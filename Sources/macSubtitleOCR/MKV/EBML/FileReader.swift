//
// FileReader.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/28/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Darwin
import Foundation

/// A read-only file read through a cursor with `pread`.
///
/// Reading moves the cursor as `FileHandle` would: a read near the end of the file returns only the bytes
/// left, and a read at or past the end returns none. The cursor may be moved past the end of the file. Every
/// read is checked against the size of the file when it was opened.
///
/// The file is not mapped into memory: an I/O error on a mapped page, from a network or external volume
/// going away or the file being cut short by another process, raises SIGBUS, which Swift cannot recover
/// from. A read that fails, or finds the file shorter than it was, sets `readError` instead, and that read
/// and every one after it read as the end of the file. Callers check for it with `reportingReadErrors(_:)`.
///
/// Small reads come from a buffer filled from the cursor, which keeps parsing as fast as it is from a
/// mapping. It is short so that the payloads skipped by their size, such as video frames, are not read; a
/// read longer than it goes straight to its destination.
final class FileReader {
    // MARK: - Properties

    /// The size of the file when it was opened, in bytes.
    let count: UInt64
    /// The offset of the next byte to read. It may be past the end of the file.
    private(set) var offsetInFile: UInt64 = 0
    /// The error that ended reading early, if a read failed or found the file shorter than it was when opened.
    private(set) var readError: macSubtitleOCRError?

    private let path: String
    private let descriptor: Int32
    /// The bytes of the file from `bufferStart` on, `bufferCount` of them.
    private let buffer: UnsafeMutableRawBufferPointer
    private var bufferStart: UInt64 = 0
    private var bufferCount = 0
    /// The bytes of the last read too long for the buffer, or of the last part of a search.
    private var largeBuffer = UnsafeMutableRawBufferPointer(start: nil, count: 0)

    /// The most bytes the buffer is filled with at once. Element headers are a few bytes each, and a Block or
    /// SimpleBlock header is followed by its payload, so most reads past this are elsewhere in the file.
    static let bufferCapacity = 512
    /// The length of each part of the file read by a search.
    static let searchChunkLength = 64 * 1024

    // MARK: - Lifecycle

