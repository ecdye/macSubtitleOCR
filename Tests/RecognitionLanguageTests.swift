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
    #expect(RecognitionLanguage.identifier(for: tag, supported: RecognitionLanguage.fallback) == identifier)
}

/// Undetermined, multiple, private-use and unknown codes, and languages Vision cannot recognize.
@Test(arguments: ["", "und", "mul", "zxx", "mis", "qaa", "xyz", "tlh", "heb", "gre", "per", "sr-Latn"])
func trackLanguageVisionDoesNotRecognizeIsLeftOut(tag: String) {
    #expect(RecognitionLanguage.identifier(for: tag, supported: RecognitionLanguage.fallback) == nil)
}

/// Every identifier Vision lists names itself, so the mapping never turns one into another.
@Test func visionIdentifiersAreKept() {
    for identifier in RecognitionLanguage.supported {
        #expect(RecognitionLanguage.identifier(for: identifier) == identifier)
    }
}

/// The list Vision gives at run time still names the languages the mapping is tested with.
@Test func visionListsTheTestedLanguages() {
    #expect(Set(RecognitionLanguage.fallback).isSubset(of: RecognitionLanguage.supported))
}

@Test func trackLanguageIsAddedAsVisionNamesIt() {
    let supported = RecognitionLanguage.fallback
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: "ger", supported: supported) == "en,de-DE")
    #expect(macSubtitleOCR.recognitionLanguages("fr", adding: "chi", supported: supported) == "fr,zh-Hans")
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: "xyz", supported: supported) == "en")
}

/// What `-l` asked for is passed on as it was, and a track in a language it already holds adds nothing.
@Test(arguments: ["eng", "en", "en-US", "en-GB"])
func requestedLanguageIsNotRepeated(track: String) {
    let supported = RecognitionLanguage.fallback
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: track, supported: supported) == "en")
    #expect(macSubtitleOCR.recognitionLanguages("fr,en-US", adding: track, supported: supported) == "fr,en-US")
    #expect(macSubtitleOCR.recognitionLanguages("de,fra", adding: "fre", supported: supported) == "de,fra")
}

/// Simplified and Traditional Chinese are recognized apart, so one does not stand in for the other.
@Test func chineseScriptsAreKeptApart() {
    let supported = RecognitionLanguage.fallback
    #expect(macSubtitleOCR.recognitionLanguages("zh-Hant", adding: "chi", supported: supported)
        == "zh-Hant,zh-Hans")
    #expect(macSubtitleOCR.recognitionLanguages("zh-Hans", adding: "zho", supported: supported) == "zh-Hans")
}
