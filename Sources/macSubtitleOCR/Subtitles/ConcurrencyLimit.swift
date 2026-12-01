//
// ConcurrencyLimit.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

/// Lets at most `limit` callers between `acquire()` and `release()` at once; the rest wait their turn, in
/// the order they arrived, suspended rather than holding a thread.
actor ConcurrencyLimit {
    nonisolated let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// A limit of `limit`, or of one if that is less.
    init(_ limit: Int) {
        self.limit = max(1, limit)
    }

    /// Returns once the caller may go ahead. Every call must be followed by one call to `release()`.
    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Ends a turn begun by `acquire()`, handing it to the caller that has waited longest, if any.
    func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}
