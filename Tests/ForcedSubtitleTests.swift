//
// ForcedSubtitleTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/28/26.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #181: PGS composition objects carry a forced flag (0x40), VobSub subpictures a forced display
// command (0x00) and Matroska tracks a FlagForced, marking subtitles to show even with subtitles turned off,
// such as translations of signs. The decoder read past all of them, so there was no way to OCR only those.

// MARK: - Synthetic PGS

private func bigEndian(_ value: Int, bytes: Int = 2) -> [UInt8] {
    (0 ..< bytes).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) }
}

/// A PGS segment presented at `seconds`, with the header a .sup file gives it.
private func segment(_ type: UInt8, at seconds: Int, _ payload: [UInt8] = []) -> [UInt8] {
    Array("PG".utf8) + bigEndian(seconds * 90000, bytes: 4) + [0, 0, 0, 0] + [type]
        + bigEndian(payload.count) + payload
}

private struct Placement {
    var id: Int
    var x: Int
    var y: Int
    var forced: Bool
}

/// The payload of a presentation composition for a 1920x1080 video, starting an epoch, placing each object.
private func presentationPayload(placing objects: [Placement]) -> [UInt8] {
    var payload = bigEndian(1920) + bigEndian(1080) + [0x10] + bigEndian(0) + [0x80, 0x00, 0x00]
    payload.append(UInt8(objects.count))
    for object in objects {
        payload += bigEndian(object.id) + [0x00, object.forced ? 0x40 : 0x00] + bigEndian(object.x)
            + bigEndian(object.y)
    }
    return payload
}

private let windowPayload: [UInt8] = [0x01, 0x00] + bigEndian(0) + bigEndian(0) + bigEndian(1920) + bigEndian(1080)

/// Palette 0: index 1 opaque white, 2 opaque black, and every other index from 3 up white with that index as
/// its alpha, as `renderedSubtitle` draws text coverage.
private let palettePayload: [UInt8] = [0x00, 0x00] + [0x01, 235, 128, 128, 0xFF] + [0x02, 16, 128, 128, 0xFF]
    + (3 ... 255).flatMap { [UInt8($0), 235, 128, 128, UInt8($0)] }

/// Run-length encodes the rows of a `width` pixel wide bitmap as PGS does.
private func rle(_ indices: [UInt8], width: Int) -> [UInt8] {
    var encoded: [UInt8] = []
    for start in stride(from: 0, to: indices.count, by: width) {
        let line = indices[start ..< start + width]
        var position = line.startIndex
        while position < line.endIndex {
            let color = line[position]
            var run = 1
            while position + run < line.endIndex, line[position + run] == color, run < 16383 {
                run += 1
            }
            switch (color, run) {
            case (0, ..<64): encoded += [0, UInt8(run)]
            case (0, _): encoded += [0, 0x40 | UInt8(run >> 8), UInt8(run & 0xFF)]
            case (_, ..<3): encoded += [UInt8](repeating: color, count: run)
            case (_, ..<64): encoded += [0, 0x80 | UInt8(run), color]
            default: encoded += [0, 0xC0 | UInt8(run >> 8), UInt8(run & 0xFF), color]
            }
            position += run
        }
        encoded += [0, 0]
    }
    return encoded
}

/// The payload of a single-fragment object.
private func objectPayload(id: Int, width: Int, height: Int, indices: [UInt8]) -> [UInt8] {
    let encoded = rle(indices, width: width)
    return bigEndian(id) + [0x00, 0xC0] + bigEndian(encoded.count + 4, bytes: 3) + bigEndian(width)
        + bigEndian(height) + encoded
}

/// A bitmap for an object: `width` by `height` pixels of `color`, or text drawn as `renderedSubtitle` does.
private enum Bitmap {
    case filled(width: Int, height: Int, color: UInt8)
    case text(String)

