//
// OutputFilesTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 12/1/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #226: the output directory was made before the input was even opened, so a run that failed
// left an empty one behind; a track that wrote nothing left an earlier run's files looking fresh;
// --save-images ignored --output-name; and an error not caught as a macSubtitleOCRError printed only
// "The operation couldn't be completed".

// MARK: - Helpers

/// The reports made while running `body`, in order. See `DiagnosticsTests`.
private nonisolated(nonsending) func reports(during body: nonisolated(nonsending) () async throws -> Void) async rethrows
    -> [String] {
    let collected = Reports()
    try await Diagnostics.$sink.withValue({ collected.append($0) }, operation: body)
    return collected.all
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    var all: [String] {
        lock.withLock { messages }
    }

    func append(_ message: String) {
        lock.withLock { messages.append(message) }
    }
}

private var decoders: [[String]] {
    #if FFMPEG
    [[], ["--ffmpeg-decoder"]]
    #else
    [[]]
    #endif
}

/// Runs the command with `arguments`, returning whether it failed and the reports it made.
private func run(_ arguments: [String]) async throws -> (failed: Bool, reports: [String]) {
    var failed = false
    let reports = try await reports {
        var runner = try macSubtitleOCR.parse(arguments + ["--no-progress"])
        do {
            try await runner.run()
        } catch let error as ExitCode {
            #expect(error == .failure)
            failed = true
        }
    }
    return (failed, reports)
}

/// A path in a new temporary directory that does not exist yet.
private func missingOutputDirectory() throws -> URL {
    try URL(fileURLWithPath: makeOutputDirectory()).appendingPathComponent("output")
}

/// Writes an earlier run's `names` into `directory`, each holding "earlier".
private func writeEarlierFiles(_ names: [String], in directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for name in names {
        try Data("earlier".utf8).write(to: directory.appendingPathComponent(name))
    }
}

private func contents(of name: String, in directory: URL) throws -> String {
    try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
}

private func staleWarning(_ name: String, in directory: URL) -> String {
    "Warning: \(directory.appendingPathComponent(name).path) is left from an earlier run, this run did not write it"
}

// MARK: - Output directory

@Test(arguments: decoders)
func missingInputLeavesNoOutputDirectory(decoder: [String]) async throws {
    let output = try missingOutputDirectory()
    defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
    let input = output.deletingLastPathComponent().appendingPathComponent("missing.sup").path

    let result = try await run([input, output.path] + decoder)
    #expect(result.failed)
    #expect(!FileManager.default.fileExists(atPath: output.path))
}

/// --output-name names the files of one track, so on an input with two it fails before anything is written.
@Test(arguments: decoders)
func outputNameOnSeveralTracksLeavesNoOutputDirectory(decoder: [String]) async throws {
    let output = try missingOutputDirectory()
    defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }

    let result = try await run([TestFilePaths.mkv.path, output.path, "--output-name", "movie"] + decoder)
    #expect(result.failed)
    #expect(result.reports.last?.contains("choose one with --track") == true)
    #expect(!FileManager.default.fileExists(atPath: output.path))
}

/// A track with no forced subtitles writes nothing, so nothing is created for it.
@Test(arguments: decoders)
func trackWritingNothingLeavesNoOutputDirectory(decoder: [String]) async throws {
    let output = try missingOutputDirectory()
    defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }

    let result = try await run([TestFilePaths.sup.path, output.path, "--forced-only"] + decoder)
    #expect(!result.failed)
    #expect(!FileManager.default.fileExists(atPath: output.path))
}

/// An output directory that is a file fails the run before anything is recognized, rather than once the
/// first file is written.
@Test func outputDirectoryThatIsAFileFailsBeforeRecognizing() async throws {
    let output = try missingOutputDirectory()
    defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
    try Data().write(to: output)

    let result = try await run([TestFilePaths.sup.path, output.path])
    #expect(result.failed)
    #expect(result.reports == ["Error: \(output.path) is not a directory, exiting..."])
}

/// The directory, and any directory above it, is made when the first file is written.
@Test func outputDirectoryIsMadeOnFirstWrite() throws {
    let output = try missingOutputDirectory().appendingPathComponent("nested")
    defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent().deletingLastPathComponent()) }
    let handler = macSubtitleOCRFileHandler(outputDirectory: output.path)
    #expect(!FileManager.default.fileExists(atPath: output.path))

    let subtitle = Subtitle(index: 1, text: "Hello", startTimestamp: 0, endTimestamp: 1)
    let json = SubtitleJSONResult(index: 1, lines: [], text: "Hello")
    try handler.saveFiles(for: macSubtitleOCRResult(trackNumber: 3, srt: [subtitle], json: [json]), json: true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).sorted() == ["track_3.json", "track_3.srt"])
}

// MARK: - Files left by an earlier run

