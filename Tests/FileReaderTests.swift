//
// FileReaderTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/28/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import CryptoKit
import Foundation
@testable import macSubtitleOCR
import Testing

// An MKV file is read with pread through a cursor whose every read is checked against the size of the file
// when it was opened. A file that cannot be opened, or fails or ends early while read, is an error, not a crash
// or a hang.

/// Writes `bytes` to a temporary file and runs `body` with it open.
private func withFileReader<T>(_ bytes: [UInt8], _ body: (FileReader) throws -> T) throws -> T {
    let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).bin")
    try Data(bytes).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(FileReader(path: url.path))
}

/// Whether `body` throws a `fileReadError`.
private func throwsFileReadError(_ body: () throws -> Void) -> Bool {
    do {
        try body()
    } catch macSubtitleOCRError.fileReadError {
        return true
    } catch {
        return false
    }
    return false
}

// MARK: - Cursor

@Test
func fileReaderReadsStopAtTheEndOfTheFile() throws {
    try withFileReader([0x01, 0x02, 0x03]) { file in
        #expect(file.count == 3)
        #expect(file.readByte() == 0x01)
        #expect(file.remaining == 2)
        // A read past the end returns only the bytes left and moves to the end.
        #expect(Array(file.readBytes(ofLength: 5)) == [0x02, 0x03])
        #expect(file.offsetInFile == 3)
        #expect(file.readByte() == nil)
        #expect(file.readBytes(ofLength: 1).isEmpty)
        #expect(file.readData(ofLength: 1).isEmpty)
        #expect(file.offsetInFile == 3)
    }
}

@Test
func fileReaderReadsNothingPastTheEnd() throws {
    try withFileReader([0x01, 0x02, 0x03]) { file in
        // The cursor may be moved past the end, as a size that runs past a truncated file moves it.
        file.seek(toFileOffset: .max)
        #expect(file.remaining == 0)
        #expect(file.readByte() == nil)
        #expect(file.readBytes(ofLength: .max).isEmpty)
        #expect(file.offsetInFile == .max)

        file.seek(toFileOffset: 1)
        #expect(file.readBytes(ofLength: 0).isEmpty)
        #expect(file.readBytes(ofLength: -1).isEmpty)
        #expect(file.offsetInFile == 1)
        #expect(file.readData(ofLength: .max) == Data([0x02, 0x03]))
    }
}

@Test
func fileReaderSearchStaysWithinItsRange() throws {
    let pattern: [UInt8] = [0x1F, 0x43, 0xB6, 0x75]
    try withFileReader([0x00] + pattern + [0x00] + pattern) { file in
        #expect(file.firstOffset(of: pattern, from: 0, before: 11) == 1)
        #expect(file.firstOffset(of: pattern, from: 1, before: 11) == 1)
        #expect(file.firstOffset(of: pattern, from: 2, before: 11) == 6)
        // A match must end by the end of the range, which is cut at the end of the file.
        #expect(file.firstOffset(of: pattern, from: 2, before: 10) == 6)
        #expect(file.firstOffset(of: pattern, from: 2, before: 9) == nil)
        #expect(file.firstOffset(of: pattern, from: 2, before: .max) == 6)
        #expect(file.firstOffset(of: pattern, from: 7, before: .max) == nil)
        #expect(file.firstOffset(of: pattern, from: .max, before: .max) == nil)
        #expect(file.firstOffset(of: pattern, from: 5, before: 2) == nil)
        // Searching does not move the cursor.
        #expect(file.offsetInFile == 0)
    }
}

@Test
func emptyFileReadsAsEmpty() throws {
    try withFileReader([]) { file in
        #expect(file.count == 0)
        #expect(file.readByte() == nil)
        #expect(file.readBytes(ofLength: 4).isEmpty)
        #expect(file.firstOffset(of: [0x1F], from: 0, before: .max) == nil)
    }
}

// MARK: - Files that cannot be read

@Test(.timeLimit(.minutes(1)))
func emptyMKVIsRejected() throws {
    let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).mkv")
    try Data().write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }

    let parser = try MKVSubtitleExtractor(filePath: url.path)
    #expect(throws: macSubtitleOCRError.self) { try parser.parseTracks(for: ["S_HDMV/PGS", "S_VOBSUB"]) }
}

@Test(.timeLimit(.minutes(1)))
func directoryIsNotReadAsMKV() throws {
    let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).mkv")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: url) }

    #expect(throwsFileReadError { _ = try MKVSubtitleExtractor(filePath: url.path) })
}

