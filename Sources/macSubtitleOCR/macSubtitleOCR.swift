//
// macSubtitleOCR.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 9/2/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import ArgumentParser
import os
import UniformTypeIdentifiers

private let logger = Logger(subsystem: "com.ecdye.macSubtitleOCR", category: "main")

@main
struct macSubtitleOCR: AsyncParsableCommand {
    // MARK: - Properties

    static let configuration = CommandConfiguration(
        commandName: "macSubtitleOCR",
        abstract: "macSubtitleOCR - Convert bitmap subtitles into SubRip format using the macOS Vision framework",
        version: versionDescription)

    @Argument(help: ArgumentHelp(inputHelp))
    var input: String

    // The formats the input can be in, with this build's decoders.
    #if FFMPEG
    private static let inputHelp = "Input subtitle file (supported formats: .sup, .sub, .idx, .mkv, .mks; "
        + "with --ffmpeg-decoder, also .ts and other files holding bitmap subtitles FFmpeg can decode, "
        + "such as DVB subtitles)"
    #else
    private static let inputHelp = "Input subtitle file (supported formats: .sup, .sub, .idx, .mkv, .mks)"
    #endif

    @Argument(help: "Directory to save the output files")
    var outputDirectory: String

    @OptionGroup(title: "Options")
    var options: Options

    @OptionGroup(title: "Experimental Options", visibility: .hidden)
    var experimentalOptions: ExperimentalOptions

    // MARK: - Entrypoint

    mutating func run() async throws {
        // Every diagnostic is written through the progress line while it is shown, so the two never mix.
        // A sink already in place takes what would go to standard error, so the line is drawn into it.
        let sink = Diagnostics.sink
        let showProgress = ProgressDisplay.isEnabled(options.progress, standardErrorIsTerminal: sink == nil
            && isatty(STDERR_FILENO) == 1, environment: ProcessInfo.processInfo.environment)
        guard showProgress else {
            return try await run(showing: nil)
        }
        let progress = ProgressDisplay(write: sink ?? ProgressDisplay.writeToStandardError)
        defer { progress.clear() }
        try await Diagnostics.$sink.withValue(progress.report) {
            try await run(showing: progress)
        }
    }

    /// Runs the command, showing how far along each track is on `progress`, if any.
    private func run(showing progress: ProgressDisplay?) async throws {
        // Vision is asked for its languages here, once, before any recognition starts alongside it.
        let (requested, warnings) = Self.requestedLanguages(options.languages,
                                                            fastMode: experimentalOptions.fastMode)
        for warning in warnings {
            Diagnostics.report("Warning: \(warning)")
        }
        var failedTracks: [Int] = []
        do {
            // Nothing is created until a track's files are written.
            let fileHandler = macSubtitleOCRFileHandler(outputDirectory: outputDirectory,
                                                        outputName: options.outputBaseName)
            try fileHandler.checkOutputDirectory()
            let context = TrackContext(fileHandler, progress: progress)
            failedTracks = try await processInput(requested, writingTo: context)
        } catch {
            // A macSubtitleOCRError is a LocalizedError, so this is its description.
            Diagnostics.report("Error: \(error.localizedDescription), exiting...")
            throw ExitCode.failure
        }

        // Every other track has been written; the run still fails so that a script can tell.
        guard failedTracks.isEmpty else {
            let count = failedTracks.count
            Diagnostics.report("Error: \(count) subtitle track\(count == 1 ? "" : "s") failed, exiting...")
            throw ExitCode.failure
        }
    }

    // MARK: - Methods

    /// Reads the input and processes each of its subtitle tracks, returning the numbers of the tracks that
    /// failed. An input that cannot be read at all throws.
    ///
    /// `requested` is the `-l` languages as Vision names them, from `requestedLanguages(_:fastMode:)`.
    private func processInput(_ requested: String,
                              writingTo context: TrackContext) async throws -> [Int] {
        #if FFMPEG
        if options.ffmpegDecoder {
            try await processFFmpegDecoder(requested, writingTo: context)
        } else {
            try await processInternalDecoder(requested, writingTo: context)
        }
        #else
        try await processInternalDecoder(requested, writingTo: context)
        #endif
    }

