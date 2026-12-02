//
// SubtitleProcessor.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 10/17/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import CoreGraphics
import Foundation
import os
import UniformTypeIdentifiers
import Vision

typealias TextRecognizer = @Sendable (CGImage) async -> (String, [SubtitleLine])

/// A subtitle image as the recognizer is given it, and how its pixels relate to the subtitle's.
struct PreparedImage {
    /// How the subtitle was enlarged and framed to make the prepared image.
    struct Geometry: Equatable {
        let scale: Int
        let margin: Int

        /// The rectangle in the subtitle's own pixels that `rect` covers in the prepared image.
        ///
        /// The margin is the same on every side, so this holds whichever corner the origin is in.
        func original(_ rect: CGRect) -> CGRect {
            let factor = CGFloat(scale)
            return CGRect(x: (rect.minX - CGFloat(margin)) / factor, y: (rect.minY - CGFloat(margin)) / factor,
                          width: rect.width / factor, height: rect.height / factor)
        }
    }

    let image: CGImage
    let geometry: Geometry

    /// The image as given, for when it cannot be redrawn.
    init(unchanged image: CGImage) {
        self.image = image
        geometry = Geometry(scale: 1, margin: 0)
    }

    /// `image` drawn flat onto white at three times the size inside a margin, or nil if it cannot be drawn.
    ///
    /// A subtitle image arrives with its glyphs dark on white but its anti-aliased edges still partly
    /// transparent, and Vision reads those edges as noise; drawing it onto white settles them. It is
    /// also cropped to its visible pixels, so a glyph can sit flush against the border with nowhere for
    /// the recognizer's box to extend, and it reads the line without that glyph, most often a closing
    /// full stop. The margin restores it. Enlarging helps every frame, not only small ones: it separates
    /// strokes the recognizer otherwise merges, `vv` read as `w` or `I` as `|`. Over 1,312 DVD subtitle
    /// lines a reader had confirmed, the share read exactly rose from 88% for the image as previously
    /// given to 92% at twice the size and 93% at three times; four times was eight times slower and lost
    /// single words to nothing.
    init?(_ image: CGImage) {
        let geometry = Geometry(scale: 3, margin: 16)
        let width = image.width * geometry.scale + geometry.margin * 2
        let height = image.height * geometry.scale + geometry.margin * 2
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let context else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: geometry.margin, y: geometry.margin,
                                       width: image.width * geometry.scale, height: image.height * geometry.scale))
        guard let drawn = context.makeImage() else { return nil }
        self.image = drawn
        self.geometry = geometry
    }

    /// The part of the image around `box`, a box in its pixels measured from the top left, with half the
    /// box's height to spare on every side, or nil if that leaves nothing inside the image.
    ///
    /// The room is there for the same reason as the margin: glyphs flush with the edge lose their outer
    /// strokes to the recognizer.
    func region(around box: CGRect) -> CGImage? {
        let pad = box.height / 2
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rect = box.insetBy(dx: -pad, dy: -pad).intersection(bounds)
        guard !rect.isEmpty else { return nil }
        return image.cropping(to: rect)
    }
}

/// A recognized line, with its box in the pixels of the subtitle measured from the top left.
struct PlacedLine {
    let text: String
    let confidence: Float
    let rect: CGRect
    /// The line's box in the pixels of the prepared image it was read from, measured from the top left.
    let pageRect: CGRect
    let alternates: [String]
    /// Whether the recognizer read the line the right way up.
    let upright: Bool

    var subtitleLine: SubtitleLine {
        SubtitleLine(text: text, confidence: confidence, x: max(0, Int(rect.minX)), width: Int(rect.width),
                     y: max(0, Int(rect.minY)), height: Int(rect.height), alternates: alternates)
    }

    /// The line with the text of `rereading`, the lines read when it was read again on its own, in its
    /// own place; or the line as it is if nothing was read.
    ///
    /// Only the text, confidence and alternates of `rereading` are used. Their boxes are measured in the
    /// image they were read from, not the subtitle.
    func replacingReading(with rereading: [PlacedLine]) -> PlacedLine {
        guard let first = rereading.first else { return self }
        return PlacedLine(text: rereading.map(\.text).joined(separator: "\n"),
                          confidence: rereading.map(\.confidence).min() ?? first.confidence,
                          rect: rect, pageRect: pageRect,
                          alternates: rereading.count == 1 ? first.alternates : [], upright: true)
    }
}

