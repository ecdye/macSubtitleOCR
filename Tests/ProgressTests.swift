//
// ProgressTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation
@testable import macSubtitleOCR
import os
import Testing

// Issue #40: a long run printed nothing until it was done, so there was no telling how far along it was.
// Progress is now drawn on standard error, only for a person watching a terminal.

// MARK: - Deciding

@Test func progressIsShownOnATerminal() {
    #expect(ProgressDisplay.isEnabled(nil, standardErrorIsTerminal: true, environment: ["TERM": "xterm-256color"]))
    #expect(ProgressDisplay.isEnabled(nil, standardErrorIsTerminal: true, environment: [:]))
}

@Test func progressIsNotShownWhenStandardErrorIsNotATerminal() {
    #expect(!ProgressDisplay.isEnabled(nil, standardErrorIsTerminal: false, environment: ["TERM": "xterm"]))
}

@Test func progressIsNotShownOnADumbTerminal() {
    #expect(!ProgressDisplay.isEnabled(nil, standardErrorIsTerminal: true, environment: ["TERM": "dumb"]))
}

@Test(arguments: ["true", "1", "yes"])
func progressIsNotShownInCI(value: String) {
    #expect(!ProgressDisplay.isEnabled(nil, standardErrorIsTerminal: true, environment: ["CI": value]))
}

@Test(arguments: ["", "0", "false"])
func progressIsShownWhenCIIsOff(value: String) {
    #expect(ProgressDisplay.isEnabled(nil, standardErrorIsTerminal: true, environment: ["CI": value]))
}

@Test(arguments: [true, false])
func progressOptionOverridesTheTerminal(terminal: Bool) {
    let environments: [[String: String]] = [[:], ["TERM": "dumb"], ["CI": "true"]]
    for environment in environments {
        #expect(ProgressDisplay.isEnabled(true, standardErrorIsTerminal: terminal, environment: environment))
        #expect(!ProgressDisplay.isEnabled(false, standardErrorIsTerminal: terminal, environment: environment))
    }
}

@Test func progressOptionIsParsed() throws {
    #expect(try macSubtitleOCR.parse(["input.sup", "output"]).options.progress == nil)
    #expect(try macSubtitleOCR.parse(["input.sup", "output", "--progress"]).options.progress == true)
    #expect(try macSubtitleOCR.parse(["input.sup", "output", "--no-progress"]).options.progress == false)
}

// MARK: - Formatting

@Test func trackProgressIsDescribed() {
    #expect(TrackProgress(track: 2, done: 340, total: 1598).description == "Track 2: 340/1598 (21%)")
    #expect(TrackProgress(track: 0, done: 0, total: 0).description == "Track 0: 0/0 (100%)")
}

@Test func lineJoinsTracksAndFitsTheTerminal() {
    let tracks = [TrackProgress(track: 2, done: 1598, total: 1598), TrackProgress(track: 3, done: 1, total: 4)]
    #expect(ProgressDisplay.line(for: tracks, width: 80) == "Track 2: 1598/1598 (100%)  Track 3: 1/4 (25%)")
    let cut = ProgressDisplay.line(for: tracks, width: 20)
    #expect(cut == "Track 2: 1598/1598…")
    #expect(cut.count < 20)
}

// MARK: - Drawing

/// What a display has written, and a clock the test moves by hand.
private final class Terminal: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (written: [String](), time: ContinuousClock.now))

    var written: [String] {
        state.withLock(\.written)
    }

    var all: String {
        written.joined()
    }

    func display(width: Int = 80) -> ProgressDisplay {
        ProgressDisplay(width: width, interval: .milliseconds(100), now: { self.state.withLock(\.time) },
                        write: append)
    }

    @Sendable func append(_ text: String) {
        state.withLock { $0.written.append(text) }
    }

    func wait(_ duration: Duration) {
        state.withLock { $0.time += duration }
    }

    func reset() {
        state.withLock { $0.written = [] }
    }
}

@Test func progressIsRedrawnInPlace() {
    let terminal = Terminal()
    let display = terminal.display()
    display.start(track: 2, total: 10)
    terminal.wait(.seconds(1))
    display.advance(track: 2)
    #expect(terminal.written == ["\rTrack 2: 0/10 (0%)", "\rTrack 2: 1/10 (10%)"])
}

