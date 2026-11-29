//
// RecognitionLanguageTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/28/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

@testable import macSubtitleOCR
import Testing

// Issue #190: track languages reached Vision as the container stores them, such as `eng` or `fre`, which
// it does not recognize, so a track's language had no effect and the English "I" correction never saw it.

/// What Vision's accurate recognizer listed on macOS 26. Each macOS lists its own, and older ones fewer, so
/// the mapping is tested against this list rather than the one the Mac running the tests gives.
private let visionLanguages = [
    "en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR", "zh-Hans", "zh-Hant", "yue-Hans", "yue-Hant",
    "ko-KR", "ja-JP", "ru-RU", "uk-UA", "th-TH", "vi-VT", "ar-SA", "ars-SA", "tr-TR", "id-ID", "cs-CZ",
    "da-DK", "nl-NL", "no-NO", "nn-NO", "nb-NO", "ms-MY", "pl-PL", "ro-RO", "sv-SE", "fi-FI", "hi-IN",
    "mr-IN"
]

/// Matroska and VobSub tags, ISO 639-2 in both forms, ISO 639-1 and BCP 47, and what Vision gets.
@Test(arguments: [
    ("eng", "en-US"), ("en", "en-US"), ("en-GB", "en-US"), ("EN", "en-US"),
    ("fre", "fr-FR"), ("fra", "fr-FR"), ("fr-CA", "fr-FR"),
    ("ger", "de-DE"), ("deu", "de-DE"),
    ("spa", "es-ES"), ("ita", "it-IT"), ("por", "pt-BR"), ("pt-BR", "pt-BR"), ("pt-PT", "pt-BR"),
    ("jpn", "ja-JP"), ("kor", "ko-KR"),
    ("chi", "zh-Hans"), ("zho", "zh-Hans"), ("zh", "zh-Hans"), ("zh-CN", "zh-Hans"),
    ("zh-Hant", "zh-Hant"), ("zh-TW", "zh-Hant"), ("zh-HK", "zh-Hant"), ("yue", "yue-Hant"),
    ("ara", "ar-SA"), ("rus", "ru-RU"), ("ukr", "uk-UA"),
    ("dut", "nl-NL"), ("nld", "nl-NL"), ("cze", "cs-CZ"), ("rum", "ro-RO"), ("may", "ms-MY"),
    ("swe", "sv-SE"), ("vie", "vi-VT"), ("nor", "nb-NO"), ("no-NO", "no-NO"), ("nno", "nn-NO"), ("nob", "nb-NO")
])
func trackLanguageIsWrittenAsVisionNamesIt(tag: String, identifier: String) {
    #expect(RecognitionLanguage.identifier(for: tag, supported: visionLanguages) == identifier)
}

/// Undetermined, multiple, private-use and unknown codes, and languages Vision cannot recognize.
@Test(arguments: ["", "und", "mul", "zxx", "mis", "qaa", "xyz", "tlh", "heb", "gre", "per", "sr-Latn"])
func trackLanguageVisionDoesNotRecognizeIsLeftOut(tag: String) {
    #expect(RecognitionLanguage.identifier(for: tag, supported: visionLanguages) == nil)
}

/// Every identifier Vision lists names itself, so the mapping never turns one into another.
@Test func visionIdentifiersAreKept() {
    for identifier in visionLanguages {
        #expect(RecognitionLanguage.identifier(for: identifier, supported: visionLanguages) == identifier)
    }
}

/// The list this Mac's Vision gives is usable: it has English, and each of its identifiers names itself.
@Test func visionListOnThisMacIsUsable() {
    let supported = RecognitionLanguage.supported
    #expect(supported.contains("en-US"))
    for identifier in supported {
        #expect(RecognitionLanguage.identifier(for: identifier, supported: supported) == identifier)
    }
}

/// The fallback names only languages every supported macOS recognizes, each as Vision names it.
@Test func fallbackIsVisionsOwnIdentifiers() {
    #expect(Set(RecognitionLanguage.fallback).isSubset(of: visionLanguages))
    #expect(RecognitionLanguage.fallback.contains("en-US"))
}

@Test func trackLanguageIsAddedAsVisionNamesIt() {
    let supported = visionLanguages
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: "ger", supported: supported) == "en,de-DE")
    #expect(macSubtitleOCR.recognitionLanguages("fr", adding: "chi", supported: supported) == "fr,zh-Hans")
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: "xyz", supported: supported) == "en")
}

/// What `-l` asked for is passed on as it was, and a track in a language it already holds adds nothing.
@Test(arguments: ["eng", "en", "en-US", "en-GB"])
func requestedLanguageIsNotRepeated(track: String) {
    let supported = visionLanguages
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: track, supported: supported) == "en")
    #expect(macSubtitleOCR.recognitionLanguages("fr,en-US", adding: track, supported: supported) == "fr,en-US")
    #expect(macSubtitleOCR.recognitionLanguages("de,fra", adding: "fre", supported: supported) == "de,fra")
}

/// Simplified and Traditional Chinese are recognized apart, so one does not stand in for the other.
@Test func chineseScriptsAreKeptApart() {
    let supported = visionLanguages
    #expect(macSubtitleOCR.recognitionLanguages("zh-Hant", adding: "chi", supported: supported)
        == "zh-Hant,zh-Hans")
    #expect(macSubtitleOCR.recognitionLanguages("zh-Hans", adding: "zho", supported: supported) == "zh-Hans")
}