private struct OCRSubtitleTaskInput {
    let index: Int
    let startTimestamp: TimeInterval?
    let endTimestamp: TimeInterval?
    /// The subtitle, its bitmap still encoded until the task reading it decodes it.
    private let subtitle: Subtitle

    init(_ subtitle: Subtitle) {
        index = subtitle.index
        startTimestamp = subtitle.startTimestamp
        endTimestamp = subtitle.endTimestamp
        self.subtitle = subtitle
    }

    /// Decodes the subtitle's bitmap and draws it, or nil if it has nothing to draw.
    ///
    /// Decoding here, in the task, rather than when the track is parsed, lets the bitmaps decode in
    /// parallel, and the pixels go as soon as the image is drawn, so only those in flight are in memory.
    func makeImage(invert: Bool) -> CGImage? {
        guard let imageSource = subtitle.makeImageSource(), imageSource.width > 0, imageSource.height > 0
        else { return nil }
        return imageSource.createImage(invert)
    }

    /// The subtitle read as `text`, still marked forced if it was, which decides which cues merge.
    func makeSubtitle(text: String) -> Subtitle {
        Subtitle(index: index, text: text, startTimestamp: startTimestamp, endTimestamp: endTimestamp,
                 isForced: subtitle.isForced)
    }
}

struct SubtitleProcessor {
    /// How the subtitles are recognized and saved: the same for every track of a run, unlike the track's
    /// number and languages.
    struct Settings {
        var invert = false
        var saveImages = false
        var customWords: [String]?
        var fastMode = false
        var disableLanguageCorrection = false
        var disableICorrection = false
        var forceOldAPI = false
        var outputDirectory: String
        /// The base name of the track's output files, from `--output-name`, which names the directory its
        /// `--save-images` images go in as well, or nil to name it `track_N`.
        var outputName: String?
        var maxConcurrentTasks = 1
    }

    private let subtitles: [Subtitle]
    private let trackNumber: Int
    private let language: String
    private let settings: Settings

    init(for subtitles: [Subtitle], from trackNumber: Int, in language: String, with settings: Settings) {
        self.subtitles = subtitles
        self.trackNumber = trackNumber
        self.language = language
        self.settings = settings
    }

    /// Recognizes every subtitle of the track, at most `settings.maxConcurrentTasks` at a time.
    ///
    /// The CLI instead runs every track's subtitles through one `TrackPool`, with `recognize` and `result`.
    func process() async throws -> macSubtitleOCRResult {
        let accumulator = SubtitleAccumulator()
        let recognizer = makeTextRecognizer()
        let track = PoolTrack(number: trackNumber) { [self] in
            OpenedTrack(items: subtitles,
                        process: { await recognize($0, into: accumulator, using: recognizer) },
                        finish: {})
        }
        await TrackPool.run([track], maxConcurrentTasks: settings.maxConcurrentTasks) { _, _ in }
        return await result(from: accumulator)
    }

    /// The track's result once every subtitle has been recognized into `accumulator`, naming any subtitle
    /// that came back with no text.
    ///
    /// The cues are merged where one caption was read several times over, as a fade is, and renumbered;
    /// see `mergingRepeatedCues()`. The JSON keeps one entry per bitmap, numbered as the subtitles were
    /// before merging, as are the images `--save-images` writes, since each bitmap was read on its own.
    func result(from accumulator: SubtitleAccumulator) async -> macSubtitleOCRResult {
        let recognized = await accumulator.subtitles
        reportSubtitlesWithoutText(in: recognized)

        let cues = recognized.mergingRepeatedCues()
        if cues.count < recognized.count {
            Self.logger.debug(
                "Track \(trackNumber): merged \(recognized.count) subtitles into \(cues.count) cues")
        }
        return await macSubtitleOCRResult(trackNumber: trackNumber, srt: cues, json: accumulator.json)
    }

    private static let logger = Logger(subsystem: "com.ecdye.macSubtitleOCR", category: "SubtitleProcessor")

    /// Names every subtitle that came back with no text at all.
    ///
    /// A cue carrying correct timing and an empty body reads as valid output, so losing one is only
    /// visible to someone scanning the file for blanks. Saying which cues they are makes the loss
    /// something the run reports rather than something the output hides.
    private func reportSubtitlesWithoutText(in subtitles: [Subtitle]) {
        let blank = subtitles.filter { $0.text?.isEmpty ?? true }.sorted { $0.index < $1.index }
        guard !blank.isEmpty else { return }

        for subtitle in blank {
            let at = subtitle.startTimestamp?.srtTimestamp ?? "an unknown time"
            Diagnostics.report("No text recognized for track \(trackNumber), subtitle \(subtitle.index) at \(at)")
        }
        Diagnostics.report("Track \(trackNumber): \(blank.count) of \(subtitles.count) subtitles produced no text")
    }

