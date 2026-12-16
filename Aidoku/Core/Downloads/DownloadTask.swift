//
//  DownloadTask.swift
//  Aidoku
//
//  Created by Skitty on 5/14/22.
//

import AidokuRunner
import Foundation
import Nuke
import UniformTypeIdentifiers
import ZIPFoundation

protocol DownloadTaskDelegate: AnyObject, Sendable {
    func taskCancelled(task: DownloadTask) async
    func taskPaused(task: DownloadTask) async
    func taskFinished(task: DownloadTask) async
    func downloadProgressChanged(download: Download) async
    func downloadFinished(download: Download) async
    func downloadFailed(download: Download) async
    func downloadCancelled(download: Download) async
}

// performs the actual download operations
actor DownloadTask: Identifiable {
    let id: String

    private let cache: DownloadCache
    private var downloads: [Download]
    private weak var delegate: DownloadTaskDelegate?

    private var currentPage: Int = 0
    private var failedPages: Int = 0
    private var failedPageNumbers: [Int] = []
    private var pages: [Page] = []

    private(set) var running: Bool = false
    private var activeTask: Task<Void, Never>?

    private static let maxConcurrentPageTasks = 5

    private static let maxPageRetries = 3
    private static let retryBaseDelay: TimeInterval = 1
    private static let maxRetryDelay: TimeInterval = 60

    enum DownloadError: Error {
        case pageProcessorFailed
    }

    init(id: String, cache: DownloadCache, downloads: [Download]) {
        self.id = id
        self.cache = cache
        self.downloads = downloads
    }

    func setDelegate(delegate: DownloadTaskDelegate?) {
        self.delegate = delegate
    }

    func resume() {
        guard !running else { return }
        running = true
        activeTask = Task {
            await self.runLoop()
        }
    }

    func pause() async {
        running = false
        let taskToCancel = activeTask
        activeTask = nil
        taskToCancel?.cancel()
        await taskToCancel?.value

        pages = []
        currentPage = 0
        failedPages = 0
        failedPageNumbers = []

        for (i, download) in downloads.enumerated() where download.status == .queued || download.status == .downloading {
            downloads[i].status = .paused
            downloads[i].progress = 0
        }
        await delegate?.taskPaused(task: self)
    }

    func cancel(manga: MangaIdentifier? = nil, chapter: ChapterIdentifier? = nil) async {
        if let chapter {
            guard let index = downloads.firstIndex(where: { $0.chapterIdentifier == chapter }) else { return }
            // cancel specific chapter download
            let wasRunning = running
            let download = downloads[index]
            if index == 0 {
                running = false
                let taskToCancel = activeTask
                activeTask = nil
                taskToCancel?.cancel()
                await taskToCancel?.value
                pages = []
                currentPage = 0
                failedPages = 0
                failedPageNumbers = []
            }
            if let currentIndex = downloads.firstIndex(where: { $0 == download }) {
                downloads[currentIndex].status = .cancelled
                downloads.remove(at: currentIndex)
            }
            cache.tmpDirectory(for: chapter).removeItem()
            await delegate?.downloadCancelled(download: download)
            if wasRunning && index == 0 {
                resume()
            }
        } else if let manga {
            let wasRunning = running
            let affectsActiveChapter = downloads.first?.mangaIdentifier == manga
            if affectsActiveChapter {
                running = false
                let taskToCancel = activeTask
                activeTask = nil
                taskToCancel?.cancel()
                await taskToCancel?.value
                pages = []
                currentPage = 0
                failedPages = 0
                failedPageNumbers = []
            }
            var cancelled: IndexSet = []
            for i in downloads.indices where downloads[i].mangaIdentifier == manga {
                downloads[i].status = .cancelled
                await delegate?.downloadCancelled(download: downloads[i])
                cancelled.insert(i)
            }
            downloads.remove(atOffsets: cancelled)
            cache.directory(for: manga)
                .contentsIncludingHidden
                .filter {
                    $0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix)
                        && !cache.hasFailureMarker(inTmpDirectory: $0)
                }
                .forEach { $0.removeItem() }
            if wasRunning && affectsActiveChapter {
                resume()
            }
        } else {
            // cancel all downloads in task
            running = false
            let taskToCancel = activeTask
            activeTask = nil
            taskToCancel?.cancel()
            await taskToCancel?.value

            var manga: Set<MangaIdentifier> = []
            for i in downloads.indices {
                downloads[i].status = .cancelled
                manga.insert(downloads[i].mangaIdentifier)
            }
            downloads.removeAll()
            // remove cached tmp directories
            for manga in manga {
                cache.directory(for: manga)
                    .contentsIncludingHidden
                    .filter {
                        $0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix)
                            && !cache.hasFailureMarker(inTmpDirectory: $0)
                    }
                    .forEach { $0.removeItem() }
            }
            pages = []
            currentPage = 0
            failedPages = 0
            failedPageNumbers = []
            await delegate?.taskCancelled(task: self)
        }
    }

    func add(download: Download) {
        guard !downloads.contains(where: { $0 == download }) else { return }
        downloads.append(download)
    }
}

