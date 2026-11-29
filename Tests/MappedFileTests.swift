//
// MappedFileTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/28/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Foundation
@testable import macSubtitleOCR
import Testing

// An MKV file is read from a read-only memory mapping through a cursor whose every read is checked against
// the size of the file. A file that cannot be mapped is an error, not a crash or a hang.

/// Writes `bytes` to a temporary file and runs `body` with it mapped.
private func withMappedFile<T>(_ bytes: [UInt8], _ body: (MappedFile) throws -> T) throws -> T {
    let url = URL.temporaryDirectory.appendingPathComponent("MappedFileTests-\(UUID().uuidString).bin")
    try Data(bytes).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(MappedFile(path: url.path))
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
func mappedFileReadsStopAtTheEndOfTheFile() throws {
    try withMappedFile([0x01, 0x02, 0x03]) { file in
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
func mappedFileReadsNothingPastTheEnd() throws {
    try withMappedFile([0x01, 0x02, 0x03]) { file in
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
func mappedFileSearchStaysWithinItsRange() throws {
    let pattern: [UInt8] = [0x1F, 0x43, 0xB6, 0x75]
    try withMappedFile([0x00] + pattern + [0x00] + pattern) { file in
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
func emptyFileMapsAsEmpty() throws {
    try withMappedFile([]) { file in
        #expect(file.count == 0)
        #expect(file.readByte() == nil)
        #expect(file.readBytes(ofLength: 4).isEmpty)
        #expect(file.firstOffset(of: [0x1F], from: 0, before: .max) == nil)
    }
}

// MARK: - Files that cannot be mapped

@Test(.timeLimit(.minutes(1)))
func emptyMKVIsRejected() throws {
    let url = URL.temporaryDirectory.appendingPathComponent("MappedFileTests-\(UUID().uuidString).mkv")
    try Data().write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }

    let parser = try MKVSubtitleExtractor(filePath: url.path)
    #expect(throws: macSubtitleOCRError.self) { try parser.parseTracks(for: ["S_HDMV/PGS", "S_VOBSUB"]) }
}

@Test(.timeLimit(.minutes(1)))
func directoryIsNotReadAsMKV() throws {
    let url = URL.temporaryDirectory.appendingPathComponent("MappedFileTests-\(UUID().uuidString).mkv")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: url) }

    #expect(throwsFileReadError { _ = try MKVSubtitleExtractor(filePath: url.path) })
}

@Test(.timeLimit(.minutes(1)))
func fifoIsRejectedWithoutWaitingForAWriter() throws {
    // Opened for reading with a FileHandle, a FIFO with no writer blocks forever.
    let url = URL.temporaryDirectory.appendingPathComponent("MappedFileTests-\(UUID().uuidString).mkv")
    try #require(mkfifo(url.path, 0o600) == 0)
    defer { try? FileManager.default.removeItem(at: url) }

    #expect(throwsFileReadError { _ = try MKVSubtitleExtractor(filePath: url.path) })
}

@Test(.timeLimit(.minutes(1)))
func unreadableFileIsRejected() throws {
    let url = URL.temporaryDirectory.appendingPathComponent("MappedFileTests-\(UUID().uuidString).mkv")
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

    let url = URL.temporaryDirectory.appendingPathComponent("MappedFileTests-\(UUID().uuidString).mkv")
    try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.mkv.path)).write(to: url)
    let parser = try MKVSubtitleExtractor(filePath: url.path)
    // The mapping keeps the file's data for as long as the parser needs it.
    try FileManager.default.removeItem(at: url)

    try parser.parseTracks(for: codecs)
    #expect(!parser.tracks.isEmpty)
    #expect(parser.tracks.map(\.trackNumber) == expected.tracks.map(\.trackNumber))
    #expect(parser.tracks.map(\.trackData) == expected.tracks.map(\.trackData))
}