    /// Recognizes `subtitle`, one of the track's, into `accumulator` with a recognizer from
    /// `makeTextRecognizer()`.
    func recognize(_ subtitle: Subtitle, into accumulator: SubtitleAccumulator,
                   using recognizer: TextRecognizer) async {
        let taskInput = OCRSubtitleTaskInput(subtitle)
        let subIndex = taskInput.index

        guard let subImage = taskInput.makeImage(invert: settings.invert) else {
            Diagnostics.report("Found invalid image for track: \(trackNumber), index: \(subIndex), "
                + "creating an empty placeholder!")
            await accumulator.append(taskInput.makeSubtitle(text: ""),
                                     SubtitleJSONResult(index: subIndex, lines: [], text: ""))
            return
        }

        // Save subtitle image as PNG if requested
        if settings.saveImages {
            do {
                try saveImage(subImage, index: subIndex)
            } catch {
                Diagnostics.report("Error saving image \(trackNumber)-\(subIndex): \(error.localizedDescription)")
            }
        }

        let (subtitleText, subtitleLines) = await recognizer(subImage)
        let correctedText = if Self.correctsEnglishI(for: language), !settings.disableICorrection {
            Self.correctingEnglishI(in: subtitleText)
        } else {
            subtitleText
        }

        let jsonOut = SubtitleJSONResult(index: subIndex, lines: subtitleLines, text: correctedText)

        await accumulator.append(taskInput.makeSubtitle(text: correctedText), jsonOut)
    }

    /// Vision's recognizer draws on a multilingual character inventory whatever `recognitionLanguages`
    /// asks for, so an English only track comes back with the odd Cyrillic or Greek letter. A lower
    /// ranked candidate is usually the same words spelled in the expected script, so ask for a few.
    private var candidatesToConsider: Int {
        expectsLatinScript ? 5 : 1
    }

    /// Chooses the candidate to keep, along with the text to record for it and the readings not taken.
    ///
    /// If the best candidate is wrong only in being spelled with characters drawn as Latin ones, it is
    /// repaired in place; the reading was right and the alternatives are worse. If a foreign letter
    /// survives that, the glyph was genuinely misread rather than substituted, and the ranking among
    /// candidates already in the right script is more trustworthy than repairing a worse one.
    private func bestCandidate<T>(among candidates: [(T, String)]) -> (candidate: T, text: String,
                                                                       alternates: [String])? {
        guard let first = candidates.first else { return nil }
        guard expectsLatinScript else {
            return (first.0, first.1, others(candidates.map(\.1), than: first.1))
        }

        let repaired = candidates.map { ($0.0, LatinConfusables.normalize($0.1)) }
        let chosen = !containsForeignLetters(repaired[0].1)
            ? repaired[0]
            : repaired.first { !containsForeignLetters($0.1) } ?? repaired[0]
        return (chosen.0, chosen.1, others(repaired.map(\.1), than: chosen.1))
    }

    /// The readings other than `chosen`, each once, in the recognizer's order.
    ///
    /// Two candidates can read the same, as the recognizer returns them or once repairing characters
    /// drawn as Latin ones has made them alike.
    private func others(_ readings: [String], than chosen: String) -> [String] {
        var seen: Set = [chosen]
        return readings.filter { seen.insert($0).inserted }
    }

    /// The `RecognizeTextRequest.perform` calls allowed at once, across every track, leaving one thread of
    /// Swift's cooperative pool, which has one per processor, free of them.
    ///
    /// `perform` does not suspend while Vision works: it blocks the cooperative thread it runs on, and Vision
    /// runs it in a task of its own, out of reach of a caller's task executor. A fast mode request goes
    /// through one detector, one request at a time, and the request holding it waits on work Vision has
    /// handed to the same pool. With every thread blocked in `perform`, that work never gets one, and the
    /// run hangs (#223). Accurate mode was not seen to hang, but takes the same risk. Recognizing is not
    /// meaningfully slower for the bound: fast mode reads one image at a time whatever the number of tasks,
    /// and accurate mode gains next to nothing from its last thread.
    ///
    /// `-t` still bounds the subtitles in flight, which prepare their images and assemble their text
    /// outside this limit.
    static let visionRequests = ConcurrencyLimit(ProcessInfo.processInfo.activeProcessorCount - 1)

