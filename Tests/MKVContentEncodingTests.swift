//
// MKVContentEncodingTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Compression
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #218: mkvmerge zlib-compresses PGS tracks by default, and the internal decoder ignored the track's
// ContentEncodings, so it handed compressed blocks to the PGS decoder and wrote empty output.

private let codecs = ["S_HDMV/PGS", "S_VOBSUB"]

private func parsedTracks(atPath path: String) throws -> [MKVTrack] {
    let parser = try MKVSubtitleExtractor(filePath: path)
    try parser.parseTracks(for: codecs)
    return parser.tracks
}

private func resource(_ name: String) throws -> String {
    try #require(Bundle.module.url(forResource: name, withExtension: nil)).path
}

/// What a decoded subtitle shows and when, to compare decoders and files by.
private struct SubtitleSnapshot: Equatable {
    var start: TimeInterval?
    var end: TimeInterval?
    var x: Int?
    var y: Int?
    var width: Int?
    var height: Int?
    var image: DecodedSubtitleImage?

    init(_ subtitle: Subtitle) {
        start = subtitle.startTimestamp
        end = subtitle.endTimestamp
        x = subtitle.imageXOffset
        y = subtitle.imageYOffset
        width = subtitle.imageWidth
        height = subtitle.imageHeight
        image = subtitle.decodedImage()
    }
}

// MARK: - Fixtures

/// `sintel-zlib.mks` is `sintel.mks` remuxed by mkvmerge, which compresses both tracks with zlib by default.
@Test func zlibCompressedMKVMatchesUncompressed() throws {
    let compressed = try parsedTracks(atPath: resource("sintel-zlib.mks"))
    let uncompressed = try parsedTracks(atPath: TestFilePaths.mkv.path)

    #expect(compressed.map(\.codecID) == ["S_HDMV/PGS", "S_VOBSUB"])
    #expect(compressed.map(\.codecID) == uncompressed.map(\.codecID))
    #expect(compressed.allSatisfy { $0.failure == nil })
    for (track, reference) in zip(compressed, uncompressed) {
        // The streams handed to the decoders are the same, byte for byte.
        #expect(track.trackData == reference.trackData, "Track \(track.trackNumber)")
        // mkvmerge gives the language as LanguageBCP47 "en" where the original has Language "eng".
        #expect(track.idxData?.replacingOccurrences(of: "id: en,", with: "id: eng,") == reference.idxData,
                "Track \(track.trackNumber)")
        let subtitles = try track.subtitles().map(SubtitleSnapshot.init)
        #expect(subtitles.count == 26, "Track \(track.trackNumber)")
        let expected = try reference.subtitles().map(SubtitleSnapshot.init)
        #expect(subtitles == expected, "Track \(track.trackNumber)")
    }
}

/// `sintel-header-removal.mks` holds the first blocks of each track of `sintel.mks`, with the bytes all of a
/// track's blocks start with stripped and given as its ContentCompSettings. See `Tests/Resources/README.md`.
@Test func headerStrippedMKVMatchesUncompressed() throws {
    let stripped = try parsedTracks(atPath: resource("sintel-header-removal.mks"))
    let uncompressed = try parsedTracks(atPath: TestFilePaths.mkv.path)

    #expect(stripped.map(\.codecID) == ["S_HDMV/PGS", "S_VOBSUB"])
    #expect(stripped.allSatisfy { $0.failure == nil })
    for (track, reference) in zip(stripped, uncompressed) {
        let subtitles = try track.subtitles().map(SubtitleSnapshot.init)
        #expect(subtitles.count == 2, "Track \(track.trackNumber)")
        #expect(reference.trackData.starts(with: track.trackData), "Track \(track.trackNumber)")
        // The file stops before the clear that ends the second PGS subtitle.
        let expected = try reference.subtitles().prefix(subtitles.count).map(SubtitleSnapshot.init)
        #expect(subtitles.dropLast() == expected.dropLast(), "Track \(track.trackNumber)")
        var last = try #require(subtitles.last)
        last.end = expected.last?.end
        #expect(last == expected.last, "Track \(track.trackNumber)")
    }
}

