//
// TrackPoolTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/29/26.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #92: tracks were recognized one after another, so the pool ran short of work while the last
// subtitles of each track finished. Every track's subtitles now go through one bounded pool, and each
// track is written as soon as its own subtitles are done.

/// Records what the pool does, in the order it does it.
private final class PoolLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    private var inFlight = 0
    private var _mostInFlight = 0

    var events: [String] {
        lock.withLock { _events }
    }

    var mostInFlight: Int {
        lock.withLock { _mostInFlight }
    }

    func record(_ event: String) {
        lock.withLock { _events.append(event) }
    }

    func start(_ event: String) {
        lock.withLock {
            _events.append(event)
            inFlight += 1
            _mostInFlight = max(_mostInFlight, inFlight)
        }
    }

    func end(_ event: String) {
        lock.withLock {
            _events.append(event)
            inFlight -= 1
        }
    }
}

private struct TrackFailure: Error {}

/// A track of `count` items that logs opening it, starting and ending each item, and finishing it, and
/// fails as asked.
private func track(_ number: Int, items count: Int, log: PoolLog, failOpen: Bool = false, failFinish: Bool = false,
                   skip: Bool = false, work: @escaping @Sendable (Int) async -> Void = { _ in await Task.yield() })
    -> PoolTrack<Int> {
    PoolTrack(number: number) {
        log.record("open \(number)")
        if failOpen {
            throw TrackFailure()
        }
        if skip {
            return nil
        }
        return OpenedTrack(items: Array(0 ..< count),
                           process: { item in
                               log.start("start \(number).\(item)")
                               await work(item)
                               log.end("end \(number).\(item)")
                           },
                           finish: {
                               log.record("finish \(number)")
                               if failFinish {
                                   throw TrackFailure()
                               }
                           })
    }
}

@Test(arguments: [1, 2, 3, 4, 7])
func poolNeverRunsMoreThanItsBoundAcrossTracks(bound: Int) async {
    let log = PoolLog()
    let tracks = (1 ... 4).map { number in
        track(number, items: 3, log: log) { _ in try? await Task.sleep(for: .milliseconds(5)) }
    }
    await TrackPool.run(tracks, maxConcurrentTasks: bound) { _, _ in Issue.record("no track should fail") }
    // Every track holds 3 items, so a bound above 3 is only reached by running two tracks at once.
    #expect(log.mostInFlight == min(bound, 12))
    #expect(log.events.filter { $0.hasPrefix("end") }.count == 12)
    #expect(log.events.filter { $0.hasPrefix("finish") }.count == 4)
}