@Test(.timeLimit(.minutes(1)))
func fifoIsRejectedWithoutWaitingForAWriter() throws {
    // Opened for reading with a FileHandle, a FIFO with no writer blocks forever.
    let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).mkv")
    try #require(mkfifo(url.path, 0o600) == 0)
    defer { try? FileManager.default.removeItem(at: url) }

    #expect(throwsFileReadError { _ = try MKVSubtitleExtractor(filePath: url.path) })
}

@Test(.timeLimit(.minutes(1)))
func unreadableFileIsRejected() throws {
    let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).mkv")
    try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.mkv.path)).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
    // The superuser may read it anyway.
    try #require(!FileManager.default.isReadableFile(atPath: url.path))

    #expect(throwsFileReadError { _ = try MKVSubtitleExtractor(filePath: url.path) })
}

@Test(.timeLimit(.minutes(1)))
func mkvIsReadAfterItsFileIsRemoved() throws {
    let codecs = ["S_HDMV/PGS", "S_VOBSUB"]
    let expected = try MKVSubtitleExtractor(filePath: TestFilePaths.mkv.path)
    try expected.parseTracks(for: codecs)

    let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).mkv")
    try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.mkv.path)).write(to: url)
    let parser = try MKVSubtitleExtractor(filePath: url.path)
    // The open file keeps its data for as long as the parser needs it.
    try FileManager.default.removeItem(at: url)

    try parser.parseTracks(for: codecs)
    #expect(!parser.tracks.isEmpty)
    #expect(parser.tracks.map(\.trackNumber) == expected.tracks.map(\.trackNumber))
    #expect(parser.tracks.map(\.trackData) == expected.tracks.map(\.trackData))
}

// MARK: - Buffered reads

/// Checks that reads and searches at random offsets and lengths, many of them at or across the edges of the
/// read buffer and of each part of a search, return exactly the bytes of the file at `url`.
private func checkReadsMatch(_ url: URL, seed: UInt64) throws {
    let expected = try [UInt8](Data(contentsOf: url))
    let file = try FileReader(path: url.path)
    #expect(file.count == UInt64(expected.count))
    var rng = FuzzRandom(seed: seed)
    let edges = [FileReader.bufferCapacity, FileReader.searchChunkLength]

    // An offset near an edge, or anywhere in the file or just past it.
    func offset() -> Int {
        guard rng.below(3) != 0 else { return rng.below(expected.count + 16) }
        let edge = edges[rng.below(edges.count)]
        let multiple = rng.below(expected.count / edge + 2) * edge
        return max(multiple + rng.within(-3 ..< 4), 0)
    }

    // A length near the buffer's, or one that runs past it.
    func length() -> Int {
        [
            0,
            1,
            rng.below(16),
            FileReader.bufferCapacity - 1,
            FileReader.bufferCapacity,
            FileReader.bufferCapacity + 1,
            rng.below(4 * FileReader.bufferCapacity),
            FileReader.searchChunkLength + rng.below(3)
        ][rng.below(8)]
    }

    for _ in 0 ..< 2000 {
        let start = offset()
        file.seek(toFileOffset: UInt64(start))
        let wanted = length()
        let end = min(start + wanted, expected.count)
        let bytes = start < expected.count ? Array(expected[start ..< end]) : []
        switch rng.below(4) {
        case 0:
            let byte = start < expected.count ? expected[start] : nil
            #expect(file.readByte() == byte, "readByte at \(start)")
            #expect(file.offsetInFile == UInt64(start + (byte == nil ? 0 : 1)))
        case 1:
            #expect(Array(file.readBytes(ofLength: wanted)) == bytes, "readBytes(\(wanted)) at \(start)")
            #expect(file.offsetInFile == UInt64(start + bytes.count))
        case 2:
            #expect(file.readData(ofLength: wanted) == Data(bytes), "readData(\(wanted)) at \(start)")
            #expect(file.offsetInFile == UInt64(start + bytes.count))
        default:
            // Search for bytes of the file, so there is a match, from somewhat before them.
            let found = Array(expected[min(start, expected.count - 4)...].prefix(rng.within(1 ..< 5)))
            let from = min(max(start - rng.below(2 * FileReader.searchChunkLength), 0), expected.count)
            let until = rng.below(2) == 0 ? UInt64.max : UInt64(start + found.count)
            let model = expected[from ..< min(Int(clamping: until), expected.count)].firstRange(of: found)?.lowerBound
            #expect(file.firstOffset(of: found, from: UInt64(from), before: until) == model.map(UInt64.init),
                    "firstOffset of \(found) from \(from) before \(until)")
            #expect(file.offsetInFile == UInt64(start))
        }
    }
    #expect(file.readError == nil)
}

