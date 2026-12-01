//
// EmptyTrackTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #224: a track that gave no subtitles, or no cue with text, wrote nothing or an empty SRT and the
// run exited 0, so a script could not tell it from success. Such a track now fails, and the run exits
// non-zero once the other tracks are written. --forced-only on a track with no forced subtitles still
// passes it over without failing.

// MARK: - Helpers

/// The reports made while running `body`, in order. See `DiagnosticsTests`.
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

private var decoders: [[String]] {
    #if FFMPEG
    [[], ["--ffmpeg-decoder"]]
    #else
    [[]]
    #endif
}

/// A new directory holding `files`, by name.
private func makeInputDirectory(_ files: [String: Data]) throws -> URL {
    let directory = URL.temporaryDirectory.appendingPathComponent("EmptyTrackTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for (name, data) in files {
        try data.write(to: directory.appendingPathComponent(name))
    }
    return directory
}

/// The outcome of running the command on `input` with `arguments`: whether it failed, the reports it made,
/// and the names of the files it wrote.
private struct Run {
    var failed = false
    var reports: [String] = []
    var files: [String] = []
}

private func run(_ input: String, _ arguments: [String]) async throws -> Run {
    let output = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: output) }
    var result = Run()
    result.reports = try await reports {
        var runner = try macSubtitleOCR.parse([input, output] + arguments)
        do {
            try await runner.run()
        } catch let error as ExitCode {
            #expect(error == .failure)
            result.failed = true
        }
    }
    result.files = try FileManager.default.contentsOfDirectory(atPath: output).sorted()
    return result
}

private func bigEndian(_ value: Int, bytes: Int = 2) -> [UInt8] {
    (0 ..< bytes).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) }
}

/// A PGS segment presented at `seconds`.
private func segment(_ type: UInt8, at seconds: Int, _ payload: [UInt8] = []) -> [UInt8] {
    Array("PG".utf8) + bigEndian(seconds * 90000, bytes: 4) + [0, 0, 0, 0] + [type]
        + bigEndian(payload.count) + payload
}

/// A .sup showing, from 1 s to 3 s, a 64x32 object filled with one opaque color: a subtitle that OCR
/// reads no text in.
private func blankSup() -> [UInt8] {
    let width = 64
    let height = 32
    let composition = bigEndian(1920) + bigEndian(1080) + [0x10] + bigEndian(0) + [0x80, 0x00, 0x00, 0x01]
        + bigEndian(0) + [0x00, 0x00] + bigEndian(100) + bigEndian(900)
    let window = [0x01, 0x00] + bigEndian(100) + bigEndian(900) + bigEndian(width) + bigEndian(height)
    let palette: [UInt8] = [0x00, 0x00, 0x01, 235, 128, 128, 0xFF]
    var rle: [UInt8] = []
    for _ in 0 ..< height {
        // A run of `width` pixels of color 1, then the end of the line.
        rle += [0x00, 0xC0 | UInt8(width >> 8), UInt8(width & 0xFF), 0x01, 0x00, 0x00]
    }
    let object = bigEndian(0) + [0x00, 0xC0] + bigEndian(rle.count + 4, bytes: 3) + bigEndian(width)
        + bigEndian(height) + rle
    let clear = bigEndian(1920) + bigEndian(1080) + [0x10] + bigEndian(1) + [0x00, 0x00, 0x00, 0x00]
    return segment(0x16, at: 1, composition) + segment(0x17, at: 1, window) + segment(0x14, at: 1, palette)
        + segment(0x15, at: 1, object) + segment(0x80, at: 1)
        + segment(0x16, at: 3, clear) + segment(0x17, at: 3, window) + segment(0x80, at: 3)
}

/// Encodes an MKV element with its size written eight bytes wide.
private func element(_ id: [UInt8], _ children: [UInt8]...) -> [UInt8] {
    let payload = children.flatMap(\.self)
    let size = withUnsafeBytes(of: UInt64(payload.count).bigEndian) { Array($0.dropFirst()) }
    return id + [0x01] + size + payload
}

