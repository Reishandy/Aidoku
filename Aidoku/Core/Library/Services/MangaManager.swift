//
//  MangaManager.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/14/22.
//

import AidokuRunner
@preconcurrency import BackgroundTasks
import CoreData
import Nuke
import os
import UIKit

actor MangaManager {
    private enum LibraryRefreshStatus: Sendable {
        case completed
        case skippedNoWifi
        case skippedEmpty
        case cancelled
    }

    private struct LibraryRefreshOutcome: Sendable {
        let status: LibraryRefreshStatus
        let queuedAutoDownloads: Bool
    }

    private struct MangaRefreshUpdateOptions: Sendable {
        let updateMetadata: Bool
        let autoDownloadEnabled: Bool
        let checkAllRead: Bool
        let cancellationFlag: BackgroundCancellationFlag
    }

    private struct FetchedMangaUpdate: Sendable {
        let mangaId: MangaIdentifier
        let mangaTitle: String?
        let mangaHashValue: Int
        let newManga: AidokuRunner.Manga
    }

    private struct QueuedAutoDownload: Sendable {
        let manga: AidokuRunner.Manga
        let newChapters: [AidokuRunner.Chapter]
        let allExistingChaptersRead: Bool
    }

    private struct BatchRefreshUpdateResult: Sendable {
        let summaries: [NotificationManager.NewChaptersSummary]
        let queuedAutoDownloads: [QueuedAutoDownload]

        static let empty = Self(summaries: [], queuedAutoDownloads: [])
    }

    static let shared = MangaManager()

    private static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".libraryRefresh"
    private static let continuedTaskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".libraryRefresh.continued"

    private var libraryRefreshTask: Task<LibraryRefreshOutcome, Never>?
    private var libraryRefreshCancellation: BackgroundCancellationFlag?
    private var libraryRefreshProgressTask: Task<(), Never>?
    private var onLibraryRefreshProgress: (@MainActor (Progress) -> Void)?
    private var activeBackgroundProgressTask: ProgressReporting?
    private var isSubmittingContinuedRefresh = false
    private var continuedRefreshSubmitToken: UUID?
    private var lastBgSubtitle: String?
    private var lastLoggedRefreshProgressBucket: Int = -1

    private var targetCategories: [String]?
    private var skipReachabilityCheck: Bool = false

    private static let maxConcurrentLibraryUpdateTasks = 6
    private static let deferredRefreshRetryInterval: TimeInterval = 3600

    nonisolated func getNextChapter(
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter],
        readingHistory: [String: (page: Int, date: Int)],
        sortAscending: Bool
    ) -> AidokuRunner.Chapter? {
        let resumeLastOpened = AppSettings.library.resumeLastOpenedChapter.get()

        // 1. Resume Reading: Find the most recently read chapter that isn't
        // completed, unless the "resume last opened" option is enabled.
        var selectedChapter: AidokuRunner.Chapter?
        var selectedDate: Int = -1

        for chapter in chapters {
            guard
                let history = readingHistory[chapter.id],
                resumeLastOpened || history.page != -1,
                history.date > selectedDate
            else { continue }

            if chapter.locked {
                let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
                let isDownloaded = DownloadManager.shared.getDownloadStatus(for: identifier) == .finished
                guard isDownloaded else { continue }
            }

            selectedDate = history.date
            selectedChapter = chapter
        }

        if let selectedChapter {
            return selectedChapter
        }

        // 2. Fallback: Find first uncompleted chapter in sort order (Start Reading)
        let sorted = sortAscending ? chapters : chapters.reversed()

        return sorted.first(where: { chapter in
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
            let isDownloaded = DownloadManager.shared.getDownloadStatus(for: identifier) == .finished
            let isUnlocked = !chapter.locked || isDownloaded
            let history = readingHistory[chapter.id]
            let isCompleted = history?.page ?? 0 == -1

            return isUnlocked && !isCompleted
        })
    }

    /// Fetches the stored chapters for a manga in the user's sort order, along with the next chapter to read.
    nonisolated func getNextChapter(
        mangaId: MangaIdentifier,
        fallbackChapters: [AidokuRunner.Chapter]? = nil,
        fetchIfNeeded: Bool = false
    ) async -> (chapters: [AidokuRunner.Chapter], nextChapter: AidokuRunner.Chapter?) {
        let readingHistory = await CoreDataManager.shared.getReadingHistory(mangaId: mangaId)
        var chapters = await CoreDataManager.shared.getChapters(mangaId: mangaId)
            .map { $0.toNew() }

        // chapters are only stored for manga in the library, so fall back to the ones we have loaded
        if chapters.isEmpty {
            if let fallbackChapters, !fallbackChapters.isEmpty {
                chapters = fallbackChapters
            } else if fetchIfNeeded, let source = await SourceManager.shared.source(for: mangaId.sourceKey) {
                let manga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
                let updatedManga = try? await source.getMangaUpdate(
                    manga: manga,
                    needsDetails: false,
                    needsChapters: true
                )
                chapters = updatedManga?.chapters ?? []
            }
        }

        let filters = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getMangaChapterFilters(
                mangaId: mangaId,
                context: context
            )
        }
        let sortOption = ChapterSortOption(flags: filters.flags)
        let sortAscending = filters.flags & ChapterFlagMask.sortAscending != 0

        let sortedChapters: [AidokuRunner.Chapter] = switch sortOption {
            case .sourceOrder:
                sortAscending ? chapters.reversed() : chapters
            case .chapter:
                chapters.sorted {
                    let lhs = $0.chapterNumber ?? -1
                    let rhs = $1.chapterNumber ?? -1
                    return sortAscending ? lhs < rhs : lhs > rhs
                }
            case .uploadDate:
                chapters.sorted {
                    let lhs = $0.dateUploaded ?? .distantPast
                    let rhs = $1.dateUploaded ?? .distantPast
                    return sortAscending ? lhs < rhs : lhs > rhs
                }
        }

        let manga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
        let nextChapter = getNextChapter(
            manga: manga,
            chapters: sortedChapters,
            readingHistory: readingHistory,
            sortAscending: sortAscending
        )

        return (sortedChapters, nextChapter)
    }
}

