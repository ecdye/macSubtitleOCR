//
// FFmpeg.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 10/10/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

#if FFMPEG
import CFFmpeg
import Foundation
import os

struct FFmpeg {
    /// The subtitles of one bitmap subtitle stream, numbered and labelled as the internal decoder does.
    struct Track {
        /// The number the internal decoder gives the track: its track number in a Matroska file and its
        /// `index:` in a VobSub idx. In any other input, such as a PGS .sup, it is the stream index.
        let number: Int
        /// The language the internal decoder gives the track, else the stream's language tag, if any.
        let language: String?
        let subtitles: [Subtitle]
    }

    // MARK: - Properties

    private let logger = Logger(subsystem: "com.ecdye.macSubtitleOCR", category: "FFmpeg")
    /// The decoded subtitles of each bitmap subtitle stream that had any packets, by FFmpeg stream index,
    /// with none if its packets decoded to none. A stream that continues an earlier one, as a repeated
    /// VobSub `index:` does, is kept under the earlier stream.
    private(set) var subtitleTracks = [Int: [Subtitle]]()
    /// The bitmap subtitle tracks that had any packets, in track number order. A track whose packets
    /// decoded to no subtitles has none, so that it fails as the internal decoder's would; a track with no
    /// packets at all is left out, as the internal decoder passes over a track with no blocks.
    private(set) var tracks: [Track] = []
    /// How many bitmap subtitle streams were decoded, whether or not they gave any subtitles.
    private(set) var bitmapStreamCount = 0

    // MARK: - Lifecycle

    /// Decodes the bitmap subtitle streams of `sub`. With `forcedOnly`, only the forced bitmaps of each
    /// stream are kept, unless the container marks the whole stream as forced.
    ///
    /// `select` is given the number of every bitmap subtitle track there is, in order, before any is decoded,
    /// and returns the ones to decode; the demuxer drops the others' packets. It may throw to decode none.
    init(_ sub: String, forcedOnly: Bool = false,
         selecting select: ([Int]) throws -> Set<Int> = { Set($0) }) throws {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?

        // Open the input file
        if avformat_open_input(&fmtCtx, sub, nil, nil) != 0 {
            throw macSubtitleOCRError.fileReadError("Failed to open input file: \(sub)")
        }
        defer { avformat_close_input(&fmtCtx) }

        // Retrieve stream information
        if avformat_find_stream_info(fmtCtx, nil) < 0 {
            throw macSubtitleOCRError.ffmpegError("FFmpeg failed to find stream info")
        }

        let container = Self.containerTracks(fmtCtx!, path: sub)

        // Open a decoder for each bitmap subtitle stream and have the demuxer drop every other stream's
        // packets, so it does not read video and audio data, or decode text subtitles, for nothing.
        var streamsToProcess = [Int: FFStream]()
        // The stream whose track each stream's subtitles go to: its own, unless it continues another.
        var trackStreams = [Int: Int]()
        for i in 0 ..< Int(fmtCtx!.pointee.nb_streams) {
            let stream = fmtCtx!.pointee.streams[i]!
            let codecParameters = stream.pointee.codecpar!
            guard FFStream.isBitmapSubtitle(codecParameters) else {
                stream.pointee.discard = AVDISCARD_ALL
                continue
            }
            if let first = Self.streamContinued(by: i, in: container, among: trackStreams.values) {
                streamsToProcess[i] = streamsToProcess[first]
                trackStreams[i] = first
                continue
            }
            do {
                streamsToProcess[i] = try FFStream(
                    codecParameters: codecParameters, timeBase: stream.pointee.time_base,
                    isForcedTrack: stream.pointee.disposition & AV_DISPOSITION_FORCED != 0, forcedOnly: forcedOnly)
                trackStreams[i] = i
            } catch {
                Diagnostics.report("Warning: skipping subtitle stream \(i): \(error)")
                stream.pointee.discard = AVDISCARD_ALL
            }
        }

        // Numbered before decoding, so that the tracks not selected are never decoded. A stream that
        // continues another is part of that one's track.
        let numbering = Self.trackNumbers(for: trackStreams.filter { $0.key == $0.value }.map(\.key),
                                          containerNumbers: container.numbers)
        let numbers = numbering.numbers
        let selected = try select(numbers.values.sorted())
        for (i, first) in trackStreams where !selected.contains(numbers[first]!) {
            streamsToProcess[i] = nil
            fmtCtx!.pointee.streams[i]!.pointee.discard = AVDISCARD_ALL
        }

        bitmapStreamCount = streamsToProcess.count
        if !streamsToProcess.isEmpty {
            processSubtitleTracks(fmtCtx: fmtCtx, streams: streamsToProcess, trackStreams: trackStreams)
        }

        if numbering.fellBack, !subtitleTracks.isEmpty {
            Diagnostics.report("Warning: could not match the subtitle streams of \(sub) to its track numbers, "
                + "so its tracks are numbered by stream index; output file names may differ from the internal decoder's")
        }
        tracks = subtitleTracks.map { index, subtitles in
            let metadata = fmtCtx!.pointee.streams[index]!.pointee.metadata
            let language = numbers[index] == container.numbers?[index] ? container.languages[index] : nil
            return Track(number: numbers[index]!, language: language ?? Self.language(from: metadata),
                         subtitles: subtitles)
        }.sorted { $0.number < $1.number }
    }

