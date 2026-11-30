//
// DiagnosticsTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/30/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #95: some warnings went to standard output and others to standard error, so standard output
// was not clean. Every diagnostic now goes through `Diagnostics.report`, which writes to standard error.

/// The reports made while running `body`, in order.
///
/// Standard output and standard error belong to the whole process and other tests print to them as
/// these run, so the reports are taken from `Diagnostics.sink` instead of either.
private nonisolated(nonsending) func reports(during body: nonisolated(nonsending) () async throws -> Void) async rethrows
    -> [String] {
    let collected = Reports()
    try await Diagnostics.$sink.withValue({ collected.append($0) }, operation: body)
    return collected.all
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    var all: [String] {
        lock.withLock { messages }
    }

    func append(_ message: String) {
        lock.withLock { messages.append(message) }
    }
}

@Test func emptyPGSBufferIsReported() async throws {
    let messages = try await reports {
        _ = try [UInt8]().withUnsafeBytes { try PGS($0) }
    }
    #expect(messages == ["Found empty PGS buffer, skipping track!"])
}

@Test func vobSubSubpictureCutShortIsReported() async throws {
    // The first subpicture of sintel.sub, which spans several packs, with all but its first pack zeroed.
    let sub = try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.sub.path))
    let bytes = sub.prefix(0x800) + Data(count: 0x1000)
    let idx = """
    palette: 000000, 0000ff, 00ff00, ff0000, ffff00, ff00ff, 00ffff, ffffff, 808000, 8080ff, 800080, 80ff80, \
    008080, ff8080, 555555, aaaaaa
    id: en, index: 0
    timestamp: 00:01:47:250, filepos: 000000000
    """
    let messages = try await reports {
        _ = try bytes.withUnsafeBytes { try VobSub($0, idx) }
    }
    #expect(messages.first == "No VobSub PS packet at offset 2048, trying to decode anyway")
}

/// The sink is carried into the tasks a run starts, as the tracks are recognized in a task group.
@Test func failedRunIsReported() async throws {
    let directory = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let messages = await reports {
        var runner = try? macSubtitleOCR.parse(["\(directory)/missing.sup", directory])
        await #expect(throws: ExitCode.failure) { try await runner?.run() }
    }
    #expect(messages.count == 1)
    #expect(messages.first?.hasPrefix("Error: ") == true)
}

/// Each report is one line, written whole, so reports from tracks recognized together do not mix.
@Test func reportIsWrittenAsOneLine() throws {
    let pipe = Pipe()
    Diagnostics.write("Skipping VobSub subtitle 3", to: pipe.fileHandleForWriting)
    try pipe.fileHandleForWriting.close()
    let written = try #require(try pipe.fileHandleForReading.readToEnd())
    #expect(String(decoding: written, as: UTF8.self) == "Skipping VobSub subtitle 3\n")
}

/// Nothing in the program prints to standard output; diagnostics go through `Diagnostics.report`.
@Test func sourcesDoNotPrintToStandardOutput() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources")
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    let print = try Regex(#"(?:^|[^\w.])(print|debugPrint|dump|putchar|puts|printf)\("#)
    var offenders: [String] = []
    for case let file as URL in files where file.pathExtension == "swift" {
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        for (number, line) in lines.enumerated() where line.contains(print) {
            offenders.append("\(file.lastPathComponent):\(number + 1)")
        }
    }
    #expect(offenders.isEmpty, "Use Diagnostics.report: \(offenders)")
}
