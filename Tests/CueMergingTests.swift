//
// CueMergingTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/30/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #186: a caption that fades in or out through PGS palette updates is one display set per step of
// the fade, so once read it was several cues of the same text back to back, and the SRT repeated the line.

private func cue(_ index: Int, _ text: String?, _ start: TimeInterval?, _ end: TimeInterval?,
                 forced: Bool = false) -> Subtitle {
    Subtitle(index: index, text: text, startTimestamp: start, endTimestamp: end, isForced: forced)
}

/// The cues as (index, text, start, end), to compare.
private func summary(_ subtitles: [Subtitle]) -> [String] {
    subtitles.map { "\($0.index) \($0.text ?? "nil") \($0.startTimestamp ?? -1)-\($0.endTimestamp ?? -1)" }
}

@Test func identicalTouchingCuesMerge() {
    let merged = [
        cue(1, "Hello", 1, 1.2),
        cue(2, "Hello", 1.2, 1.4),
        cue(3, "Hello", 1.4, 3),
        cue(4, "Goodbye", 3, 5)
    ].mergingRepeatedCues()
    #expect(summary(merged) == ["1 Hello 1.0-3.0", "2 Goodbye 3.0-5.0"])
}

@Test func cuesInAnyOrderAreMergedInIndexOrder() {
    // Tracks are recognized concurrently, so their subtitles come back in the order they finished.
    let merged = [cue(3, "Next", 2, 3), cue(2, "Hello", 1.5, 2), cue(1, "Hello", 1, 1.5)].mergingRepeatedCues()
    #expect(summary(merged) == ["1 Hello 1.0-2.0", "2 Next 2.0-3.0"])
}

@Test func cuesDifferingOnlyInWhitespaceMerge() {
    let merged = [cue(1, "Hello  there\nfriend ", 1, 2), cue(2, " Hello there friend", 2, 3)].mergingRepeatedCues()
    // The first cue's text is kept as it was read.
    #expect(summary(merged) == ["1 Hello  there\nfriend  1.0-3.0"])
}

@Test func cuesWithinAFrameMerge() {
    let merged = [cue(1, "Hello", 1, 2), cue(2, "Hello", 2.04, 3)].mergingRepeatedCues()
    #expect(summary(merged) == ["1 Hello 1.0-3.0"])
    let overlapping = [cue(1, "Hello", 1, 2), cue(2, "Hello", 1.97, 3)].mergingRepeatedCues()
    #expect(summary(overlapping) == ["1 Hello 1.0-3.0"])
}

@Test func cuesMoreThanAFrameApartStaySeparate() {
    let merged = [cue(1, "Hello", 1, 2), cue(2, "Hello", 2.05, 3)].mergingRepeatedCues()
    #expect(merged.count == 2)
    let repeated = [cue(1, "Hello", 1, 2), cue(2, "Hello", 4, 5)].mergingRepeatedCues()
    #expect(repeated.count == 2)
}

@Test func differentTextStaysSeparate() {
    let merged = [cue(1, "Hello", 1, 2), cue(2, "Hello!", 2, 3), cue(3, "hello!", 3, 4)].mergingRepeatedCues()
    #expect(summary(merged) == ["1 Hello 1.0-2.0", "2 Hello! 2.0-3.0", "3 hello! 3.0-4.0"])
}

@Test func emptyTextIsNeverMerged() {
    // A cue with no text is left out of the SRT; merging across it would show the text through the gap.
    let merged = [
        cue(1, "", 0, 1), cue(2, "", 1, 2), cue(3, nil, 2, 3), cue(4, "Hello", 3, 4), cue(5, " ", 4, 5),
        cue(6, "Hello", 5, 6)
    ].mergingRepeatedCues()
    #expect(merged.count == 6)
    #expect(merged.map(\.index) == [1, 2, 3, 4, 5, 6])
}

@Test func cuesWithUnknownTimesStaySeparate() {
    // With no end to the first, there is no telling whether the second follows straight on.
    let noFirstEnd = [cue(1, "Hello", 1, nil), cue(2, "Hello", 2, 3)].mergingRepeatedCues()
    #expect(summary(noFirstEnd) == ["1 Hello 1.0--1.0", "2 Hello 2.0-3.0"])
    // The last caption of a PGS stream can have no end. Merged, its default duration would run from the
    // earlier start and take it down sooner, so it is kept on its own.
    let noLastEnd = [cue(1, "Hello", 1, 2), cue(2, "Hello", 2, nil)].mergingRepeatedCues()
    #expect(summary(noLastEnd) == ["1 Hello 1.0-2.0", "2 Hello 2.0--1.0"])
    let noStart = [cue(1, "Hello", 1, 2), cue(2, "Hello", nil, 3)].mergingRepeatedCues()
    #expect(noStart.count == 2)
}

@Test func forcedAndOtherCuesStaySeparate() {
    let mixed = [cue(1, "Hello", 1, 2, forced: true), cue(2, "Hello", 2, 3)].mergingRepeatedCues()
    #expect(mixed.map(\.isForced) == [true, false])
    let forced = [cue(1, "Hello", 1, 2, forced: true), cue(2, "Hello", 2, 3, forced: true)].mergingRepeatedCues()
    #expect(summary(forced) == ["1 Hello 1.0-3.0"])
    #expect(forced.map(\.isForced) == [true])
}

@Test func noCuesMergeToNone() {
    #expect([Subtitle]().mergingRepeatedCues().isEmpty)
}

/// The SRT written for a fade holds the line once, spanning the fade, and the JSON keeps every bitmap.
@Test func fadeIsWrittenAsOneCue() async throws {
    let accumulator = SubtitleAccumulator()
    for (index, start) in [1.0, 1.5, 2.0].enumerated() {
        await accumulator.append(cue(index + 1, "Hello", start, start + 0.5),
                                 SubtitleJSONResult(index: index + 1, lines: [], text: "Hello"))
    }
    await accumulator.append(cue(4, "Goodbye", 3, 4), SubtitleJSONResult(index: 4, lines: [], text: "Goodbye"))

    let processor = SubtitleProcessor(for: [], from: 0, in: "en",
                                      with: .init(outputDirectory: NSTemporaryDirectory()))
    let result = await processor.result(from: accumulator)
    #expect(summary(result.srt) == ["1 Hello 1.0-2.5", "2 Goodbye 3.0-4.0"])
    #expect(result.json.map(\.index) == [1, 2, 3, 4])
}
