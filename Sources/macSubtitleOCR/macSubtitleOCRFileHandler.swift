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

    init(outputDirectory: String, outputName: String? = nil) throws {
        self.outputDirectory = URL(fileURLWithPath: outputDirectory)
        self.outputName = outputName
        try FileManager.default.createDirectory(
            at: self.outputDirectory,
            withIntermediateDirectories: true,
            attributes: nil)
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
    }

    func saveSRTFile(for result: macSubtitleOCRResult) throws {
        if result.srt.isEmpty {
            return
        }
        let srtFilePath = outputDirectory.appendingPathComponent("\(baseName(for: result.trackNumber)).srt")
        let srt = SRT(subtitles: result.srt.sorted { $0.index < $1.index })
        try srt.write(toFileAt: srtFilePath)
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
        try jsonString.write(to: jsonFilePath, atomically: true, encoding: .utf8)
    }

    /// The name, without extension, of the output files of track `trackNumber`.
    func baseName(for trackNumber: Int) -> String {
        outputName ?? "track_\(trackNumber)"
    }
}
