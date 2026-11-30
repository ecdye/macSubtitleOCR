//
// Diagnostics.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/30/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Foundation

/// Warnings, errors, and notices of data that is skipped or invalid.
///
/// They all go to standard error, so that a script reading standard output gets none of them. Each is
/// written as one line in a single write: tracks are recognized at the same time, so their reports can
/// come in any order, but one is never broken up by another.
enum Diagnostics {
    /// Takes each report in place of standard error, for the task that sets it and the tasks it starts,
    /// so a test sees what its own work reports and nothing from the tests running alongside it.
    @TaskLocal static var sink: (@Sendable (String) -> Void)?

    /// Reports `message`, a single line without its line break.
    static func report(_ message: String) {
        if let sink {
            sink(message)
        } else {
            write(message, to: .standardError)
        }
    }

    /// Writes `message` and its line break to `fileHandle` in one write.
    static func write(_ message: String, to fileHandle: FileHandle) {
        try? fileHandle.write(contentsOf: Data((message + "\n").utf8))
    }
}