    // MARK: - Track Numbering

    /// The track number of each of `streams`, by stream index: its number in `containerNumbers`, so that
    /// both decoders name their output files alike. Unless that gives every stream a distinct number, each
    /// is numbered by its stream index instead. `fellBack` says so when the container does number its
    /// streams, that is when `containerNumbers` is not nil, as the numbers may then differ from the
    /// internal decoder's.
    static func trackNumbers(for streams: [Int],
                             containerNumbers: [Int: Int]?) -> (numbers: [Int: Int], fellBack: Bool) {
        let numbers = streams.compactMap { containerNumbers?[$0] }
        guard let containerNumbers, numbers.count == streams.count, Set(numbers).count == numbers.count,
              numbers.allSatisfy({ $0 >= 0 }) else {
            return (Dictionary(uniqueKeysWithValues: streams.map { ($0, $0) }), containerNumbers != nil)
        }
        return (Dictionary(uniqueKeysWithValues: streams.map { ($0, containerNumbers[$0]!) }), false)
    }

    /// How a container numbers its streams, where it has numbers the internal decoder uses.
    struct ContainerTracks {
        /// The container's number for each stream, by stream index, or nil when it does not number them,
        /// as a PGS .sup does not. Empty when it does, but its numbers could not be matched to the streams.
        var numbers: [Int: Int]?
        /// The language the internal decoder reads for each stream, by stream index.
        var languages: [Int: String] = [:]
        /// Whether streams with the same number are one track, as in a VobSub idx.
        var mergesRepeatedNumbers = false
    }

    /// The stream among `opened` whose track stream `index` continues, if any.
    ///
    /// A VobSub idx may list the same `index:` again after another stream. The internal decoder carries on
    /// the stream it already has there, as FFmpeg's demuxer does since FFmpeg 9.0. Earlier demuxers make a
    /// new stream with that ID, so here the two share one decoder and their subtitles make one track.
    static func streamContinued(by index: Int, in container: ContainerTracks,
                                among opened: some Sequence<Int>) -> Int? {
        guard container.mergesRepeatedNumbers, let number = container.numbers?[index] else { return nil }
        return opened.filter { $0 != index && container.numbers?[$0] == number }.min()
    }

