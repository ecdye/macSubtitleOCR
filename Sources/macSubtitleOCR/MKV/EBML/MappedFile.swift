//
// MappedFile.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/28/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Darwin
import Foundation

/// A file mapped read-only into memory, read through a cursor.
///
/// Reading moves the cursor as `FileHandle` would: a read near the end of the file returns only the bytes
/// left, and a read at or past the end returns none. The cursor may be moved past the end of the file. Every
/// read is checked against the size of the file, so nothing outside the mapping is touched.
///
/// No read or seek makes a system call. Pages are read from disk when first touched, so the parts of large
/// payloads skipped by their size, such as video frames, are not read at all.
final class MappedFile {
    // MARK: - Properties

    /// The size of the file, in bytes.
    let count: UInt64
    /// The offset of the next byte to read. It may be past the end of the file.
    private(set) var offsetInFile: UInt64 = 0
    private let bytes: UnsafeRawBufferPointer

    // MARK: - Lifecycle

    /// Maps the regular file at `path`, or throws `fileReadError` if it cannot be opened or mapped.
    init(path: String) throws {
        // Without O_NONBLOCK, opening a FIFO would wait for a writer; a regular file is not affected by it.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw macSubtitleOCRError.fileReadError("Failed to open file: \(path) (\(String(cString: strerror(errno))))")
        }
        defer { close(descriptor) }

        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw macSubtitleOCRError.fileReadError("Failed to read file: \(path) (\(String(cString: strerror(errno))))")
        }
        // A directory, pipe or device has no size to map, and reading one would fail or block.
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw macSubtitleOCRError.fileReadError("Not a regular file: \(path)")
        }
        guard let size = Int(exactly: status.st_size), size >= 0 else {
            throw macSubtitleOCRError.fileReadError("Failed to read file: \(path)")
        }

        // An empty file cannot be mapped, and needs no mapping.
        guard size > 0 else {
            bytes = UnsafeRawBufferPointer(start: nil, count: 0)
            count = 0
            return
        }
        let address = mmap(nil, size, PROT_READ, MAP_PRIVATE, descriptor, 0)
        guard let address, address != MAP_FAILED else {
            throw macSubtitleOCRError.fileReadError("Failed to map file: \(path) (\(String(cString: strerror(errno))))")
        }
        bytes = UnsafeRawBufferPointer(start: address, count: size)
        count = UInt64(size)
    }

    deinit {
        if let address = bytes.baseAddress {
            munmap(UnsafeMutableRawPointer(mutating: address), bytes.count)
        }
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

    /// Reads one byte, or returns `nil` without moving if the cursor is at or past the end of the file.
    func readByte() -> UInt8? {
        guard offsetInFile < count else { return nil }
        defer { offsetInFile += 1 }
        return bytes[Int(offsetInFile)]
    }

    /// Reads up to `length` bytes, fewer if the file ends first, and moves past them. The bytes are valid as long
    /// as this file is.
    func readBytes(ofLength length: Int) -> UnsafeRawBufferPointer {
        let available = Int(min(UInt64(max(length, 0)), remaining))
        guard available > 0 else { return UnsafeRawBufferPointer(start: nil, count: 0) }
        let start = Int(offsetInFile)
        offsetInFile += UInt64(available)
        return UnsafeRawBufferPointer(rebasing: bytes[start ..< start + available])
    }

    /// Reads up to `length` bytes into a new `Data`, fewer if the file ends first, and moves past them.
    func readData(ofLength length: Int) -> Data {
        Data(readBytes(ofLength: length))
    }

    /// Returns the offset of the first occurrence of `pattern` that starts at or after `startOffset` and ends at
    /// or before `endOffset`, or `nil` if there is none. The cursor does not move.
    func firstOffset(of pattern: [UInt8], from startOffset: UInt64, before endOffset: UInt64) -> UInt64? {
        let end = min(endOffset, count)
        guard !pattern.isEmpty, startOffset < end, end - startOffset >= UInt64(pattern.count),
              let base = bytes.baseAddress
        else { return nil }
        let found = pattern.withUnsafeBytes { needle in
            memmem(base + Int(startOffset), Int(end - startOffset), needle.baseAddress, needle.count)
        }
        return found.map { UInt64(base.distance(to: UnsafeRawPointer($0))) }
    }
}
