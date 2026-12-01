//
// macSubtitleOCRFileHandler.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 10/17/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import Foundation

struct macSubtitleOCRFileHandler {
    private let outputDirectory: URL
    /// The base name of the output files, from `--output-name`, or nil to name them `track_N`.
    private let outputName: String?
    /// The output files written so far, so that one an earlier run left is not taken for one of them.
    private let written = WrittenFiles()

    /// Creates nothing: the output directory is made when the first file is written into it, so a run that
    /// fails before writing anything, such as one whose input is missing, leaves no directory behind.
    init(outputDirectory: String, outputName: String? = nil) {
        self.outputDirectory = URL(fileURLWithPath: outputDirectory)
        self.outputName = outputName
    }

    /// Throws if the output directory is a file, which nothing could be written into, so that the run fails
    /// before recognizing anything rather than when the first file is written. Creates nothing.
    func checkOutputDirectory() throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: outputDirectory.path, isDirectory: &isDirectory),
           !isDirectory.boolValue {
            throw macSubtitleOCRError.invalidOutputDirectory("\(outputDirectory.path) is not a directory")
        }
    }

    /// Writes the SRT of `result`, and its JSON too when `json` is set.
    ///
    /// A track with no cue to write fails rather than leaving an empty SRT, or a JSON with no SRT beside
    /// it, that a script could take for a track with no dialogue: the files are written together or not
    /// at all.
    func saveFiles(for result: macSubtitleOCRResult, json: Bool) throws {
        guard !SRT(subtitles: result.srt).isEmpty else {
            throw macSubtitleOCRError.noRecognizedText
        }
        try saveSRTFile(for: result)
        if json {
            try saveJSONFile(for: result)
        }
        // An earlier run's JSON beside this run's SRT would read as the JSON of the same recognition.
        reportStaleFiles(for: result.trackNumber)
    }

    func saveSRTFile(for result: macSubtitleOCRResult) throws {
        if result.srt.isEmpty {
            return
        }
        let srtFilePath = outputDirectory.appendingPathComponent("\(baseName(for: result.trackNumber)).srt")
        let srt = SRT(subtitles: result.srt.sorted { $0.index < $1.index })
        try createOutputDirectory()
        try srt.write(toFileAt: srtFilePath)
        written.insert(srtFilePath)
    }

    func saveJSONFile(for result: macSubtitleOCRResult) throws {
        let jsonResults = result.json.sorted { $0.index < $1.index }.map { jsonResult in
            var image: [String: Any] = [
                "image": jsonResult.index,
                "lines": jsonResult.lines.map { line in
                    [
                        "text": line.text,
                        "confidence": line.confidence,
                        "x": line.x,
                        "width": line.width,
                        "y": line.y,
                        "height": line.height,
                        "alternates": line.alternates
                    ] as [String: Any]
                },
                "text": jsonResult.text
            ]
            // Only forced subtitles are marked, so the JSON of a track with none is as it was.
            if result.forcedIndices.contains(jsonResult.index) {
                image["forced"] = true
            }
            return image
        }

        let jsonData = try JSONSerialization.data(withJSONObject: jsonResults, options: [.prettyPrinted, .sortedKeys])
        let jsonString = String(data: jsonData, encoding: .utf8) ?? "[]"
        let jsonFilePath = outputDirectory.appendingPathComponent("\(baseName(for: result.trackNumber)).json")
        try createOutputDirectory()
        try jsonString.write(to: jsonFilePath, atomically: true, encoding: .utf8)
        written.insert(jsonFilePath)
    }

    /// Warns of each output file of track `trackNumber` that is in the output directory but was not
    /// written by this run, as when the track failed, had no forced subtitles with `--forced-only`, or was
    /// written without `--json` this time.
    ///
    /// Left unmentioned, they would read as this run's results. They are not removed: the names are not
    /// only ever ours, as `--output-name` can name a file the user made, such as a subtitle beside a video.
    func reportStaleFiles(for trackNumber: Int) {
        for file in staleFiles(for: trackNumber) {
            Diagnostics.report("Warning: \(file.path) is left from an earlier run, this run did not write it")
        }
    }

    /// The output files of track `trackNumber` that are in the output directory but were not written by
    /// this run. See `reportStaleFiles(for:)`.
    func staleFiles(for trackNumber: Int) -> [URL] {
        let base = outputDirectory.appendingPathComponent(baseName(for: trackNumber))
        return ["srt", "json"].map { base.appendingPathExtension($0) }.filter { file in
            !written.contains(file) && FileManager.default.fileExists(atPath: file.path)
        }
    }

    private func createOutputDirectory() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    }

    /// The name, without extension, of the output files of track `trackNumber`.
    func baseName(for trackNumber: Int) -> String {
        Self.baseName(for: trackNumber, outputName: outputName)
    }

    /// The name, without extension, of the output files of track `trackNumber`, and of the directory its
    /// `--save-images` images are written to: `outputName`, from `--output-name`, or else `track_N`.
    static func baseName(for trackNumber: Int, outputName: String?) -> String {
        outputName ?? "track_\(trackNumber)"
    }
}

/// The files a run has written, shared by every copy of its `macSubtitleOCRFileHandler`.
private final class WrittenFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String> = []

    func insert(_ url: URL) {
        lock.withLock { _ = paths.insert(url.standardizedFileURL.path) }
    }

    func contains(_ url: URL) -> Bool {
        lock.withLock { paths.contains(url.standardizedFileURL.path) }
    }
}
