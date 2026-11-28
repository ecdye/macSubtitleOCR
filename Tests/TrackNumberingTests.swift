//
// TrackNumberingTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/28/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

#if FFMPEG
import CFFmpeg
#endif
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #96: the FFmpeg decoder numbered tracks by stream index where the internal one uses the MKV track
// number, so the same file gave track_3.srt with one and track_2.srt with the other, and it left the
// track's language out of the recognition languages.

@Test func trackLanguageIsAddedToTheRequestedOnes() {
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: "fre") == "en,fre")
    #expect(macSubtitleOCR.recognitionLanguages("en,de", adding: "pt-BR") == "en,de,pt-BR")
}

/// `und` says the language is not known. FFmpeg drops it from a stream's tags, and Vision cannot use it.
@Test(arguments: [nil, "", "und"] as [String?])
func unknownTrackLanguageIsLeftOut(language: String?) {
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: language) == "en")
}

#if FFMPEG
/// Each decoder's tracks of one input, by number, with the languages the CLI recognizes them in.
private func internalTracks(of path: String) throws -> [Int: String] {
    let url = URL(fileURLWithPath: path)
    switch url.pathExtension {
    case "sup":
        return [0: "en"]
    case "idx", "sub":
        let sub = url.deletingPathExtension().appendingPathExtension("sub")
        let idx = url.deletingPathExtension().appendingPathExtension("idx")
        return try Dictionary(uniqueKeysWithValues: VobSub(sub, idx).tracks.map {
            ($0.index, macSubtitleOCR.recognitionLanguages("en", adding: $0.language))
        })
    default:
        let mkv = try MKVSubtitleExtractor(filePath: path)
        try mkv.parseTracks(for: ["S_HDMV/PGS", "S_VOBSUB"])
        return Dictionary(uniqueKeysWithValues: mkv.tracks.map {
            ($0.trackNumber, macSubtitleOCR.recognitionLanguages("en", adding: $0.language))
        })
    }
}

private func ffmpegTracks(of path: String) throws -> [Int: String] {
    try Dictionary(uniqueKeysWithValues: FFmpeg(path).tracks.map {
        ($0.number, macSubtitleOCR.recognitionLanguages("en", adding: $0.language))
    })
}

private let sintelIDX = Bundle.module.url(forResource: "sintel.idx", withExtension: nil)!.path

@Test(arguments: [TestFilePaths.mkv.path, TestFilePaths.sup.path, sintelIDX])
func ffmpegNumbersTracksAsTheInternalDecoderDoes(path: String) throws {
    let expected = try internalTracks(of: path)
    try #require(!expected.isEmpty)
    #expect(try ffmpegTracks(of: path) == expected)
}

@Test func sintelTrackNumbersAndLanguages() throws {
    #expect(try ffmpegTracks(of: TestFilePaths.mkv.path) == [1: "en,eng", 2: "en,eng"])
    #expect(try ffmpegTracks(of: sintelIDX) == [0: "en,en"])
    #expect(try FFmpeg(TestFilePaths.sup.path).tracks.map(\.number) == [0])
}

/// A stream ahead of the subtitle ones shifts FFmpeg's stream indices but not the MKV track numbers.
@Test func streamBeforeTheSubtitlesDoesNotShiftTrackNumbers() throws {
    let mkv = try mkvWithLeadingTextStream()
    defer { try? FileManager.default.removeItem(atPath: mkv) }

    let ffmpeg = try FFmpeg(mkv)
    #expect(ffmpeg.subtitleTracks.keys.sorted() == [1, 2])
    #expect(ffmpeg.tracks.map(\.number) == [2, 3])
    #expect(ffmpeg.tracks.map(\.language) == ["fre", "und"])
    #expect(try ffmpegTracks(of: mkv) == internalTracks(of: mkv))
    #expect(try internalTracks(of: mkv) == [2: "en,fre", 3: "en"])
}

private let mkvmerge = ["/opt/homebrew/bin/mkvmerge", "/usr/local/bin/mkvmerge"].first {
    FileManager.default.isExecutableFile(atPath: $0)
}

/// FFmpeg tags a Matroska stream with its Language alone, so a track whose LanguageBCP47 says more, or
/// that has no Language, would otherwise be recognized in other languages than with the internal decoder.
@Test(.enabled(if: mkvmerge != nil, "needs mkvmerge"))
func ffmpegTakesTheMatroskaLanguageAsTheInternalDecoderDoes() throws {
    let directory = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let mkv = "\(directory)/languages.mkv"
    let sup = TestFilePaths.sup.path
    let process = Process()
    let tool = try #require(mkvmerge)
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = ["-q", "-o", mkv, "--language", "0:pt-BR", sup, "--language", "0:und", sup]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)

    #expect(try FFmpeg(mkv).tracks.map(\.language) == ["pt-BR", "und"])
    #expect(try ffmpegTracks(of: mkv) == internalTracks(of: mkv))
    #expect(try internalTracks(of: mkv) == [1: "en,pt-BR", 2: "en"])
}

