//
// TrackSelectionTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #46: every track was always recognized and written as track_N, so a script wanting one track had
// to wait for all of them and then rename its file.

// MARK: - Options

@Test(arguments: [
    (["--track", "2"], [2]),
    (["--track", "1,2"], [1, 2]),
    (["--track", "1", "--track", "2"], [1, 2]),
    (["--track", " 0 , 3"], [0, 3]),
    (["--track=4,4"], [4])
])
func trackOptionTakesCommaSeparatedAndRepeatedNumbers(arguments: [String], expected: [Int]) throws {
    let command = try macSubtitleOCR.parse(["input.mkv", "output"] + arguments)
    #expect(command.options.tracks == Set(expected))
}

@Test func noTrackOptionSelectsEveryTrack() throws {
    #expect(try macSubtitleOCR.parse(["input.mkv", "output"]).options.tracks == nil)
}

@Test(arguments: ["x", "1,", "1,,2", "-1", "1.5"])
func invalidTrackNumbersAreRejected(value: String) {
    let error = #expect(throws: (any Error).self) { try macSubtitleOCR.parse(["input.mkv", "output", "--track=\(value)"]) }
    let message = error.map { macSubtitleOCR.message(for: $0) } ?? ""
    #expect(message.contains("--track takes track numbers"))
}

@Test(arguments: [("movie.en", "movie.en"), ("movie.en.srt", "movie.en"), ("Movie.SRT", "Movie"), ("a.json", "a.json")])
func outputNameDropsATrailingSRTExtension(name: String, expected: String) throws {
    let command = try macSubtitleOCR.parse(["input.sup", "output", "--output-name", name])
    #expect(command.options.outputBaseName == expected)
}

@Test(arguments: ["", ".srt", "dir/movie", "/tmp/movie.srt", ".", ".."])
func outputNameMustBeAFileName(name: String) {
    let error = #expect(throws: (any Error).self) {
        try macSubtitleOCR.parse(["input.sup", "output", "--output-name", name])
    }
    let message = error.map { macSubtitleOCR.message(for: $0) } ?? ""
    #expect(message.contains("--output-name must be a file name"))
}

@Test func outputNameWithSeveralSelectedTracksIsRejected() {
    let error = #expect(throws: (any Error).self) {
        try macSubtitleOCR.parse(["input.mkv", "output", "--track", "2,1", "--output-name", "movie"])
    }
    let message = error.map { macSubtitleOCR.message(for: $0) } ?? ""
    #expect(message.contains("--track selects 2: 1, 2"))
}

@Test func outputNameWithOneSelectedTrackIsAccepted() throws {
    let command = try macSubtitleOCR.parse(["input.mkv", "output", "--track", "2", "--output-name", "movie"])
    #expect(command.options.tracks == [2])
    #expect(command.options.outputBaseName == "movie")
}

// MARK: - Selecting from the input's tracks

@Test func everyTrackIsSelectedByDefault() throws {
    #expect(try macSubtitleOCR.selectTracks(nil, outputName: nil, from: [1, 2, 5]) == [1, 2, 5])
    #expect(try macSubtitleOCR.selectTracks([5], outputName: nil, from: [1, 2, 5]) == [5])
    #expect(try macSubtitleOCR.selectTracks(nil, outputName: "movie", from: [0]) == [0])
    #expect(try macSubtitleOCR.selectTracks([2], outputName: "movie", from: [1, 2]) == [2])
}

@Test func unknownTrackIsAnErrorListingTheTracks() {
    #expect {
        try macSubtitleOCR.selectTracks([2, 3, 4], outputName: nil, from: [1, 2])
    } throws: { error in
        (error as? macSubtitleOCRError)?.description == "The input has no track 3, 4; its subtitle tracks are 1, 2"
    }
}

@Test func outputNameForAnInputWithSeveralTracksNeedsATrack() {
    #expect {
        try macSubtitleOCR.selectTracks(nil, outputName: "movie", from: [1, 2])
    } throws: { error in
        (error as? macSubtitleOCRError)?.description.contains("choose one with --track") == true
    }
}

