//
// ODS.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 9/19/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import Foundation

struct ODS: Equatable {
    // MARK: - Properties

    private(set) var objectWidth: Int = 0
    private(set) var objectHeight: Int = 0
    private var encodedImageData: Data = .init()

    /// The number of bytes of run-length encoded image data read so far.
    var encodedDataLength: Int {
        encodedImageData.count
    }

    // MARK: - Lifecycle

    init(_ buffer: UnsafeRawBufferPointer, _ offset: Int, _ segmentLength: Int) throws {
        try ODS.validate(buffer, offset, segmentLength)
        try parseODS(buffer, offset, segmentLength)
    }

    mutating func appendSegment(_ buffer: UnsafeRawBufferPointer, _ offset: Int, _ segmentLength: Int) throws {
        try ODS.validate(buffer, offset, segmentLength)
        try parseODS(buffer, offset, segmentLength)
    }

    /// A segment must carry a full header and lie entirely inside the buffer, otherwise `parseODS`
    /// reads past the end of the stream. The first fragment of an object has an 11 byte header, any
    /// other fragment a 4 byte one.
    private static func validate(_ buffer: UnsafeRawBufferPointer, _ offset: Int, _ segmentLength: Int) throws {
        guard segmentLength >= 4, offset >= 0, offset + segmentLength <= buffer.count,
              buffer[offset + 3] & 0x80 == 0 || segmentLength >= 11
        else {
            throw macSubtitleOCRError.invalidODSDataLength(length: segmentLength)
        }
    }

    /// Decodes the run-length encoded (RLE) image data
    func decodeRLEData() throws -> Data {
        let rleImageData = RLEData(data: encodedImageData, width: objectWidth, height: objectHeight)
        return try rleImageData.decodePGS()
    }

    // MARK: - Methods

    // Parses the Object Definition Segment (ODS) to extract the subtitle image bitmap.
    // ODS structure (simplified):
    //   0x15: Segment Type; already checked by the caller
    //   2 bytes: Object ID (unused by us)
    //   1 byte: Version number (unused by us)
    //   1 byte: Sequence flag (0x80: First in sequence, 0x40: Last in sequence,
    //                          0xC0: First and last in sequence (0x40 | 0x80),
    //                          0x00: Neither, a middle fragment)
    //   Only in a fragment with the first in sequence bit (0x80) set:
    //     3 bytes: Object data length (unused by us)
    //     2 bytes: Object width
    //     2 bytes: Object height
    //   Rest: Image data (run-length encoded, RLE)
    private mutating func parseODS(_ buffer: UnsafeRawBufferPointer, _ offset: Int, _ segmentLength: Int) throws {
        let isFirstInSequence = buffer[offset + 3] & 0x80 != 0

        // Only the first fragment of an object carries its dimensions
        if isFirstInSequence {
            objectWidth = Int(buffer.loadUnaligned(fromByteOffset: offset + 7, as: UInt16.self).bigEndian)
            objectHeight = Int(buffer.loadUnaligned(fromByteOffset: offset + 9, as: UInt16.self).bigEndian)
        }

        // Append image data to the encoded image data buffer
        let dataOffset = isFirstInSequence ? offset + 11 : offset + 4
        encodedImageData.append(contentsOf: buffer[dataOffset ..< (offset + segmentLength)])
    }
}