@Test
func fileReaderReadsMatchTheFile() throws {
    for seed in fuzzSeeds(4) {
        // Not a whole number of buffers or of parts of a search.
        var rng = FuzzRandom(seed: seed)
        let bytes = (0 ..< 3 * FileReader.searchChunkLength + 777).map { _ in rng.byte() }
        let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).bin")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try checkReadsMatch(url, seed: seed)
    }
    try checkReadsMatch(URL(fileURLWithPath: TestFilePaths.mkv.path), seed: 0)
}

@Test
func fileReaderFindsAMatchAcrossTheEdgeOfAPartOfTheSearch() throws {
    let pattern: [UInt8] = [0x1F, 0x43, 0xB6, 0x75]
    for split in 1 ..< pattern.count {
        var bytes = [UInt8](repeating: 0, count: 2 * FileReader.searchChunkLength)
        let start = FileReader.searchChunkLength - split
        bytes.replaceSubrange(start ..< start + pattern.count, with: pattern)
        try withFileReader(bytes) { file in
            #expect(file.firstOffset(of: pattern, from: 0, before: .max) == UInt64(start))
            #expect(file.firstOffset(of: pattern, from: 0, before: UInt64(start + pattern.count - 1)) == nil)
        }
    }
}

@Test
func sintelTracksAreReadAsTheyWereFromAMapping() throws {
    // Digests of the tracks as read from a memory mapping, before the file was read with pread.
    let parser = try MKVSubtitleExtractor(filePath: TestFilePaths.mkv.path)
    try parser.parseTracks(for: ["S_HDMV/PGS", "S_VOBSUB"])
    let digests = parser.tracks.map { track in
        let data = SHA256.hash(data: track.trackData).map { String(format: "%02x", $0) }.joined()
        let idx = SHA256.hash(data: Data((track.idxData ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(track.trackNumber) \(track.codecID) \(track.trackData.count) \(data) \(idx)"
    }
    #expect(digests == [
        "1 S_HDMV/PGS 288413 aceb6d6c234f3a7bfc7df04197091ea45be6b098abb8f19ceeff7b9cd6462a9c "
            + "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "2 S_VOBSUB 112289 16c54eb4dab08516a3b61e36654a39563ddb15ddce32cea637de2c5686b00cc1 "
            + "e82c85e7e8e0c31775fc26f99acd348d3db4cce1d61502d201189302d18c0813"
    ])
}

// MARK: - Files changed while read

/// Copies `sintel.mks` to a temporary file and returns a parser for it and its path.
private func sintelCopy() throws -> (MKVSubtitleExtractor, String) {
    let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).mkv")
    try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.mkv.path)).write(to: url)
    return try (MKVSubtitleExtractor(filePath: url.path), url.path)
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 1, 2])
func mkvTruncatedWhileReadIsAnError(eighths: Int) throws {
    // Cut short after it is opened, as by another process, the file ends before the size it had. Mapped,
    // touching a page past the new end raised SIGBUS; read with pread, it is an error. Cut to nothing, no
    // Segment is found; cut to a quarter, the Tracks are read but the Clusters end early.
    let (parser, path) = try sintelCopy()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let size = parser.file.count
    try #require(truncate(path, off_t(size) * off_t(eighths) / 8) == 0)

    #expect(throwsFileReadError { try parser.parseTracks(for: ["S_HDMV/PGS", "S_VOBSUB"]) })
    #expect(parser.tracks.isEmpty)
    // Every read after the error reads as the end of the file, without moving.
    let file = parser.file
    #expect(file.readError != nil)
    file.seek(toFileOffset: 0)
    #expect(file.readByte() == nil)
    #expect(file.readBytes(ofLength: 4).isEmpty)
    #expect(file.readData(ofLength: 4096).isEmpty)
    #expect(file.firstOffset(of: [0x1A, 0x45, 0xDF, 0xA3], from: 0, before: .max) == nil)
    #expect(file.offsetInFile == 0)
}

@Test(.timeLimit(.minutes(1)))
func fileReaderReadsOnlyTheSizeTheFileHadWhenOpened() throws {
    let url = URL.temporaryDirectory.appendingPathComponent("FileReaderTests-\(UUID().uuidString).bin")
    try Data([0x01, 0x02, 0x03]).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let file = try FileReader(path: url.path)

    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data([0x04, 0x05]))
    try handle.close()

    #expect(Array(file.readBytes(ofLength: 10)) == [0x01, 0x02, 0x03])
    #expect(file.readByte() == nil)
    #expect(file.readError == nil)
}
