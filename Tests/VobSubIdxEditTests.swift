//
// VobSubIdxEditTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #225: sintel.sub read through edited copies of sintel.idx. An idx listing its entries out of
// order, or repeating a filepos, lost a subpicture's later packets, and the idx timestamps were replaced
// by the PTS of the .sub, so an idx retimed by hand was ignored. FFmpeg's vobsub demuxer handles both.

private let sintelIdxLines: [String] = {
    let idxURL = URL(fileURLWithPath: TestFilePaths.sub.path.replacingOccurrences(of: ".sub", with: ".idx"))
    return try! String(contentsOf: idxURL, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init)
}()

/// The positions in `sintelIdxLines` of its `timestamp:` lines.
private let timestampLines = sintelIdxLines.indices.filter { sintelIdxLines[$0].hasPrefix("timestamp:") }

/// sintel.sub and `idx` written as a `.sub`/`.idx` pair in a new temporary directory, which `body` is given
/// the idx of. The directory is removed afterwards.
private func withEditedSintel<T>(_ idx: [String], _ body: (URL) throws -> T) throws -> T {
    let directory = URL.temporaryDirectory.appendingPathComponent("VobSubIdxEditTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let sub = directory.appendingPathComponent("sintel.sub")
    let idxURL = directory.appendingPathComponent("sintel.idx")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: TestFilePaths.sub.path), to: sub)
    try Data(idx.joined(separator: "\n").utf8).write(to: idxURL)
    return try body(idxURL)
}

private func internalSubtitles(_ idx: [String]) throws -> [Subtitle] {
    try withEditedSintel(idx) { idxURL in
        try VobSub(idxURL.deletingPathExtension().appendingPathExtension("sub"), idxURL).subtitles
    }
}

/// The idx with the time of every `timestamp:` line moved `seconds` later.
private func shifted(by seconds: Int) -> [String] {
    var lines = sintelIdxLines
    for line in timestampLines {
        let parts = lines[line].dropFirst("timestamp: ".count).components(separatedBy: ", filepos:")
        let fields = parts[0].split(separator: ":").map { Int($0)! }
        let milliseconds = ((fields[0] * 60 + fields[1]) * 60 + fields[2] + seconds) * 1000 + fields[3]
        let time = String(format: "%02d:%02d:%02d:%03d", milliseconds / 3600000, milliseconds / 60000 % 60,
                          milliseconds / 1000 % 60, milliseconds % 1000)
        lines[line] = "timestamp: \(time), filepos:\(parts[1])"
    }
    return lines
}

/// The idx with its first two `timestamp:` lines swapped.
private var swapped: [String] {
    var lines = sintelIdxLines
    lines.swapAt(timestampLines[0], timestampLines[1])
    return lines
}

/// The idx with the second subtitle's filepos replaced by the first one's.
private var repeatedFilepos: [String] {
    var lines = sintelIdxLines
    let filepos = lines[timestampLines[0]].components(separatedBy: "filepos: ")[1]
    let time = lines[timestampLines[1]].components(separatedBy: ", filepos:")[0]
    lines[timestampLines[1]] = "\(time), filepos: \(filepos)"
    return lines
}

/// Whether `time` is 10 s after `original`, or both are nil.
private func isTenSecondsLater(_ time: TimeInterval?, than original: TimeInterval?) -> Bool {
    switch (time, original) {
    case let (time?, original?):
        abs(time - original - 10) < 1e-6
    case (nil, nil):
        true
    default:
        false
    }
}

@Test func vobSubIdxOutOfOrderLosesNoSubpicture() throws {
    let original = try internalSubtitles(sintelIdxLines)
    let subtitles = try internalSubtitles(swapped)
    try #require(subtitles.count == original.count)
    // As FFmpeg does, the entries are read in order of time, which puts them back as they were.
    for (subtitle, expected) in zip(subtitles, original) {
        #expect(subtitle.imageData != nil, "Subtitle \(subtitle.index)")
        #expect(subtitle.imageData == expected.imageData, "Subtitle \(subtitle.index)")
        #expect(subtitle.startTimestamp == expected.startTimestamp, "Subtitle \(subtitle.index)")
        #expect(subtitle.endTimestamp == expected.endTimestamp, "Subtitle \(subtitle.index)")
    }
}

@Test func vobSubIdxRepeatedFileposReadsTheWholeSubpicture() throws {
    let original = try internalSubtitles(sintelIdxLines)
    let subtitles = try internalSubtitles(repeatedFilepos)
    try #require(subtitles.count == original.count)
    // The first subpicture spans several packs, all of which are read although the next entry has no
    // later filepos to end them at. The second entry then shows the same subpicture at its own time.
    #expect(subtitles[0].imageData != nil)
    #expect(subtitles[0].imageData == original[0].imageData)
    #expect(subtitles[0].endTimestamp == original[0].endTimestamp)
    #expect(subtitles[1].imageData == original[0].imageData)
    #expect(subtitles[1].startTimestamp == original[1].startTimestamp)
}

@Test func vobSubIsTimedByShiftedIdxTimestamps() throws {
    let original = try internalSubtitles(sintelIdxLines)
    let subtitles = try internalSubtitles(shifted(by: 10))
    try #require(subtitles.count == original.count)
    for (subtitle, expected) in zip(subtitles, original) {
        #expect(subtitle.startTimestamp != nil, "Subtitle \(subtitle.index)")
        #expect(isTenSecondsLater(subtitle.startTimestamp, than: expected.startTimestamp), "Subtitle \(subtitle.index)")
        // A subpicture without a stop command has no end time either way.
        #expect(isTenSecondsLater(subtitle.endTimestamp, than: expected.endTimestamp), "Subtitle \(subtitle.index)")
        #expect(subtitle.imageData == expected.imageData, "Subtitle \(subtitle.index)")
    }
}

#if FFMPEG
private func ffmpegSubtitles(_ idx: [String]) throws -> [Subtitle] {
    try withEditedSintel(idx) { idxURL in try #require(FFmpeg(idxURL.path).tracks.first).subtitles }
}

@Test(arguments: [("shifted", shifted(by: 10)), ("swapped", swapped)])
func ffmpegAndInternalDecodersAgreeOnAnEditedIdx(name: String, idx: [String]) throws {
    let internalCues = try internalSubtitles(idx)
    let ffmpegCues = try ffmpegSubtitles(idx)
    try #require(internalCues.count == ffmpegCues.count, "\(name)")
    for (internalCue, ffmpegCue) in zip(internalCues, ffmpegCues) {
        let internalStart = try #require(internalCue.startTimestamp)
        let ffmpegStart = try #require(ffmpegCue.startTimestamp)
        #expect(abs(internalStart - ffmpegStart) < 0.001, "\(name) subtitle \(internalCue.index)")
    }
}

@Test func ffmpegIsTimedByShiftedIdxTimestamps() throws {
    let original = try ffmpegSubtitles(sintelIdxLines)
    let subtitles = try ffmpegSubtitles(shifted(by: 10))
    try #require(subtitles.count == original.count)
    for (subtitle, expected) in zip(subtitles, original) {
        #expect(subtitle.startTimestamp != nil, "Subtitle \(subtitle.index)")
        #expect(isTenSecondsLater(subtitle.startTimestamp, than: expected.startTimestamp), "Subtitle \(subtitle.index)")
    }
}
#endif