// MARK: - Library Managing
extension MangaManager {
    func addToLibrary(
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter] = [],
        fetchMangaDetails: Bool = false
    ) async {
        var manga = manga
        var chapters = chapters
        // update manga or chapters
        if fetchMangaDetails || chapters.isEmpty {
            if let source = await SourceManager.shared.source(for: manga.sourceKey) {
                manga = (try? await source.getMangaUpdate(manga: manga, needsDetails: fetchMangaDetails, needsChapters: chapters.isEmpty)) ?? manga
                chapters = manga.chapters ?? chapters
            }
        }
        await CoreDataManager.shared.container.performBackgroundTask { [manga, chapters] context in
            CoreDataManager.shared.addToLibrary(
                manga: manga,
                chapters: chapters,
                context: context
            )
            // add to default category
            let defaultCategory = AppSettings.library.defaultCategory.get()
            if let defaultCategory {
                let hasCategory = CoreDataManager.shared.hasCategory(title: defaultCategory, context: context)
                if hasCategory {
                    CoreDataManager.shared.addCategoriesToManga(
                        mangaId: manga.identifier,
                        categories: [defaultCategory],
                        context: context
                    )
                }
            }
            do {
                try context.save()
            } catch {
                LogManager.logger.error("MangaManager.addToLibrary: \(error.localizedDescription)")
            }
        }
        // add enhanced trackers
        await TrackerManager.shared.bindEnhancedTrackers(manga: manga)

        let mangaId = manga.identifier
        await MainActor.run {
            NotificationCenter.default.post(name: .addToLibrary, object: mangaId)
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
        }
    }

    func removeFromLibrary(mangaId: MangaIdentifier) async {
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.removeManga(mangaId: mangaId, context: context)
            CoreDataManager.shared.removeChapters(mangaId: mangaId, context: context)
            CoreDataManager.shared.removeTracks(mangaId: mangaId, context: context)
            do {
                try context.save()
            } catch {
                LogManager.logger.error("Failed to remove manga: \(error)")
            }
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .removeFromLibrary, object: mangaId)
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
    }

    func removeFromLibrary(mangaIds: [MangaIdentifier]) async {
        if mangaIds.count > 100 {
            await UIApplication.shared.appDelegate?.showLoadingIndicator()
        }
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.removeFromLibrary(ids: mangaIds, context: context)
            do {
                try context.save()
            } catch {
                LogManager.logger.error("Failed to remove multiple manga: \(error)")
            }
        }
        await MainActor.run {
            for id in mangaIds {
                NotificationCenter.default.post(name: .removeFromLibrary, object: id)
            }
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
        await UIApplication.shared.appDelegate?.hideLoadingIndicator()
    }

    func restoreToLibrary(
        manga: Manga,
        chapters: [Chapter],
        trackItems: [TrackItem],
        categories: [String]
    ) async {
        let newManga = manga.toNew()
        let newChapters = chapters.map { $0.toNew() }
        let lastOpened = manga.lastOpened
        let lastUpdated = manga.lastUpdated
        let lastUpdatedChapters = manga.lastUpdatedChapters
        let lastChapter = manga.lastChapter
        let lastRead = manga.lastRead
        let dateAdded = manga.dateAdded

        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.addToLibrary(
                manga: newManga,
                chapters: newChapters,
                context: context
            )

            if let libraryObject = CoreDataManager.shared.getLibraryManga(
                mangaId: newManga.identifier,
                context: context
            ) {
                if
                    let lastOpened,
                    let lastUpdated,
                    let lastUpdatedChapters,
                    let dateAdded
                {
                    libraryObject.lastOpened = lastOpened
                    libraryObject.lastUpdated = lastUpdated
                    libraryObject.lastUpdatedChapters = lastUpdatedChapters
                    libraryObject.lastChapter = lastChapter
                    libraryObject.lastRead = lastRead
                    libraryObject.dateAdded = dateAdded
                }
            }

            for item in trackItems {
                CoreDataManager.shared.createTrack(
                    id: item.id,
                    trackerId: item.trackerId,
                    mangaId: item.mangaId,
                    title: item.title,
                    context: context
                )
            }

            for category in categories {
                let hasCategory = CoreDataManager.shared.hasCategory(title: category, context: context)
                if !hasCategory {
                    CoreDataManager.shared.createCategory(title: category, context: context)
                }
            }
            CoreDataManager.shared.addCategoriesToManga(
                mangaId: newManga.identifier,
                categories: categories,
                context: context
            )

            do {
                try context.save()
            } catch {
                LogManager.logger.error(
                    "MangaManager.restoreToLibrary: \(error.localizedDescription)")
            }
        }
    }

    static func shouldAskForCategories() async -> Bool {
        let categories = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getCategoryTitles(sorted: false, context: context)
        }
        guard !categories.isEmpty else { return false }
        if
            let defaultCategory = AppSettings.library.defaultCategory.get(),
            defaultCategory == "none" || categories.contains(defaultCategory)
        {
            return false
        }
        return true
    }
}

// MARK: - Category Managing
extension MangaManager {
    func setCategories(mangaId: MangaIdentifier, categories: [String]) async {
        await CoreDataManager.shared.setMangaCategories(
            mangaId: mangaId,
            categories: categories
        )
        NotificationCenter.default.post(name: .updateMangaCategories, object: MangaInfo(id: mangaId))
    }
}

// MARK: - Library Updating
extension MangaManager {
    nonisolated func register() {
#if !targetEnvironment(simulator)
        let registeredScheduled = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskIdentifier,
            using: nil
        ) { @Sendable [weak self] task in
            guard let self else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleRegisteredTask(task)
        }
        BGTaskScheduler.logger.notice(
            "Registered BGProcessingTask id=\(Self.taskIdentifier, privacy: .public) success=\(registeredScheduled)"
        )

        if #available(iOS 26.0, *) {
            let registeredContinued = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.continuedTaskIdentifier,
                using: nil
            ) { @Sendable [weak self] task in
                guard let self else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.handleRegisteredTask(task)
            }
            BGTaskScheduler.logger.notice(
                "Registered BGContinuedProcessingTask id=\(Self.continuedTaskIdentifier, privacy: .public) success=\(registeredContinued)"
            )
        }
#endif
    }