extension DownloadTask {
    private func runLoop() async {
        defer {
            activeTask = nil
        }

        while running && !Task.isCancelled {
            // done with all downloads
            if downloads.isEmpty {
                running = false
                await delegate?.taskFinished(task: self)
                return
            }

            // attempt to download first chapter in the queue
            if
                let download = downloads.first,
                let source = await SourceManager.shared.source(for: download.chapterIdentifier.sourceKey)
            {
                guard running && !Task.isCancelled else { return }

                // if chapter already downloaded, skip
                let directory = cache.directory(for: download.chapterIdentifier)
                guard !directory.exists && !directory.appendingPathExtension("cbz").exists else {
                    downloads.removeFirst()
                    await delegate?.downloadFinished(download: download)
                    continue
                }

                // download has been cancelled or failed, skip
                if download.status != .queued && download.status != .downloading && download.status != .paused {
                    downloads.removeFirst()
                    await delegate?.downloadCancelled(download: download)
                    continue
                }

                await self.download(from: source)
            } else {
                // source not found, skip this download
                if !downloads.isEmpty {
                    let removed = downloads.removeFirst()
                    await delegate?.downloadCancelled(download: removed)
                }
            }
        }
    }

    struct NetworkPage {
        let url: URL
        let context: PageContext?
        let targetPath: URL
        /// The page's position in the chapter, one-based, which is the number it is stored under.
        let pageNumber: Int
    }

    /// A finished page download, carrying the page it belongs to.
    ///
    /// A concurrent download hands results back in whatever order they finish, so a failure has to
    /// name its page rather than be inferred from how many have completed.
    struct PageDownloadResult {
        let page: NetworkPage
        let data: Data?
        let targetPath: URL?
    }

