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
    /// The languages Vision recognizes, as it names them.
    ///
    /// Read from the accurate recognizer, which supports every language the fast one does and more. The
    /// macOS 15 `RecognizeTextRequest` lists the same languages, so one list serves both APIs.
    static let supported: [String] = {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = .accurate
        if let languages = try? request.supportedRecognitionLanguages(), !languages.isEmpty {
            return languages
        }
        return fallback
    }()

    /// What Vision listed on macOS 26, for when it cannot be asked.
    static let fallback = [
        "en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR", "zh-Hans", "zh-Hant", "yue-Hans", "yue-Hant",
        "ko-KR", "ja-JP", "ru-RU", "uk-UA", "th-TH", "vi-VT", "ar-SA", "ars-SA", "tr-TR", "id-ID", "cs-CZ",
        "da-DK", "nl-NL", "no-NO", "nn-NO", "nb-NO", "ms-MY", "pl-PL", "ro-RO", "sv-SE", "fi-FI", "hi-IN",
        "mr-IN"
    ]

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