    /// The container's own number for each stream, by stream index, where it has one the internal decoder
    /// uses: the Matroska track number, or the `index:` of a VobSub idx stream. For Matroska, also the
    /// language the internal decoder reads, as FFmpeg's tag leaves out LanguageBCP47.
    private static func containerTracks(_ fmtCtx: UnsafeMutablePointer<AVFormatContext>,
                                        path: String) -> ContainerTracks {
        let streams = (0 ..< Int(fmtCtx.pointee.nb_streams)).map { fmtCtx.pointee.streams[$0]! }
        switch String(cString: fmtCtx.pointee.iformat.pointee.name) {
        case "vobsub":
            // The demuxer gives each stream the `index:` of its `id:` line as its ID.
            let numbers = Dictionary(uniqueKeysWithValues: streams.indices.map { ($0, Int(streams[$0].pointee.id)) })
            return ContainerTracks(numbers: numbers, mergesRepeatedNumbers: true)
        case let name where name.split(separator: ",").contains("matroska"):
            // The demuxer leaves stream IDs unset, but makes a stream of each TrackEntry, in order. Its
            // subtitle streams are then the subtitle TrackEntries, unless it passed one over.
            let subtitleStreams = streams.indices.filter {
                streams[$0].pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE
            }
            guard let parser = try? MKVTrackParser(filePath: path), (try? parser.parseTrackEntries(for: [])) != nil,
                  parser.subtitleTrackEntryNumbers.count == subtitleStreams.count else {
                return ContainerTracks(numbers: [:])
            }
            let numbers = Dictionary(uniqueKeysWithValues: zip(subtitleStreams, parser.subtitleTrackEntryNumbers))
            return ContainerTracks(numbers: numbers, languages: numbers.compactMapValues { parser.languages[$0] })
        default:
            return ContainerTracks()
        }
    }

    /// The stream's `language` tag, leaving out an empty one and `und`, which says it is not known.
    private static func language(from metadata: OpaquePointer?) -> String? {
        guard let entry = av_dict_get(metadata, "language", nil, 0), let value = entry.pointee.value else {
            return nil
        }
        let language = String(cString: value)
        return language.isEmpty || language == "und" ? nil : language
    }

    // MARK: - Methods

    /// Decodes the packets of `streams`, keeping each stream's subtitles under the stream whose track
    /// `trackStreams` says they belong to.
    private mutating func processSubtitleTracks(fmtCtx: UnsafeMutablePointer<AVFormatContext>?,
                                                streams: [Int: FFStream], trackStreams: [Int: Int]) {
        // Allocate packet
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        var frames = [Int: [DecodedSubtitleFrame]]()
        // The tracks that had any packets, by the stream index of their first stream.
        var tracksWithPackets = Set<Int>()

        // Read frames for the specific subtitle stream
        while av_read_frame(fmtCtx, packet) >= 0 {
            defer { av_packet_unref(packet) }
            let streamNumber = Int(packet!.pointee.stream_index)
            guard let stream = streams[streamNumber] else {
                continue // Skip if stream is not a subtitle stream
            }
            logger.debug("Got packet for stream \(streamNumber)")
            tracksWithPackets.insert(trackStreams[streamNumber] ?? streamNumber)
            if let frame = decode(packet!, stream: stream, streamNumber: streamNumber) {
                frames[trackStreams[streamNumber] ?? streamNumber, default: []].append(frame)
            }
            stream.lastPacketPTS = packet!.pointee.pts
        }

        // Drain decoders that hold subtitles back. FFmpeg only passes the empty packet on to decoders
        // with AV_CODEC_CAP_DELAY, so for the others this returns nothing. A decoder that streams share is
        // drained once.
        av_packet_unref(packet)
        for (streamNumber, stream) in streams where trackStreams[streamNumber] == streamNumber {
            while let frame = decode(packet!, stream: stream, streamNumber: streamNumber) {
                frames[streamNumber, default: []].append(frame)
            }
        }

        for streamNumber in tracksWithPackets.union(frames.keys) {
            subtitleTracks[streamNumber] = SubtitleTimeline.subtitles(from: frames[streamNumber] ?? [])
        }
    }