    func pixels() throws -> (width: Int, height: Int, indices: [UInt8]) {
        switch self {
        case let .filled(width, height, color):
            return (width, height, [UInt8](repeating: color, count: width * height))
        case let .text(text):
            let drawn = try renderedSubtitle(text, index: 1, pointSize: 32, transparent: true)
            // Coverage below 3 is taken as none, so the text never uses the opaque indices 1 and 2.
            let indices = try #require(drawn.imageData).map { $0 < 3 ? 0 : $0 }
            return try (#require(drawn.imageWidth), #require(drawn.imageHeight), indices)
        }
    }
}

private struct ShownObject {
    var placement: Placement
    var bitmap: Bitmap
}

/// The segments, as (type, payload), of a display set showing `objects`, or clearing the screen if none.
private func displaySetSegments(_ objects: [ShownObject]) throws -> [(UInt8, [UInt8])] {
    var segments: [(UInt8, [UInt8])] = [
        (0x16, presentationPayload(placing: objects.map(\.placement))),
        (0x17, windowPayload)
    ]
    if !objects.isEmpty {
        segments.append((0x14, palettePayload))
        for object in objects {
            let (width, height, indices) = try object.bitmap.pixels()
            segments.append((0x15, objectPayload(id: object.placement.id, width: width, height: height,
                                                 indices: indices)))
        }
    }
    segments.append((0x80, []))
    return segments
}

/// A .sup stream of the display sets, each presented at its second.
private func supStream(_ displaySets: [(seconds: Int, objects: [ShownObject])]) throws -> [UInt8] {
    try displaySets.flatMap { displaySet in
        try displaySetSegments(displaySet.objects).flatMap { segment($0.0, at: displaySet.seconds, $0.1) }
    }
}

private func forced(_ id: Int, x: Int = 100, y: Int = 800, _ bitmap: Bitmap) -> ShownObject {
    ShownObject(placement: Placement(id: id, x: x, y: y, forced: true), bitmap: bitmap)
}

private func normal(_ id: Int, x: Int = 100, y: Int = 900, _ bitmap: Bitmap) -> ShownObject {
    ShownObject(placement: Placement(id: id, x: x, y: y, forced: false), bitmap: bitmap)
}

private func parse(_ stream: [UInt8], forcedOnly: Bool = false) throws -> [Subtitle] {
    try Data(stream).withUnsafeBytes { try PGS($0, forcedOnly: forcedOnly).subtitles }
}

/// A forced caption at 1, a caption that is not forced at 3, both together at 5 and a clear at 7.
private let mixedStream = try! supStream([
    (1, [forced(0, .filled(width: 4, height: 2, color: 1))]),
    (3, [normal(0, .filled(width: 6, height: 2, color: 2))]),
    (5, [forced(0, .filled(width: 4, height: 2, color: 1)), normal(1, .filled(width: 6, height: 2, color: 2))]),
    (7, [])
])

/// A forced caption at 1, then at 2 the same caption with one that is not forced below it, and a clear at 3.
private let forcedThenMixedStream = try! supStream([
    (1, [forced(0, .filled(width: 4, height: 2, color: 1))]),
    (2, [forced(0, .filled(width: 4, height: 2, color: 1)), normal(1, .filled(width: 6, height: 2, color: 2))]),
    (3, [])
])

// MARK: - PGS

@Test func pgsForcedFlagIsReadForEachDisplaySet() throws {
    let subtitles = try parse(mixedStream)

    #expect(subtitles.map(\.startTimestamp) == [1, 3, 5])
    // A display set mixing forced and other objects is forced.
    #expect(subtitles.map(\.isForced) == [true, false, true])
}

@Test func pgsDisplaySetMixingForcedAndOtherObjectsShowsBoth() throws {
    let mixed = try #require(parse(mixedStream).last)

    // Both objects, from (100, 800) to (106, 902), as before.
    #expect(mixed.imageXOffset == 100)
    #expect(mixed.imageYOffset == 800)
    #expect(mixed.imageWidth == 6)
    #expect(mixed.imageHeight == 102)
}

@Test func pgsForcedOnlyShowsOnlyForcedObjects() throws {
    let subtitles = try parse(mixedStream, forcedOnly: true)

    // The caption that is not forced shows nothing, so it takes the forced one before it down.
    #expect(subtitles.map(\.startTimestamp) == [1, 5])
    #expect(subtitles.map(\.endTimestamp) == [3, 7])
    #expect(subtitles.map(\.index) == [1, 2])
    #expect(subtitles.allSatisfy { $0.isForced })

    // Of the display set mixing them, only the forced object is shown.
    let mixed = try #require(subtitles.last)
    #expect(mixed.imageXOffset == 100)
    #expect(mixed.imageYOffset == 800)
    #expect(mixed.imageWidth == 4)
    #expect(mixed.imageHeight == 2)
    #expect(mixed.imageData == Data(repeating: 1, count: 8))
}

@Test func pgsForcedOnlyContinuesForcedCaptionWhenOnlyOtherObjectsChange() throws {
    let all = try parse(forcedThenMixedStream)
    #expect(all.map(\.startTimestamp) == [1, 2])
    #expect(all.map(\.isForced) == [true, true])

    // With the object that is not forced left out, the screen does not change at 2.
    let forcedOnly = try parse(forcedThenMixedStream, forcedOnly: true)
    #expect(forcedOnly.map(\.startTimestamp) == [1])
    #expect(forcedOnly.map(\.endTimestamp) == [3])
}

/// Issue #226: the forced subtitles were renumbered from 1, so their PNGs and JSON entries were numbered
/// otherwise than without --forced-only. They keep their place among all of the track's subtitles.
@Test func forcedSubtitlesKeepTheirIndices() {
    let subtitles = (1 ... 4).map { Subtitle(index: $0, startTimestamp: TimeInterval($0), isForced: $0.isMultiple(of: 2)) }

    let forced = subtitles.forcedSubtitles()
    #expect(forced.map(\.startTimestamp) == [2, 4])
    #expect(forced.map(\.index) == [2, 4])
}

// MARK: - Synthetic VobSub

private let packHeader: [UInt8] = [0, 0, 1, 0xBA, 0x44, 0, 4, 0, 4, 1, 0x01, 0x89, 0xC3, 0xF8]

/// One pack holding a 4x2 subpicture presented at `second`, drawn at x = 16 * `column`, with the forced
/// display command when `forced`, and stopped half a second after it starts, before the next one.
private func vobSubPack(second: Int, column: UInt8, forced: Bool) -> [UInt8] {
    let rle: [UInt8] = [0x12, 0x11]
    let controlOffset = 4 + rle.count
    let commands: [UInt8] = (forced ? [0x00] : []) + [
        0x01, // Start display
        0x03, 0x21, 0x03, // Colors
        0x04, 0xFF, 0xF0, // Contrast
        0x05, column, 0x00, column << 4 | 3, 0x00, 0x00, 0x01, // Display area
        0x06, 0x00, 0x05, 0x00, 0x04, // Line offsets
        0xFF
    ]
    let stopOffset = controlOffset + 4 + commands.count
    // 44 units of 1024/90000 s is 500 ms.
    let control = [0, 0, UInt8(stopOffset >> 8), UInt8(stopOffset & 0xFF)] + commands
        + [0x00, 44, UInt8(stopOffset >> 8), UInt8(stopOffset & 0xFF), 0x02, 0xFF]
    let size = 4 + rle.count + control.count
    let spu = [UInt8(size >> 8), UInt8(size & 0xFF), UInt8(controlOffset >> 8), UInt8(controlOffset & 0xFF)]
        + rle + control
    let pts = UInt64(second) * 90000
    let ptsBytes: [UInt8] = [
        0x21 | UInt8(pts >> 29 & 0x0E), UInt8(pts >> 22 & 0xFF), UInt8(pts >> 14 & 0xFE) | 1,
        UInt8(pts >> 7 & 0xFF), UInt8(pts << 1 & 0xFE) | 1
    ]
    let body: [UInt8] = [0x81, 0x80, 5] + ptsBytes + [0x20] + spu
    return packHeader + [0, 0, 1, 0xBD, UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
}

/// Subpictures at 1 to 4 seconds, of which those at 2 and 4 are forced.
private let vobSubPacks = (1 ... 4).map { vobSubPack(second: $0, column: UInt8($0), forced: $0.isMultiple(of: 2)) }

/// The idx for a `.sub` holding `packs` one after another, presented at 1, 2, 3 and so on seconds.
private func vobSubIDX(for packs: [[UInt8]]) -> String {
    var offset = 0
    var lines = ["size: 720x480", "palette: 000000, ffffff, 808080, 404040", "id: en, index: 0"]
    for (index, pack) in packs.enumerated() {
        lines.append("timestamp: 00:00:\(String(format: "%02d", index + 1)):000, filepos: \(String(offset, radix: 16))")
        offset += pack.count
    }
    return lines.joined(separator: "\n")
}

/// Writes `packs` and their idx as a `.sub`/`.idx` pair in a new temporary directory.
private func writeVobSub(_ packs: [[UInt8]]) throws -> (sub: URL, idx: URL) {
    let directory = URL.temporaryDirectory.appendingPathComponent("ForcedSubtitleTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let sub = directory.appendingPathComponent("forced.sub")
    let idx = directory.appendingPathComponent("forced.idx")
    try Data(packs.flatMap(\.self)).write(to: sub)
    try vobSubIDX(for: packs).write(to: idx, atomically: true, encoding: .utf8)
    return (sub, idx)
}

// MARK: - VobSub

@Test func vobSubForcedDisplayCommandMarksSubpictureForced() throws {
    let files = try writeVobSub(vobSubPacks)
    defer { try? FileManager.default.removeItem(at: files.sub.deletingLastPathComponent()) }
    let subtitles = try VobSub(files.sub, files.idx).subtitles

    #expect(subtitles.map(\.startTimestamp) == [1, 2, 3, 4])
    #expect(subtitles.map(\.isForced) == [false, true, false, true])
    // The command changes nothing else.
    #expect(subtitles.map(\.imageWidth) == [4, 4, 4, 4])
    #expect(subtitles.map { (($0.endTimestamp ?? 0) * 1000).rounded() } == [1500, 2500, 3500, 4500])
}

/// The internal decoder reads every subpicture of a VobSub track, so with --forced-only the PNGs of the
/// forced ones are named by their place in the stream, as they are without it.
@Test func forcedOnlyImagesAreNumberedByStreamPosition() async throws {
    let files = try writeVobSub(vobSubPacks)
    defer { try? FileManager.default.removeItem(at: files.sub.deletingLastPathComponent()) }
    let output = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: output) }

    var runner = try macSubtitleOCR.parse([files.sub.path, output, "--forced-only", "--save-images", "--no-progress"])
    // The subpictures are too small for any text to be read in them, which fails the track, but each is
    // saved before it is read.
    await #expect(throws: ExitCode.failure) { try await runner.run() }
    let images = try FileManager.default.contentsOfDirectory(atPath: "\(output)/images/track_0").sorted()
    #expect(images == ["subtitle_2.png", "subtitle_4.png"])
}

// MARK: - Matroska

private func element(_ id: [UInt8], _ children: [UInt8]...) -> [UInt8] {
    let payload = children.flatMap(\.self)
    return id + withUnsafeBytes(of: (1 << 56 | UInt64(payload.count)).bigEndian) { Array($0) } + payload
}

/// An MKV with one PGS track, track 1, with FlagForced set to `flagForced` if given, holding `displaySets`.
private func syntheticMKV(flagForced: UInt8?, _ displaySets: [(seconds: Int, objects: [ShownObject])]) throws
    -> String {
    let header = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
    let info = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], [0x0F, 0x42, 0x40]))
    let entry = element([0xD7], [1]) + element([0x73, 0xC5], [1]) + element([0x83], [0x11])
        + element([0x86], Array("S_HDMV/PGS".utf8)) + (flagForced.map { element([0x55, 0xAA], [$0]) } ?? [])
    let tracks = element([0x16, 0x54, 0xAE, 0x6B], element([0xAE], entry))
    var clusters: [UInt8] = []
    for displaySet in displaySets {
        // Matroska stores PGS segments without their header: only the type and payload length.
        let payload = try displaySetSegments(displaySet.objects).flatMap { [$0.0] + bigEndian($0.1.count) + $0.1 }
        let milliseconds = UInt64(displaySet.seconds * 1000)
        clusters += element([0x1F, 0x43, 0xB6, 0x75],
                            element([0xE7], withUnsafeBytes(of: milliseconds.bigEndian) { Array($0) }),
                            element([0xA3], [0x81, 0x00, 0x00, 0x80], payload))
    }
    let segment = element([0x18, 0x53, 0x80, 0x67], info + tracks + clusters)
    let url = URL.temporaryDirectory.appendingPathComponent("ForcedSubtitleTests-\(UUID().uuidString).mks")
    try Data(header + segment).write(to: url)
    return url.path
}