    private func processInternalDecoder(_ requested: String,
                                        writingTo context: TrackContext) async throws -> [Int] {
        let tracks: [PoolTrack<Subtitle>]

        switch try macSubtitleOCRInput(path: input, hint: Self.ffmpegHint) {
        case let .vobSub(subURL, idxURL):
            let sub = try VobSub(subURL, idxURL) { try selectedTracks(from: $0) }
            // Each stream of the idx, usually one per language, is its own track, numbered by its index.
            tracks = sub.tracks.map { track in
                poolTrack(track.index, requested, adding: track.language, writingTo: context) {
                    if let failure = track.failure {
                        throw macSubtitleOCRError.invalidInputFile(failure)
                    }
                    return track.subtitles
                }
            }
        case let .matroska(url):
            let mkvStream = try MKVSubtitleExtractor(filePath: url.path)
            try mkvStream.parseTracks(for: ["S_HDMV/PGS", "S_VOBSUB"])
            if mkvStream.tracks.isEmpty {
                let found = mkvStream.skippedSubtitleCodecs
                let detail = found.isEmpty ? "no subtitle tracks" : "only \(found.joined(separator: ", "))"
                throw macSubtitleOCRError.invalidInputFile(
                    "No PGS or VobSub subtitle tracks found, the file has \(detail)\(Self.ffmpegHint)")
            }
            let emptyTracks = Set(mkvStream.tracks.filter(\.hasNoBlocks).map(\.trackNumber))
            let selected = try selectedTracks(from: mkvStream.tracks.map(\.trackNumber), empty: emptyTracks)
            for trackNumber in emptyTracks.subtracting(selected).sorted() {
                Diagnostics.report("Track \(trackNumber) has no subtitles, skipping it...")
                context.fileHandler.reportStaleFiles(for: trackNumber)
            }
            tracks = mkvStream.tracks.filter { selected.contains($0.trackNumber) }.map { track in
                logger.debug("Found subtitle track: \(track.trackNumber), Codec: \(track.codecID)")
                return poolTrack(track.trackNumber, requested, adding: track.language, writingTo: context) {
                    if experimentalOptions.saveSubtitleFile {
                        try mkvStream.saveSubtitleTrackData(track,
                                                            outputDirectory: URL(fileURLWithPath: outputDirectory))
                    }
                    return try track.subtitles(forcedOnly: options.forcedOnly)
                }
            }
        case let .pgs(url):
            // A .sup holds one track, numbered 0.
            _ = try selectedTracks(from: [0])
            let PGS = try PGS(url, forcedOnly: options.forcedOnly)
            tracks = [poolTrack(0, requested, adding: nil, writingTo: context) { PGS.subtitles }]
        }

        return await processTracks(tracks, writingTo: context)
    }

    /// Points at the FFmpeg decoder when the internal one cannot read an input, if this build has it.
    private static var ffmpegHint: String {
        #if FFMPEG
        "; the FFmpeg decoder (--ffmpeg-decoder) reads other formats, such as DVB subtitles"
        #else
        ""
        #endif
    }