    /// Opens the regular file at `path`, or throws `fileReadError` if it cannot be opened.
    init(path: String) throws {
        // Without O_NONBLOCK, opening a FIFO would wait for a writer; a regular file is not affected by it.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw macSubtitleOCRError.fileReadError("Failed to open file: \(path) (\(String(cString: strerror(errno))))")
        }
        var opened = false
        defer {
            if !opened {
                close(descriptor)
            }
        }

        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw macSubtitleOCRError.fileReadError("Failed to read file: \(path) (\(String(cString: strerror(errno))))")
        }
        // A directory, pipe or device has no size to read to, and reading one would fail or block.
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw macSubtitleOCRError.fileReadError("Not a regular file: \(path)")
        }
        guard status.st_size >= 0 else {
            throw macSubtitleOCRError.fileReadError("Failed to read file: \(path)")
        }

        opened = true
        self.path = path
        self.descriptor = descriptor
        count = UInt64(status.st_size)
        buffer = .allocate(byteCount: Self.bufferCapacity, alignment: 16)
    }

    deinit {
        close(descriptor)
        buffer.deallocate()
        largeBuffer.deallocate()
    }

    // MARK: - Functions

    /// The number of bytes from the cursor to the end of the file, zero if the cursor is past it.
    var remaining: UInt64 {
        count - min(offsetInFile, count)
    }

    /// Moves the cursor to `offset`, which may be past the end of the file.
    func seek(toFileOffset offset: UInt64) {
        offsetInFile = offset
    }

    /// Reads one byte, or returns `nil` without moving if the cursor is at or past the end of the file or the
    /// read fails.
    func readByte() -> UInt8? {
        guard offsetInFile < count, let index = bufferIndex(of: offsetInFile, length: 1) else { return nil }
        offsetInFile += 1
        return buffer[index]
    }

    /// Reads up to `length` bytes, fewer if the file ends first, and moves past them. Returns no bytes, without
    /// moving, if the read fails. The bytes are valid until the next read from this file.
    func readBytes(ofLength length: Int) -> UnsafeRawBufferPointer {
        let available = Int(min(UInt64(max(length, 0)), remaining))
        guard available > 0 else { return UnsafeRawBufferPointer(start: nil, count: 0) }
        let start = offsetInFile

        if available <= Self.bufferCapacity {
            guard let index = bufferIndex(of: start, length: available) else {
                return UnsafeRawBufferPointer(start: nil, count: 0)
            }
            offsetInFile += UInt64(available)
            return UnsafeRawBufferPointer(rebasing: buffer[index ..< index + available])
        }
        guard let bytes = readIntoLargeBuffer(length: available, at: start) else {
            return UnsafeRawBufferPointer(start: nil, count: 0)
        }
        offsetInFile += UInt64(available)
        return bytes
    }

    /// Reads up to `length` bytes into a new `Data`, fewer if the file ends first, and moves past them. Returns
    /// no bytes, without moving, if the read fails.
    func readData(ofLength length: Int) -> Data {
        let available = Int(min(UInt64(max(length, 0)), remaining))
        // A long read goes straight into the Data.
        guard available > Self.bufferCapacity else {
            return Data(readBytes(ofLength: length))
        }
        var data = Data(count: available)
        let start = offsetInFile
        let read = data.withUnsafeMutableBytes { readFully(into: $0.baseAddress!, length: available, at: start) }
        guard read else { return Data() }
        offsetInFile += UInt64(available)
        return data
    }

    /// Returns the offset of the first occurrence of `pattern` that starts at or after `startOffset` and ends at
    /// or before `endOffset`, or `nil` if there is none or a read fails. The cursor does not move.
    func firstOffset(of pattern: [UInt8], from startOffset: UInt64, before endOffset: UInt64) -> UInt64? {
        let end = min(endOffset, count)
        guard !pattern.isEmpty, pattern.count <= Self.searchChunkLength, startOffset < end,
              end - startOffset >= UInt64(pattern.count)
        else { return nil }

        // Search a part at a time, each starting early enough to catch a match across the last boundary.
        var chunkStart = startOffset
        while end - chunkStart >= UInt64(pattern.count) {
            let length = Int(min(UInt64(Self.searchChunkLength), end - chunkStart))
            guard let chunk = readIntoLargeBuffer(length: length, at: chunkStart), let base = chunk.baseAddress else {
                return nil
            }
            let found = pattern.withUnsafeBytes { needle in
                memmem(base, length, needle.baseAddress, needle.count)
            }
            if let found {
                return chunkStart + UInt64(base.distance(to: UnsafeRawPointer(found)))
            }
            chunkStart += UInt64(length - pattern.count + 1)
        }
        return nil
    }

    /// Runs `body`, then throws `readError` if a read has failed, in place of whatever `body` returned or threw:
    /// a parse cut short by a failed read only sees the file end early.
    func reportingReadErrors<T>(_ body: () throws -> T) throws -> T {
        let result = Result(catching: body)
        if let readError {
            throw readError
        }
        return try result.get()
    }

    // MARK: - Reading

    /// The index in the buffer of the `length` bytes at `offset`, which must be in the file and no more than
    /// the buffer holds, filling the buffer from `offset` if they are not all in it. Returns `nil` if the read
    /// fails.
    private func bufferIndex(of offset: UInt64, length: Int) -> Int? {
        if offset >= bufferStart, offset + UInt64(length) <= bufferStart + UInt64(bufferCount) {
            return Int(offset - bufferStart)
        }
        let fill = Int(min(UInt64(Self.bufferCapacity), count - offset))
        bufferCount = 0
        guard readFully(into: buffer.baseAddress!, length: fill, at: offset) else { return nil }
        bufferStart = offset
        bufferCount = fill
        return 0
    }

    /// Reads the `length` bytes at `offset`, which must be in the file, into the large buffer and returns them,
    /// or returns `nil` if the read fails.
    private func readIntoLargeBuffer(length: Int, at offset: UInt64) -> UnsafeRawBufferPointer? {
        if largeBuffer.count < length {
            largeBuffer.deallocate()
            largeBuffer = .allocate(byteCount: length, alignment: 16)
        }
        guard readFully(into: largeBuffer.baseAddress!, length: length, at: offset) else { return nil }
        return UnsafeRawBufferPointer(rebasing: largeBuffer[0 ..< length])
    }

    /// Reads exactly `length` bytes at `offset` into `destination`. Returns `false`, and sets `readError`, if a
    /// read has failed, this one fails, or the file now ends first.
    private func readFully(into destination: UnsafeMutableRawPointer, length: Int, at offset: UInt64) -> Bool {
        guard readError == nil else { return false }
        var done = 0
        while done < length {
            let result = pread(descriptor, destination + done, length - done, off_t(offset) + off_t(done))
            if result > 0 {
                done += result
            } else if result == 0 {
                readError = .fileReadError("File ended early, it may have been changed while being read: \(path)")
                return false
            } else if errno != EINTR {
                readError = .fileReadError("Failed to read file: \(path) (\(String(cString: strerror(errno))))")
                return false
            }
        }
        return true
    }
}
