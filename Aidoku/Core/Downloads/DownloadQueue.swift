//
//  DownloadQueue.swift
//  Aidoku
//
//  Created by Skitty on 5/13/22.
//

import AidokuRunner
@preconcurrency import BackgroundTasks
import Foundation
import os
import UIKit

// stores queued and active downloads
// creates a downloadtask for every source
// only one chapter per source is downloaded at a time
actor DownloadQueue {
    private enum BackgroundTaskFinishReason {
        case completed
        case paused
        case expired
    }

    private let cache: DownloadCache
    private var onCompletion: (() -> Void)?

    private(set) var queue: [String: [Download]] = [:] // all queued downloads stored under source id
    private var tasks: [String: DownloadTask] = [:] // tasks for each source
    private var progressBlocks: [ChapterIdentifier: (Int, Int) -> Void] = [:]

    private var paused = false
    private var pausedByExpiration = false
    private var totalDownloads: Int = 0
    private var completedDownloads: Int = 0
    private var chapterProgressUnits: [ChapterIdentifier: Int64] = [:]
    private var bgTask: ProgressReporting?
    private var bgTaskContinuation: CheckedContinuation<BackgroundTaskFinishReason, Never>?
    private var isSubmittingBgTask = false
    private var bgSubmitToken: UUID?
    private var isRunningExternalBgTask = false
    private var lastBgSubtitle: String?
    private var lastLoggedProgressBucket: Int = -1
    private var sendCancelNotification = true

    private static let progressUnitsPerChapter: Int64 = 1000
    private static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".download"
    private static let registerLock = NSLock()
    private nonisolated(unsafe) static var registeredTask = false

    init(cache: DownloadCache, onCompletion: (() -> Void)? = nil) {
        self.cache = cache
        self.onCompletion = onCompletion
    }

    func setOnCompletion(_ onCompletion: (() -> Void)?) {
        self.onCompletion = onCompletion
    }

    func start() async {
        paused = false
        pausedByExpiration = false

        guard !queue.isEmpty else { return }

#if !targetEnvironment(simulator)
        if
            bgTask == nil,
            !isRunningExternalBgTask,
            #available(iOS 26.0, *),
            AppSettings.downloads.background.get(),
            !ProcessInfo.processInfo.isMacCatalystApp
        {
            if isSubmittingBgTask {
                BGTaskScheduler.logger.debug("Download BGContinuedProcessingTask submission already in flight")
                return
            }

            let appState = await MainActor.run { UIApplication.shared.applicationState }
            if appState == .active {
                register()
                let token = UUID()
                bgSubmitToken = token
                isSubmittingBgTask = true

                let request = BGContinuedProcessingTaskRequest(
                    identifier: Self.taskIdentifier,
                    title: NSLocalizedString("DOWNLOADING"),
                    subtitle: NSLocalizedString("PROCESSING_QUEUE")
                )
                request.strategy = .fail
                BGTaskScheduler.logger.notice("Submitting BGContinuedProcessingTaskRequest id=\(Self.taskIdentifier, privacy: .public)")
                do {
                    try await BGTaskScheduler.shared.submit(request: request)
                    BGTaskScheduler.logger.notice("Submitted BGContinuedProcessingTaskRequest id=\(Self.taskIdentifier, privacy: .public)")
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        await self?.handleBgSubmitTimeout(token: token)
                    }
                    return
                } catch {
                    bgSubmitToken = nil
                    isSubmittingBgTask = false
                    BGTaskScheduler.logSubmissionError(error, identifier: Self.taskIdentifier, context: "Download BGContinuedProcessingTask submit")
                    LogManager.logger.error("Failed to start background downloading: \(error)")
                }
            } else {
                BGTaskScheduler.logger.notice("Deferring queued downloads while app is not active without an active BGTask")
                return
            }
        }
#endif

        await initAndResumeTasks()
    }

    private func handleBgSubmitTimeout(token: UUID) async {
        guard bgSubmitToken == token, isSubmittingBgTask else { return }
        bgSubmitToken = nil
        isSubmittingBgTask = false
        BGTaskScheduler.logger.warning(
            "Timed out waiting for BGContinuedProcessingTask launch id=\(Self.taskIdentifier, privacy: .public)"
        )
        let isActive = await MainActor.run { UIApplication.shared.applicationState == .active }
        if isActive, !paused, !queue.isEmpty {
            await initAndResumeTasks()
        }
    }

    private func initAndResumeTasks() async {
        guard !queue.isEmpty else { return }

        var startedAny = false
        for (sourceKey, downloads) in queue {
            if tasks[sourceKey] == nil {
                let task = DownloadTask(id: sourceKey, cache: cache, downloads: downloads)
                await task.setDelegate(delegate: self)
                tasks[sourceKey] = task
            }
            if let task = tasks[sourceKey], !(await task.running) {
                await task.resume()
                startedAny = true
            }
        }
        if startedAny {
            NotificationCenter.default.post(name: .downloadsResumed, object: nil)
        }
    }

    func resume() async {
        await start()
    }

    func startIfNeeded() async {
        guard !paused || pausedByExpiration, !queue.isEmpty else { return }
        if AppSettings.downloads.downloadOnlyOnWifi.get(), Reachability.getConnectionType() != .wifi {
            return
        }
        if bgTask == nil && !isSubmittingBgTask && !isRunningExternalBgTask {
            await start()
        } else if !(await isRunning()) && !isSubmittingBgTask {
            paused = false
            pausedByExpiration = false
            await initAndResumeTasks()
        }
    }

    func pause() async {
        await pause(finishReason: .paused)
    }

    private func pause(finishReason: BackgroundTaskFinishReason) async {
        paused = true
        pausedByExpiration = finishReason == .expired

        if #available(iOS 26.0, *) {
            if let task = bgTask as? BGContinuedProcessingTask {
                let pausedSubtitle = NSLocalizedString("PAUSED")
                lastBgSubtitle = pausedSubtitle
                task.updateTitle(
                    NSLocalizedString("DOWNLOADING"),
                    subtitle: pausedSubtitle
                )
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for task in tasks.values {
                group.addTask { await task.pause() }
            }
        }

        finishBackgroundTaskWait(finishReason)
    }

    func handleBackgroundTaskExpiration() async {
        await pause(finishReason: .expired)
        setBackgroundTask(nil)
        NotificationCenter.default.post(name: .downloadsPaused, object: nil)
    }

    func handleExternalBackgroundTaskExpiration() async {
        guard isRunningExternalBgTask else { return }
        await handleBackgroundTaskExpiration()
    }

    func runWithExternalBackgroundTask(_ task: ProgressReporting?) async -> Bool {
        guard !queue.isEmpty else { return true }
        if bgTask != nil || isSubmittingBgTask {
            BGTaskScheduler.logger.debug("Skipping external download execution because download BGTask is already active")
            return true
        }

        isRunningExternalBgTask = true
        defer { isRunningExternalBgTask = false }

        paused = false
        pausedByExpiration = false
        setBackgroundTask(task)
        await initAndResumeTasks()

        let reason = await waitForDownloadsToFinish()
        setBackgroundTask(nil)
        return reason == .completed
    }

    @discardableResult
    func add(chapters: [AidokuRunner.Chapter], manga: AidokuRunner.Manga, autoStart: Bool = true) async -> [Download] {
        var downloads: [Download] = []
        for chapter in chapters {
            let identifier = ChapterIdentifier(
                sourceKey: manga.sourceKey,
                mangaKey: manga.key,
                chapterKey: chapter.key
            )
            guard !(await cache.isChapterDownloaded(identifier: identifier)) else {
                continue
            }

            // create tmp directory so we know it's queued
            let tmpDirectory = cache.tmpDirectory(for: identifier)
            tmpDirectory.removeItem() // remove in case it exists from a previous failed download
            tmpDirectory.createDirectory()

            let download = Download.from(manga: manga, chapter: chapter)
            downloads.append(download)
            if queue[manga.sourceKey] == nil {
                queue[manga.sourceKey] = [download]
            } else {
                queue[manga.sourceKey]?.append(download)
            }
            await tasks[manga.sourceKey]?.add(download: download)
        }
        totalDownloads += downloads.count
        updateBackgroundTaskProgress()
        saveQueueState()
        if autoStart {
            await start()
        }
        return downloads
    }

    func cancelDownload(for chapter: ChapterIdentifier) async {
        if let task = tasks[chapter.sourceKey] {
            await task.cancel(chapter: chapter)
        } else {
            // no longer in queue but the tmp download directory still exists, so we should remove it
            cache.tmpDirectory(for: chapter).removeItem()
        }
        saveQueueState()
    }

    func cancelDownloads(for chapters: [ChapterIdentifier]) async {
        // disable individual download cancelled notifications
        sendCancelNotification = false
        defer { sendCancelNotification = true }
        for chapter in chapters {
            if let task = tasks[chapter.sourceKey] {
                await task.cancel(chapter: chapter)
            } else {
                cache.tmpDirectory(for: chapter).removeItem()
            }
            if let queueItem = queue[chapter.sourceKey]?.firstIndex(where: {
                $0.chapterIdentifier == chapter
            }) {
                queue[chapter.sourceKey]?.remove(at: queueItem)
                if queue[chapter.sourceKey]?.isEmpty == true {
                    queue.removeValue(forKey: chapter.sourceKey)
                }
            }
            chapterProgressUnits.removeValue(forKey: chapter)
        }
        NotificationCenter.default.post(name: .downloadsCancelled, object: chapters)
        saveQueueState()
        if queue.isEmpty {
            finishBackgroundTaskWait(.completed)
        }
    }

    func cancelDownloads(for manga: MangaIdentifier) async {
        if let task = tasks[manga.sourceKey] {
            await task.cancel(manga: manga)
        } else {
            cache.directory(for: manga)
                .contentsIncludingHidden
                .filter {
                    $0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix)
                        && !cache.hasFailureMarker(inTmpDirectory: $0)
                }
                .forEach { $0.removeItem() }
        }
        saveQueueState()
    }

    func cancelAll() async {
        sendCancelNotification = false
        defer { sendCancelNotification = true }
        for task in tasks {
            await task.value.cancel()
        }
        queue = [:]
        chapterProgressUnits.removeAll()
        NotificationCenter.default.post(name: .downloadsCancelled, object: nil)
        saveQueueState()
        finishBackgroundTaskWait(.completed)
    }

    // register callback for download progress change
    func onProgress(for chapter: ChapterIdentifier, block: @escaping (Int, Int) -> Void) {
        progressBlocks[chapter] = block
    }

    func removeProgressBlock(for chapter: ChapterIdentifier) {
        progressBlocks.removeValue(forKey: chapter)
    }

    func saveQueueState() {
        let queueData = try? JSONEncoder().encode(queue)
        UserDefaults.standard.set(queueData, forKey: "Data.downloadQueueState")
    }

    func loadQueueState() async {
        guard
            let queueData = UserDefaults.standard.data(forKey: "Data.downloadQueueState"),
            let queueState = try? JSONDecoder().decode([String: [Download]].self, from: queueData)
        else {
            return
        }
        queue = queueState
        if !queue.isEmpty {
            await start()
        }
    }

    func hasQueuedDownloads() -> Bool {
        !queue.isEmpty
    }

    func isRunning() async -> Bool {
        if isSubmittingBgTask && !paused && !queue.isEmpty {
            return true
        }
        for task in tasks where await task.value.running {
            return true
        }
        return false
    }
}