/// Streams the container does not number, or numbers alike, are numbered by stream index.
@Test func streamsWithoutDistinctContainerNumbersAreNumberedByStreamIndex() {
    #expect(FFmpeg.trackNumbers(for: [0, 2], containerNumbers: [0: 5, 1: 6, 2: 7]) == [0: 5, 2: 7])
    #expect(FFmpeg.trackNumbers(for: [0, 2], containerNumbers: [0: 5, 2: 5]) == [0: 0, 2: 2])
    #expect(FFmpeg.trackNumbers(for: [0, 2], containerNumbers: [0: 5]) == [0: 0, 2: 2])
    #expect(FFmpeg.trackNumbers(for: [1], containerNumbers: [1: -1]) == [1: 1])
    #expect(FFmpeg.trackNumbers(for: [0], containerNumbers: [:]) == [0: 0])
}

/// Both decoders write the same SRT files for the same input.
@Test func bothDecodersWriteTheSameFiles() async throws {
    let mkv = try mkvWithLeadingTextStream()
    defer { try? FileManager.default.removeItem(atPath: mkv) }

    var written: [[String]] = []
    for extra in [[], ["--ffmpeg-decoder"]] {
        let directory = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var runner = try macSubtitleOCR.parse([mkv, directory] + extra)
        try await runner.run()
        try written.append(FileManager.default.contentsOfDirectory(atPath: directory).sorted())
    }
    #expect(written[0] == ["track_2.srt", "track_3.srt"])
    #expect(written[1] == written[0])
}

/// Writes a Matroska file holding a SubRip stream, with no packets, followed by sintel.mks's PGS stream
/// tagged French and its VobSub stream tagged `und`. The muxer numbers the tracks 1, 2 and 3.
private func mkvWithLeadingTextStream() throws -> String {
    let input = TestFilePaths.mkv.path
    let output = URL.temporaryDirectory.appendingPathComponent("macSubtitleOCRTests-\(UUID().uuidString).mkv").path

    var inputContext: UnsafeMutablePointer<AVFormatContext>?
    try check(avformat_open_input(&inputContext, input, nil, nil), "Opening \(input)")
    defer { avformat_close_input(&inputContext) }
    try check(avformat_find_stream_info(inputContext, nil), "Reading stream info")
    let inputStreams = Int(inputContext!.pointee.nb_streams)
    try #require(inputStreams == 2)

    var outputContext: UnsafeMutablePointer<AVFormatContext>?
    try check(avformat_alloc_output_context2(&outputContext, nil, "matroska", output), "Allocating the muxer")
    defer { avformat_free_context(outputContext) }

    let text = try #require(avformat_new_stream(outputContext, nil))
    text.pointee.codecpar.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
    text.pointee.codecpar.pointee.codec_id = AV_CODEC_ID_SUBRIP
    text.pointee.time_base = AVRational(num: 1, den: 1000)
    for (i, language) in zip(0 ..< inputStreams, ["fre", "und"]) {
        let source = inputContext!.pointee.streams[i]!
        let copy = try #require(avformat_new_stream(outputContext, nil))
        try check(avcodec_parameters_copy(copy.pointee.codecpar, source.pointee.codecpar), "Copying parameters")
        copy.pointee.codecpar.pointee.codec_tag = 0
        copy.pointee.time_base = source.pointee.time_base
        try check(av_dict_set(&copy.pointee.metadata, "language", language, 0), "Tagging the language")
    }

    try check(avio_open(&outputContext!.pointee.pb, output, AVIO_FLAG_WRITE), "Opening \(output)")
    defer { avio_closep(&outputContext!.pointee.pb) }
    try check(avformat_write_header(outputContext, nil), "Writing the header")

    var packet = av_packet_alloc()
    defer { av_packet_free(&packet) }
    while av_read_frame(inputContext, packet) >= 0 {
        let index = Int(packet!.pointee.stream_index)
        packet!.pointee.stream_index = Int32(index + 1)
        av_packet_rescale_ts(packet, inputContext!.pointee.streams[index]!.pointee.time_base,
                             outputContext!.pointee.streams[index + 1]!.pointee.time_base)
        try check(av_interleaved_write_frame(outputContext, packet), "Writing a packet")
    }
    try check(av_write_trailer(outputContext), "Writing the trailer")
    return output
}

private func check(_ result: Int32, _ what: String) throws {
    try #require(result >= 0, "\(what) failed with \(result)")
}
#endif