    // perform download
    private func download(from source: AidokuRunner.Source) async {
        guard running && !Task.isCancelled && !downloads.isEmpty else { return }

        let download = downloads[0]
        downloads[0].status = .downloading

        let tmpDirectory = cache.tmpDirectory(for: download.chapterIdentifier)
        tmpDirectory.removeItem() // remove in case it exists from a previous failed download
        tmpDirectory.createDirectory()

        if pages.isEmpty {
            let language = download.chapter.language ?? source.languages.first
            do {
                pages = try await source.getPageList(
                    manga: download.manga,
                    chapter: download.chapter
                ).map {
                    $0.toOld(
                        sourceId: source.key,
                        chapterId: download.chapterIdentifier.chapterKey,
                        language: language
                    )
                }
            } catch {
                guard running && !Task.isCancelled && downloads.first == download else { return }
                pages = []
            }
            guard running && !Task.isCancelled && downloads.first == download else { return }
            downloads[0].total = pages.count
        }

        var networkPages: [NetworkPage] = []

        for (i, page) in pages.enumerated() {
            guard running && !Task.isCancelled else { return }
            let pageNumber = String(format: "%03d", i + 1)
            let targetPath = tmpDirectory.appendingPathComponent(pageNumber)

            if let urlString = page.imageURL, let url = URL(string: urlString) {
                // add pages that require network requests to a concurrent queue
                networkPages.append(.init(
                    url: url,
                    context: page.context,
                    targetPath: targetPath,
                    pageNumber: i + 1
                ))
            } else {
                currentPage += 1
                do {
                    if let base64 = page.base64, let data = Data(base64Encoded: base64) {
                        let ext = AnimatedImageHelper.fileExtension(for: data) ?? "png"
                        try data.write(to: targetPath.appendingPathExtension(ext))
                    } else if let text = page.text, let data = text.data(using: .utf8) {
                        try data.write(to: targetPath.appendingPathExtension("txt"))
                    } else if let image = page.image {
                        let data = image.pngData()
                        try data?.write(to: targetPath.appendingPathExtension("png"))
                    }
                } catch {
                    failedPages += 1
                    failedPageNumbers.append(i + 1)
                    LogManager.logger.error("Error writing page data: \(error)")
                }
            }

            if page.hasDescription {
                var description = page.description
                if description == nil {
                    description = try? await source.getPageDescription(page: page.toNew())
                }
                guard running && !Task.isCancelled else { return }
                if let description {
                    let data = description.data(using: .utf8)
                    try? data?.write(to: targetPath.appendingPathExtension("desc.txt"))
                }
            }
        }

        if AppSettings.downloads.parallel.get() {
            // download pages from the network concurrently using a sliding window
            await withTaskGroup(of: PageDownloadResult.self) { taskGroup in
                let groupSize = max(1, min(source.config?.maximumParallelRequests ?? Self.maxConcurrentPageTasks, Self.maxConcurrentPageTasks))
                var iterator = networkPages.makeIterator()
                for _ in 0..<groupSize {
                    guard running && !Task.isCancelled, let page = iterator.next() else { break }
                    taskGroup.addTask {
                        await self.downloadPage(page, source: source, tmpDirectory: tmpDirectory)
                    }
                }
                for await result in taskGroup {
                    guard running && !Task.isCancelled && tmpDirectory.exists else {
                        // download was paused or cancelled, stop processing
                        taskGroup.cancelAll()
                        return
                    }
                    if let data = result.data, let path = result.targetPath {
                        do {
                            try data.write(to: path)
                        } catch {
                            LogManager.logger.error("Error writing downloaded image: \(error)")
                        }
                    }
                    await self.incrementProgress(
                        for: download.chapterIdentifier,
                        failedPage: result.data == nil ? result.page.pageNumber : nil
                    )
                    if running && !Task.isCancelled, let nextPage = iterator.next() {
                        taskGroup.addTask {
                            await self.downloadPage(nextPage, source: source, tmpDirectory: tmpDirectory)
                        }
                    }
                }
            }
        } else {
            // download pages from the network serially
            for page in networkPages {
                guard running && !Task.isCancelled else { return }
                let result = await self.downloadPage(page, source: source, tmpDirectory: tmpDirectory)
                guard running && !Task.isCancelled && tmpDirectory.exists else {
                    // download was paused or cancelled, stop processing
                    return
                }
                if let data = result.data, let path = result.targetPath {
                    do {
                        try data.write(to: path)
                    } catch {
                        LogManager.logger.error("Error writing downloaded image: \(error)")
                    }
                }
                await self.incrementProgress(
                    for: download.chapterIdentifier,
                    failedPage: result.data == nil ? page.pageNumber : nil
                )
            }
        }

        // handle completion of the current download
        if running && !Task.isCancelled && networkPages.isEmpty && currentPage == pages.count {
            await handleChapterDownloadFinish(download: download)
        }
    }

    // fetch a single page's data
    private func downloadPage(
        _ page: NetworkPage,
        source: AidokuRunner.Source,
        tmpDirectory: URL
    ) async -> PageDownloadResult {
        let urlRequest = await source.getModifiedImageRequest(
            url: page.url,
            context: page.context
        )

        let result = await self.fetchPageData(for: urlRequest, tmpDirectory: tmpDirectory)

        var resultData: Data?
        var resultPath: URL?

        if source.features.processesPages {
            let image = result.flatMap { PlatformImage(data: $0.0) } ?? .mangaPlaceholder
            do {
                let pageInterceptor = PageInterceptorProcessor(source: source, pageContext: page.context)
                let container = ImageContainer(image: image, data: result?.0)
                let request = ImageRequest(
                    urlRequest: urlRequest,
                    userInfo: [.processesKey: true]
                )
                let processed = try await pageInterceptor.processAsyncWithMetadata(
                    container,
                    context: .init(
                        request: request,
                        response: .init(
                            container: container,
                            request: request,
                            urlResponse: result?.1 ?? (request.url ?? request.urlRequest?.url).flatMap {
                                HTTPURLResponse(
                                    url: $0,
                                    statusCode: 404,
                                    httpVersion: nil,
                                    headerFields: nil
                                )
                            }
                        ),
                        isCompleted: true
                    )
                )
                guard let newImage = processed.image else {
                    throw DownloadError.pageProcessorFailed
                }
                if
                    processed.preservedOriginalData,
                    let (rawData, res) = result,
                    AnimatedImageHelper.isAnimatedImageData(rawData)
                {
                    let fileExtension = self.guessFileExtension(response: res, data: rawData, defaultValue: "png")
                    resultData = rawData
                    resultPath = page.targetPath.appendingPathExtension(fileExtension)
                } else {
                    resultData = newImage.pngData()
                    resultPath = page.targetPath.appendingPathExtension("png")
                }
            } catch {
                LogManager.logger.error("Error processing image: \(error)")
            }
        } else if let (data, res) = result {
            let fileExtension = self.guessFileExtension(response: res, data: data, defaultValue: "png")
            resultData = data
            resultPath = page.targetPath.appendingPathExtension(fileExtension)
        }

        return .init(page: page, data: resultData, targetPath: resultPath)
    }

