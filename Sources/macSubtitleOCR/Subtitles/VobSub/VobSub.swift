//
// VobSub.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 10/4/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import Foundation
import os

struct VobSub {
    /// The subtitles of one stream of a VobSub, such as one language of a VobSubRip `.idx`/`.sub`.
    struct Track {
        /// The stream's `index:` in the idx.
        let index: Int
        let language: String?
        var subtitles: [Subtitle]
        /// Why the stream could not be read, when it could not. Its subtitles are then empty, and the
        /// other streams are read all the same.
        var failure: String?
    }

    // MARK: - Properties

    private var logger = Logger(subsystem: "com.ecdye.macSubtitleOCR", category: "VobSub")
    /// One track per stream of the idx that lists any subtitles, in index order, as the FFmpeg decoder
    /// gives them. There is always at least one, which may be empty, unless the selection left it out.
    private(set) var tracks = [Track]()

    /// The subtitles of the first track, for a VobSub holding a single one.
    var subtitles: [Subtitle] {
        tracks.first?.subtitles ?? []
    }

    /// The language of the first track, for a VobSub holding a single one.
    var language: String? {
        tracks.first?.language
    }

    // MARK: - Lifecycle

    /// Read the streams of a `.sub` and the `.idx` that indexes it.
    ///
    /// `select` is given the index of every track there is, in order, and returns the ones to read; the
    /// others are not decoded and are left out of `tracks`. It may throw to read none.
    init(_ sub: URL, _ idx: URL, selecting select: ([Int]) throws -> Set<Int> = { Set($0) }) throws {
        let data = try Data(contentsOf: sub)
        let idx = try VobSubIDX(idx)
        var streams = idx.streams.filter { !$0.offsets.isEmpty }.sorted { $0.index < $1.index }
        if streams.isEmpty {
            streams = [idx.streams.first ?? VobSubIDX.Stream(index: 0)]
        }
        let selected = try select(streams.map(\.index))
        streams = streams.filter { selected.contains($0.index) }
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            for stream in streams {
                // Packets carry the stream in a 5 bit substream ID, so, as in FFmpeg, an index past 31
                // names no stream of the .sub. Only that stream is lost: the others are read as usual.
                guard stream.index < 32 else {
                    tracks.append(Track(index: stream.index, language: stream.language, subtitles: [],
                                        failure: "VobSub stream index \(stream.index) is not between 0 and 31"))
                    continue
                }
                tracks.append(Track(
                    index: stream.index,
                    language: stream.language,
                    subtitles: extractSubtitleImages(buffer: buffer, stream: timeOrdered(stream), palette: idx.palette,
                                                     substream: stream.index, timedByIdx: true)))
            }
        }
    }

    /// Read the single stream of a VobSub track extracted from an MKV.
    ///
    /// Every packet of the buffer belongs to the track, so their substream IDs are not checked.
    ///
    /// Each subpicture is timed by its block, which its packet's presentation timestamp carries exactly,
    /// as FFmpeg's Matroska demuxer times it. A `delay:` in the track's CodecPrivate is ignored, as there.
    init(_ buffer: UnsafeRawBufferPointer, _ idxData: String) throws {
        let idx = try VobSubIDX(idxData)
        let stream = idx.streams.first { !$0.offsets.isEmpty } ?? idx.streams.first ?? VobSubIDX.Stream(index: 0)
        tracks.append(Track(
            index: stream.index,
            language: stream.language,
            subtitles: extractSubtitleImages(buffer: buffer, stream: stream, palette: idx.palette, substream: nil,
                                             timedByIdx: false)))
    }

    // MARK: - Methods

    /// `stream` with its subtitles in order of time, and of file position for the same time, as FFmpeg's
    /// vobsub demuxer sorts an idx's entries before reading them.
    ///
    /// An idx listing its entries out of order then gives its subtitles in the order they are shown, and
    /// each subtitle's packets end at the file position of the one after it in that order.
    private func timeOrdered(_ stream: VobSubIDX.Stream) -> VobSubIDX.Stream {
        let order = stream.offsets.indices.sorted {
            (stream.timestamps[$0], stream.offsets[$0]) < (stream.timestamps[$1], stream.offsets[$1])
        }
        var sorted = stream
        sorted.timestamps = order.map { stream.timestamps[$0] }
        sorted.offsets = order.map { stream.offsets[$0] }
        sorted.delays = order.map { stream.delays[$0] }
        return sorted
    }

    /// Decode the subtitles of `stream`, reading only packets of `substream` (any when nil).
    ///
    /// When `timedByIdx`, each subtitle starts at its idx `timestamp:` plus the `delay:` in effect, as
    /// FFmpeg's vobsub demuxer times it, whatever presentation timestamp its packets carry. Otherwise it
    /// starts at the presentation timestamp of its first packet, with no delay.
    ///
    /// A subtitle that cannot be decoded is replaced by an empty one with its timing, with a warning, so the
    /// numbering and timing of the rest stay intact and one bad subpicture does not lose the track.
    ///
    /// The color map and alpha carry from each subpicture decoded to the next, as in FFmpeg's decoder
    /// for the stream; one that cannot be decoded leaves them as they were.
    private func extractSubtitleImages(buffer: UnsafeRawBufferPointer, stream: VobSubIDX.Stream, palette: [UInt8]?,
                                       substream: Int?, timedByIdx: Bool) -> [Subtitle] {
        if buffer.count == 0 {
            Diagnostics.report("Found empty VobSub buffer, skipping track!")
            return []
        }
        var subtitles = [Subtitle]()
        var colors = VobSubParser.Colors()
        for index in stream.offsets.indices {
            let offset = stream.offsets[index]
            let timestamp = timedByIdx ? stream.timestamps[index] : stream.timestamps[index] - stream.delays[index]
            logger.debug("Parsing subtitle \(index + 1), offset: \(offset), timestamp: \(timestamp)")

            let nextOffset: UInt64 = if index + 1 < stream.offsets.count {
                stream.offsets[index + 1]
            } else {
                UInt64(buffer.count)
            }
            do {
                let parser = try VobSubParser(
                    index: index + 1,
                    buffer: buffer,
                    timestamp: timedByIdx ? timestamp : nil,
                    offset: offset,
                    nextOffset: nextOffset,
                    idxPalette: palette,
                    substream: substream,
                    colors: colors)
                colors = parser.colors
                subtitles.append(parser.subtitle)
            } catch {
                // Keep an empty subtitle in its place so the numbering and timing of the rest stay intact.
                Diagnostics.report("Skipping VobSub subtitle \(index + 1): \(error)")
                subtitles.append(Subtitle(index: index + 1, startTimestamp: timestamp))
            }
        }
        return subtitles
    }
}
