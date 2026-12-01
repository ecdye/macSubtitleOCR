//
// macSubtitleOCROptions.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 10/24/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import Foundation

struct Options: ParsableArguments {
    @Option(wrappedValue: "en", name: [.customShort("l"), .long],
            help: ArgumentHelp(
                "Comma-separated list of languages for OCR",
                discussion: """
                Accepts ISO 639-1 (en), ISO 639-2 (eng, fre, fra) and BCP 47 (en-US, zh-Hant, pt-BR) codes, \
                each mapped to the identifier Vision uses for it (en becomes en-US). A language Vision \
                cannot recognize, or cannot recognize in fast mode, is left out with a warning.
                """,
                valueName: "l"))
    var languages: String

    @Option(wrappedValue: ProcessInfo.processInfo.activeProcessorCount, name: [.customShort("t"), .long],
            help: ArgumentHelp("Maximum number of subtitles to recognize at once", valueName: "n"))
    var maxThreads: Int

    @Option(name: [.customShort("w"), .long],
            help: ArgumentHelp("Comma-separated list of custom words to recognize", valueName: "w"))
    var customWords: String?

    /// Images are inverted before OCR by default, so the usually light subtitle text reads as dark ink on a
    /// light background. Despite its name, this flag turns that inversion off.
    @Flag(name: [.customShort("i"), .long],
          help: "Don't invert images before OCR (they are inverted by default)")
    var invert = false

    @Flag(name: [.customShort("s"), .long], help: "Save extracted subtitle images to disk")
    var saveImages = false

    @Flag(name: [.customShort("j"), .long], help: "Save OCR results as raw JSON files")
    var json = false

    #if FFMPEG
    @Flag(name: [.customShort("f"), .long], help: "Use FFmpeg decoder")
    var ffmpegDecoder = false
    #endif

    @Flag(help: "Only OCR forced subtitles, such as translations of signs or foreign dialogue")
    var forcedOnly = false

    @Flag(help: "Disable correction of 'l' to 'I' in OCR results")
    var disableICorrection = false

    @Option(name: .customLong("track"), parsing: .singleValue,
            help: ArgumentHelp(
                "Only OCR these tracks (comma-separated, may be repeated)",
                discussion: """
                Takes the numbers the output files are named with, track_N.srt, so that the same number \
                selects the same track with either decoder. The other tracks are not decoded at all. A number \
                the input has no track for is an error that lists the tracks it has.
                """,
                valueName: "n"),
            transform: Options.trackNumbers)
    var trackLists: [[Int]] = []

    @Option(help: ArgumentHelp(
        "Name the output files <name>.srt (and <name>.json) instead of track_N",
        discussion: """
        A file name, not a path: the files are written in the output directory. A trailing .srt is dropped, \
        so movie.en.srt and movie.en both give movie.en.srt. Only allowed when exactly one track is \
        processed, the input's only track or the one --track selects.
        """,
        valueName: "name"))
    var outputName: String?

    /// Nil, when neither `--progress` nor `--no-progress` is given, shows progress only on a terminal.
    @Flag(inversion: .prefixedNo, help: ArgumentHelp(
        "Show how many subtitles of each track are done, on standard error",
        discussion: """
        By default progress is shown only when standard error is an interactive terminal, TERM is not dumb \
        and CI is not set, so it never reaches a pipe, a file or a CI log. --progress shows it anyway and \
        --no-progress never does. It does not change the output files.
        """))
    var progress: Bool?

    /// The tracks `--track` selects, or nil to process every track.
    var tracks: Set<Int>? {
        trackLists.isEmpty ? nil : Set(trackLists.joined())
    }

    /// The base name of the output files `--output-name` gives, with a trailing `.srt` dropped.
    var outputBaseName: String? {
        guard let outputName else { return nil }
        return outputName.lowercased().hasSuffix(".srt") ? String(outputName.dropLast(4)) : outputName
    }

    func validate() throws {
        guard maxThreads >= 1 else {
            throw ValidationError("--max-threads must be at least 1")
        }
        if let outputName {
            guard let name = outputBaseName, !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                throw ValidationError("--output-name must be a file name, not a path or empty: '\(outputName)'")
            }
            if let tracks, tracks.count > 1 {
                throw ValidationError("--output-name names the files of one track, but --track selects "
                    + "\(tracks.count): \(tracks.sorted().map(String.init).joined(separator: ", "))")
            }
        }
    }

    /// The track numbers of one `--track` value, such as `3` or `2,4`.
    static func trackNumbers(_ value: String) throws -> [Int] {
        try value.split(separator: ",", omittingEmptySubsequences: false).map { part in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let number = Int(trimmed), number >= 0 else {
                throw ValidationError("--track takes track numbers of 0 or more, separated by commas, "
                    + "not '\(value)'")
            }
            return number
        }
    }
}

struct ExperimentalOptions: ParsableArguments {
    @Flag(help: "Force old API (experimental)")
    var forceOldAPI = false

    @Flag(help: "Save extracted subtitle file to disk (experimental)")
    var saveSubtitleFile = false

    @Flag(help: "Enable fast mode (experimental)")
    var fastMode = false

    @Flag(help: "Disable language correction (experimental)")
    var disableLanguageCorrection = false
}