#if !targetEnvironment(simulator)
    private nonisolated func handleRegisteredTask(_ task: BGTask) {
        let completionGuard = BGTaskCompletionGuard(task: task)
        BGTaskScheduler.logger.notice("Library refresh BGTask launched id=\(task.identifier, privacy: .public)")

        task.expirationHandler = {
            BGTaskScheduler.logger.warning("Library refresh BGTask expired id=\(task.identifier, privacy: .public)")
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                completionGuard.complete(success: false, reason: "expired_timeout")
            }
            Task {
                await self.handleBackgroundTaskExpiration()
                completionGuard.complete(success: false, reason: "expired")
            }
        }

        Task { @Sendable in
            let status = await self.runBackgroundLibraryRefresh(bgTask: task)
            switch status {
                case .completed:
                    completionGuard.complete(success: true, reason: "completed")
                    let isForeground = await MainActor.run { UIApplication.shared.applicationState == .active }
                    if isForeground {
                        await DownloadManager.shared.startQueuedDownloadsIfNeeded()
                    }
                    await self.scheduleLibraryRefresh()
                case .skippedNoWifi:
                    completionGuard.complete(success: false, reason: "skipped_no_wifi")
                    await self.scheduleDeferredLibraryRefresh()
                case .skippedEmpty:
                    completionGuard.complete(success: true, reason: "skipped_empty")
                case .cancelled:
                    completionGuard.complete(success: false, reason: "cancelled_or_expired")
            }
        }
    }
#endif

    private func handleBackgroundTaskExpiration() async {
        isSubmittingContinuedRefresh = false
        continuedRefreshSubmitToken = nil
        libraryRefreshCancellation?.cancel()
        libraryRefreshTask?.cancel()
        _ = await libraryRefreshTask?.value
        await DownloadManager.shared.pauseDownloadsForExpiration()
        activeBackgroundProgressTask = nil
    }

    private func runBackgroundLibraryRefresh(bgTask: BGTask) async -> LibraryRefreshStatus {
        let progressTask = bgTask as? ProgressReporting
        return await refreshLibraryInternal(
            categories: targetCategories,
            skipReachabilityCheck: skipReachabilityCheck,
            forceAll: false,
            bgTask: bgTask,
            progressTask: progressTask
        )
    }

    private nonisolated func isBlockedByNoWifi(skipReachabilityCheck: Bool) -> Bool {
        !skipReachabilityCheck
            && AppSettings.library.updateOnlyOnWifi.get()
            && Reachability.getConnectionType() != .wifi
    }

    private nonisolated func libraryUpdateInterval() -> Double {
        switch AppSettings.library.updateInterval.get() {
            case "12hours": 43200
            case "daily": 86400
            case "2days": 172800
            case "weekly": 604800
            default: 0
        }
    }

    private func hasLibraryManga(categories: [String]?) async -> Bool {
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.hasLibraryManga(categories: categories, context: context)
        }
    }

    private func submitScheduledLibraryRefresh(earliestBeginDate: Date) {
#if !targetEnvironment(simulator)
        // schedule task for the future
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = earliestBeginDate
        request.requiresExternalPower = false
        request.requiresNetworkConnectivity = true

        Task {
            do {
                try await BGTaskScheduler.shared.submit(request: request)
                BGTaskScheduler.logger.notice(
                    "Scheduled BGProcessingTaskRequest id=\(Self.taskIdentifier, privacy: .public) earliestBeginDate=\(earliestBeginDate)"
                )
            } catch {
                BGTaskScheduler.logSubmissionError(error, identifier: Self.taskIdentifier, context: "Library refresh BGProcessingTask submit")
                LogManager.logger.error("Could not schedule library refresh: \(error)")
            }
        }
#endif
    }

    private func scheduleDeferredLibraryRefresh() {
        let interval = libraryUpdateInterval()
        guard interval > 0 else {
#if !targetEnvironment(simulator)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
#endif
            return
        }
        submitScheduledLibraryRefresh(
            earliestBeginDate: Date.now.addingTimeInterval(min(interval, Self.deferredRefreshRetryInterval))
        )
    }

    func scheduleLibraryRefresh() {
        let lastUpdated = AppSettings.library.lastUpdated.get()
        let interval = libraryUpdateInterval()
        guard interval > 0 else {
#if !targetEnvironment(simulator)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
#endif
            return
        }
        let nextUpdateTime = lastUpdated + interval

        if nextUpdateTime < Date.now {
            guard !AppSettings.flags.libraryRefreshInProgress.get() else { return }
            guard !isBlockedByNoWifi(skipReachabilityCheck: false) else {
                BGTaskScheduler.logger.notice(
                    "Deferring overdue library refresh because Wi-Fi is required and unavailable"
                )
                scheduleDeferredLibraryRefresh()
                return
            }
            // interval time has passed, refresh now
            Task {
                guard await hasLibraryManga(categories: nil) else { return }
                let isForeground = await MainActor.run { UIApplication.shared.applicationState == .active }
                if isForeground {
                    await backgroundRefreshLibrary()
                } else {
                    await refreshLibrary()
                }
            }
        } else {
            submitScheduledLibraryRefresh(earliestBeginDate: nextUpdateTime)
        }
    }

    func backgroundRefreshLibrary(categories: [String]? = nil, skipReachabilityCheck: Bool = false) async {
        guard !isBlockedByNoWifi(skipReachabilityCheck: skipReachabilityCheck) else {
            BGTaskScheduler.logger.notice(
                "Skipping library refresh because Wi-Fi is required and unavailable"
            )
            scheduleDeferredLibraryRefresh()
            return
        }
        guard await hasLibraryManga(categories: categories) else {
            return
        }

        if libraryRefreshTask == nil && !isSubmittingContinuedRefresh {
            targetCategories = categories
            self.skipReachabilityCheck = skipReachabilityCheck
        }

#if !targetEnvironment(simulator)
        if
            libraryRefreshTask == nil,
            #available(iOS 26.0, *),
            AppSettings.library.backgroundRefresh.get(),
            !ProcessInfo.processInfo.isMacCatalystApp
        {
            if isSubmittingContinuedRefresh {
                BGTaskScheduler.logger.debug("Library refresh BGContinuedProcessingTask submission already in flight")
                return
            }

            let isForeground = await MainActor.run { UIApplication.shared.applicationState == .active }
            if isForeground {
                let token = UUID()
                continuedRefreshSubmitToken = token
                isSubmittingContinuedRefresh = true
                let request = BGContinuedProcessingTaskRequest(
                    identifier: Self.continuedTaskIdentifier,
                    title: NSLocalizedString("REFRESHING_LIBRARY"),
                    subtitle: NSLocalizedString("PROCESSING_ENTRIES")
                )
                request.strategy = .fail
                BGTaskScheduler.logger.notice(
                    "Submitting BGContinuedProcessingTaskRequest id=\(Self.continuedTaskIdentifier, privacy: .public)"
                )
                do {
                    try await BGTaskScheduler.shared.submit(request: request)
                    BGTaskScheduler.logger.notice(
                        "Submitted BGContinuedProcessingTaskRequest id=\(Self.continuedTaskIdentifier, privacy: .public)"
                    )
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        await self?.handleContinuedRefreshSubmitTimeout(
                            token: token,
                            categories: categories,
                            skipReachabilityCheck: skipReachabilityCheck
                        )
                    }
                    return
                } catch {
                    continuedRefreshSubmitToken = nil
                    isSubmittingContinuedRefresh = false
                    BGTaskScheduler.logSubmissionError(
                        error,
                        identifier: Self.continuedTaskIdentifier,
                        context: "Library refresh BGContinuedProcessingTask submit"
                    )
                    LogManager.logger.error("Failed to start background library refresh: \(error)")
                }
            }
        }
