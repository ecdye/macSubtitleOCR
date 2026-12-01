//
// RecognitionConcurrencyTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #223: with --fast-mode, a --max-threads at or above the number of processors, which is the
// default, hung for good. Every thread of Swift's cooperative pool blocked in `RecognizeTextRequest.perform`,
// and the work Vision waited on needed one of them. Vision requests are now bounded below the pool's width
// whatever the number of tasks.

/// Ends the test process if it is not cancelled within `seconds`.
///
/// A deadlocked cooperative pool has no thread left to run a Swift Testing time limit, or anything else in
/// the process that is async, so a hang would otherwise stall the whole run. The watchdog waits on a thread
/// of its own.
private final class Watchdog: Sendable {
    private let done = DispatchSemaphore(value: 0)

    init(seconds: Int, _ message: String) {
        let done = done
        Thread {
            if done.wait(timeout: .now() + .seconds(seconds)) == .timedOut {
                fatalError(message)
            }
        }.start()
    }

    func cancel() {
        done.signal()
    }
}

/// The files written for `input` with `arguments`.
private func output(for input: String, _ arguments: [String]) async throws -> [String: Data] {
    let directory = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    var runner = try macSubtitleOCR.parse([input, directory, "--json"] + arguments)
    try await runner.run()
    let names = try FileManager.default.contentsOfDirectory(atPath: directory)
    return try Dictionary(uniqueKeysWithValues: names.map {
        try ($0, Data(contentsOf: URL(fileURLWithPath: "\(directory)/\($0)")))
    })
}

/// Twice as many tasks as processors put a Vision request on every cooperative thread at once if nothing
/// bounds them, on a machine of any size. The output is that of one task at a time.
@Test(arguments: [["--fast-mode"], []])
func recognitionWithMoreTasksThanProcessorsFinishes(mode: [String]) async throws {
    let tasks = ProcessInfo.processInfo.activeProcessorCount * 2
    // The first request loads Vision's models, which can take a while on a cold machine.
    let watchdog = Watchdog(seconds: 300, "Recognizing with \(tasks) tasks did not finish (issue #223)")
    defer { watchdog.cancel() }

    let pooled = try await output(for: TestFilePaths.sup.path, mode + ["--max-threads", String(tasks)])
    #expect(pooled.keys.sorted() == ["track_0.json", "track_0.srt"])
    #expect(try await output(for: TestFilePaths.sup.path, mode + ["--max-threads", "1"]) == pooled)
}

@Test func concurrencyLimitBoundsCallersInFlight() async {
    let limit = ConcurrencyLimit(3)
    let log = InFlightLog()
    await withTaskGroup(of: Void.self) { group in
        for _ in 0 ..< 20 {
            group.addTask {
                await limit.acquire()
                log.enter()
                await Task.yield()
                log.leave()
                await limit.release()
            }
        }
    }
    #expect(log.most <= 3)
}

@Test func concurrencyLimitIsAtLeastOne() {
    #expect(ConcurrencyLimit(0).limit == 1)
    #expect(ConcurrencyLimit(-4).limit == 1)
}

private final class InFlightLog: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var _most = 0

    var most: Int {
        lock.withLock { _most }
    }

    func enter() {
        lock.withLock {
            current += 1
            _most = max(_most, current)
        }
    }

    func leave() {
        lock.withLock { current -= 1 }
    }
}