    /// Decodes one packet of `stream`, or flushes the decoder if the packet is empty, returning the
    /// subtitle it puts out, if any.
    private func decode(_ packet: UnsafeMutablePointer<AVPacket>, stream: FFStream,
                        streamNumber: Int) -> DecodedSubtitleFrame? {
        var subtitle = AVSubtitle()
        var gotSubtitle: Int32 = 0
        guard avcodec_decode_subtitle2(stream.codecContext, &subtitle, &gotSubtitle, packet) >= 0 else {
            logger.warning("Failed to decode subtitle for stream \(streamNumber), skipping...")
            return nil
        }
        guard gotSubtitle != 0 else { return nil }
        defer { avsubtitle_free(&subtitle) }

        // The decoder rescales the packet's timestamp to AV_TIME_BASE, using the time base FFStream gives
        // it. A packet with none leaves the subtitle without one too, so the packet's own is the fallback,
        // or the last packet's for the empty one that flushes the decoder.
        let packetPTS = packet.pointee.data == nil ? stream.lastPacketPTS : packet.pointee.pts
        let presentationTime = subtitle.pts != Int64.min
            ? convertToTimeInterval(subtitle.pts, timeBase: AVRational(num: 1, den: AV_TIME_BASE))
            : convertToTimeInterval(packetPTS, timeBase: stream.timeBase)

        // A frame with no rects is kept: it is what takes the caption before it off the screen. So is one whose
        // rects are all left out for not being forced, as the PGS decoder leaves them transparent.
        var rects: [DecodedSubtitleFrame.Rect] = []
        for i in 0 ..< Int(subtitle.num_rects) {
            let avRect = subtitle.rects[i]!
            let isForced = stream.isForcedTrack || avRect.pointee.flags & AV_SUBTITLE_FLAG_FORCED != 0
            guard isForced || !stream.forcedOnly else { continue }
            if var rect = extractRect(avRect) {
                rect.isForced = isForced
                rects.append(rect)
            }
        }
        // The container's display duration, such as a Matroska BlockDuration. FFmpeg makes it the end time of a
        // subtitle its decoder gives none; the timeline also uses it when the stream's end is unknown.
        var packetDuration: UInt32?
        if packet.pointee.data != nil, packet.pointee.duration > 0 {
            let milliseconds = av_rescale_q(packet.pointee.duration, stream.timeBase, AVRational(num: 1, den: 1000))
            packetDuration = milliseconds > 0 ? UInt32(clamping: milliseconds) : nil
        }

        logger.debug("Track \(streamNumber) - \(presentationTime): \(rects.count) rects")
        return DecodedSubtitleFrame(presentationTime: presentationTime,
                                    startDisplayTime: subtitle.start_display_time,
                                    endDisplayTime: subtitle.end_display_time,
                                    packetDuration: packetDuration,
                                    rects: rects)
    }

    private func extractRect(_ rect: UnsafeMutablePointer<AVSubtitleRect>) -> DecodedSubtitleFrame.Rect? {
        let width = Int(rect.pointee.w)
        let height = Int(rect.pointee.h)
        let colors = Int(rect.pointee.nb_colors)
        guard rect.pointee.type == SUBTITLE_BITMAP, width > 0, height > 0, colors > 0,
              let bitmapData = rect.pointee.data.0, let paletteData = rect.pointee.data.1 else {
            return nil
        }

        // Entries are native endian 0xAARRGGBB words. Only `nb_colors` of them are guaranteed to exist.
        var palette: [UInt8] = []
        palette.reserveCapacity(min(colors, 256) * 4)
        for i in 0 ..< min(colors, 256) {
            #if _endian(little)
            let b = paletteData[i * 4 + 0]
            let g = paletteData[i * 4 + 1]
            let r = paletteData[i * 4 + 2]
            let a = paletteData[i * 4 + 3]
            #else
            let a = paletteData[i * 4 + 0]
            let r = paletteData[i * 4 + 1]
            let g = paletteData[i * 4 + 2]
            let b = paletteData[i * 4 + 3]
            #endif
            palette += [r, g, b, a]
        }

        // FFmpeg subtitle bitmaps may include padding at the end of each row.
        // Repack rows to a tightly packed width * height buffer so downstream OCR
        // interprets only actual image pixels.
        let lineSize = Int(rect.pointee.linesize.0)
        var indices = Data(capacity: width * height)
        for row in 0 ..< height {
            indices.append(UnsafeBufferPointer(start: bitmapData.advanced(by: row * lineSize), count: width))
        }

        return DecodedSubtitleFrame.Rect(x: Int(rect.pointee.x), y: Int(rect.pointee.y),
                                         width: width, height: height, indices: indices, palette: palette)
    }

    private func convertToTimeInterval(_ pts: some BinaryInteger, timeBase: AVRational) -> TimeInterval {
        let seconds = Double(pts) * av_q2d(timeBase)
        return TimeInterval(seconds)
    }
}
#endif