    /// Builds the text recognizer shared by every subtitle in the track, and by the other tracks
    /// recognized in the same languages.
    ///
    /// Vision builds its recognition engine while performing a request, so creating a request per image
    /// makes it build a fresh engine per image. Those constructions are not thread safe and corrupt each
    /// other when they overlap, so a single request is reused for the whole track instead.
    ///
    /// Every image is read as `PreparedImage` draws it. One that recognizes as nothing at all is read
    /// again before it is written off as blank, because a cue carrying correct timing and no text reads
    /// as valid output and hides its own loss. Language correction can discard an observation outright
    /// rather than return a reading its language model cannot account for, so a short line offering it
    /// no context, a subtitle holding nothing but a team name for instance, comes back empty; switching
    /// correction off recovers the text the detector already had. That reading is only ever reached from
    /// nothing, so it cannot cost a subtitle a reading it already had.
    ///
    /// The recognizer decides for itself which way up each line is drawn, and can settle on upside down
    /// for a short line that reads as other characters that way up: "Oh!" read as "¡40", "MOM" as "WOW".
    /// Nothing in the request turns that decision off, and the orientation given with an image describes
    /// the whole image rather than each line. The decision shows in the line's corners (`isUpright`), and
    /// a line read upside down is read again on its own, cropped from the prepared image and declared
    /// upside down. Starting from the other way up, the recognizer's decision lands on the line as drawn.
    /// The lines are then put in reading order by position; `assemble` says why.
    func makeTextRecognizer() -> TextRecognizer {
        if !settings.forceOldAPI, #available(macOS 15.0, *) {
            let request = createRecognizeTextRequest(usingLanguageCorrection: !settings.disableLanguageCorrection)
            let uncorrected = settings.disableLanguageCorrection
                ? nil
                : createRecognizeTextRequest(usingLanguageCorrection: false)

            @Sendable func perform(_ request: RecognizeTextRequest, on image: CGImage,
                                   orientation: CGImagePropertyOrientation?) async -> [RecognizedTextObservation] {
                await Self.visionRequests.acquire()
                let observations = try? await request.perform(on: image, orientation: orientation)
                await Self.visionRequests.release()
                return observations ?? []
            }

            @Sendable func read(_ image: CGImage,
                                orientation: CGImagePropertyOrientation?) async -> [RecognizedTextObservation] {
                let observations = await perform(request, on: image, orientation: orientation)
                guard observations.isEmpty, let uncorrected else { return observations }
                return await perform(uncorrected, on: image, orientation: orientation)
            }

            return { image in await readLines(of: image, with: read, placing: placedLine) }
        }