/// A forced caption at 1, one that is not forced at 2 and a clear at 3.
private let mkvDisplaySets: [(seconds: Int, objects: [ShownObject])] = [
    (1, [forced(0, .filled(width: 4, height: 2, color: 1))]),
    (2, [normal(0, .filled(width: 6, height: 2, color: 2))]),
    (3, [])
]

private func mkvTrack(flagForced: UInt8?) throws -> MKVTrack {
    let path = try syntheticMKV(flagForced: flagForced, mkvDisplaySets)
    defer { try? FileManager.default.removeItem(atPath: path) }
    let extractor = try MKVSubtitleExtractor(filePath: path)
    try extractor.parseTracks(for: ["S_HDMV/PGS"])
    return try #require(extractor.tracks.first)
}

@Test(arguments: [nil, 0] as [UInt8?])
func mkvTrackWithoutFlagForcedKeepsEachSubtitlesFlag(flagForced: UInt8?) throws {
    let track = try mkvTrack(flagForced: flagForced)

    #expect(!track.isForced)
    #expect(try track.subtitles().map(\.isForced) == [true, false])
    #expect(try track.subtitles(forcedOnly: true).map(\.startTimestamp) == [1])
}

@Test func mkvTrackWithFlagForcedIsForcedWhole() throws {
    let track = try mkvTrack(flagForced: 1)

    #expect(track.isForced)
    #expect(try track.subtitles().map(\.isForced) == [true, true])
    // A forced track is shown whole, objects that are not forced included.
    let forcedOnly = try track.subtitles(forcedOnly: true)
    #expect(forcedOnly.map(\.startTimestamp) == [1, 2])
    #expect(forcedOnly.map(\.imageWidth) == [4, 6])
}