    // fetch page data, retrying on any non-2xx HTTP response or network error
    private func fetchPageData(for urlRequest: URLRequest, tmpDirectory: URL) async -> (Data, URLResponse)? {
        var attempt = 0
        while true {
            guard running && !Task.isCancelled && tmpDirectory.exists else { return nil }
            let result = try? await URLSession.shared.data(for: urlRequest)
            guard running && !Task.isCancelled && tmpDirectory.exists else { return nil }

            // response was okay, bail out
            if let result, self.isSuccessResponse(result.1) {
                return result
            }

            let statusCode = (result?.1 as? HTTPURLResponse)?.statusCode

            let reason = switch statusCode {
                case 429: "rate limited (HTTP 429)"
                case let statusCode?: "HTTP \(statusCode)"
                case nil: "network error"
            }

            let isRetryable = statusCode.map(self.isRetryableStatus) ?? true

            guard isRetryable, attempt < Self.maxPageRetries else {
                LogManager.logger.error("Failed to download image (\(reason)): \(urlRequest)")
                return nil
            }

            // honor the server's Retry-After when present, otherwise use exponential backoff
            let (delay, waitSource): (TimeInterval, String) = if let retryAfter = self.retryDelay(from: result?.1) {
                (retryAfter, "Retry-After")
            } else {
                (Self.backoffDelay(forAttempt: attempt), "backoff")
            }
            LogManager.logger.warn("Image download \(reason), retrying in \(Int(delay))s via \(waitSource): \(urlRequest)")

            // stop retrying if the download was paused or cancelled
            guard running && !Task.isCancelled && tmpDirectory.exists else { return nil }
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return nil // task cancelled during backoff
            }
            guard running && !Task.isCancelled && tmpDirectory.exists else { return nil }

            attempt += 1
        }
    }

    private func incrementProgress(for id: ChapterIdentifier, failedPage: Int? = nil) async {
        guard
            running && !Task.isCancelled,
            let downloadIndex = downloads.firstIndex(where: { $0.chapterIdentifier == id })
        else {
            return
        }
        currentPage += 1
        downloads[downloadIndex].progress = currentPage
        let download = downloads[downloadIndex]
        await delegate?.downloadProgressChanged(download: download)
        if let failedPage {
            failedPages += 1
            failedPageNumbers.append(failedPage)
        }
        if currentPage == pages.count {
            await handleChapterDownloadFinish(download: download)
        }
    }

    private func handleChapterDownloadFinish(download: Download) async {
        guard running && !Task.isCancelled else { return }

        let tmpDirectory = cache.tmpDirectory(for: download.chapterIdentifier)

        if failedPages == pages.count {
            // the entire chapter failed to download, skip adding to cache and cancel
            tmpDirectory.removeItem()
            if let downloadIndex = downloads.firstIndex(where: { $0 == download }) {
                downloads[downloadIndex].status = .cancelled
                downloads.remove(at: downloadIndex)
                await delegate?.downloadCancelled(download: download)
            }
            LogManager.logger.error("Chapter failed to download: \(download.chapter.formattedTitle())")
        } else if failedPages > 0 {
            LogManager.logger.error(
                "Chapter downloaded with \(failedPages) failed page\(failedPages == 1 ? "" : "s"): \(download.chapter.formattedTitle())"
            )

            // save metadata for failed download in downloads view
            await DownloadManager.shared.saveChapterMetadata(manga: download.manga, chapter: download.chapter, to: tmpDirectory)

            markFailed(tmpDirectory: tmpDirectory)

            if let downloadIndex = downloads.firstIndex(where: { $0 == download }) {
                downloads[downloadIndex].status = .failed
                let failed = downloads.remove(at: downloadIndex)
                await delegate?.downloadFailed(download: failed)
            }
        } else {
            do {
                // Save chapter metadata after successful download
                await DownloadManager.shared.saveChapterMetadata(manga: download.manga, chapter: download.chapter, to: tmpDirectory)

                let directory = cache.directory(for: download.chapterIdentifier)

                try FileManager.default.moveItem(at: tmpDirectory, to: directory)

                if AppSettings.downloads.compress.get() {
                    try FileManager.default.zipItem(at: directory, to: directory.appendingPathExtension("cbz"), shouldKeepParent: false)
                    directory.removeItem()
                }

                // save manga cover if not already present
                let mangaDirectory = cache.directory(for: download.mangaIdentifier)
                let coverPath = mangaDirectory.appendingPathComponent("cover.png")
                if
                    !coverPath.exists,
                    let coverUrl = download.manga.cover.flatMap({ URL(string: $0) }),
                    let source = await SourceManager.shared.source(for: download.chapterIdentifier.sourceKey)
                {
                    let request = await source.getModifiedImageRequest(url: coverUrl, context: nil)
                    let result = try? await URLSession.shared.data(for: request)
                    if let data = result?.0, self.isSuccessResponse(result?.1) {
                        try? data.write(to: coverPath)
                    }
                }

                await cache.add(chapter: download.chapterIdentifier)
            } catch {
                LogManager.logger.error("Error moving temporary download directory (\(tmpDirectory)) to final location: \(error)")
            }
            if let downloadIndex = downloads.firstIndex(where: { $0 == download }) {
                downloads[downloadIndex].status = .finished
                downloads.remove(at: downloadIndex)
                await delegate?.downloadFinished(download: download)
            }
        }
        pages = []
        currentPage = 0
        failedPages = 0
        failedPageNumbers = []
    }

    // store file with failed pages in failed download directory
    private func markFailed(tmpDirectory: URL) {
        let marker = cache.failureMarker(inTmpDirectory: tmpDirectory)
        do {
            try JSONEncoder().encode(failedPageNumbers.sorted()).write(to: marker)
        } catch {
            LogManager.logger.error("Error marking failed download (\(tmpDirectory)): \(error)")
        }
    }
}

