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
            help: ArgumentHelp("Maximum number of threads to use for OCR", valueName: "n"))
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

    func validate() throws {
        guard maxThreads >= 1 else {
            throw ValidationError("--max-threads must be at least 1")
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