// MARK: - Command line

/// A forced caption at 1, one that is not forced at 3, both together at 5, the forced one above, and a
/// clear at 7.
private let textStream = try! supStream([
    (1, [forced(0, .text("Stop right there"))]),
    (3, [normal(0, .text("Good morning"))]),
    (5, [forced(0, y: 820, .text("Danger ahead")), normal(1, y: 900, .text("Hello friend"))]),
    (7, [])
])

/// Runs the command line on `textStream` with `arguments`, returning the SRT and the JSON images it writes.
private func runOnTextStream(_ arguments: [String]) async throws -> (srt: String, json: [[String: Any]]) {
    let directory = URL.temporaryDirectory.appendingPathComponent("ForcedSubtitleTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("forced.sup")
    try Data(textStream).write(to: input)
    let output = directory.appendingPathComponent("output").path

    var runner = try macSubtitleOCR.parse([input.path, output, "--json", "--max-threads", "1"] + arguments)
    try await runner.run()

    let files = try FileManager.default.contentsOfDirectory(atPath: output).filter { $0.hasPrefix("track_") }
    let track = try #require(files.first { $0.hasSuffix(".srt") }?.dropLast(4))
    let srt = try String(contentsOfFile: "\(output)/\(track).srt", encoding: .utf8)
    let data = try Data(contentsOf: URL(fileURLWithPath: "\(output)/\(track).json"))
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    return (srt, json)
}

private func timings(_ srt: String) -> [String] {
    srt.split(separator: "\n").filter { $0.contains("-->") }.map(String.init)
}

@Test func commandLineMarksForcedSubtitlesInJSON() async throws {
    let (srt, json) = try await runOnTextStream([])

    #expect(timings(srt) == [
        "00:00:01,000 --> 00:00:03,000",
        "00:00:03,000 --> 00:00:05,000",
        "00:00:05,000 --> 00:00:07,000"
    ])
    #expect(srt.contains("morning"))
    #expect(srt.contains("friend"))
    #expect(json.map { $0["image"] as? Int } == [1, 2, 3])
    // Only forced subtitles are marked.
    #expect(json.map { $0["forced"] as? Bool } == [true, nil, true])
}