extension DownloadQueue {
    private func setBackgroundTask(_ task: ProgressReporting?) {
        bgSubmitToken = nil
        isSubmittingBgTask = false
        bgTask = task
        totalDownloads = queue.values.reduce(0) { $0 + $1.count }
        completedDownloads = 0
        chapterProgressUnits.removeAll()
        lastBgSubtitle = nil
        lastLoggedProgressBucket = -1
        if let task {
            task.progress.totalUnitCount = 1
            task.progress.completedUnitCount = 0
            updateBackgroundTaskProgress()
        }
    }

    private func waitForDownloadsToFinish() async -> BackgroundTaskFinishReason {
        if queue.isEmpty {
            return .completed
        }
        if paused {
            return .paused
        }
        return await withCheckedContinuation { continuation in
            bgTaskContinuation = continuation
        }
    }

    private func finishBackgroundTaskWait(_ reason: BackgroundTaskFinishReason) {
        guard let continuation = bgTaskContinuation else { return }
        bgTaskContinuation = nil
        continuation.resume(returning: reason)
    }

    private func updateBackgroundTaskProgress() {
        guard let bgTask else { return }

        let queuedCount = queue.values.reduce(0) { $0 + $1.count }
        let totalChapters = max(totalDownloads, completedDownloads + queuedCount)
        let totalUnits = max(1, Int64(totalChapters) * Self.progressUnitsPerChapter)
        let activeUnits = chapterProgressUnits.values.reduce(0, +)
        let rawCompleted = Int64(completedDownloads) * Self.progressUnitsPerChapter + activeUnits
        let completedUnits = min(totalUnits, max(bgTask.progress.completedUnitCount, rawCompleted))

        bgTask.progress.totalUnitCount = totalUnits
        bgTask.progress.completedUnitCount = completedUnits

        if #available(iOS 26.0, *) {
            if !paused, let task = bgTask as? BGContinuedProcessingTask {
                let subtitle = String(format: NSLocalizedString("%i_OF_%i"), completedDownloads, totalChapters)
                if subtitle != lastBgSubtitle {
                    lastBgSubtitle = subtitle
                    task.updateTitle(
                        NSLocalizedString("DOWNLOADING"),
                        subtitle: subtitle
                    )
                }
            }
        }