#endif

        await refreshLibrary(categories: categories, skipReachabilityCheck: skipReachabilityCheck)
    }

    private func handleContinuedRefreshSubmitTimeout(
        token: UUID,
        categories: [String]?,
        skipReachabilityCheck: Bool
    ) async {
        guard continuedRefreshSubmitToken == token, isSubmittingContinuedRefresh else { return }
        continuedRefreshSubmitToken = nil
        isSubmittingContinuedRefresh = false
        BGTaskScheduler.logger.warning(
            "Timed out waiting for BGContinuedProcessingTask launch id=\(Self.continuedTaskIdentifier, privacy: .public)"
        )
        let isForeground = await MainActor.run { UIApplication.shared.applicationState == .active }
        if isForeground {
            await refreshLibrary(categories: categories, skipReachabilityCheck: skipReachabilityCheck)
        }
    }

    /// Refresh manga objects in library.
    func refreshLibrary(
        categories: [String]? = nil,
        skipReachabilityCheck: Bool? = nil,
        forceAll: Bool = false,
        task: (ProgressReporting & Sendable)? = nil
    ) async {
        _ = await refreshLibraryInternal(
            categories: categories,
            skipReachabilityCheck: skipReachabilityCheck ?? self.skipReachabilityCheck,
            forceAll: forceAll,
            bgTask: nil,
            progressTask: task
        )
    }

    private func refreshLibraryInternal(
        categories: [String]?,
        skipReachabilityCheck: Bool,
        forceAll: Bool,
        bgTask: BGTask?,
        progressTask: ProgressReporting?
    ) async -> LibraryRefreshStatus {
        continuedRefreshSubmitToken = nil
        isSubmittingContinuedRefresh = false

        if let progressTask {
            activeBackgroundProgressTask = progressTask
            lastBgSubtitle = nil
            lastLoggedRefreshProgressBucket = -1
            progressTask.progress.totalUnitCount = 1
            progressTask.progress.completedUnitCount = 0
        }

        let tabController = await UIApplication.shared.firstKeyWindow?.rootViewController as? TabBarController

        if let existingTask = libraryRefreshTask {
            // wait for already running library refresh
            let outcome = await existingTask.value
            return outcome.status
        }

        let cancellationFlag = BackgroundCancellationFlag()
        libraryRefreshCancellation = cancellationFlag
        AppSettings.flags.libraryRefreshInProgress.set(true)
        let deferAutoDownloadStart = bgTask != nil

        let task = Task<LibraryRefreshOutcome, Never> {
            await doLibraryRefresh(
                categories: categories,
                skipReachabilityCheck: skipReachabilityCheck,
                forceAll: forceAll,
                deferAutoDownloadStart: deferAutoDownloadStart,
                cancellationFlag: cancellationFlag,
                refreshStarted: {
                    await tabController?.showLibraryRefreshView()

                    self.onLibraryRefreshProgress = { progress in
                        tabController?.setLibraryRefreshProgress(Float(progress.fractionCompleted))
                    }
                }
            )
        }
        libraryRefreshTask = task
        let outcome = await task.value

        libraryRefreshTask = nil
        libraryRefreshCancellation = nil
        AppSettings.flags.libraryRefreshInProgress.reset()
        self.targetCategories = nil
        self.skipReachabilityCheck = false

        if cancellationFlag.isCancelled {
            await tabController?.hideAccessoryView()
            activeBackgroundProgressTask = nil
            return .cancelled
        }

        guard outcome.status == .completed else {
            await tabController?.hideAccessoryView()
            activeBackgroundProgressTask = nil
            if bgTask == nil && outcome.status == .skippedNoWifi {
                scheduleDeferredLibraryRefresh()
            }
            return outcome.status
        }

        let isActiveBeforeHide = await MainActor.run { UIApplication.shared.applicationState == .active }
        if isActiveBeforeHide {
            // wait 0.5s for final progress animation to complete
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        await tabController?.hideAccessoryView()

        guard !cancellationFlag.isCancelled else {
            activeBackgroundProgressTask = nil
            return .cancelled
        }

        NotificationCenter.default.post(name: .updateLibrary, object: nil)

        if outcome.queuedAutoDownloads {
            let appState = await MainActor.run { UIApplication.shared.applicationState }
            if appState == .active {
                activeBackgroundProgressTask = nil
                if bgTask == nil {
                    await DownloadManager.shared.startQueuedDownloadsIfNeeded()
                }
            } else if let bgTask {
                BGTaskScheduler.logger.notice(
                    "Running queued auto-downloads inside active refresh BGTask id=\(bgTask.identifier, privacy: .public)"
                )
                let downloadsCompleted = await DownloadManager.shared.runQueuedDownloads(for: progressTask)
                activeBackgroundProgressTask = nil
                if !downloadsCompleted {
                    return .cancelled
                }
            } else {
                BGTaskScheduler.logger.notice("Auto-downloads queued in background; will start on next foreground activation")
                activeBackgroundProgressTask = nil
            }
        } else {
            activeBackgroundProgressTask = nil
        }

        if bgTask == nil {
            scheduleLibraryRefresh()
        }

        return .completed
    }

    /// Check if a manga should skip updating based on skip options.
    private nonisolated func shouldSkip(
        manga: Manga,
        options: [String],
        excludedCategories: [String] = [],
        loadedSourceKeys: Set<String>,
        context: NSManagedObjectContext
    ) -> Bool {
        // update strategy is never
        if manga.updateStrategy == .never {
            return true
        }
        // next update time hasn't been reached
        if let nextUpdateTime = manga.nextUpdateTime {
            if nextUpdateTime > Date() {
                return true
            }
        }
        // source is missing
        if !loadedSourceKeys.contains(manga.sourceId) {
            return true
        }
        // completed
        if options.contains("completed") && manga.status == .completed {
            return true
        }
        // has unread chapters
        if options.contains("hasUnread") && CoreDataManager.shared.unreadCount(
            mangaId: manga.identifier,
            lang: manga.langFilter,
            scanlators: manga.scanlatorFilter,
            context: context
        ) > 0 {
            return true
        }
        // has no read chapters
        if options.contains("notStarted") && CoreDataManager.shared.readCount(
            mangaId: manga.identifier,
            lang: manga.langFilter,
            scanlators: manga.scanlatorFilter,
            context: context
        ) == 0 {
            return true
        }

        if !excludedCategories.isEmpty {
            // check if excluded via category
            let categories = CoreDataManager.shared.getCategories(
                mangaId: manga.identifier,
                context: context
            ).compactMap { $0.title }

            if !categories.isEmpty {
                if excludedCategories.contains(where: categories.contains) {
                    return true
                }
            }
        }

        return false
    }

    private func reportBackgroundRefreshProgress(completed: Int, total: Int) {
        guard let task = activeBackgroundProgressTask else { return }

        let safeTotal = max(1, total)
        let safeCompleted = min(safeTotal, max(0, completed))
        task.progress.totalUnitCount = Int64(safeTotal)
        task.progress.completedUnitCount = Int64(safeCompleted)

        if #available(iOS 26.0, *), let continuedTask = task as? BGContinuedProcessingTask {
            let subtitle = String(format: NSLocalizedString("%i_OF_%i"), safeCompleted, safeTotal)
            if subtitle != lastBgSubtitle {
                lastBgSubtitle = subtitle
                continuedTask.updateTitle(
                    NSLocalizedString("REFRESHING_LIBRARY"),
                    subtitle: subtitle
                )
            }
        }

        let bucket = Int((Double(safeCompleted) / Double(safeTotal)) * 10)
        if bucket > lastLoggedRefreshProgressBucket {
            lastLoggedRefreshProgressBucket = bucket
            BGTaskScheduler.logger.debug("Library refresh BGTask progress \(safeCompleted)/\(safeTotal)")
        }
    }

    private func doLibraryRefresh(
        categories: [String]?,
        skipReachabilityCheck: Bool,
        forceAll: Bool,
        deferAutoDownloadStart: Bool,
        cancellationFlag: BackgroundCancellationFlag,
        refreshStarted: (() async -> Void)? = nil
    ) async -> LibraryRefreshOutcome {
        guard !cancellationFlag.isCancelled else { return .init(status: .cancelled, queuedAutoDownloads: false) }

        // check if connected to wi-fi before doing any network or database work
        guard !isBlockedByNoWifi(skipReachabilityCheck: skipReachabilityCheck) else {
            return .init(status: .skippedNoWifi, queuedAutoDownloads: false)
        }

        // make sure user agent and sources have loaded before doing library refresh
        _ = await UserAgentProvider.shared.getUserAgent()
        await SourceManager.shared.waitForSourcesLoad()
        guard !cancellationFlag.isCancelled else { return .init(status: .cancelled, queuedAutoDownloads: false) }

        // process failed tracker updates first
        await TrackerManager.shared.processPendingUpdates()
        guard !cancellationFlag.isCancelled else { return .init(status: .cancelled, queuedAutoDownloads: false) }

        // fetch all library items from db
        let allManga = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getLibraryManga(categories: categories, context: context).compactMap { $0.manga?.toManga() }
        }
        guard !cancellationFlag.isCancelled else { return .init(status: .cancelled, queuedAutoDownloads: false) }

        // ensure there are manga to update
        guard !allManga.isEmpty else {
            return .init(status: .skippedEmpty, queuedAutoDownloads: false)
        }

        // re-check wi-fi in case connectivity changed while waiting for sources
        guard !isBlockedByNoWifi(skipReachabilityCheck: skipReachabilityCheck) else {
            return .init(status: .skippedNoWifi, queuedAutoDownloads: false)
        }

        let skipOptions = forceAll ? [] : AppSettings.library.skipTitles.get()
        let selectedCategorySet = Set(categories ?? [])
        let excludedCategories = forceAll
            ? []
            : AppSettings.library.excludedUpdateCategories.get().filter { !selectedCategorySet.contains($0) }
        let updateMetadata = forceAll || AppSettings.library.refreshMetadata.get()

        await refreshStarted?()

        let allLoadedSourceKeys = await Set(SourceManager.shared.getLoadedSources().map { $0.key })

        // filter items that we should skip
        let filteredManga = await CoreDataManager.shared.container.performBackgroundTask { context in
            allManga.filter { manga in
                !self.shouldSkip(
                    manga: manga,
                    options: skipOptions,
                    excludedCategories: excludedCategories,
                    loadedSourceKeys: allLoadedSourceKeys,
                    context: context
                )
            }
        }
        guard !cancellationFlag.isCancelled else { return .init(status: .cancelled, queuedAutoDownloads: false) }

        let total = filteredManga.count
        var completed = 0
        reportBackgroundRefreshProgress(completed: 0, total: max(1, total))

        struct RefreshTarget: Sendable {
            let manga: AidokuRunner.Manga
            let sourceId: String
            let mangaId: MangaIdentifier
            let title: String?
            let hashValue: Int
        }

        let targets = filteredManga.map {
            RefreshTarget(
                manga: $0.toNew(),
                sourceId: $0.sourceId,
                mangaId: $0.identifier,
                title: $0.title,
                hashValue: $0.hashValue
            )
        }

        var fetchedUpdates: [FetchedMangaUpdate] = []
        fetchedUpdates.reserveCapacity(targets.count)
        var newDetails: [Int: AidokuRunner.Manga] = [:]
        let progress = Progress(totalUnitCount: Int64(total))

        await withTaskGroup(of: (RefreshTarget, AidokuRunner.Manga?).self) { group in
            var nextIndex = 0
            let initialBatch = min(Self.maxConcurrentLibraryUpdateTasks, targets.count)

            for _ in 0..<initialBatch {
                guard !cancellationFlag.isCancelled else { break }
                let target = targets[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard !cancellationFlag.isCancelled else { return (target, nil) }
                    let newManga = try? await SourceManager.shared.source(for: target.sourceId)?
                        .getMangaUpdate(manga: target.manga, needsDetails: updateMetadata, needsChapters: true)
                    return (target, newManga)
                }
            }

            for await (target, newManga) in group {
                guard !cancellationFlag.isCancelled else {
                    group.cancelAll()
                    break
                }

                if let newManga {
                    if updateMetadata {
                        newDetails[target.hashValue] = newManga
                    }
                    fetchedUpdates.append(.init(
                        mangaId: target.mangaId,
                        mangaTitle: target.title,
                        mangaHashValue: target.hashValue,
                        newManga: newManga
                    ))
                }

                completed += 1
                progress.completedUnitCount = Int64(completed)
                let reportedCompleted = total > 1 ? min(completed, total - 1) : 0
                reportBackgroundRefreshProgress(completed: reportedCompleted, total: total)
                updateLibraryRefreshProgress(progress)

                if nextIndex < targets.count, !cancellationFlag.isCancelled {
                    let nextTarget = targets[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        guard !cancellationFlag.isCancelled else { return (nextTarget, nil) }
                        let newManga = try? await SourceManager.shared.source(for: nextTarget.sourceId)?
                            .getMangaUpdate(manga: nextTarget.manga, needsDetails: updateMetadata, needsChapters: true)
                        return (nextTarget, newManga)
                    }
                }
            }
        }

        guard !cancellationFlag.isCancelled else {
            return .init(status: .cancelled, queuedAutoDownloads: false)
        }

        let notificationsEnabled = NotificationManager.shared.isEnabled()
        let autoDownloadEnabled = AppSettings.downloads.autoDownload.get()
        let checkAllRead = autoDownloadEnabled && AppSettings.downloads.autoDownloadConditions.get().contains("allRead")

        let updateOptions = MangaRefreshUpdateOptions(
            updateMetadata: updateMetadata,
            autoDownloadEnabled: autoDownloadEnabled,
            checkAllRead: checkAllRead,
            cancellationFlag: cancellationFlag
        )

        let batchResult = await applyLibraryMangaUpdates(
            fetchedUpdates,
            options: updateOptions
        )

        guard !cancellationFlag.isCancelled else {
            return .init(status: .cancelled, queuedAutoDownloads: false)
        }

        var queuedAutoDownloads = false
        for entry in batchResult.queuedAutoDownloads {
            guard !cancellationFlag.isCancelled else {
                return .init(status: .cancelled, queuedAutoDownloads: queuedAutoDownloads)
            }
            let didQueue = await DownloadManager.shared.autoDownload(
                manga: entry.manga,
                newChapters: entry.newChapters,
                allExistingChaptersRead: entry.allExistingChaptersRead,
                autoStart: !deferAutoDownloadStart
            )
            queuedAutoDownloads = queuedAutoDownloads || didQueue
        }

        if !queuedAutoDownloads {
            reportBackgroundRefreshProgress(completed: total, total: total)
        }

        guard !cancellationFlag.isCancelled else {
            return .init(status: .cancelled, queuedAutoDownloads: queuedAutoDownloads)
        }

        let isBackground = await MainActor.run { UIApplication.shared.applicationState != .active }
        if isBackground, notificationsEnabled, !batchResult.summaries.isEmpty {
            await NotificationManager.shared.notifyNewChapters(batchResult.summaries)
        }

        if updateMetadata {
            for mangaItem in filteredManga {
                guard let newInfo = newDetails[mangaItem.hashValue] else { continue }
                mangaItem.load(from: newInfo.toOld())
            }
        }

        AppSettings.library.lastUpdated.set(Date.now)
        return .init(status: .completed, queuedAutoDownloads: queuedAutoDownloads)
    }

    private func applyLibraryMangaUpdates(
        _ updates: [FetchedMangaUpdate],
        options: MangaRefreshUpdateOptions
    ) async -> BatchRefreshUpdateResult {
        guard !updates.isEmpty, !options.cancellationFlag.isCancelled else {
            return .empty
        }

        return await CoreDataManager.shared.container.performBackgroundTask { context -> BatchRefreshUpdateResult in
            var summaries: [NotificationManager.NewChaptersSummary] = []
            var queuedAutoDownloads: [QueuedAutoDownload] = []

            for update in updates {
                guard !options.cancellationFlag.isCancelled else { return .empty }
                guard
                    let libraryObject = CoreDataManager.shared.getLibraryManga(
                        mangaId: update.mangaId,
                        context: context
                    ),
                    let mangaObject = libraryObject.manga
                else {
                    continue
                }

                // update details
                var metadataChanged = false
                if options.updateMetadata {
                    mangaObject.load(from: update.newManga)
                    metadataChanged = mangaObject.hasChanges
                }

                // update chapters
                guard let chapters = update.newManga.chapters, !chapters.isEmpty else {
                    if metadataChanged {
                        libraryObject.lastUpdated = Date.now
                    }
                    continue
                }

                // check read status before inserting new chapters so newly added chapters aren't counted as unread
                let normalizedScanlators = mangaObject.scanlatorFilter?.isEmpty == false ? mangaObject.scanlatorFilter : nil
                let allExistingChaptersRead = options.checkAllRead
                    && CoreDataManager.shared.unreadCount(
                        mangaId: update.mangaId,
                        lang: mangaObject.langFilter,
                        scanlators: normalizedScanlators,
                        context: context
                    ) == 0
                    && CoreDataManager.shared.readCount(
                        mangaId: update.mangaId,
                        lang: mangaObject.langFilter,
                        scanlators: normalizedScanlators,
                        context: context
                    ) > 0

                let newChapters = CoreDataManager.shared.setChapters(
                    chapters,
                    mangaId: update.mangaId,
                    context: context
                )
                var notifiableCount = 0
                var chaptersToAutoDownload: [AidokuRunner.Chapter] = []
                if !newChapters.isEmpty {
                    // add manga updates
                    let scanlatorFilter = mangaObject.scanlatorFilter ?? []
                    for chapter in newChapters
                    where
                        (mangaObject.langFilter != nil ? chapter.lang == mangaObject.langFilter : true)
                        && (!scanlatorFilter.isEmpty ? scanlatorFilter.contains(chapter.scanlator ?? "") : true)
                    {
                        CoreDataManager.shared.createMangaUpdate(
                            mangaId: update.mangaId,
                            chapterObject: chapter,
                            context: context
                        )
                        notifiableCount += 1
                        if options.autoDownloadEnabled && !chapter.locked && chapter.history?.completed != true {
                            chaptersToAutoDownload.append(chapter.toNewChapter())
                        }
                    }
                    libraryObject.lastChapter = chapters.compactMap { $0.dateUploaded }.max()
                    libraryObject.lastUpdatedChapters = Date.now
                }

                if metadataChanged || !newChapters.isEmpty {
                    libraryObject.lastUpdated = Date.now
                }

                if notifiableCount > 0 {
                    summaries.append(NotificationManager.NewChaptersSummary(
                        mangaIdentifier: update.mangaId,
                        mangaTitle: mangaObject.title.isEmpty ? (update.mangaTitle ?? "") : mangaObject.title,
                        chapterCount: notifiableCount
                    ))
                }

                if !chaptersToAutoDownload.isEmpty {
                    queuedAutoDownloads.append(QueuedAutoDownload(
                        manga: mangaObject.toNewManga(),
                        newChapters: chaptersToAutoDownload,
                        allExistingChaptersRead: allExistingChaptersRead
                    ))
                }
            }

            guard !options.cancellationFlag.isCancelled else { return .empty }
            if context.hasChanges {
                try? context.save()
            }

            return BatchRefreshUpdateResult(
                summaries: summaries,
                queuedAutoDownloads: queuedAutoDownloads
            )
        }
    }

    private func updateLibraryRefreshProgress(_ progress: Progress) {
        libraryRefreshProgressTask?.cancel()
        libraryRefreshProgressTask = Task {
            // buffer progress updates by 100ms
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            await onLibraryRefreshProgress?(progress)
        }
    }
}

