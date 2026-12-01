//
// Progress.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Foundation
import os

/// How far along one track's recognition is.
struct TrackProgress: Equatable {
    let track: Int
    var done: Int
    let total: Int

    /// `Track 2: 340/1598 (21%)`.
    var description: String {
        let percent = total > 0 ? done * 100 / total : 100
        return "Track \(track): \(done)/\(total) (\(percent)%)"
    }
}

/// A line on standard error, redrawn in place, showing how far along each track being recognized is.
///
/// It is only for a person watching a terminal: `isEnabled(_:)` turns it off when standard error is a
/// file, a pipe, or a terminal that cannot redraw a line. Every diagnostic is written through `report(_:)`
/// while it is shown, which takes the line away, writes the diagnostic, and draws the line again, all in
/// one write, so a diagnostic is never broken up by the line or left with part of it.
///
/// Tracks are recognized in many tasks at once, so the counts are kept behind a lock, and the line is
/// redrawn at most once every `interval` however often a subtitle is done.
final class ProgressDisplay: Sendable {
    private struct State {
        /// The tracks being recognized, in the order they started.
        var tracks: [TrackProgress] = []
        /// How many characters the line has on the screen now, 0 when it is not shown.
        var shown = 0
        var lastDraw: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let write: @Sendable (String) -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let width: Int
    private let interval: Duration

    /// A display writing with `write`, keeping the line shorter than `width` characters so it never wraps.
    init(width: Int = ProgressDisplay.terminalWidth(), interval: Duration = .milliseconds(100),
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
         write: @escaping @Sendable (String) -> Void = ProgressDisplay.writeToStandardError) {
        self.width = max(width, 2)
        self.interval = interval
        self.now = now
        self.write = write
    }

    // MARK: - Deciding

    /// Whether to show progress: `option` when `--progress` or `--no-progress` is given, otherwise only
    /// when standard error is an interactive terminal that can redraw a line, outside of CI.
    static func isEnabled(_ option: Bool?, standardErrorIsTerminal: Bool, environment: [String: String]) -> Bool {
        if let option {
            return option
        }
        guard standardErrorIsTerminal else { return false }
        if environment["TERM"] == "dumb" {
            return false
        }
        if let ci = environment["CI"], !ci.isEmpty, ci != "0", ci.lowercased() != "false" {
            return false
        }
        return true
    }

    /// `isEnabled(_:standardErrorIsTerminal:environment:)` for this process.
    static func isEnabled(_ option: Bool?) -> Bool {
        isEnabled(option, standardErrorIsTerminal: isatty(STDERR_FILENO) == 1,
                  environment: ProcessInfo.processInfo.environment)
    }

    // MARK: - Tracks

    /// Shows `track`, with `total` subtitles to recognize.
    func start(track: Int, total: Int) {
        state.withLock { state in
            state.tracks.append(TrackProgress(track: track, done: 0, total: total))
            draw(&state)
        }
    }

    /// Counts one more subtitle of `track` as recognized.
    func advance(track: Int) {
        state.withLock { state in
            guard let index = state.tracks.firstIndex(where: { $0.track == track }) else { return }
            state.tracks[index].done += 1
            if let last = state.lastDraw, now() - last < interval {
                return
            }
            draw(&state)
        }
    }

    /// Takes `track` off the line, leaving its final count on a line of its own when it `succeeded`.
    func finish(track: Int, succeeded: Bool) {
        state.withLock { state in
            guard let index = state.tracks.firstIndex(where: { $0.track == track }) else { return }
            let progress = state.tracks.remove(at: index)
            if succeeded {
                writeAbove(progress.description, &state)
            } else {
                draw(&state)
            }
        }
    }

    /// Writes the diagnostic `message` on a line of its own, above the progress line.
    func report(_ message: String) {
        state.withLock { writeAbove(message, &$0) }
    }

    /// Takes the line off the screen, leaving the cursor where it was before the line was drawn.
    func clear() {
        state.withLock { state in
            guard state.shown > 0 else { return }
            write("\r" + String(repeating: " ", count: state.shown) + "\r")
            state.shown = 0
        }
    }

    // MARK: - Drawing

    /// The line for `tracks`, cut short to fewer than `width` characters.
    static func line(for tracks: [TrackProgress], width: Int) -> String {
        let line = tracks.map(\.description).joined(separator: "  ")
        return line.count < width ? line : String(line.prefix(width - 2)) + "…"
    }

    /// Writes `message` and a line break over the line, then the line again below it, in one write.
    private func writeAbove(_ message: String, _ state: inout State) {
        let line = Self.line(for: state.tracks, width: width)
        let padding = String(repeating: " ", count: max(state.shown - message.count, 0))
        write((state.shown > 0 ? "\r" : "") + message + padding + "\n" + line)
        state.shown = line.count
        state.lastDraw = now()
    }

    /// Draws the line over the one on the screen, blanking what is left of a longer one.
    private func draw(_ state: inout State) {
        let line = Self.line(for: state.tracks, width: width)
        let padding = String(repeating: " ", count: max(state.shown - line.count, 0))
        // Spaces rather than an erase sequence, and back over them, so any terminal shows it.
        write("\r" + line + padding + (padding.isEmpty ? "" : "\r" + line))
        state.shown = line.count
        state.lastDraw = now()
    }

    // MARK: - Terminal

    /// The width of the terminal standard error is written to, or 80 if it cannot be told.
    static func terminalWidth() -> Int {
        var size = winsize()
        guard ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 else { return 80 }
        return Int(size.ws_col)
    }

    @Sendable static func writeToStandardError(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
    }
}