@Test func commandLineForcedOnlyRecognizesOnlyForcedSubtitles() async throws {
    let (srt, json) = try await runOnTextStream(["--forced-only"])

    #expect(timings(srt) == ["00:00:01,000 --> 00:00:03,000", "00:00:05,000 --> 00:00:07,000"])
    #expect(srt.contains("Stop right there"))
    #expect(srt.contains("Danger ahead"))
    #expect(!srt.contains("morning"))
    #expect(!srt.contains("friend"))
    #expect(json.map { $0["image"] as? Int } == [1, 2])
    #expect(json.map { $0["forced"] as? Bool } == [true, true])
}

#if FFMPEG
private let decoderArguments = [[], ["--ffmpeg-decoder"]]
#else
private let decoderArguments = [[String]()]
#endif

@Test(arguments: decoderArguments)
func commandLineForcedOnlySkipsTrackWithoutForcedSubtitles(decoder: [String]) async throws {
    let directory = URL.temporaryDirectory.appendingPathComponent("ForcedSubtitleTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("normal.sup")
    try Data(supStream([(1, [normal(0, .filled(width: 4, height: 2, color: 1))]), (2, [])])).write(to: input)
    let output = directory.appendingPathComponent("output").path

    // Not a failure: the run succeeds and writes nothing, not even the output directory.
    var runner = try macSubtitleOCR.parse([input.path, output, "--forced-only"] + decoder)
    try await runner.run()
    #expect(!FileManager.default.fileExists(atPath: output))
}

#if FFMPEG

// MARK: - Agreement with FFmpeg

/// The RGBA color each pixel of a subtitle's image shows, with every fully transparent color as 0.
private func shownColors(_ subtitle: Subtitle) throws -> [UInt32] {
    let data = try #require(subtitle.imageData)
    let palette = try #require(subtitle.imagePalette)
    return data.map { index in
        let offset = Int(index) * 4
        guard offset + 3 < palette.count, palette[offset + 3] != 0 else { return 0 }
        return palette[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }
}

/// What each cue shows and when, and whether it is forced.
private func cues(_ subtitles: [Subtitle]) throws -> [[String]] {
    try subtitles.map { subtitle in
        try [
            "\(subtitle.startTimestamp ?? -1)-\(subtitle.endTimestamp ?? -1)",
            "\(subtitle.imageXOffset ?? -1),\(subtitle.imageYOffset ?? -1)",
            "\(subtitle.imageWidth ?? -1)x\(subtitle.imageHeight ?? -1)",
            shownColors(subtitle).map { String($0, radix: 16) }.joined(separator: " "),
            subtitle.isForced ? "forced" : ""
        ]
    }
}

@Test(arguments: [
    ("mixed", mixedStream, false),
    ("mixed, forced only", mixedStream, true),
    ("forced then mixed", forcedThenMixedStream, false),
    ("forced then mixed, forced only", forcedThenMixedStream, true)
])
func pgsForcedSubtitlesMatchFFmpegDecoder(name: String, stream: [UInt8], forcedOnly: Bool) throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pgs-forced-\(UUID().uuidString).sup")
    try Data(stream).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }

    let ffmpeg = try cues(FFmpeg(url.path, forcedOnly: forcedOnly).subtitleTracks.values.first ?? [])
    let decoded = try cues(PGS(url, forcedOnly: forcedOnly).subtitles)
    #expect(!decoded.isEmpty, "\(name)")
    #expect(decoded == ffmpeg, "\(name)")
}