// MARK: Utility
extension DownloadTask {
    private nonisolated func isSuccessResponse(_ response: URLResponse?) -> Bool {
        guard let httpResponse = response as? HTTPURLResponse else { return true }

        // redirect are followed by URLSession
        return (200..<300).contains(httpResponse.statusCode)
    }

    private nonisolated func isRetryableStatus(_ statusCode: Int) -> Bool {
        statusCode == 429 || (500...599).contains(statusCode)
    }

    // exponential backoff
    private nonisolated static func backoffDelay(forAttempt attempt: Int) -> TimeInterval {
        min(maxRetryDelay, retryBaseDelay * pow(2, Double(attempt)))
    }

    private nonisolated func retryDelay(from response: URLResponse?) -> TimeInterval? {
        guard
            let httpResponse = response as? HTTPURLResponse,
            let value = httpResponse.value(forHTTPHeaderField: "Retry-After")?
                .trimmingCharacters(in: .whitespaces),
            !value.isEmpty
        else {
            return nil
        }

        // Retry-After: <delay-seconds>
        if let seconds = TimeInterval(value) {
            return min(Self.maxRetryDelay, max(0, seconds))
        }

        // Retry-After: <http-date> (e.g. "Wed, 21 Oct 2015 07:28:00 GMT")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: value) {
            return min(Self.maxRetryDelay, max(0, date.timeIntervalSinceNow))
        }

        return nil
    }

    private nonisolated func guessFileExtension(response: URLResponse, data: Data? = nil, defaultValue: String) -> String {
        if
            let data,
            let detectedExtension = AnimatedImageHelper.fileExtension(for: data),
            LocalFileManager.allowedImageExtensions.contains(detectedExtension)
        {
            return detectedExtension
        }
        if
            let suggestedFilename = response.suggestedFilename,
            !suggestedFilename.isEmpty
        {
            let pathExtension = URL(fileURLWithPath: suggestedFilename).pathExtension.lowercased()
            if LocalFileManager.allowedImageExtensions.contains(pathExtension) {
                return pathExtension
            }
        }
        if
            let mimeType = response.mimeType,
            let type = UTType(mimeType: mimeType),
            let pathExtension = type.preferredFilenameExtension?.lowercased(),
            LocalFileManager.allowedImageExtensions.contains(pathExtension)
        {
            return pathExtension
        }
        return defaultValue
    }
}