// MARK: - Detail Editing
extension MangaManager {
    // sets uploaded cover image and returns the new cover url
    func setCover(manga: AidokuRunner.Manga, cover: PlatformImage) async -> String? {
        if manga.isLocal() {
            return await LocalFileManager.shared.setCover(for: manga.key, image: cover)
        }

        // upload cover image to Documents/Covers/id.png
        let documentsDirectory = FileManager.default.documentDirectory
        let targetDirectory = documentsDirectory.appendingPathComponent("Covers")
        let ext = if #available(iOS 17.0, *) {
            "heic"
        } else {
            "png"
        }
        var targetUrl = targetDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        while targetUrl.exists {
            targetUrl = targetDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        }
        targetDirectory.createDirectory()
        do {
            let data = if #available(iOS 17.0, *) {
                cover.heicData()
            } else {
                cover.pngData()
            }
            try data?.write(to: targetUrl)
        } catch {
            LogManager.logger.error("MangaManager.setMangaCover: \(error.localizedDescription)")
            return nil
        }

        // set cover in coredata
        let coverUrl = "aidoku-image:///Covers/\(targetUrl.lastPathComponent)"
        await CoreDataManager.shared.setCover(
            mangaId: manga.identifier,
            coverUrl: coverUrl
        )

        return coverUrl
    }

    func resetCover(manga: AidokuRunner.Manga) async -> String? {
        var cover: String?
        defer {
            // set new cover and get old cover url
            let originalCover = await CoreDataManager.shared.setCover(
                mangaId: manga.identifier,
                coverUrl: cover,
                original: true
            )

            // if the original cover is an aidoku image, remove it
            if originalCover != cover, let originalCover, let url = URL(string: originalCover)?.toAidokuFileUrl() {
                url.removeItem()
            }
        }

        guard let source = await SourceManager.shared.source(for: manga.sourceKey) else { return nil }

        // fetch new manga details (for cover)
        let newManga = try? await source.getMangaUpdate(
            manga: manga,
            needsDetails: true,
            needsChapters: false
        )

        cover = newManga?.cover

        return cover
    }
}

