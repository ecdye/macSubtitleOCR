//
// MKVContentEncoding.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Compression
import Foundation

/// One ContentEncoding of a TrackEntry, as read, with the Matroska defaults for elements it leaves out.
struct MKVContentEncoding: Equatable {
    /// The encodings are undone from the highest order down.
    var order: UInt64 = 0
    /// Bit 0x1: the frames are encoded. Bit 0x2: the CodecPrivate is encoded. Bit 0x4: the next encoding's
    /// settings are.
    var scope: UInt64 = 1
    /// 0 for compression, 1 for encryption.
    var type: UInt64 = 0
    /// ContentCompAlgo: 0 zlib, 1 bzlib, 2 lzo1x, 3 header stripping.
    var compressionAlgorithm: UInt64 = 0
    var compressionSettings = Data()
    /// Whether the encoding has a ContentEncryption element.
    var isEncrypted = false
}

/// Undoes a track's ContentEncodings on each of its frames and on its CodecPrivate.
///
/// zlib and header stripping are undone. A track that uses bzlib, lzo1x, an unknown algorithm or
/// encryption cannot be read, so making its decoder throws.
struct MKVContentDecoder {
    private enum Step {
        case inflate
        case prepend(Data)
    }

    /// The largest a frame may be once decompressed, so that a damaged or hostile block cannot exhaust memory.
    /// A PGS display set or a VobSub subpicture is far smaller.
    static let maximumDecodedSize = 64 << 20

    private let frameSteps: [Step]
    private let privateSteps: [Step]

    /// Whether frames come out as they went in.
    var decodesFrames: Bool {
        !frameSteps.isEmpty
    }

    /// Whether the CodecPrivate comes out as it went in.
    var decodesPrivateData: Bool {
        !privateSteps.isEmpty
    }

    init(_ encodings: [MKVContentEncoding]) throws(macSubtitleOCRError) {
        var frameSteps: [Step] = []
        var privateSteps: [Step] = []
        // The decoder starts with the encoding of the highest order. Encodings of the same order are undone in
        // the order they are listed.
        let ordered = encodings.enumerated()
            .sorted { ($0.element.order, $1.offset) > ($1.element.order, $0.offset) }
            .map(\.element)
        for encoding in ordered {
            let step = try Self.step(for: encoding)
            if encoding.scope & 0x1 != 0 {
                frameSteps.append(step)
            }
            if encoding.scope & 0x2 != 0 {
                privateSteps.append(step)
            }
        }
        self.frameSteps = frameSteps
        self.privateSteps = privateSteps
    }

    /// Undoes the encodings on one frame, the data of a block after its header.
    func decodeFrame(_ frame: Data) throws(macSubtitleOCRError) -> Data {
        try Self.apply(frameSteps, to: frame)
    }

    /// Undoes the encodings on the track's CodecPrivate.
    func decodePrivateData(_ data: Data) throws(macSubtitleOCRError) -> Data {
        try Self.apply(privateSteps, to: data)
    }

    private static func apply(_ steps: [Step], to data: Data) throws(macSubtitleOCRError) -> Data {
        var data = data
        for step in steps {
            switch step {
            case .inflate:
                data = try Zlib.inflate(data, maximumSize: maximumDecodedSize)
            case let .prepend(header):
                data = header + data
            }
        }
        return data
    }

    private static func step(for encoding: MKVContentEncoding) throws(macSubtitleOCRError) -> Step {
        guard encoding.type == 0, !encoding.isEncrypted else {
            throw .unsupportedContentEncoding("the track is encrypted, which is not supported")
        }
        let name: String
        switch encoding.compressionAlgorithm {
        case 0:
            return .inflate
        case 3:
            return .prepend(encoding.compressionSettings)
        case 1:
            name = "bzlib"
        case 2:
            name = "lzo1x"
        default:
            name = "an unknown algorithm"
        }
        var message = "the track is compressed with \(name) (ContentCompAlgo \(encoding.compressionAlgorithm)), "
            + "which is not supported; remux it uncompressed, such as with mkvmerge --compression <track ID>:none"
        #if FFMPEG
        message += ", or try the FFmpeg decoder (--ffmpeg-decoder)"
        #endif
        throw .unsupportedContentEncoding(message)
    }
}