/// An MKV with a VobSub track of each of `tracks`, by number, with its CodecPrivate, if any, and the
/// subpicture of each of its blocks, which are presented a second apart.
private func vobSubMKV(_ tracks: [(number: UInt8, codecPrivate: String?, blocks: [[UInt8]])]) -> Data {
    let header = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
    let entries = tracks.map { track in
        element([0xAE], element([0xD7], [track.number]), element([0x83], [0x11]),
                element([0x86], Array("S_VOBSUB".utf8)),
                track.codecPrivate.map { element([0x63, 0xA2], Array($0.utf8)) } ?? [])
    }
    let blocks = tracks.flatMap { track in
        track.blocks.enumerated().map { index, spu in
            element([0xA3], [0x80 | track.number], bigEndian(index * 1000), [0x80], spu)
        }
    }
    let cluster = element([0x1F, 0x43, 0xB6, 0x75], element([0xE7], [0x00, 0x00]), blocks.flatMap(\.self))
    return Data(header + element(
        [0x18, 0x53, 0x80, 0x67],
        element([0x16, 0x54, 0xAE, 0x6B], entries.flatMap(\.self)),
        cluster))
}

/// `spu` with every color of its first control sequence made fully transparent, so that nothing of it is seen.
private func transparent(_ spu: [UInt8]) -> [UInt8] {
    var spu = spu
    // The control sequence starts with its delay and the offset of the next one, then its commands.
    var offset = (Int(spu[2]) << 8 | Int(spu[3])) + 4
    let argumentLengths: [UInt8: Int] = [0x00: 0, 0x01: 0, 0x02: 0, 0x03: 2, 0x04: 2, 0x05: 6, 0x06: 4]
    while offset < spu.count, let length = argumentLengths[spu[offset]] {
        if spu[offset] == 0x04 {
            spu[offset + 1] = 0
            spu[offset + 2] = 0
        }
        offset += 1 + length
    }
    return spu
}

private let sintelCodecPrivate = "size: 720x480\n\(sintelPalette)\n"

// MARK: - Inputs with no subtitles

@Test(arguments: decoders)
func supThatIsNotPGSFailsTheRun(decoder: [String]) async throws {
    let directory = try makeInputDirectory(["garbage.sup": Data(repeating: 0xA5, count: 5000)])
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("garbage.sup").path
    let result = try await run(input, decoder)
    #expect(result.failed)
    #expect(result.files.isEmpty)
    #expect(result.reports.last?.hasPrefix("Error: ") == true)
    if decoder.isEmpty {
        #expect(result.reports == ["Error: \(input) is not a PGS subtitle stream: it does not start with the "
                + "\"PG\" magic, exiting..."])
    }
}

/// A truncated .sup used to write a JSON of `[ ]` with -j and no SRT: now neither.
@Test(arguments: decoders)
func supCutShortBeforeItsFirstSubtitleFailsTheRun(decoder: [String]) async throws {
    let sup = try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.sup.path)).prefix(3000)
    let directory = try makeInputDirectory(["cut.sup": sup])
    defer { try? FileManager.default.removeItem(at: directory) }
    let result = try await run(directory.appendingPathComponent("cut.sup").path, decoder + ["--json"])
    #expect(result.failed)
    #expect(result.files.isEmpty)
    #expect(result.reports.suffix(2) == [
        "Error: track 0 failed: it has no subtitles, skipping it...",
        "Error: 1 subtitle track failed, exiting..."
    ])
}

@Test(arguments: decoders)
func emptySubWithItsIdxFailsTheRun(decoder: [String]) async throws {
    let idx = try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.sub.path).deletingPathExtension()
        .appendingPathExtension("idx"))
    let directory = try makeInputDirectory(["empty.sub": Data(), "empty.idx": idx])
    defer { try? FileManager.default.removeItem(at: directory) }
    let result = try await run(directory.appendingPathComponent("empty.sub").path, decoder)
    #expect(result.failed)
    #expect(result.files.isEmpty)
    #expect(result.reports.last?.hasPrefix("Error: ") == true)
}

// MARK: - Subtitles with no text