// MARK: Migration
extension MangaManager {
    func migrate(
        copy: Bool,
        forceRemoveFromLibrary: Bool = false,
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:],
        progressReport: (@Sendable (Float) -> Void)? = nil
    ) async {
        let newDetails = await fetchNewDetails(
            fromSeries: fromSeries,
            toSeries: toSeries,
            withChapters: withChapters,
            progressReport: { counter in
                if let progressReport {
                    progressReport(Float(counter) / Float(fromSeries.count * 2))
                }
            }
        )

        await withTaskGroup(of: (from: AidokuRunner.Manga, to: AidokuRunner.Manga)?.self) { group in
            let batchSize = 10
            var counter = fromSeries.count

            for i in stride(from: 0, to: fromSeries.count, by: batchSize) {
                let batch = Array(fromSeries[i..<min(i + batchSize, fromSeries.count)])

                for oldManga in batch {
                    group.addTask {
                        guard
                            let details = newDetails[oldManga.key]
                        else { return nil }

                        let newManga = details.0
                        let newChapters = details.1

                        return await Self.migrate(
                            copy: copy,
                            forceRemoveFromLibrary: forceRemoveFromLibrary,
                            from: oldManga,
                            to: newManga,
                            withChapters: newChapters
                        )
                    }
                }

                for await result in group {
                    counter += 1
                    if let progressReport {
                        progressReport(Float(counter) / Float(fromSeries.count * 2))
                    }
                    if let result {
                        if !copy {
                            await TrackerManager.shared.bindEnhancedTrackers(manga: result.to)
                            NotificationCenter.default.post(name: .migratedManga, object: result)
                        }
                    }
                }
            }
        }
    }

    private static func migrate(
        copy: Bool,
        forceRemoveFromLibrary: Bool,
        from oldManga: AidokuRunner.Manga,
        to newManga: AidokuRunner.Manga,
        withChapters newChapters: [AidokuRunner.Chapter],
    ) async -> (AidokuRunner.Manga, AidokuRunner.Manga)? {
        // migrate settings
        if let readingMode = UserDefaults.standard.string(forKey: "Reader.readingMode.\(oldManga.identifier)") {
            UserDefaults.standard.set(readingMode, forKey: "Reader.readingMode.\(newManga.identifier)")
            if !copy {
                UserDefaults.standard.removeObject(forKey: "Reader.readingMode.\(oldManga.identifier)")
            }
        }

        // add new item to library if copying
        if copy {
            let inLibrary = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
                let storedNewManga = CoreDataManager.shared.getManga(
                    mangaId: newManga.identifier,
                    context: context
                )
                guard let storedNewManga else {
                    return false // add to library
                }
                // update details
                storedNewManga.load(from: newManga)
                // update chapters
                CoreDataManager.shared.setChapters(
                    newChapters,
                    mangaId: newManga.identifier,
                    context: context
                )
                return true
            }
            if !inLibrary {
                await MangaManager.shared.addToLibrary(
                    manga: newManga,
                    chapters: newChapters
                )
            }
        }

        // migrate/copy data
        let result: (AidokuRunner.Manga, AidokuRunner.Manga)? = await CoreDataManager.shared.container.performBackgroundTask { context in
            do {
                // update manga object in library with new data
                // remove old entry if the new one already exists in library
                if !copy {
                    var mangaObjectToUpdate: MangaObject?

                    // new is already in library
                    if newManga.key != oldManga.key, let storedNewManga = CoreDataManager.shared.getManga(
                        mangaId: newManga.identifier,
                        context: context
                    ) {
                        // update the object in the library with the new details we fetched already
                        mangaObjectToUpdate = storedNewManga
                        // remove old entry
                        CoreDataManager.shared.removeManga(
                            mangaId: oldManga.identifier,
                            context: context
                        )
                    } else {
                        // get existing old object to replace data with new details
                        mangaObjectToUpdate = CoreDataManager.shared.getManga(
                            mangaId: oldManga.identifier,
                            context: context
                        )
                    }

                    mangaObjectToUpdate?.load(from: newManga)
                }

                // copy categories
                if copy {
                    let categories = CoreDataManager.shared.getCategories(
                        mangaId: oldManga.identifier,
                        context: context
                    )
                    CoreDataManager.shared.addCategoriesToManga(
                        mangaId: newManga.identifier,
                        categories: categories,
                        context: context
                    )
                }

                // migrate history
                let storedOldHistory = CoreDataManager.shared.getHistoryForManga(
                    mangaId: oldManga.identifier,
                    context: context
                )

                var maxChapterRead = storedOldHistory
                    .compactMap { history -> NSNumber? in
                        if history.completed, let chapterNum = history.chapter?.chapter {
                            return chapterNum
                        } else {
                            return nil
                        }
                    }
                    .max { $0.decimalValue < $1.decimalValue }?
                    .floatValue

                if maxChapterRead == nil || maxChapterRead == -1 {
                    // try finding max volume read instead, in case of no chapters
                    maxChapterRead = storedOldHistory
                        .compactMap { $0.chapter?.volume != nil ? $0.chapter : nil }
                        .max { $0.volume!.decimalValue < $1.volume!.decimalValue }?
                        .volume?.floatValue
                }

                // remove old chapters and history
                if !copy {
                    CoreDataManager.shared.removeChapters(
                        mangaId: oldManga.identifier,
                        context: context
                    )

                    CoreDataManager.shared.removeHistory(
                        mangaId: oldManga.identifier,
                        context: context
                    )

                    // store new chapters
                    CoreDataManager.shared.setChapters(
                        newChapters,
                        mangaId: newManga.identifier,
                        context: context
                    )
                }

                // mark new chapters as read
                if let maxChapterRead {
                    var chaptersToMark = newChapters.filter({ $0.chapterNumber ?? Float.greatestFiniteMagnitude <= maxChapterRead })
                    if chaptersToMark.isEmpty {
                        // fall back to using volume numbers instead, in case the source we're migrating to uses volumes
                        chaptersToMark = newChapters.filter({ $0.volumeNumber ?? Float.greatestFiniteMagnitude <= maxChapterRead })
                    }
                    if !chaptersToMark.isEmpty {
                        CoreDataManager.shared.setCompleted(
                            chapterIds: chaptersToMark.map {
                                .init(sourceKey: newManga.sourceKey, mangaKey: newManga.key, chapterKey: $0.key)
                            },
                            context: context
                        )
                    }
                }

                // migrate trackers
                let trackItems = CoreDataManager.shared.getTracks(
                    mangaId: oldManga.identifier,
                    context: context
                )

                for item in trackItems {
                    guard
                        let trackId = item.id,
                        let trackerId = item.trackerId,
                        !CoreDataManager.shared.hasTrack(
                            trackerId: trackerId,
                            mangaId: newManga.identifier,
                            context: context
                        ),
                        let tracker = TrackerManager.getTracker(id: trackerId),
                        tracker.canRegister(mangaId: newManga.identifier)
                    else {
                        if !copy && newManga.identifier != oldManga.identifier {
                            context.delete(item)
                        }
                        continue
                    }

                    if copy {
                        CoreDataManager.shared.createTrack(
                            id: trackId,
                            trackerId: trackerId,
                            mangaId: newManga.identifier,
                            title: item.title,
                            context: context
                        )
                    } else {
                        item.sourceId = newManga.sourceKey
                        item.mangaId = newManga.key
                    }
                }

                try context.save()

                return (from: oldManga, to: newManga)
            } catch {
                LogManager.logger.error("Error migrating manga \(oldManga.key): \(error)")
                return nil
            }
        }

        if copy && result != nil {
            // remove old item from library
            if forceRemoveFromLibrary {
                await shared.removeFromLibrary(mangaId: oldManga.identifier)
            } else {
                await MainActor.run {
                    NotificationCenter.default.post(name: .updateLibrary, object: nil)
                }
            }
        }

        return result
    }

    private func fetchNewDetails(
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]],
        progressReport: (Int) -> Void
    ) async -> [String: (AidokuRunner.Manga, [AidokuRunner.Chapter])] {
        await withTaskGroup(
            of: (String, AidokuRunner.Manga, [AidokuRunner.Chapter])?.self,
            returning: [String: (AidokuRunner.Manga, [AidokuRunner.Chapter])].self
        ) { group in
            let batchSize = 5
            var ret: [String: (AidokuRunner.Manga, [AidokuRunner.Chapter])] = [:]
            var counter = 0

            for i in stride(from: 0, to: fromSeries.count, by: batchSize) {
                let batch = Array(fromSeries[i..<min(i + batchSize, fromSeries.count)])

                for oldManga in batch {
                    group.addTask {
                        guard
                            let newManga = toSeries[oldManga.identifier],
                            let newManga,
                            let source = await SourceManager.shared.source(for: newManga.sourceKey)
                        else { return nil }

                        let newChapters = withChapters[oldManga.identifier]

                        let updatedManga = try? await source.getMangaUpdate(
                            manga: newManga,
                            needsDetails: true,
                            needsChapters: newChapters == nil
                        )

                        let mangaDetails = updatedManga ?? newManga
                        let chapters = newChapters ?? updatedManga?.chapters ?? []

                        return (oldManga.key, mangaDetails, chapters)
                    }
                }

                // wait for all results in batch to finish before continuing
                for await result in group {
                    counter += 1
                    progressReport(counter)
                    if let result {
                        ret[result.0] = (result.1, result.2)
                    }
                }
            }

            return ret
        }
    }
}