    #if FFMPEG
    private func processFFmpegDecoder(_ requested: String,
                                      writingTo context: TrackContext) async throws -> [Int] {
        // A bare VobSub .sub is a plain MPEG-PS stream: FFmpeg only gets the palette and frame size when
        // it opens the .idx, and without them it guesses a palette that turns filled glyphs hollow.
        var ffmpegInput = input
        let inputURL = URL(fileURLWithPath: input)
        if inputURL.pathExtension.lowercased() == "sub", let idx = macSubtitleOCRInput.vobSubIndex(for: inputURL) {
            ffmpegInput = idx.path
        }
        var selected: Set<Int> = []
        let ffmpeg = try FFmpeg(ffmpegInput, forcedOnly: options.forcedOnly) { available in
            selected = try selectedTracks(from: available)
            return selected
        }
        // A track chosen with --track that had no packets is processed all the same, to fail as having no
        // subtitles, as in the internal decoder; one that was not chosen is passed over, as one with no
        // blocks or no idx entries is.
        var decoded = ffmpeg.tracks
        if options.tracks != nil {
            let missing = selected.subtracting(decoded.map(\.number))
            decoded += missing.map { FFmpeg.Track(number: $0, language: nil, subtitles: []) }
            decoded.sort { $0.number < $1.number }
        }

        if decoded.isEmpty {
            // As the internal decoder passes over a track with no forced subtitles, not failing the run.
            if options.forcedOnly, ffmpeg.bitmapStreamCount > 0 {
                Diagnostics.report("No forced subtitles found in \(input), skipping it...")
                for trackNumber in selected.sorted() {
                    context.fileHandler.reportStaleFiles(for: trackNumber)
                }
                return []
            }
            throw macSubtitleOCRError.invalidInputFile("No bitmap subtitles found in \(input)")
        }

        // Numbered and given their language as the internal decoder does, so either decoder writes the
        // same files for the same input.
        let tracks = decoded.map { track in
            poolTrack(track.number, requested, adding: track.language, writingTo: context) {
                logger.debug("Processing subtitle track: \(track.number)")
                return track.subtitles
            }
        }
        return await processTracks(tracks, writingTo: context)
    }
    #endif

    /// The tracks to process out of `available`, the numbers of every track of the input, in order: the
    /// ones `--track` selects, else all of them but the `empty` ones. See `selectTracks`.
    private func selectedTracks(from available: [Int], empty: Set<Int> = []) throws -> Set<Int> {
        try Self.selectTracks(options.tracks, outputName: options.outputBaseName, from: available, empty: empty)
    }

    /// The tracks to process out of `available`: `selection`, or every track when it is nil.
    ///
    /// With no `selection`, the `empty` tracks, which have no data to decode at all, are passed over, as
    /// long as any track has data. A track that is processed but has no subtitles fails the run.
    ///
    /// Throws when `selection` holds a track the input does not have, listing the ones it has, or when
    /// `outputName` is given but more than one track would be processed, as their files would take the
    /// same name. An input with no tracks at all is left for the decoder to report.
    static func selectTracks(_ selection: Set<Int>?, outputName: String?, from available: [Int],
                             empty: Set<Int> = []) throws -> Set<Int> {
        guard !available.isEmpty else { return [] }
        let list = available.map(String.init).joined(separator: ", ")
        let missing = (selection ?? []).subtracting(available).sorted()
        guard missing.isEmpty else {
            let names = missing.map(String.init).joined(separator: ", ")
            throw macSubtitleOCRError.invalidTrackSelection(
                "The input has no track \(names); its subtitle tracks are \(list)")
        }
        var selected = selection ?? Set(available)
        if selection == nil, !selected.isSubset(of: empty) {
            selected.subtract(empty)
        }
        if outputName != nil, selected.count > 1 {
            throw macSubtitleOCRError.invalidTrackSelection(
                "--output-name names the files of one track, but the input has tracks \(list); choose one with --track")
        }
        return selected
    }

    /// The `-l` languages, `option`, as Vision names them, joined with commas, and the warnings to print for
    /// the ones left out.
    ///
    /// Each is matched against the languages of the recognizer in use, so with `--fast-mode` one only the
    /// accurate recognizer supports is left out with a warning. See `RecognitionLanguage.requested`.
    static func requestedLanguages(_ option: String, fastMode: Bool) -> (languages: String, warnings: [String]) {
        let accurate = RecognitionLanguage.supported
        let (identifiers, warnings) = RecognitionLanguage.requested(
            option, supported: RecognitionLanguage.supported(fastMode: fastMode), accurate: accurate)
        return (identifiers.joined(separator: ","), warnings)
    }