/// A 0-byte SRT used to be written for a track whose every subtitle OCR read no text in.
@Test(arguments: decoders)
func trackWithNoTextRecognizedFailsTheRun(decoder: [String]) async throws {
    let directory = try makeInputDirectory(["blank.sup": Data(blankSup())])
    defer { try? FileManager.default.removeItem(at: directory) }
    let result = try await run(directory.appendingPathComponent("blank.sup").path, decoder + ["--json"])
    #expect(result.failed)
    #expect(result.files.isEmpty)
    #expect(result.reports.suffix(2) == [
        "Error: track 0 failed: no text was recognized in any of its subtitles, skipping it...",
        "Error: 1 subtitle track failed, exiting..."
    ])
}

/// A track whose every subtitle could not be decoded holds only placeholders, with no image, which used
/// to be written as an empty SRT.
@Test(arguments: decoders)
func trackOfOnlyPlaceholdersFailsTheRun(decoder: [String]) async throws {
    // Stream 0's one entry points at packets of stream 1, so the subpicture cannot be read for it.
    let idx = "\(sintelPalette)\nid: en, index: 0\ntimestamp: 00:00:01:000, filepos: 000000000\n"
    let directory = try makeInputDirectory([
        "bad.sub": Data(sintelSubpicturePacks(substream: 0x21)),
        "bad.idx": Data(idx.utf8)
    ])
    defer { try? FileManager.default.removeItem(at: directory) }
    if decoder.isEmpty {
        let vobSub = try VobSub(directory.appendingPathComponent("bad.sub"), directory.appendingPathComponent("bad.idx"))
        #expect(vobSub.subtitles.count == 1)
        #expect(vobSub.subtitles.first?.imageData == nil)
    }
    let result = try await run(directory.appendingPathComponent("bad.sub").path, decoder + ["--json"])
    #expect(result.failed)
    #expect(result.files.isEmpty)
    #expect(result.reports.last?.hasPrefix("Error: ") == true)
}

@Test func filesOfATrackWithNoCueAreNotWritten() throws {
    let directory = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let handler = try macSubtitleOCRFileHandler(outputDirectory: directory)
    let blank = Subtitle(index: 1, text: " \n", startTimestamp: 0, endTimestamp: 1)
    let untimed = Subtitle(index: 2, text: "Hello", startTimestamp: nil, endTimestamp: nil)
    let json = SubtitleJSONResult(index: 1, lines: [], text: "")
    let result = macSubtitleOCRResult(trackNumber: 0, srt: [blank, untimed], json: [json])
    #expect {
        try handler.saveFiles(for: result, json: true)
    } throws: { error in
        if case .noRecognizedText = error as? macSubtitleOCRError {
            true
        } else {
            false
        }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty)

    let spoken = Subtitle(index: 3, text: "Hello", startTimestamp: 2, endTimestamp: 3)
    try handler.saveFiles(for: macSubtitleOCRResult(trackNumber: 0, srt: [blank, spoken], json: [json]), json: true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).sorted() == ["track_0.json", "track_0.srt"])
}

@Test func srtWithNoCueIsEmpty() {
    #expect(SRT(subtitles: []).isEmpty)
    #expect(SRT(subtitles: [Subtitle(index: 1, text: "", startTimestamp: 0, endTimestamp: 1)]).isEmpty)
    #expect(!SRT(subtitles: [Subtitle(index: 1, text: "Hi", startTimestamp: 0, endTimestamp: 1)]).isEmpty)
}

// MARK: - Matroska

/// The other track is written, and the run still fails.
@Test(arguments: decoders)
func mkvTrackWithNoTextFailsAfterTheOtherTrackIsWritten(decoder: [String]) async throws {
    let spu = try sintelSubpicture()
    let directory = try makeInputDirectory(["two.mks": vobSubMKV([
        (1, sintelCodecPrivate, [spu]),
        (2, sintelCodecPrivate, [transparent(spu)])
    ])])
    defer { try? FileManager.default.removeItem(at: directory) }
    let result = try await run(directory.appendingPathComponent("two.mks").path, decoder)
    #expect(result.failed)
    #expect(result.files == ["track_1.srt"])
    // FFmpeg's decoder gives no subtitle for a subpicture with nothing to see, where the internal one
    // gives one with no text in it.
    let reason = decoder.isEmpty ? "no text was recognized in any of its subtitles" : "it has no subtitles"
    #expect(result.reports.suffix(2) == [
        "Error: track 2 failed: \(reason), skipping it...",
        "Error: 1 subtitle track failed, exiting..."
    ])
}