#if FFMPEG
/// The two decoders hand over their images in different forms and crops, so they are compared by when each
/// subtitle shows; `decoderComparison` compares what OCR reads from `sintel-zlib.mks`.
@Test(arguments: ["sintel-zlib.mks", "sintel-header-removal.mks"])
func compressedMKVMatchesFFmpegDecoder(name: String) throws {
    let path = try resource(name)
    let tracks = try parsedTracks(atPath: path)
    let ffmpeg = try FFmpeg(path).subtitleTracks
    let ffmpegUncompressed = try FFmpeg(TestFilePaths.mkv.path).subtitleTracks
    #expect(tracks.count == 2)
    // FFmpeg numbers streams from zero, in the order of the TrackEntries.
    for (streamIndex, track) in tracks.enumerated() {
        let internalSubtitles = try track.subtitles()
        let ffmpegSubtitles = try #require(ffmpeg[streamIndex])
        #expect(!internalSubtitles.isEmpty)
        #expect(internalSubtitles.count == ffmpegSubtitles.count, "Track \(track.trackNumber)")
        for (own, other) in zip(internalSubtitles, ffmpegSubtitles) {
            let start = try abs(#require(own.startTimestamp) - #require(other.startTimestamp))
            #expect(start < 0.001, "Track \(track.trackNumber) subtitle \(own.index)")
        }
        // FFmpeg reads the compressed file as it reads the uncompressed one.
        let reference = try #require(ffmpegUncompressed[streamIndex]).prefix(ffmpegSubtitles.count)
        #expect(ffmpegSubtitles.map(\.startTimestamp) == reference.map(\.startTimestamp))
        #expect(ffmpegSubtitles.map { $0.decodedImage() } == reference.map { $0.decodedImage() })
    }
}
#endif

// MARK: - zlib

/// `bytes` as a zlib stream: the header, the raw DEFLATE data the Compression framework writes, and the
/// Adler-32 checksum.
private func zlibCompressed(_ bytes: [UInt8]) throws -> Data {
    var deflated = [UInt8](repeating: 0, count: bytes.count + 1024)
    let count = compression_encode_buffer(&deflated, deflated.count, bytes, bytes.count, nil, COMPRESSION_ZLIB)
    try #require(count > 0)
    let checksum = bytes.withUnsafeBytes(Zlib.adler32)
    return Data([0x78, 0x9C] + deflated.prefix(count) + withUnsafeBytes(of: checksum.bigEndian) { Array($0) })
}

/// Bytes that compress well but not trivially, and inflate to more than one output buffer.
private let sampleBytes: [UInt8] = (0 ..< 300000).map { UInt8(truncatingIfNeeded: $0 * 7 / 1000 + $0 % 3) }

@Test func adler32MatchesKnownValues() {
    #expect(Array("Wikipedia".utf8).withUnsafeBytes(Zlib.adler32) == 0x11E6_0398)
    #expect([UInt8]().withUnsafeBytes(Zlib.adler32) == 1)
    // Long enough to need the sums reduced along the way.
    #expect([UInt8](repeating: 0xFF, count: 100000).withUnsafeBytes(Zlib.adler32) == 0x149A_302C)
}

@Test func zlibInflatesWhatItWasGiven() throws {
    let compressed = try zlibCompressed(sampleBytes)
    #expect(compressed.count < sampleBytes.count / 10)
    #expect(try Zlib.inflate(compressed, maximumSize: 1 << 20) == Data(sampleBytes))
    // A stream written by zlib itself: zlib.compress(b"hello hello hello") in Python.
    let python: [UInt8] = [
        0x78, 0x9C, 0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x57, 0xC8, 0x40, 0x90, 0x00, 0x3A, 0x2E, 0x06, 0x7D
    ]
    #expect(try Zlib.inflate(Data(python), maximumSize: 100) == Data("hello hello hello".utf8))
}

@Test func zlibInflatesASlice() throws {
    let compressed = try zlibCompressed(sampleBytes)
    let slice = (Data([0, 1, 2]) + compressed + Data([3]))
    #expect(try Zlib.inflate(slice[3 ..< slice.count - 1], maximumSize: 1 << 20) == Data(sampleBytes))
}

@Test func zlibRejectsCorruptData() throws {
    let compressed = try zlibCompressed(sampleBytes)
    func rejects(_ data: Data, maximumSize: Int = 1 << 20) -> Bool {
        do {
            _ = try Zlib.inflate(data, maximumSize: maximumSize)
            return false
        } catch .contentDecodingFailed {
            return true
        } catch {
            return false
        }
    }

    #expect(rejects(Data()))
    #expect(rejects(Data([0x78, 0x9C, 0x03, 0x00])))
    // Not a zlib header: a wrong method, a header that fails its check, and one asking for a dictionary.
    #expect(rejects(Data([0x77, 0x9C]) + compressed.dropFirst(2)))
    #expect(rejects(Data([0x78, 0x9D]) + compressed.dropFirst(2)))
    #expect(rejects(Data([0x78, 0xBB]) + compressed.dropFirst(2)))
    // A checksum that does not match.
    var checksum = compressed
    checksum[checksum.count - 1] ^= 0x01
    #expect(rejects(checksum))
    // DEFLATE data cut short, with the checksum still after it.
    #expect(rejects(compressed.prefix(compressed.count / 2) + compressed.suffix(4)))
    // Garbage in place of the DEFLATE data.
    var garbage = compressed
    for index in 2 ..< min(garbage.count - 4, 64) {
        garbage[index] = 0xFF
    }
    #expect(rejects(garbage))
    // More than the limit.
    #expect(rejects(compressed, maximumSize: sampleBytes.count - 1))
}

// MARK: - Encodings

@Test func encodingsAreUndoneFromTheHighestOrder() throws {
    let frame: [UInt8] = Array("header and payload".utf8)
    let stripped = Array(frame.dropFirst(7))
    // Header stripping applied first, at order 0, then zlib at order 1.
    let encoded = try zlibCompressed(stripped)
    let encodings = [
        MKVContentEncoding(order: 0, compressionAlgorithm: 3, compressionSettings: Data(frame.prefix(7))),
        MKVContentEncoding(order: 1, compressionAlgorithm: 0)
    ]
    #expect(try MKVContentDecoder(encodings).decodeFrame(encoded) == Data(frame))
    #expect(try MKVContentDecoder(encodings.reversed()).decodeFrame(encoded) == Data(frame))
}

@Test func encodingScopeSelectsFramesOrCodecPrivate() throws {
    let header = MKVContentEncoding(scope: 2, compressionAlgorithm: 3, compressionSettings: Data([1, 2]))
    let decoder = try MKVContentDecoder([header])
    #expect(!decoder.decodesFrames)
    #expect(decoder.decodesPrivateData)
    #expect(try decoder.decodePrivateData(Data([3])) == Data([1, 2, 3]))
    #expect(try MKVContentDecoder([MKVContentEncoding()]).decodesPrivateData == false)
}

@Test(arguments: [
    (MKVContentEncoding(compressionAlgorithm: 1), "bzlib"),
    (MKVContentEncoding(compressionAlgorithm: 2), "lzo1x"),
    (MKVContentEncoding(compressionAlgorithm: 9), "unknown"),
    (MKVContentEncoding(type: 1), "encrypted"),
    (MKVContentEncoding(isEncrypted: true), "encrypted")
])
func unsupportedEncodingsAreRejected(encoding: MKVContentEncoding, name: String) {
    do {
        _ = try MKVContentDecoder([MKVContentEncoding(), encoding])
        Issue.record("\(name) was accepted")
    } catch let .unsupportedContentEncoding(message) {
        #expect(message.contains(name))
    } catch {
        Issue.record("\(name) failed with \(error)")
    }
}

// MARK: - Synthetic files

/// Encodes an element with its size written eight bytes wide.
private func element(_ id: [UInt8], _ children: [UInt8]...) -> [UInt8] {
    let payload = children.flatMap(\.self)
    return id + withUnsafeBytes(of: (1 << 56 | UInt64(payload.count)).bigEndian) { Array($0) } + payload
}

private func bigEndian(_ value: Int, bytes: Int = 2) -> [UInt8] {
    (0 ..< bytes).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) }
}