    /// The recognition languages for one track: the requested list plus the track's own language.
    ///
    /// Built fresh for each track. Appending onto the requested languages instead leaves every track
    /// carrying the languages of the tracks before it, so in a file with several subtitle tracks the
    /// later ones are recognized with the earlier tracks' languages taking priority.
    ///
    /// With `--fast-mode`, a track language only the accurate recognizer supports is left out with a
    /// warning, as an `-l` language is.
    private func languages(_ requested: String, adding trackLanguage: String?, track: Int) -> String {
        let fastMode = experimentalOptions.fastMode
        if fastMode, let trackLanguage,
           RecognitionLanguage.identifier(for: trackLanguage, supported: RecognitionLanguage.supportedFast) == nil,
           RecognitionLanguage.identifier(for: trackLanguage, supported: RecognitionLanguage.supported) != nil {
            Diagnostics.report("Warning: track \(track) language '\(trackLanguage)' is not supported in fast mode, "
                + "leaving it out")
        }
        return Self.recognitionLanguages(requested, adding: trackLanguage,
                                         supported: RecognitionLanguage.supported(fastMode: fastMode))
    }

    /// `trackLanguage`, written as Vision names it, followed by `requested`.
    ///
    /// The track's language comes first because Vision gives the first language priority, and a track
    /// tagged with its language is better evidence of what its text is written in than `-l`, whose default
    /// is English for every track. If `requested` already holds the track's language, as `en` does `eng`,
    /// that entry is moved to the front rather than repeated.
    ///
    /// The track's language is left out if it has none, if it is `und`, which says it is not known (FFmpeg
    /// leaves `und` out of a stream's tags, so dropping it keeps both decoders' languages alike), or if
    /// Vision does not recognize it. `requested` is otherwise passed on as it is; the CLI gives it the `-l`
    /// languages already mapped by `requestedLanguages(_:fastMode:)`.
    static func recognitionLanguages(_ requested: String, adding trackLanguage: String?,
                                     supported: [String] = RecognitionLanguage.supported) -> String {
        guard let trackLanguage, !trackLanguage.isEmpty else { return requested }
        guard let identifier = RecognitionLanguage.identifier(for: trackLanguage, supported: supported) else {
            logger.debug("Leaving out track language \(trackLanguage): Vision does not recognize it")
            return requested
        }
        var languages = requested.split(separator: ",").map(String.init)
        if let index = languages.firstIndex(where: {
            RecognitionLanguage.identifier(for: $0, supported: supported) == identifier
        }) {
            languages.insert(languages.remove(at: index), at: 0)
        } else {
            languages.insert(identifier, at: 0)
        }
        return languages.joined(separator: ",")
    }

    /// Recognizes the subtitles of every track in one pool of `--max-threads` tasks, returning the numbers
    /// of the tracks that failed.
    ///
    /// Each track's SRT, and its JSON when asked for, are written as soon as its own subtitles are done, so
    /// a later track that fails, or a run that is stopped, does not lose it. A track that fails is reported
    /// on stderr and the other tracks are processed all the same, as is any file of it left by an earlier
    /// run.
    private func processTracks(_ tracks: [PoolTrack<Subtitle>], writingTo context: TrackContext) async -> [Int] {
        var failedTracks: [Int] = []
        await TrackPool.run(tracks, maxConcurrentTasks: options.maxThreads) { trackNumber, error in
            Diagnostics.report("Error: track \(trackNumber) failed: \(error.localizedDescription), skipping it...")
            context.fileHandler.reportStaleFiles(for: trackNumber)
            failedTracks.append(trackNumber)
        }
        return failedTracks
    }