/// A track with no blocks is passed over, as a stream of an idx with no entries is, unless --track
/// chooses it: then it fails as having no subtitles rather than as a track the input does not have.
@Test(arguments: decoders)
func mkvTrackWithNoBlocksFailsOnlyWhenChosen(decoder: [String]) async throws {
    let spu = try sintelSubpicture()
    let directory = try makeInputDirectory(["blockless.mks": vobSubMKV([
        (1, sintelCodecPrivate, [spu]),
        (2, sintelCodecPrivate, [])
    ])])
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("blockless.mks").path

    let all = try await run(input, decoder)
    #expect(!all.failed)
    #expect(all.files == ["track_1.srt"])

    let chosen = try await run(input, decoder + ["--track", "2"])
    #expect(chosen.failed)
    #expect(chosen.files.isEmpty)
    #expect(chosen.reports.suffix(2) == [
        "Error: track 2 failed: it has no subtitles, skipping it...",
        "Error: 1 subtitle track failed, exiting..."
    ])
}

@Test func mkvTrackWithNoBlocksIsKept() throws {
    let spu = try sintelSubpicture()
    let directory = try makeInputDirectory(["blockless.mks": vobSubMKV([
        (1, sintelCodecPrivate, [spu]),
        (2, sintelCodecPrivate, [])
    ])])
    defer { try? FileManager.default.removeItem(at: directory) }
    let parser = try MKVSubtitleExtractor(filePath: directory.appendingPathComponent("blockless.mks").path)
    try parser.parseTracks(for: ["S_VOBSUB"])
    #expect(parser.tracks.map(\.trackNumber) == [1, 2])
    #expect(parser.tracks.map(\.hasNoBlocks) == [false, true])
    #expect(try parser.tracks[1].subtitles().isEmpty)
}

/// FFmpeg decodes such a track with its default palette, and so does the internal decoder now: no
/// timestamps were indexed for it before, so it gave no subtitles.
@Test(arguments: decoders)
func vobSubTrackWithNoCodecPrivateIsDecoded(decoder: [String]) async throws {
    let spu = try sintelSubpicture()
    let directory = try makeInputDirectory(["nopriv.mks": vobSubMKV([(1, nil, [spu, spu])])])
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("nopriv.mks").path

    if decoder.isEmpty {
        let parser = try MKVSubtitleExtractor(filePath: input)
        try parser.parseTracks(for: ["S_VOBSUB"])
        let track = try #require(parser.tracks.first)
        #expect(track.idxData?.contains("id: eng, index: 0") == true)
        let subtitles = try track.subtitles()
        #expect(subtitles.map(\.startTimestamp) == [0, 1])
        #expect(subtitles.allSatisfy { $0.imageData != nil })
    }

    let result = try await run(input, decoder)
    #expect(!result.failed)
    #expect(result.files == ["track_1.srt"])
}

// MARK: - Selecting tracks

@Test func tracksWithNoDataArePassedOverUnlessChosen() throws {
    #expect(try macSubtitleOCR.selectTracks(nil, outputName: nil, from: [1, 2, 3], empty: [2]) == [1, 3])
    #expect(try macSubtitleOCR.selectTracks([2], outputName: nil, from: [1, 2, 3], empty: [2]) == [2])
    // With every track empty, they are all processed, to fail, rather than the run succeeding with none.
    #expect(try macSubtitleOCR.selectTracks(nil, outputName: nil, from: [1, 2], empty: [1, 2]) == [1, 2])
    // Only the track with data is written, so its files can be named.
    #expect(try macSubtitleOCR.selectTracks(nil, outputName: "movie", from: [1, 2], empty: [2]) == [1])
}