/// An input with no tracks is left for the decoder to report, as it was before.
@Test func inputWithNoTracksSelectsNone() throws {
    #expect(try macSubtitleOCR.selectTracks([3], outputName: "movie", from: []).isEmpty)
}

@Test func vobSubDecodesOnlyTheSelectedStreams() throws {
    let sub = URL(fileURLWithPath: TestFilePaths.sub.path)
    let idx = sub.deletingPathExtension().appendingPathExtension("idx")
    var offered: [Int] = []
    let none = try VobSub(sub, idx) { offered = $0
        return []
    }
    #expect(offered == [0])
    #expect(none.tracks.isEmpty)
    #expect(try VobSub(sub, idx) { Set($0) }.tracks.map(\.index) == [0])
}

// MARK: - Running

/// The files a run of `arguments` after the input and the output directory writes, by name.
private func run(_ input: String, _ arguments: [String]) async throws -> [String: Data] {
    let directory = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    var runner = try macSubtitleOCR.parse([input, directory] + arguments)
    try await runner.run()
    var files: [String: Data] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: directory) {
        files[name] = try Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent(name))
    }
    return files
}

private var decoders: [[String]] {
    #if FFMPEG
    [[], ["--ffmpeg-decoder"]]
    #else
    [[]]
    #endif
}

@Test(arguments: decoders)
func selectedTrackIsWrittenAsInAFullRun(decoder: [String]) async throws {
    let all = try await run(TestFilePaths.mkv.path, decoder)
    #expect(all.keys.sorted() == ["track_1.srt", "track_2.srt"])
    let one = try await run(TestFilePaths.mkv.path, decoder + ["--track", "2"])
    #expect(one.keys.sorted() == ["track_2.srt"])
    #expect(one["track_2.srt"] == all["track_2.srt"])
}

@Test(arguments: decoders)
func outputNameNamesTheSRTAndJSON(decoder: [String]) async throws {
    let named = try await run(TestFilePaths.mkv.path, decoder + ["--track", "1", "--json", "--output-name", "movie.en.srt"])
    #expect(named.keys.sorted() == ["movie.en.json", "movie.en.srt"])
    let plain = try await run(TestFilePaths.mkv.path, decoder + ["--track", "1", "--json"])
    #expect(named["movie.en.srt"] == plain["track_1.srt"])
}

@Test(arguments: decoders)
func outputNameNeedsNoTrackForASingleTrackInput(decoder: [String]) async throws {
    #expect(try await run(TestFilePaths.sup.path, decoder + ["--output-name", "movie"]).keys.sorted() == ["movie.srt"])
}

@Test(arguments: decoders)
func trackTheInputDoesNotHaveFailsTheRun(decoder: [String]) async throws {
    for (input, track) in [(TestFilePaths.mkv.path, "3"), (TestFilePaths.sup.path, "1"), (TestFilePaths.sub.path, "1")] {
        let directory = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var runner = try macSubtitleOCR.parse([input, directory, "--track", track] + decoder)
        await #expect(throws: ExitCode.failure) { try await runner.run() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty)
    }
}

/// Every track would get the same name, so the run stops before any is recognized.
@Test(arguments: decoders)
func outputNameForSeveralTracksFailsTheRun(decoder: [String]) async throws {
    let directory = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    var runner = try macSubtitleOCR.parse([TestFilePaths.mkv.path, directory, "--output-name", "movie"] + decoder)
    await #expect(throws: ExitCode.failure) { try await runner.run() }
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty)
}

#if FFMPEG
@Test func ffmpegDecodesOnlyTheSelectedTracks() throws {
    var offered: [Int] = []
    let ffmpeg = try FFmpeg(TestFilePaths.mkv.path) { offered = $0
        return [2]
    }
    #expect(offered == [1, 2])
    #expect(ffmpeg.tracks.map(\.number) == [2])
    #expect(ffmpeg.bitmapStreamCount == 1)
}
#endif
