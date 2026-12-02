//
// SRT.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 9/19/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import Foundation
import os

struct SRT {
    // MARK: - Properties

    private var subtitles: [Subtitle]

    /// How long a subtitle with no end time in the stream stays on screen, in seconds.
    // TODO: Make this smarter, use length of the text to make it more dynamic
    private static let defaultDuration: TimeInterval = 5

    // MARK: - Lifecycle

    init(subtitles: [Subtitle]) {
        self.subtitles = subtitles
    }

    // MARK: - Functions

    /// Whether not one of the subtitles is written as a cue, so the SRT would be empty.
    var isEmpty: Bool {
        !subtitles.contains { subtitle in
            subtitle.startTimestamp != nil
                && !(subtitle.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Writes the SRT object to the file at the given URL
    func write(toFileAt url: URL) throws {
        try encodeSRT().write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Methods

    /// Encodes the SRT object into SRT format and returns it as a string
    ///
    /// A cue with no text (OCR recognized none) or no start time cannot be written as a valid SRT
    /// cue, so it is left out and the cues written are numbered from 1. A cue left out for having no
    /// text was still on screen, so the cue before it still ends when it starts.
    private func encodeSRT() -> String {
        var srtContent = ""
        var number = 0

        for (position, subtitle) in subtitles.enumerated() {
            guard let start = subtitle.startTimestamp,
                  let text = subtitle.text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                continue
            }
            let laterStart = subtitles[(position + 1)...].lazy.compactMap(\.startTimestamp)
                .first { $0.srtMilliseconds > start.srtMilliseconds }
            let end = endTimestamp(start: start, end: subtitle.endTimestamp, laterStart: laterStart)

            number += 1
            srtContent += "\(number)\n"
            srtContent += "\(start.srtTimestamp) --> \(end.srtTimestamp)\n"
            srtContent += "\(text)\n\n"
        }

        return srtContent
    }

    /// The time the subtitle should leave the screen, always a whole millisecond or more after `start` as
    /// the SRT writes them, so that no cue is written with no length, which many players drop.
    ///
    /// An end time from the stream is kept if it is after the start; one that is not is taken for no end
    /// time at all, and the subtitle stays up for `defaultDuration`. Bitmap subtitle streams replace what
    /// is on screen, so either way it ends no later than `laterStart`, the first start after its own of the
    /// subtitles after it. A subtitle after it that starts at the same time is shown alongside it, so the
    /// two end together rather than the first ending before it is shown.
    private func endTimestamp(start: TimeInterval, end: TimeInterval?, laterStart: TimeInterval?) -> TimeInterval {
        var end = end.flatMap { $0.srtMilliseconds > start.srtMilliseconds ? $0 : nil } ?? start + SRT.defaultDuration
        if let laterStart {
            end = min(end, laterStart)
        }
        return end
    }
}
