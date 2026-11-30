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
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: "ger", supported: supported) == "de-DE,en")
    #expect(macSubtitleOCR.recognitionLanguages("fr", adding: "chi", supported: supported) == "zh-Hans,fr")
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: "xyz", supported: supported) == "en")
}

/// A track in a language `-l` already holds adds nothing; that language is moved to the front instead.
@Test(arguments: ["eng", "en", "en-US", "en-GB"])
func requestedLanguageIsNotRepeated(track: String) {
    let supported = visionLanguages
    #expect(macSubtitleOCR.recognitionLanguages("en", adding: track, supported: supported) == "en")
    #expect(macSubtitleOCR.recognitionLanguages("fr,en-US", adding: track, supported: supported) == "en-US,fr")
    #expect(macSubtitleOCR.recognitionLanguages("de,fra", adding: "fre", supported: supported) == "fra,de")
}

/// Simplified and Traditional Chinese are recognized apart, so one does not stand in for the other.
@Test func chineseScriptsAreKeptApart() {
    let supported = visionLanguages
    #expect(macSubtitleOCR.recognitionLanguages("zh-Hant", adding: "chi", supported: supported)
        == "zh-Hans,zh-Hant")
    #expect(macSubtitleOCR.recognitionLanguages("zh-Hans", adding: "zho", supported: supported) == "zh-Hans")
}

// Issue #196: `-l` values reached Vision as they were typed, so `-l eng` or `-l fre` asked for a language
// Vision does not know, and with `--fast-mode` languages only the accurate recognizer supports went unnoticed.

/// What Vision's fast recognizer listed on macOS 26.
private let fastVisionLanguages = ["en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR"]

/// Each `-l` value is written as Vision names it, whatever form it is given in.
@Test(arguments: [
    ("eng", ["en-US"]), ("en", ["en-US"]), ("en-US", ["en-US"]), ("fre", ["fr-FR"]), ("fra", ["fr-FR"]),
    ("zh", ["zh-Hans"]), ("zh-Hant", ["zh-Hant"]), ("en,fre,ger", ["en-US", "fr-FR", "de-DE"]),
    (" en , ja ", ["en-US", "ja-JP"]), ("fr,en", ["fr-FR", "en-US"])
])
func requestedLanguageIsWrittenAsVisionNamesIt(option: String, identifiers: [String]) {
    let (requested, warnings) = RecognitionLanguage.requested(option, supported: visionLanguages)
    #expect(requested == identifiers)
    #expect(warnings.isEmpty)
}

/// `-l eng` turns on the English "I" correction, which looks for `en` in the languages.
@Test(arguments: ["en", "eng", "en-US"])
func requestedEnglishStillReadsAsEnglish(option: String) {
    let languages = RecognitionLanguage.requested(option, supported: visionLanguages).identifiers
        .joined(separator: ",")
    #expect(languages == "en-US")
    #expect(languages.contains("en"))
}

/// A language asked for twice, in any form, is passed once.
@Test func requestedLanguageIsPassedOnce() {
    let (requested, warnings) = RecognitionLanguage.requested("en,eng,en-US,fre,fra", supported: visionLanguages)
    #expect(requested == ["en-US", "fr-FR"])
    #expect(warnings.isEmpty)
}

/// A value Vision does not recognize is left out with a warning naming it.
@Test func unknownRequestedLanguageIsLeftOutWithWarning() {
    let (requested, warnings) = RecognitionLanguage.requested("en,xyz,heb", supported: visionLanguages)
    #expect(requested == ["en-US"])
    #expect(warnings.count == 2)
    #expect(warnings.first?.contains("'xyz'") == true)
    #expect(warnings.last?.contains("'heb'") == true)
}

/// Empty values, as in `en,` or `en,,fr`, are passed over without a warning.
@Test func emptyRequestedValuesAreIgnored() {
    let (requested, warnings) = RecognitionLanguage.requested("en,,fr,", supported: visionLanguages)
    #expect(requested == ["en-US", "fr-FR"])
    #expect(warnings.isEmpty)
}

/// When nothing asked for can be recognized, English is used, and said so.
@Test(arguments: ["xyz", "und", "", ",", "tlh,heb"])
func noRecognizableRequestedLanguageFallsBackToEnglish(option: String) {
    let (requested, warnings) = RecognitionLanguage.requested(option, supported: visionLanguages)
    #expect(requested == ["en-US"])
    #expect(warnings.last?.contains("using en-US") == true)
}

/// In fast mode, a language only the accurate recognizer supports is left out, with a warning saying so.
@Test func fastModeLeavesOutAccurateOnlyLanguages() {
    let (requested, warnings) = RecognitionLanguage.requested(
        "en,ja,zh,xyz", supported: fastVisionLanguages, accurate: visionLanguages)
    #expect(requested == ["en-US"])
    #expect(warnings.count == 3)
    guard warnings.count == 3 else { return }
    #expect(warnings[0].contains("'ja'") && warnings[0].contains("fast mode"))
    #expect(warnings[1].contains("'zh'") && warnings[1].contains("fast mode"))
    #expect(warnings[2].contains("'xyz'") && !warnings[2].contains("fast mode"))
}

