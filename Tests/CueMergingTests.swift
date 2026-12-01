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

/// The track's cues hold the line once, spanning the fade, and the JSON keeps every bitmap.
@Test func resultMergesCuesButKeepsEveryJSONEntry() async {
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

// MARK: - A fade through palette updates

private func bigEndian(_ value: Int, bytes: Int = 2) -> [UInt8] {
    (0 ..< bytes).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) }
}

/// A PGS segment presented at `seconds`, with the header a .sup file gives it.
private func segment(_ type: UInt8, at seconds: Int, _ payload: [UInt8] = []) -> [UInt8] {
    Array("PG".utf8) + bigEndian(seconds * 90000, bytes: 4) + [0, 0, 0, 0] + [type]
        + bigEndian(payload.count) + payload
}

/// A display set at `seconds` for a 1920x1080 video. With `object`, it starts an epoch showing it; without,
/// it only updates the palette the object already shown is drawn in. Index `i` of the palette, from 1 up,
/// is white with `i` scaled by `alpha` as its alpha, as `renderedSubtitle` draws coverage. With no alpha
/// the screen is cleared.
private func displaySet(at seconds: Int, version: UInt8 = 0, alpha: Double?,
                        object: (width: Int, height: Int, indices: [UInt8])? = nil) -> [UInt8] {
    let state: UInt8 = object == nil ? 0x00 : 0x80
    let paletteUpdate: UInt8 = object == nil && alpha != nil ? 0x80 : 0x00
    var presentation = bigEndian(1920) + bigEndian(1080) + [0x10] + bigEndian(seconds) + [state, paletteUpdate, 0]
    presentation += alpha == nil ? [0] : [1] + bigEndian(0) + [0x00, 0x00] + bigEndian(100) + bigEndian(900)
    var segments = segment(0x16, at: seconds, presentation)
        + segment(0x17, at: seconds, [0x01, 0x00] + bigEndian(0) + bigEndian(0) + bigEndian(1920) + bigEndian(1080))
    if let alpha {
        let entries = (1 ... 255).flatMap { index -> [UInt8] in
            [UInt8(index), 235, 128, 128, UInt8((Double(index) * alpha).rounded())]
        }
        segments += segment(0x14, at: seconds, [0x00, version] + entries)
    }
    if let object {
        var rle: [UInt8] = []
        for row in stride(from: 0, to: object.indices.count, by: object.width) {
            for color in object.indices[row ..< row + object.width] {
                rle += color == 0 ? [0x00, 0x01] : [color]
            }
            rle += [0x00, 0x00]
        }
        segments += segment(0x15, at: seconds, bigEndian(0) + [0x00, 0xC0] + bigEndian(rle.count + 4, bytes: 3)
            + bigEndian(object.width) + bigEndian(object.height) + rle)
    }
    return segments + segment(0x80, at: seconds)
}

/// A caption fading in over three display sets, the last two only changing its palette, then cleared,
/// followed by a second caption.
private func fadeStream() throws -> [UInt8] {
    func bitmap(_ text: String) throws -> (width: Int, height: Int, indices: [UInt8]) {
        let drawn = try renderedSubtitle(text, index: 1, pointSize: 40, transparent: true)
        return try (#require(drawn.imageWidth), #require(drawn.imageHeight), [UInt8](#require(drawn.imageData)))
    }
    return try displaySet(at: 1, alpha: 0.5, object: bitmap("Fading into view"))
        + displaySet(at: 2, version: 1, alpha: 0.75) + displaySet(at: 3, version: 2, alpha: 1)
        + displaySet(at: 5, alpha: nil)
        + displaySet(at: 6, alpha: 1, object: bitmap("Something else")) + displaySet(at: 8, alpha: nil)
}

/// The cues `subtitles` are written as, once read.
private func recognizedCues(_ subtitles: [Subtitle]) async throws -> [String] {
    let processor = try SubtitleProcessor(for: subtitles, from: 0, in: "en",
                                          with: .init(outputDirectory: makeOutputDirectory()))
    return try await summary(processor.process().srt)
}

/// Each step of the fade is a subtitle of its own, but the SRT shows the caption once, for all of it.
@Test func pgsFadeIsOneCue() async throws {
    let subtitles = try Data(fadeStream()).withUnsafeBytes { try PGS($0) }.subtitles
    #expect(subtitles.count == 4)
    #expect(try await recognizedCues(subtitles) == ["1 Fading into view 1.0-5.0", "2 Something else 6.0-8.0"])
}

#if FFMPEG
/// FFmpeg decodes the fade into the same subtitles, so it is written as the same one cue.
@Test func pgsFadeIsOneCueWithFFmpeg() async throws {
    let url = URL.temporaryDirectory.appendingPathComponent("CueMergingTests-\(UUID().uuidString).sup")
    try Data(fadeStream()).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let subtitles = try #require(FFmpeg(url.path).tracks.first).subtitles
    #expect(subtitles.count == 4)
    #expect(try await recognizedCues(subtitles) == ["1 Fading into view 1.0-5.0", "2 Something else 6.0-8.0"])
}
#endif
