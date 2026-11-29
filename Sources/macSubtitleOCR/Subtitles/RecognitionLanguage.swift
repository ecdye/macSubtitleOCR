//
// RecognitionLanguage.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/28/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Foundation
import Vision

/// Turns the language a subtitle track is tagged with into one Vision recognizes.
///
/// Containers store a track's language as an ISO 639-2 code, in either its bibliographic (`fre`, `ger`,
/// `chi`) or its terminology (`fra`, `deu`, `zho`) form, as an ISO 639-1 code (VobSub idx), or as a
/// BCP 47 tag (Matroska's LanguageBCP47). Vision's `recognitionLanguages` takes only the identifiers it
/// lists as supported, such as `en-US`, `fr-FR`, `pt-BR` and `zh-Hans`, and ignores anything else.
enum RecognitionLanguage {
    /// The languages Vision's accurate recognizer recognizes on this Mac, as it names them.
    ///
    /// The list grows with each macOS release, so it is asked for, not written down. It is read from the
    /// accurate recognizer, which supports every language the fast one does and more. The macOS 15
    /// `RecognizeTextRequest` lists the same languages, so one list serves both APIs.
    ///
    /// Vision is asked once, the first time the list is used; a `static let` is initialized exactly once even
    /// when several threads reach it together. The CLI reads it before it starts recognizing (see
    /// `macSubtitleOCR.run()`), so the query never runs alongside recognition.
    static let supported: [String] = query(.accurate, fallback: fallback)

    /// The languages Vision's fast recognizer (`--fast-mode`) recognizes on this Mac, a few Latin script
    /// languages. Asked for once, like `supported`, and before recognition starts.
    static let supportedFast: [String] = query(.fast, fallback: fastFallback)

    /// The languages the recognizer `--fast-mode` picks recognizes.
    static func supported(fastMode: Bool) -> [String] {
        fastMode ? supportedFast : supported
    }

    private static func query(_ level: VNRequestTextRecognitionLevel, fallback: [String]) -> [String] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = level
        let languages = (try? request.supportedRecognitionLanguages()) ?? []
        return languages.isEmpty ? fallback : languages
    }

    /// For when Vision cannot be asked: the languages the accurate recognizer has listed since before
    /// macOS 14, the oldest this runs on, so none of them is one this Mac might lack.
    static let fallback = [
        "en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR", "zh-Hans", "zh-Hant", "yue-Hans", "yue-Hant",
        "ko-KR", "ja-JP", "ru-RU", "uk-UA"
    ]

    /// For when Vision cannot be asked about the fast recognizer: the languages it has listed since before
    /// macOS 14.
    static let fastFallback = ["en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR"]

    /// What `-l` gives when none of the languages asked for can be recognized: English, the option's default.
    static let defaultLanguage = "en"

    /// The languages `option`, the value of `-l`, asks for, written as Vision names them, with a warning for
    /// each one left out.
    ///
    /// Each comma-separated value is mapped as a track's language is, by `identifier(for:supported:)`, so
    /// `eng`, `en` and `en-US` all become `en-US`, the identifier Vision lists, and a language asked for
    /// twice is passed once. A value Vision does not recognize at the recognition level in use is left out,
    /// rather than passed on for Vision to ignore or fail on. `accurate` is what the accurate recognizer
    /// supports; when it differs from `supported`, `--fast-mode` is on, and a language only the accurate
    /// recognizer supports is said to need accurate mode. If nothing is left, `defaultLanguage` is used.
    static func requested(_ option: String, supported: [String],
                          accurate: [String]? = nil) -> (identifiers: [String], warnings: [String]) {
        var identifiers: [String] = []
        var warnings: [String] = []
        for value in option.split(separator: ",") {
            let value = value.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { continue }
            if let identifier = identifier(for: value, supported: supported) {
                if !identifiers.contains(identifier) {
                    identifiers.append(identifier)
                }
            } else if let accurate, accurate != supported, identifier(for: value, supported: accurate) != nil {
                warnings.append("Language '\(value)' is not supported in fast mode, leaving it out")
            } else {
                warnings.append("Language '\(value)' is not supported by Vision, leaving it out")
            }
        }
        if identifiers.isEmpty, let fallback = identifier(for: defaultLanguage, supported: supported)
            ?? supported.first {
            warnings.append("No supported language given with --languages, using \(fallback)")
            identifiers.append(fallback)
        }
        return (identifiers, warnings)
    }

    /// The tags that say a track has no single language: undetermined, multiple, no linguistic content and
    /// uncoded languages.
    private static let unspecified: Set = ["und", "mul", "zxx", "mis"]

    /// The identifier in `supported` for the language `tag` names, or `nil` if it names none of them.
    ///
    /// The tag is first canonicalized, which turns ISO 639-2 codes into ISO 639-1 (`fre` and `fra` into
    /// `fr`), then matched to a supported identifier of the same language. Where Vision has several for a
    /// language, the one sharing the tag's script, then its region, wins, filling in the likely script and
    /// region of a bare language: `zh`, `chi` and `zho` become `zh-Hans` (Simplified, the default for
    /// Chinese), while `zh-TW`, `zh-HK` and `zh-Hant` become `zh-Hant`. A language Vision has only one
    /// identifier for takes it whatever the region, so `pt-PT` still becomes `pt-BR`. A tag that is already
    /// one of Vision's identifiers is kept as it is; otherwise canonicalizing makes `nor` and `no` Bokmål,
    /// `nb-NO`, the form most written Norwegian takes.
    static func identifier(for tag: String, supported: [String] = supported) -> String? {
        let tag = tag.trimmingCharacters(in: .whitespaces)
        let primary = tag.prefix { $0 != "-" && $0 != "_" }.lowercased()
        // qaa-qtz are reserved for local use, so they say nothing about the language either.
        guard !primary.isEmpty, !unspecified.contains(primary), !("qaa" ... "qtz").contains(primary) else {
            return nil
        }
        // Canonicalizing would turn some of Vision's own identifiers into others, such as `no-NO` into `nb-NO`.
        let written = tag.replacingOccurrences(of: "_", with: "-")
        if let exact = supported.first(where: { $0.caseInsensitiveCompare(written) == .orderedSame }) {
            return exact
        }

        let language = Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: tag))
        guard let code = language.languageCode else { return nil }
        let likely = Locale.Language(identifier: language.maximalIdentifier)

        var best: (identifier: String, score: Int)?
        for identifier in supported {
            let candidate = Locale.Language(identifier: identifier)
            guard candidate.languageCode == code else { continue }
            let full = Locale.Language(identifier: candidate.maximalIdentifier)
            var score = 0
            if full.script != nil, full.script == likely.script {
                score += 2
            }
            if full.region != nil, full.region == likely.region {
                score += 1
            }
            if score > best?.score ?? -1 {
                best = (identifier, score)
            }
        }
        return best?.identifier
    }
}
