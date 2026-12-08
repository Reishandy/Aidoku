//
//  BGTaskScheduler.swift
//  Aidoku
//
//  Created by skitty on 8/16/26.
//

@preconcurrency import BackgroundTasks
import Foundation
import os

extension BGTaskScheduler {
    static let logger = os.Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "app.aidoku.Aidoku",
        category: "BackgroundTasks"
    )

    static func logSubmissionError(_ error: Swift.Error, identifier: String, context: String) {
        let nsError = error as NSError
        logger.error(
            """
            \(context, privacy: .public) failed for \(identifier, privacy: .public) \
            domain=\(nsError.domain, privacy: .public) code=\(nsError.code) error=\(error.localizedDescription, privacy: .public)
            """
        )
    }

    func submit(request: BGTaskRequest) async throws {
        if #available(iOS 27.0, *) {
            try await submitTaskRequest(request)
        } else {
            try submit(request)
        }
    }
}

final class BGTaskCompletionGuard: @unchecked Sendable {
    private let task: BGTask
    private let lock = NSLock()
    private var completed = false

    init(task: BGTask) {
        self.task = task
    }

    @discardableResult
    func complete(success: Bool, reason: String) -> Bool {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return false
        }
        completed = true
        lock.unlock()

        BGTaskScheduler.logger.notice(
            "BGTask setTaskCompleted(\(success)) id=\(self.task.identifier, privacy: .public) reason=\(reason, privacy: .public)"
        )
        task.setTaskCompleted(success: success)
        return true
    }
}

final class BackgroundCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled || Task.isCancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}