/// A PGS segment as Matroska stores it: its type, payload length and payload, with no header.
private func pgsSegment(_ type: UInt8, _ payload: [UInt8] = []) -> [UInt8] {
    [type] + bigEndian(payload.count) + payload
}

/// A PGS display set showing a 2x1 white caption, or clearing the screen if `clear`.
private func pgsDisplaySet(clear: Bool = false) -> [UInt8] {
    let composition = bigEndian(1920) + bigEndian(1080) + [0x10] + bigEndian(0) + [0x80, 0x00, 0x00]
        + (clear ? [0] : [1] + bigEndian(0) + [0x00, 0x00] + bigEndian(100) + bigEndian(50))
    let window = pgsSegment(0x17, [0x01, 0x00] + bigEndian(0) + bigEndian(0) + bigEndian(1920) + bigEndian(1080))
    guard !clear else { return pgsSegment(0x16, composition) + window + pgsSegment(0x80) }
    let palette = pgsSegment(0x14, [0x00, 0x00, 0x01, 235, 128, 128, 0xFF])
    let rle: [UInt8] = [1, 1, 0, 0]
    let object = pgsSegment(0x15, bigEndian(0) + [0x00, 0xC0] + bigEndian(rle.count + 4, bytes: 3)
        + bigEndian(2) + bigEndian(1) + rle)
    return pgsSegment(0x16, composition) + window + palette + object + pgsSegment(0x80)
}