/// A track with no forced subtitles writes nothing: the files an earlier run wrote for it are left as they
/// are, with a warning naming each.
@Test(arguments: decoders)
func earlierFilesOfATrackWritingNothingAreReported(decoder: [String]) async throws {
    let output = try URL(fileURLWithPath: makeOutputDirectory())
    defer { try? FileManager.default.removeItem(at: output) }
    try writeEarlierFiles(["track_0.srt", "track_0.json", "track_1.srt"], in: output)

    let result = try await run([TestFilePaths.sup.path, output.path, "--forced-only", "--json"] + decoder)
    #expect(!result.failed)
    #expect(result.reports.contains(staleWarning("track_0.srt", in: output)))
    #expect(result.reports.contains(staleWarning("track_0.json", in: output)))
    // Only the files of the tracks the input has are its.
    #expect(!result.reports.contains { $0.contains("track_1.srt") })
    #expect(try contents(of: "track_0.srt", in: output) == "earlier")
    #expect(try contents(of: "track_0.json", in: output) == "earlier")
}

/// A track that fails writes nothing either.
@Test(arguments: decoders)
func earlierFilesOfAFailedTrackAreReported(decoder: [String]) async throws {
    let output = try URL(fileURLWithPath: makeOutputDirectory())
    defer { try? FileManager.default.removeItem(at: output) }
    try writeEarlierFiles(["movie.srt"], in: output)
    let sup = try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.sup.path)).prefix(3000)
    let input = output.appendingPathComponent("cut.sup")
    try sup.write(to: input)

    let result = try await run([input.path, output.path, "--output-name", "movie.srt"] + decoder)
    #expect(result.failed)
    #expect(result.reports.contains(staleWarning("movie.srt", in: output)))
    #expect(try contents(of: "movie.srt", in: output) == "earlier")
}

/// An earlier run's JSON beside an SRT written without --json is not this run's, while the files written
/// over are.
@Test func earlierJSONBesideANewSRTIsReported() async throws {
    let output = try URL(fileURLWithPath: makeOutputDirectory())
    defer { try? FileManager.default.removeItem(at: output) }
    try writeEarlierFiles(["movie.srt", "movie.json"], in: output)
    let handler = macSubtitleOCRFileHandler(outputDirectory: output.path, outputName: "movie")
    let subtitle = Subtitle(index: 1, text: "Hello", startTimestamp: 0, endTimestamp: 1)
    let json = SubtitleJSONResult(index: 1, lines: [], text: "Hello")
    let result = macSubtitleOCRResult(trackNumber: 2, srt: [subtitle], json: [json])

    let withoutJSON = try await reports { try handler.saveFiles(for: result, json: false) }
    #expect(withoutJSON == [staleWarning("movie.json", in: output)])
    #expect(try contents(of: "movie.json", in: output) == "earlier")

    let withJSON = try await reports { try handler.saveFiles(for: result, json: true) }
    #expect(withJSON.isEmpty)
    #expect(handler.staleFiles(for: 2).isEmpty)
}

// MARK: - Images

/// --save-images writes into a directory named as the SRT is, so two inputs given their own
/// --output-name do not write over each other's images.
@Test func imagesAreSavedUnderTheOutputName() async throws {
    let output = try makeOutputDirectory()
    defer { try? FileManager.default.removeItem(atPath: output) }
    let subtitle = try renderedSubtitle("Hello", index: 3)
    let settings = SubtitleProcessor.Settings(saveImages: true, outputDirectory: output, outputName: "movie.en")
    _ = try await SubtitleProcessor(for: [subtitle], from: 0, in: "en", with: settings).process()

    #expect(try FileManager.default.contentsOfDirectory(atPath: "\(output)/images") == ["movie.en"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: "\(output)/images/movie.en") == ["subtitle_3.png"])
}

// MARK: - Errors

private let everyError: [macSubtitleOCRError] = [
    .fileReadError("read"), .fileCreationError, .fileWriteError, .ffmpegError("ffmpeg"), .invalidInputFile("input"),
    .invalidRLE("rle"), .invalidODSDataLength(length: 3), .invalidPDSDataLength(length: 4),
    .invalidODSDimensions("ods"), .invalidVobSubSubpicture("vobsub"), .invalidOutputDirectory("output"),
    .invalidTrackSelection("track"),
    .unsupportedContentEncoding("encoding"), .contentDecodingFailed("decoding"), .noSubtitles, .noRecognizedText
]

/// Every error prints what went wrong, however it is caught.
@Test(arguments: everyError)
func errorIsDescribedWhereverItIsCaught(error: macSubtitleOCRError) {
    let caught: any Error = error
    #expect(caught.localizedDescription == error.description)
    #expect(!caught.localizedDescription.contains("couldn’t be completed"))
}

// MARK: - Help

/// The input's help names the formats this build reads.
@Test func inputHelpNamesTheFormatsOfThisBuild() {
    let help = macSubtitleOCR.helpMessage(columns: 1000)
    #expect(help.contains(".sup, .sub, .idx, .mkv, .mks"))
    #if FFMPEG
    #expect(help.contains("with --ffmpeg-decoder, also"))
    #else
    #expect(!help.contains("ffmpeg"))
    #endif
}