        let queue = DispatchQueue(label: "com.ecdye.macSubtitleOCR.textRecognition", attributes: .concurrent)
        @Sendable func perform(_ image: CGImage,
                               orientation: CGImagePropertyOrientation) -> [VNRecognizedTextObservation] {
            let request = createLegacyRecognizeTextRequest(
                usingLanguageCorrection: !settings.disableLanguageCorrection)
            try? VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:]).perform([request])
            if let results = request.results, !results.isEmpty {
                return results
            }
            guard !settings.disableLanguageCorrection else { return [] }
            let uncorrected = createLegacyRecognizeTextRequest(usingLanguageCorrection: false)
            try? VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:]).perform([uncorrected])
            return uncorrected.results ?? []
        }

        @Sendable func read(_ image: CGImage,
                            orientation: CGImagePropertyOrientation?) async -> [VNRecognizedTextObservation] {
            await withCheckedContinuation { continuation in
                // `VNImageRequestHandler.perform` blocks its caller until Vision is done. Running it on a
                // Swift concurrency executor would tie up one of the cooperative pool's fixed number of
                // threads, and enough concurrent requests deadlock the pool, so it runs on its own queue.
                queue.async {
                    continuation.resume(returning: perform(image, orientation: orientation ?? .up))
                }
            }
        }

        return { image in await readLines(of: image, with: read, placing: placedLine) }
    }

    /// The text and lines of `image`, read with `read` as `makeTextRecognizer()` describes, its observations
    /// placed in the subtitle by `place`.
    ///
    /// A line read upside down is read again on its own, cropped from the prepared image and declared upside
    /// down, and keeps its place in the subtitle with the text it is read as then.
    private func readLines<Observation>(of image: CGImage,
                                        with read: (CGImage, CGImagePropertyOrientation?) async -> [Observation],
                                        placing place: (Observation, PreparedImage) -> PlacedLine?)
        async -> (String, [SubtitleLine]) {
        let page = PreparedImage(image) ?? PreparedImage(unchanged: image)
        var lines = await read(page.image, nil).compactMap { place($0, page) }
        for index in lines.indices where !lines[index].upright {
            guard let region = page.region(around: lines[index].pageRect) else { continue }
            let rereading = await read(region, .down).compactMap { place($0, PreparedImage(unchanged: region)) }
            lines[index] = lines[index].replacingReading(with: rereading)
        }
        return Self.assemble(lines)
    }

    /// True when the first of `languages`, comma-separated, is English, so a lone `l` is read as `I`.
    ///
    /// Only the first language counts: it is the track's own when the track gives one, and `-l` keeps
    /// English in the list for every track by default, so a French track's `l'` would otherwise become
    /// `I'`. English is told by the language subtag, not by a substring of the list.
    static func correctsEnglishI(for languages: String) -> Bool {
        guard let first = languages.split(separator: ",").first else { return false }
        let code = first.trimmingCharacters(in: .whitespaces)
        return Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: code)).languageCode == .english
    }

    /// A lone `l`, compiled once rather than for every subtitle.
    ///
    /// This is the engine `replacingOccurrences(of:with:options: .regularExpression)` uses, so word
    /// boundaries are ICU's; Swift's `Regex` draws them differently.
    private static let loneL = try! NSRegularExpression(pattern: #"\bl\b"#)

    /// `text` with every lone `l` read as `I`.
    static func correctingEnglishI(in text: String) -> String {
        loneL.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "I")
    }

    /// True when every requested language is written in the Latin script.
    private var expectsLatinScript: Bool {
        language.split(separator: ",").allSatisfy { code in
            Locale.Language(identifier: String(code)).script == Locale.Script.latin
        }
    }

    /// True if `string` holds a letter no Latin script language is written with.
    ///
    /// Latin here means the blocks a Latin script language actually draws on: ASCII letters, the
    /// Latin-1 Supplement through Latin Extended-B, and Latin Extended Additional.
    private func containsForeignLetters(_ string: String) -> Bool {
        string.unicodeScalars.contains { scalar in
            guard scalar.properties.isAlphabetic else { return false }
            switch scalar.value {
            case 0x41 ... 0x5A, 0x61 ... 0x7A, 0xC0 ... 0x24F, 0x1E00 ... 0x1EFF:
                return false
            default:
                return true
            }
        }
    }

    @available(macOS 15.0, *)
    private func createRecognizeTextRequest(usingLanguageCorrection: Bool) -> RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = getOCRMode()
        request.usesLanguageCorrection = usingLanguageCorrection
        request.recognitionLanguages = language.split(separator: ",").map { Locale.Language(identifier: String($0)) }
        if let customWords = settings.customWords {
            request.customWords = customWords
        }
        return request
    }

    private func createLegacyRecognizeTextRequest(usingLanguageCorrection: Bool) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = getOCRMode()
        request.usesLanguageCorrection = usingLanguageCorrection
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLanguages = language.split(separator: ",").map { String($0) }
        if let customWords = settings.customWords {
            request.customWords = customWords
        }
        return request
    }

    /// One recognized line, with its box in the pixels of the subtitle `page` was drawn from.
    @available(macOS 15.0, *)
    private func placedLine(_ observation: RecognizedTextObservation, _ page: PreparedImage) -> PlacedLine? {
        let pageSize = CGSize(width: page.image.width, height: page.image.height)
        let candidates = observation.topCandidates(candidatesToConsider)
        guard let (candidate, string, alternates) = bestCandidate(among: candidates.map { ($0, $0.string) })
        else { return nil }
        let stringRange = string.startIndex ..< string.endIndex
        let boundingBox = candidate.boundingBox(for: stringRange)?.boundingBox
        let pageRect = boundingBox?.toImageCoordinates(pageSize, origin: .upperLeft) ?? .zero
        let upright = Self.isUpright(topLeft: observation.topLeft.toImageCoordinates(pageSize),
                                     bottomLeft: observation.bottomLeft.toImageCoordinates(pageSize))
        return PlacedLine(text: string, confidence: candidate.confidence, rect: page.geometry.original(pageRect),
                          pageRect: pageRect, alternates: alternates, upright: upright)
    }

    /// One recognized line, with its box in the pixels of the subtitle `page` was drawn from.
    private func placedLine(_ observation: VNRecognizedTextObservation, _ page: PreparedImage) -> PlacedLine? {
        let candidates = observation.topCandidates(candidatesToConsider)
        guard let (candidate, string, alternates) = bestCandidate(among: candidates.map { ($0, $0.string) })
        else { return nil }
        let stringRange = string.startIndex ..< string.endIndex
        let boundingBox = try? candidate.boundingBox(for: stringRange)?.boundingBox
        // Vision measures from the bottom left; the box is turned to measure from the top left.
        let fromBottom = VNImageRectForNormalizedRect(boundingBox ?? .zero, page.image.width, page.image.height)
        let pageRect = CGRect(x: fromBottom.minX, y: CGFloat(page.image.height) - fromBottom.maxY,
                              width: fromBottom.width, height: fromBottom.height)
        let upright = Self.isUpright(
            topLeft: VNImagePointForNormalizedPoint(observation.topLeft, page.image.width, page.image.height),
            bottomLeft: VNImagePointForNormalizedPoint(observation.bottomLeft, page.image.width, page.image.height))
        return PlacedLine(text: string, confidence: candidate.confidence, rect: page.geometry.original(pageRect),
                          pageRect: pageRect, alternates: alternates, upright: upright)
    }

    /// Whether a line whose corners the recognizer reports at these points was read the right way up.
    ///
    /// The corners are named for the line as the recognizer read it, in image pixels measured from the
    /// bottom left, so the line's upward direction runs from `bottomLeft` to `topLeft`. Read the right
    /// way up, that direction points up the image; read rotated, it points sideways or down. A subtitle
    /// is drawn level and upright, so a line whose upward direction is nearer sideways than up was read
    /// rotated.
    static func isUpright(topLeft: CGPoint, bottomLeft: CGPoint) -> Bool {
        let rise = topLeft.y - bottomLeft.y
        return rise > abs(topLeft.x - bottomLeft.x)
    }

    /// The text and lines of a subtitle from the lines recognized in it, in reading order by position.
    ///
    /// The recognizer's own order is reading order only for lines it read upright: a line read rotated
    /// comes where the rotated reading would put it, so the bottom line of a subtitle read upside down
    /// comes first, and reading it again does not move it.
    static func assemble(_ lines: [PlacedLine]) -> (String, [SubtitleLine]) {
        let ordered = readingOrder(lines).map(\.subtitleLine)
        return (ordered.map(\.text).joined(separator: "\n"), ordered)
    }

    /// `lines` in the order they are read: rows from the top down, and within a row from the left.
    ///
    /// A line whose vertical middle lies within the height of a row's topmost line is on that row. That
    /// keeps together the pieces of one displayed row that the recognizer returned as separate lines.
    static func readingOrder(_ lines: [PlacedLine]) -> [PlacedLine] {
        var rows: [[PlacedLine]] = []
        for line in lines.sorted(by: { $0.rect.midY < $1.rect.midY }) {
            if let top = rows.last?.first, (top.rect.minY ... top.rect.maxY).contains(line.rect.midY) {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.rect.minX < $1.rect.minX } }
    }

    private func saveImage(_ image: CGImage, index: Int) throws {
        let outputDirectory = URL(fileURLWithPath: settings.outputDirectory)
        let name = macSubtitleOCRFileHandler.baseName(for: trackNumber, outputName: settings.outputName)
        let imageDirectory = outputDirectory.appendingPathComponent("images").appendingPathComponent(name)
        let pngPath = imageDirectory.appendingPathComponent("subtitle_\(index).png")

        try FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: true, attributes: nil)

        let destination = CGImageDestinationCreateWithURL(pngPath as CFURL, UTType.png.identifier as CFString, 1, nil)
        guard let destination else {
            throw macSubtitleOCRError.fileCreationError
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw macSubtitleOCRError.fileWriteError
        }
    }

    @available(macOS 15.0, *)
    private func getOCRMode() -> RecognizeTextRequest.RecognitionLevel {
        settings.fastMode ? .fast : .accurate
    }

    private func getOCRMode() -> VNRequestTextRecognitionLevel {
        settings.fastMode ? .fast : .accurate
    }
}