/// zlib (RFC 1950) streams, inflated with the Compression framework.
///
/// Its `COMPRESSION_ZLIB` reads raw DEFLATE (RFC 1951) only, so the two byte zlib header is checked and
/// stripped here, and the Adler-32 checksum that follows the DEFLATE data is verified here.
enum Zlib {
    /// Inflates `data`, a complete zlib stream, throwing if it is malformed, does not match its checksum, or
    /// inflates to more than `maximumSize` bytes.
    static func inflate(_ data: Data, maximumSize: Int) throws(macSubtitleOCRError) -> Data {
        // A header, at least one byte of DEFLATE data and the checksum.
        guard data.count >= 7 else {
            throw .contentDecodingFailed("zlib data of \(data.count) bytes is too short")
        }
        let start = data.startIndex
        let cmf = data[start]
        let flags = data[start + 1]
        guard cmf & 0x0F == 8, cmf >> 4 <= 7, (UInt16(cmf) << 8 | UInt16(flags)) % 31 == 0 else {
            throw .contentDecodingFailed("data does not start with a zlib header")
        }
        guard flags & 0x20 == 0 else {
            throw .contentDecodingFailed("zlib data needs a preset dictionary")
        }
        let checksum = data.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }

        let inflated = try inflateRaw(data[start + 2 ..< data.endIndex - 4], maximumSize: maximumSize)
        guard inflated.withUnsafeBytes(adler32) == checksum else {
            throw .contentDecodingFailed("zlib data does not match its Adler-32 checksum")
        }
        return inflated
    }

    /// The Adler-32 checksum of `bytes`.
    static func adler32(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
        let modulus: UInt32 = 65521
        // The most bytes that can be summed before `b` could overflow 32 bits.
        let run = 5552
        var a: UInt32 = 1
        var b: UInt32 = 0
        guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 1 }
        var index = 0
        while index < bytes.count {
            let end = min(index + run, bytes.count)
            for offset in index ..< end {
                a &+= UInt32(base[offset])
                b &+= a
            }
            a %= modulus
            b %= modulus
            index = end
        }
        return b << 16 | a
    }

    /// Inflates `deflated`, raw DEFLATE data that must end within it.
    private static func inflateRaw(_ deflated: Data, maximumSize: Int) throws(macSubtitleOCRError) -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else {
            throw .contentDecodingFailed("could not start zlib decompression")
        }
        defer { compression_stream_destroy(stream) }

        // Subtitle frames usually inflate to a few times their size.
        let bufferSize = min(max(deflated.count * 4, 4096), 1 << 20)
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        let result: Result<Data, macSubtitleOCRError> = deflated.withUnsafeBytes { source in
            stream.pointee.src_ptr = source.bindMemory(to: UInt8.self).baseAddress!
            stream.pointee.src_size = source.count
            var output = Data()
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = bufferSize
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufferSize - stream.pointee.dst_size
                guard output.count + produced <= maximumSize else {
                    return .failure(.contentDecodingFailed("zlib data inflates to more than \(maximumSize) bytes"))
                }
                output.append(buffer, count: produced)
                switch status {
                case COMPRESSION_STATUS_END:
                    return .success(output)
                case COMPRESSION_STATUS_OK where produced > 0:
                    continue
                case COMPRESSION_STATUS_OK:
                    // No progress with all the input given: the DEFLATE data ends early.
                    return .failure(.contentDecodingFailed("zlib data is truncated"))
                default:
                    return .failure(.contentDecodingFailed("zlib data is corrupt"))
                }
            }
        }
        return try result.get()
    }
}