        let bucket = Int((Double(completedUnits) / Double(totalUnits)) * 10)
        if bucket > lastLoggedProgressBucket {
            lastLoggedProgressBucket = bucket
            let completedCount = completedDownloads
            BGTaskScheduler.logger.debug(
                "Download BGTask progress \(completedUnits)/\(totalUnits) (\(completedCount)/\(totalChapters) chapters)"
            )
        }
    }

    private func runBackgroundTask(_ task: ProgressReporting) async -> BackgroundTaskFinishReason {
        setBackgroundTask(task)
        guard !paused, !queue.isEmpty else {
            setBackgroundTask(nil)
            return paused ? .paused : .completed
        }

        await initAndResumeTasks()

        let reason = await waitForDownloadsToFinish()
        setBackgroundTask(nil)
        return reason
    }

    nonisolated func register() {
#if !targetEnvironment(simulator)
        if #available(iOS 26.0, *) {
            Self.registerLock.lock()
            guard !Self.registeredTask else {
                Self.registerLock.unlock()
                return
            }
            Self.registeredTask = true
            Self.registerLock.unlock()

            let registered = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.taskIdentifier,
                using: nil
            ) { @Sendable [weak self] task in
                guard let self, let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }

                let completionGuard = BGTaskCompletionGuard(task: task)
                BGTaskScheduler.logger.notice("Download BGTask launched id=\(task.identifier, privacy: .public)")

                task.expirationHandler = {
                    BGTaskScheduler.logger.warning("Download BGTask expired id=\(task.identifier, privacy: .public)")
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
                    let finishReason = await self.runBackgroundTask(task)

                    let reason = switch finishReason {
                        case .completed: "completed"
                        case .paused: "paused"
                        case .expired: "expired"
                    }
                    completionGuard.complete(success: finishReason != .expired, reason: reason)
                }
            }
            BGTaskScheduler.logger.notice(
                "Registered BGContinuedProcessingTask id=\(Self.taskIdentifier, privacy: .public) success=\(registered)"
            )
        }