/// A ContentEncodings element of one ContentEncoding compressing with `algorithm`, or encrypting if
/// `algorithm` is `nil`.
private func contentEncodings(algorithm: UInt8?, settings: [UInt8] = [], scope: UInt8 = 1) -> [UInt8] {
    let encoding = if let algorithm {
        element([0x50, 0x32], [scope]) + element([0x50, 0x34], element([0x42, 0x54], [algorithm]),
                                                 element([0x42, 0x55], settings))
    } else {
        element([0x50, 0x33], [1]) + element([0x50, 0x35])
    }
    return element([0x6D, 0x80], element([0x62, 0x40], encoding))
}

/// An MKV with one PGS track, numbered 1, whose TrackEntry ends with `encodings`, and a SimpleBlock of each of
/// `frames`, one second apart.
private func syntheticMKV(encodings: [UInt8], frames: [[UInt8]]) throws -> String {
    let header = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
    let info = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], [0x0F, 0x42, 0x40]))
    let entry = element([0xD7], [1]) + element([0x83], [0x11]) + element([0x86], Array("S_HDMV/PGS".utf8))
        + encodings
    let tracks = element([0x16, 0x54, 0xAE, 0x6B], element([0xAE], entry))
    var clusters: [UInt8] = []
    for (index, frame) in frames.enumerated() {
        clusters += element([0x1F, 0x43, 0xB6, 0x75], element([0xE7], bigEndian(1000 * (index + 1))),
                            element([0xA3], [0x81, 0x00, 0x00, 0x80], frame))
    }
    let segment = element([0x18, 0x53, 0x80, 0x67], info + tracks + clusters)
    let url = URL.temporaryDirectory.appendingPathComponent("macSubtitleOCRTests-\(UUID().uuidString).mks")
    try Data(header + segment).write(to: url)
    return url.path
}

/// The display sets of a caption shown at 1 s, cleared at 2 s, shown again at 3 s and cleared at 4 s.
private let displaySets = [pgsDisplaySet(), pgsDisplaySet(clear: true), pgsDisplaySet(), pgsDisplaySet(clear: true)]