@Test func redrawingIsThrottled() {
    let terminal = Terminal()
    let display = terminal.display()
    display.start(track: 1, total: 100)
    for _ in 0 ..< 50 {
        display.advance(track: 1)
    }
    #expect(terminal.written.count == 1)
    terminal.wait(.milliseconds(100))
    display.advance(track: 1)
    #expect(terminal.written.last == "\rTrack 1: 51/100 (51%)")
}

/// A diagnostic replaces the line in the same write, so it is never broken up by it, and the line comes back.
@Test func diagnosticIsWrittenAboveTheLine() {
    let terminal = Terminal()
    let display = terminal.display()
    display.start(track: 2, total: 1598)
    terminal.reset()
    display.report("Hi")
    #expect(terminal.written == ["\rHi" + String(repeating: " ", count: 18) + "\nTrack 2: 0/1598 (0%)"])
}

@Test func diagnosticWithoutTracksIsAPlainLine() {
    let terminal = Terminal()
    terminal.display().report("Warning: something")
    #expect(terminal.written == ["Warning: something\n"])
}

@Test func finishedTrackKeepsItsLine() {
    let terminal = Terminal()
    let display = terminal.display()
    display.start(track: 0, total: 1)
    display.advance(track: 0)
    terminal.reset()
    display.finish(track: 0, succeeded: true)
    #expect(terminal.written == ["\rTrack 0: 1/1 (100%)\n"])
    display.clear()
    #expect(terminal.written.count == 1)
}

@Test func failedTrackIsTakenOffTheLine() {
    let terminal = Terminal()
    let display = terminal.display()
    display.start(track: 3, total: 4)
    display.start(track: 4, total: 4)
    terminal.reset()
    display.finish(track: 3, succeeded: false)
    let shown = "Track 3: 0/4 (0%)  Track 4: 0/4 (0%)".count
    let left = "Track 4: 0/4 (0%)"
    #expect(terminal.written == ["\r" + left + String(repeating: " ", count: shown - left.count) + "\r" + left])
}

@Test func clearBlanksTheLine() {
    let terminal = Terminal()
    let display = terminal.display()
    display.start(track: 1, total: 2)
    terminal.reset()
    display.clear()
    let shown = "Track 1: 0/2 (0%)".count
    #expect(terminal.written == ["\r" + String(repeating: " ", count: shown) + "\r"])
}

/// Subtitles are recognized in many tasks at once; every one of them is counted.
@Test func concurrentAdvancesAreAllCounted() async {
    let terminal = Terminal()
    let display = terminal.display()
    display.start(track: 1, total: 1000)
    await withTaskGroup(of: Void.self) { group in
        for _ in 0 ..< 1000 {
            group.addTask { display.advance(track: 1) }
        }
    }
    display.finish(track: 1, succeeded: true)
    #expect(terminal.written.last?.contains("Track 1: 1000/1000 (100%)\n") == true)
}

/// A run's files are written the same with progress shown as without it, and only `--progress` draws it.
@Test func progressDoesNotChangeOutput() async throws {
    var outputs: [String] = []
    var drawn: [String] = []
    for option in ["--progress", "--no-progress"] {
        let directory = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        // The line is written to this test's sink, in place of standard error.
        let terminal = Terminal()
        try await withSink({ terminal.append($0) }) {
            var runner = try macSubtitleOCR.parse([TestFilePaths.sup.path, directory, option, "--json"])
            try await runner.run()
        }
        let srt = try String(contentsOfFile: "\(directory)/track_0.srt", encoding: .utf8)
        let json = try String(contentsOfFile: "\(directory)/track_0.json", encoding: .utf8)
        outputs.append(srt + json)
        drawn.append(terminal.all)
    }
    #expect(outputs[0] == outputs[1])
    #expect(drawn[0].contains("\rTrack 0: "))
    // The track's final count is left on a line of its own, and nothing is drawn after it.
    #expect(drawn[0].hasSuffix("(100%)\n"))
    #expect(!drawn[1].contains("Track 0: "))
}

/// Runs `body` with `sink` as the diagnostics sink. Passing the operation through a
/// `nonisolated(nonsending)` parameter lets Swift 6.2 pick `withValue`'s async overload.
private nonisolated(nonsending) func withSink(_ sink: @escaping @Sendable (String) -> Void,
                                              _ body: nonisolated(nonsending) () async throws -> Void) async rethrows {
    try await Diagnostics.$sink.withValue(sink, operation: body)
}