#endif
    }
}

// MARK: - Task Delegate
extension DownloadQueue: DownloadTaskDelegate {
    func taskCancelled(task: DownloadTask) async {
        tasks.removeValue(forKey: task.id)
        queue.removeValue(forKey: task.id)
        saveQueueState()
        if queue.isEmpty {
            finishBackgroundTaskWait(.completed)
        }
    }

    func taskPaused(task _: DownloadTask) async {}

    func taskFinished(task: DownloadTask) async {
        tasks.removeValue(forKey: task.id)
        if queue[task.id]?.isEmpty ?? true {
            queue.removeValue(forKey: task.id)
        }
        saveQueueState()
        if queue.isEmpty {
            finishBackgroundTaskWait(.completed)
        } else if !paused, queue[task.id] != nil {
            await initAndResumeTasks()
        }
    }

    func downloadFinished(download: Download) async {
        await downloadCancelled(download: download)
        progressBlocks.removeValue(forKey: download.chapterIdentifier)
        onCompletion?()
        NotificationCenter.default.post(name: .downloadFinished, object: download)
    }

    func downloadFailed(download: Download) async {
        await downloadCancelled(download: download)
        progressBlocks.removeValue(forKey: download.chapterIdentifier)
        onCompletion?()
        NotificationCenter.default.post(name: .downloadFailed, object: download)
    }

    func downloadCancelled(download: Download) async {
        var sourceDownloads = queue[download.chapterIdentifier.sourceKey] ?? []
        sourceDownloads.removeAll { $0 == download }
        if sourceDownloads.isEmpty {
            queue.removeValue(forKey: download.chapterIdentifier.sourceKey)
        } else {
            queue[download.chapterIdentifier.sourceKey] = sourceDownloads
        }
        chapterProgressUnits.removeValue(forKey: download.chapterIdentifier)
        saveQueueState()
        progressBlocks.removeValue(forKey: download.chapterIdentifier)
        if sendCancelNotification {
            NotificationCenter.default.post(name: .downloadCancelled, object: download)
        }

        completedDownloads += 1
        updateBackgroundTaskProgress()

        if queue.isEmpty {
            finishBackgroundTaskWait(.completed)
        }
    }

    func downloadProgressChanged(download: Download) async {
        if let index = queue[download.chapterIdentifier.sourceKey]?.firstIndex(where: { $0 == download }) {
            queue[download.chapterIdentifier.sourceKey]?[index] = download
        }
        if download.total > 0 {
            let ratio = Double(download.progress) / Double(download.total)
            let units = min(
                Self.progressUnitsPerChapter - 1,
                max(0, Int64(ratio * Double(Self.progressUnitsPerChapter)))
            )
            let existing = chapterProgressUnits[download.chapterIdentifier] ?? 0
            if units > existing {
                chapterProgressUnits[download.chapterIdentifier] = units
                updateBackgroundTaskProgress()
            }
        }
        if let block = progressBlocks[download.chapterIdentifier] {
            block(download.progress, download.total)
        }
        NotificationCenter.default.post(name: .downloadProgressed, object: download)
    }
}