/// The track of the synthetic file, parsed, with what was reported while parsing it.
private func parsedSyntheticTrack(encodings: [UInt8], frames: [[UInt8]]) throws -> (MKVTrack, [String]) {
    let path = try syntheticMKV(encodings: encodings, frames: frames)
    defer { try? FileManager.default.removeItem(atPath: path) }
    let reports = ReportCollector()
    let tracks = try Diagnostics.$sink.withValue({ reports.append($0) }) { try parsedTracks(atPath: path) }
    return try (#require(tracks.first), reports.messages)
}

private final class ReportCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var messages: [String] {
        lock.withLock { stored }
    }

    func append(_ message: String) {
        lock.withLock { stored.append(message) }
    }
}

@Test func syntheticZlibTrackDecodes() throws {
    let frames = try displaySets.map { try [UInt8](zlibCompressed($0)) }
    let (track, reports) = try parsedSyntheticTrack(encodings: contentEncodings(algorithm: 0), frames: frames)
    let (plain, _) = try parsedSyntheticTrack(encodings: [], frames: displaySets)
    #expect(reports.isEmpty)
    #expect(track.trackData == plain.trackData)
    #expect(try track.subtitles().map(\.startTimestamp) == [1, 3])
}

@Test func syntheticHeaderStrippedTrackDecodes() throws {
    // Every display set starts with its presentation composition segment.
    let frames = displaySets.map { Array($0.dropFirst()) }
    let settings: [UInt8] = [0x16]
    #expect(displaySets.allSatisfy { $0.first == 0x16 })
    let (track, _) = try parsedSyntheticTrack(encodings: contentEncodings(algorithm: 3, settings: settings),
                                              frames: frames)
    let (plain, _) = try parsedSyntheticTrack(encodings: [], frames: displaySets)
    #expect(track.trackData == plain.trackData)
}

@Test func corruptZlibBlockIsSkippedAndReported() throws {
    var frames = try displaySets.map { try [UInt8](zlibCompressed($0)) }
    // The second caption's display set no longer matches its checksum.
    frames[2][frames[2].count - 1] ^= 0xFF
    let (track, reports) = try parsedSyntheticTrack(encodings: contentEncodings(algorithm: 0), frames: frames)
    #expect(track.failure == nil)
    #expect(try track.subtitles().map(\.startTimestamp) == [1])
    #expect(reports.count == 1)
    #expect(reports.first?.contains("skipped 1 block of track 1") == true)
    #expect(reports.first?.contains("Adler-32") == true)
}

@Test func trackOfOnlyCorruptBlocksFails() throws {
    // The blocks were never compressed, so none starts with a zlib header.
    let (track, _) = try parsedSyntheticTrack(encodings: contentEncodings(algorithm: 0), frames: displaySets)
    guard case .contentDecodingFailed = track.failure else {
        Issue.record("Track failure: \(String(describing: track.failure))")
        return
    }
    #expect(throws: macSubtitleOCRError.self) { try track.subtitles() }
}

@Test(arguments: [1, 2, nil] as [UInt8?])
func unsupportedTrackEncodingFailsTheTrack(algorithm: UInt8?) throws {
    let (track, _) = try parsedSyntheticTrack(encodings: contentEncodings(algorithm: algorithm),
                                              frames: displaySets)
    guard case let .unsupportedContentEncoding(message) = track.failure else {
        Issue.record("Track failure: \(String(describing: track.failure))")
        return
    }
    #expect(message.contains(algorithm == nil ? "encrypted" : algorithm == 1 ? "bzlib" : "lzo1x"))
    #expect(track.trackData.isEmpty)
    #expect(throws: macSubtitleOCRError.self) { try track.subtitles() }
}

/// A track that cannot be decoded fails the run, rather than writing an empty SRT and exiting 0.
@Test func unsupportedTrackEncodingFailsTheRun() async throws {
    let path = try syntheticMKV(encodings: contentEncodings(algorithm: 1), frames: displaySets)
    defer { try? FileManager.default.removeItem(atPath: path) }
    let directory = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }

    let reports = ReportCollector()
    var runner = try macSubtitleOCR.parse([path, directory])
    await Diagnostics.$sink.withValue({ reports.append($0) }) {
        await #expect(throws: (any Error).self) { try await runner.run() }
    }
    #expect(reports.messages.contains { $0.contains("track 1 failed") && $0.contains("bzlib") })
}