/// In fast mode, the languages it does support are kept.
@Test func fastModeKeepsItsLanguages() {
    let (requested, warnings) = RecognitionLanguage.requested(
        "eng,fre,ita,ger,spa,por", supported: fastVisionLanguages, accurate: visionLanguages)
    #expect(requested == fastVisionLanguages)
    #expect(warnings.isEmpty)
}

/// In fast mode, with nothing it supports asked for, English is used.
@Test func fastModeWithNoSupportedLanguageFallsBackToEnglish() {
    let (requested, warnings) = RecognitionLanguage.requested(
        "ja", supported: fastVisionLanguages, accurate: visionLanguages)
    #expect(requested == ["en-US"])
    #expect(warnings.count == 2)
}

/// A track language is not added again once the `-l` languages are mapped, nor in fast mode one it lacks.
@Test func trackLanguageIsDedupedAgainstMappedRequest() {
    let requested = RecognitionLanguage.requested("eng,fre", supported: visionLanguages).identifiers
        .joined(separator: ",")
    #expect(requested == "en-US,fr-FR")
    #expect(macSubtitleOCR.recognitionLanguages(requested, adding: "fra", supported: visionLanguages)
        == "fr-FR,en-US")
    #expect(macSubtitleOCR.recognitionLanguages(requested, adding: "en", supported: visionLanguages) == requested)
    #expect(macSubtitleOCR.recognitionLanguages(requested, adding: "jpn", supported: visionLanguages)
        == "ja-JP,en-US,fr-FR")
    #expect(macSubtitleOCR.recognitionLanguages(requested, adding: "jpn", supported: fastVisionLanguages)
        == requested)
}

/// The CLI maps `-l` with the list of the recognizer in use.
@Test func cliMapsRequestedLanguages() {
    #expect(macSubtitleOCR.requestedLanguages("eng,fre", fastMode: false).languages == "en-US,fr-FR")
    #expect(macSubtitleOCR.requestedLanguages("en", fastMode: true).languages == "en-US")
}

/// The fast fallback names only languages the accurate one has too, as Vision names them.
@Test func fastFallbackIsVisionsOwnIdentifiers() {
    #expect(RecognitionLanguage.fastFallback == fastVisionLanguages)
    #expect(Set(RecognitionLanguage.fastFallback).isSubset(of: RecognitionLanguage.fallback))
}

/// The fast list this Mac's Vision gives has English and is no wider than the accurate one.
@Test func fastVisionListOnThisMacIsUsable() {
    #expect(RecognitionLanguage.supportedFast.contains("en-US"))
    #expect(Set(RecognitionLanguage.supportedFast).isSubset(of: RecognitionLanguage.supported))
    #expect(RecognitionLanguage.supported(fastMode: true) == RecognitionLanguage.supportedFast)
    #expect(RecognitionLanguage.supported(fastMode: false) == RecognitionLanguage.supported)
}

// Issue #82: the track's language came after the default `-l en`, so a French track was recognized
// English first, and the English "I" correction, gated on the whole list containing "en", turned a
// French or Italian `l'` into `I'`.

/// The track's language leads the list, ahead of the `-l` default, as Vision gives the first priority.
@Test func trackLanguageComesFirst() {
    let requested = RecognitionLanguage.requested("en", supported: visionLanguages).identifiers
        .joined(separator: ",")
    #expect(macSubtitleOCR.recognitionLanguages(requested, adding: "fre", supported: visionLanguages)
        == "fr-FR,en-US")
    #expect(macSubtitleOCR.recognitionLanguages(requested, adding: "ger", supported: visionLanguages)
        == "de-DE,en-US")
    #expect(macSubtitleOCR.recognitionLanguages(requested, adding: "eng", supported: visionLanguages) == "en-US")
    #expect(macSubtitleOCR.recognitionLanguages(requested, adding: nil, supported: visionLanguages) == "en-US")
}

/// The "I" correction follows the first language only, told by its language subtag.
@Test(arguments: [
    ("en-US", true), ("en", true), ("eng", true), ("en-US,fr-FR", true),
    ("fr-FR,en-US", false), ("it-IT,en-US", false), ("de-DE,en-US", false), ("ja-JP,en-US", false),
    ("ben", false), ("enm", false), ("", false)
])
func iCorrectionFollowsFirstLanguage(languages: String, corrects: Bool) {
    #expect(SubtitleProcessor.correctsEnglishI(for: languages) == corrects)
}

/// Issue #94: the lone `l` pattern is compiled once rather than per subtitle; these pin what it replaces.
@Test(arguments: [
    ("l am here", "I am here"), ("l", "I"), ("hello", "hello"), ("l think l can", "I think I can"),
    ("l\nl", "I\nI"), ("(l)", "(I)"), ("l'eau", "I'eau"), ("l’m", "I’m"), ("L am", "L am"),
    ("él", "él"), ("lé", "lé"), ("1l", "1l"), ("l1", "l1"), ("_l", "_l"), ("ll", "ll"), ("", "")
])
func iCorrectionReplacesLoneL(text: String, corrected: String) {
    #expect(SubtitleProcessor.correctingEnglishI(in: text) == corrected)
}