@Test(arguments: [false, true])
func vobSubForcedSubtitlesMatchFFmpegDecoder(forcedOnly: Bool) throws {
    let files = try writeVobSub(vobSubPacks)
    defer { try? FileManager.default.removeItem(at: files.sub.deletingLastPathComponent()) }

    var decoded = try VobSub(files.sub, files.idx).subtitles
    if forcedOnly {
        decoded = decoded.forcedSubtitles()
    }
    let ffmpeg = try #require(FFmpeg(files.idx.path, forcedOnly: forcedOnly).subtitleTracks.values.first)
    // FFmpeg crops a subpicture to what it shows, so only the timing and the flag are compared.
    #expect(decoded.map(\.startTimestamp) == ffmpeg.map(\.startTimestamp))
    #expect(decoded.map(\.endTimestamp) == ffmpeg.map(\.endTimestamp))
    #expect(decoded.map(\.isForced) == ffmpeg.map(\.isForced))
    #expect(decoded.count == (forcedOnly ? 2 : 4))
}

@Test(arguments: [nil, 1] as [UInt8?], [false, true])
func mkvForcedSubtitlesMatchFFmpegDecoder(flagForced: UInt8?, forcedOnly: Bool) throws {
    let path = try syntheticMKV(flagForced: flagForced, mkvDisplaySets)
    defer { try? FileManager.default.removeItem(atPath: path) }
    let extractor = try MKVSubtitleExtractor(filePath: path)
    try extractor.parseTracks(for: ["S_HDMV/PGS"])

    let decoded = try cues(#require(extractor.tracks.first).subtitles(forcedOnly: forcedOnly))
    let ffmpeg = try cues(#require(FFmpeg(path, forcedOnly: forcedOnly).tracks.first).subtitles)
    #expect(!decoded.isEmpty)
    #expect(decoded == ffmpeg)
}

@Test func commandLineForcedOnlyMatchesFFmpegDecoder() async throws {
    let decoded = try await runOnTextStream(["--forced-only"])
    let ffmpeg = try await runOnTextStream(["--forced-only", "--ffmpeg-decoder"])

    #expect(decoded.srt == ffmpeg.srt)
    #expect(decoded.json.map { $0["forced"] as? Bool } == ffmpeg.json.map { $0["forced"] as? Bool })
}

#endif