    /// One track for `processTracks`, recognized in `requested` and its own language, `trackLanguage`.
    ///
    /// `decode` reads the track's subtitles, their bitmaps still encoded, once the pool reaches the track.
    /// With `--forced-only`, only the track's forced subtitles are recognized, and a track with none is
    /// passed over. Otherwise a track with no subtitles fails, as does one with no text recognized in any
    /// of them, writing neither its SRT nor its JSON.
    private func poolTrack(_ trackNumber: Int, _ requested: String, adding trackLanguage: String?,
                           writingTo context: TrackContext,
                           decode: @escaping () throws -> [Subtitle]) -> PoolTrack<Subtitle> {
        PoolTrack(number: trackNumber) {
            let languages = languages(requested, adding: trackLanguage, track: trackNumber)
            var subtitles = try decode()
            if options.forcedOnly {
                subtitles = subtitles.forcedSubtitles()
                guard !subtitles.isEmpty else {
                    Diagnostics.report("Track \(trackNumber) has no forced subtitles, skipping it...")
                    context.fileHandler.reportStaleFiles(for: trackNumber)
                    return nil
                }
            }
            guard !subtitles.isEmpty else {
                throw macSubtitleOCRError.noSubtitles
            }
            let forcedIndices = Set(subtitles.filter(\.isForced).map(\.index))
            let processor = createSubtitleProcessor(trackNumber, languages)
            let recognizer = context.recognizer(for: languages, from: processor)
            let accumulator = SubtitleAccumulator()
            let progress = context.progress
            progress?.start(track: trackNumber, total: subtitles.count)
            return OpenedTrack(items: subtitles,
                               process: {
                                   await processor.recognize($0, into: accumulator, using: recognizer)
                                   progress?.advance(track: trackNumber)
                               },
                               finish: {
                                   var succeeded = false
                                   defer { progress?.finish(track: trackNumber, succeeded: succeeded) }
                                   var result = await processor.result(from: accumulator)
                                   result.forcedIndices = forcedIndices
                                   try autoreleasepool {
                                       try context.fileHandler.saveFiles(for: result, json: options.json)
                                   }
                                   succeeded = true
                               })
        }
    }

    /// The subtitles are given to the processor one at a time, by `TrackPool`, rather than up front.
    private func createSubtitleProcessor(_ trackNumber: Int, _ languages: String) -> SubtitleProcessor {
        SubtitleProcessor(for: [], from: trackNumber, in: languages, with: processorSettings)
    }

    /// The settings every track's processor is made with.
    private var processorSettings: SubtitleProcessor.Settings {
        SubtitleProcessor.Settings(invert: options.invert, saveImages: options.saveImages,
                                   customWords: options.customWords?.split(separator: ",").map(String.init),
                                   fastMode: experimentalOptions.fastMode,
                                   disableLanguageCorrection: experimentalOptions.disableLanguageCorrection,
                                   disableICorrection: options.disableICorrection,
                                   forceOldAPI: experimentalOptions.forceOldAPI, outputDirectory: outputDirectory,
                                   outputName: options.outputBaseName, maxConcurrentTasks: options.maxThreads)
    }
}

/// What every track of one run shares: where its files are written, the text recognizers, and the
/// progress line, if it is shown.
///
/// Only the pool's own task opens tracks, so the recognizers are never reached from two at once.
private final class TrackContext {
    let fileHandler: macSubtitleOCRFileHandler
    let progress: ProgressDisplay?
    private var recognizers: [String: TextRecognizer] = [:]

    init(_ fileHandler: macSubtitleOCRFileHandler, progress: ProgressDisplay?) {
        self.fileHandler = fileHandler
        self.progress = progress
    }

    /// The recognizer for tracks recognized in `languages`, made by `processor` for the first of them.
    ///
    /// Tracks in the same languages share one, as the subtitles of one track do, rather than each building
    /// its own recognition engine while another track's is still in use. See `makeTextRecognizer()`.
    func recognizer(for languages: String, from processor: SubtitleProcessor) -> TextRecognizer {
        if let recognizer = recognizers[languages] {
            return recognizer
        }
        let recognizer = processor.makeTextRecognizer()
        recognizers[languages] = recognizer
        return recognizer
    }
}