/// A track is finished as soon as its own items are done, while a later track's items are still running.
@Test(.timeLimit(.minutes(1)))
func trackIsFinishedWhileLaterTracksAreStillRunning() async {
    let log = PoolLog()
    // Track 2's items wait for track 1 to be finished, so the run only ends if it is finished first.
    let second = track(2, items: 3, log: log) { _ in
        while !log.events.contains("finish 1") {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
    await TrackPool.run([track(1, items: 1, log: log), second], maxConcurrentTasks: 4) { _, _ in
        Issue.record("no track should fail")
    }
    let events = log.events
    let finished = events.firstIndex(of: "finish 1") ?? .max
    #expect(events.firstIndex(of: "start 2.0") ?? .max < finished)
    #expect(finished < events.firstIndex(of: "finish 2") ?? .max)
}

/// With one task, items run one at a time in track order, and a track is only opened, its subtitles
/// read, once every item before it has been started.
@Test func singleTaskRunsTracksInOrder() async throws {
    let log = PoolLog()
    await TrackPool.run([track(1, items: 2, log: log), track(2, items: 1, log: log)], maxConcurrentTasks: 1) { _, _ in
        Issue.record("no track should fail")
    }
    let events = log.events
    #expect(events.filter { !$0.hasPrefix("finish") }
        == ["open 1", "start 1.0", "end 1.0", "start 1.1", "end 1.1", "open 2", "start 2.0", "end 2.0"])
    // The pool starts the next item before finishing the track whose item just ended, so track 1 is
    // finished alongside track 2's item.
    let finished = try #require(events.firstIndex(of: "finish 1"))
    #expect(finished > events.firstIndex(of: "open 2") ?? .max)
    #expect(events.last == "finish 2")
}

/// A track that cannot be opened or finished fails alone; one with no items is finished, and one passed
/// over is not.
@Test func failingTracksDoNotStopTheOthers() async {
    let log = PoolLog()
    let tracks = [
        track(1, items: 2, log: log),
        track(2, items: 2, log: log, failOpen: true),
        track(3, items: 2, log: log, failFinish: true),
        track(4, items: 0, log: log),
        track(5, items: 2, log: log, skip: true),
        track(6, items: 2, log: log)
    ]
    var failed: [Int] = []
    await TrackPool.run(tracks, maxConcurrentTasks: 3) { number, error in
        #expect(error is TrackFailure)
        failed.append(number)
    }
    #expect(failed.sorted() == [2, 3])
    let events = log.events
    #expect(Set(events.filter { $0.hasPrefix("finish") }) == ["finish 1", "finish 3", "finish 4", "finish 6"])
    #expect(events.filter { $0.hasPrefix("end") }.count == 6)
}

/// Each subtitle is recognized in its own track's languages, even when the tracks' subtitles are in the
/// pool at the same time: a Japanese track's text is only read in Japanese.
@Test func eachTrackIsRecognizedInItsOwnLanguages() async throws {
    let directory = try makeOutputDirectory()
    let english = try (1 ... 3).map { try renderedSubtitle("Hello there", index: $0) }
    let japanese = try (1 ... 3).map { try renderedSubtitle("こんにちは", index: $0, font: "HiraginoSans-W3") }

    func poolTrack(_ number: Int, _ subtitles: [Subtitle], _ languages: String,
                   into results: SubtitleAccumulator) -> PoolTrack<Subtitle> {
        let processor = SubtitleProcessor(for: [], from: number, withOptions: false, false, languages, nil, false,
                                          false, false, false, directory, 4)
        let recognizer = processor.makeTextRecognizer()
        return PoolTrack(number: number) {
            OpenedTrack(items: subtitles,
                        process: { await processor.recognize($0, into: results, using: recognizer) },
                        finish: {})
        }
    }

    let englishResults = SubtitleAccumulator()
    let japaneseResults = SubtitleAccumulator()
    let tracks = [
        poolTrack(1, english, "en-US", into: englishResults),
        poolTrack(2, japanese, "ja-JP", into: japaneseResults)
    ]
    await TrackPool.run(tracks, maxConcurrentTasks: 6) { _, _ in Issue.record("no track should fail") }

    #expect(await englishResults.subtitles.map(\.text) == Array(repeating: "Hello there", count: 3))
    #expect(await japaneseResults.subtitles.map(\.text) == Array(repeating: "こんにちは", count: 3))
}

/// Recognizing both tracks of a file in one pool writes the same files as recognizing them one at a time.
@Test func everyTrackIsWrittenAsWhenRecognizedOneAtATime() async throws {
    func run(maxThreads: Int) async throws -> [String: Data] {
        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(atPath: output) }
        let arguments = [TestFilePaths.mkv.path, output, "--json", "--max-threads", String(maxThreads)]
        var runner = try macSubtitleOCR.parse(arguments)
        try await runner.run()
        let names = try FileManager.default.contentsOfDirectory(atPath: output)
        return try Dictionary(uniqueKeysWithValues: names.map {
            try ($0, Data(contentsOf: URL(fileURLWithPath: "\(output)/\($0)")))
        })
    }

    let pooled = try await run(maxThreads: 8)
    #expect(pooled.keys.sorted() == ["track_1.json", "track_1.srt", "track_2.json", "track_2.srt"])
    #expect(try await run(maxThreads: 1) == pooled)
}
