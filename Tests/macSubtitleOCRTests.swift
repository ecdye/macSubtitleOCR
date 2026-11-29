//
// macSubtitleOCRTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 9/19/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import CoreGraphics
import CoreText
import Foundation
@testable import macSubtitleOCR
import Testing

let goodSRTPath = Bundle.module.url(forResource: "sintel.srt", withExtension: nil)!.path
let goodJSONPath = Bundle.module.url(forResource: "sintel.json", withExtension: nil)!.path
#if GITHUB_ACTIONS // Lower thread count for CI to avoid timeouts
let options = ["--json", "--max-threads", "1"]
#else
let options = ["--json"]
#endif

#if FFMPEG
@Test(.serialized, arguments: TestFilePaths.allCases.map(\.path))
func ffmpegDecoder(path: String) async throws {
    let outputPath = try makeOutputDirectory()
    let options = [path, outputPath, "--ffmpeg-decoder"] + options
    try await runTest(with: options)
}
#endif

@Test(.serialized, arguments: TestFilePaths.allCases.map(\.path))
func internalDecoder(path: String) async throws {
    let outputPath = try makeOutputDirectory()
    let options = [path, outputPath] + options
    try await runTest(with: options)
}

/// Each case needs its own directory: track numbers come from the input, so `sintel.mks` writes
/// track_1 and track_2 while the other inputs write track_0. Sharing one directory lets a case
/// assert against output another case left behind.
private func makeOutputDirectory() throws -> String {
    let url = URL.temporaryDirectory.appendingPathComponent("macSubtitleOCRTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.path
}

/// Reads a JSON result with the per-line alternates dropped.
///
/// Which readings the recognizer offers below its best one, and in what order, changes between
/// releases of the framework far more readily than the reading it settles on, so they cannot be held
/// against a checked in reference. `alternatesAreOfferedPerLine` covers them instead.
private func withoutAlternates(atPath path: String) throws -> String {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard var images = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return ""
    }
    for index in images.indices {
        if let lines = images[index]["lines"] as? [[String: Any]] {
            images[index]["lines"] = lines.map { line in
                line.filter { $0.key != "alternates" }
            }
        }
    }
    let stripped = try JSONSerialization.data(withJSONObject: images, options: [.prettyPrinted, .sortedKeys])
    return String(data: stripped, encoding: .utf8) ?? ""
}

private func runTest(with options: [String]) async throws {
    let outputPath = options[1]

    // Run tests
    var runner = try macSubtitleOCR.parse(options)
    await runner.run()

    let tracks = try FileManager.default.contentsOfDirectory(atPath: outputPath)
        .compactMap { name -> Int? in
            guard name.hasPrefix("track_"), name.hasSuffix(".srt") else { return nil }
            return Int(name.dropFirst("track_".count).dropLast(".srt".count))
        }
        .sorted()

    #expect(!tracks.isEmpty)
    for track in tracks {
        try compareOutputs(with: outputPath, track: track)
    }
}

private func compareOutputs(with outputPath: String, track: Int) throws {
    let srtExpectedOutput = try String(contentsOfFile: goodSRTPath, encoding: .utf8)
    let jsonExpectedOutput = try String(contentsOfFile: goodJSONPath, encoding: .utf8)
    let srtActualOutput = try String(contentsOfFile: "\(outputPath)/track_\(track).srt", encoding: .utf8)
    let jsonActualOutput = try withoutAlternates(atPath: "\(outputPath)/track_\(track).json")

    let srtMatch = similarityPercentage(of: srtExpectedOutput, and: srtActualOutput)
    let jsonMatch = similarityPercentage(of: jsonExpectedOutput, and: jsonActualOutput)

    #expect(srtMatch >= 85.0) // Lower threshold due to timestamp differences
    #expect(jsonMatch >= 95.0)
}

/// A PGS stream that ends mid-segment must be rejected or parsed, never read past the end of the buffer.
@Test func truncatedPGSStreamIsRejectedNotTrapped() throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: TestFilePaths.sup.path))
    var parsedAnySubtitles = false

    for length in stride(from: 16, to: data.count, by: 4003) {
        let truncated = data.prefix(length)
        do {
            let pgs = try truncated.withUnsafeBytes { try PGS($0) }
            parsedAnySubtitles = parsedAnySubtitles || !pgs.subtitles.isEmpty
            for subtitle in pgs.subtitles {
                _ = subtitle.makeImageSource()
            }
        } catch is macSubtitleOCRError {
            // Reporting malformed input is fine; trapping on it is not.
        }
    }

    // Guard against the parser passing this test by rejecting everything.
    #expect(parsedAnySubtitles)
}

/// Builds a PGS segment: 2 byte magic, 4 byte PTS, 4 byte DTS, 1 byte type, 2 byte payload length.
private func pgsSegment(type: UInt8, payload: [UInt8]) -> [UInt8] {
    var segment: [UInt8] = Array("PG".utf8) + [0, 0, 0, 0] + [0, 0, 0, 0] + [type]
    segment += [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
    return segment + payload
}

/// An object claiming to be larger than the video it is composited onto must be rejected, because
/// decoding it would reserve a buffer of `objectWidth * objectHeight`.
@Test func oversizedObjectIsRejected() throws {
    // Presentation composition segment declaring a 1920x1080 video.
    let presentation = pgsSegment(type: 0x16, payload: [0x07, 0x80, 0x04, 0x38] + [UInt8](repeating: 0, count: 7))
    // Palette definition segment holding a single entry, so a subtitle can be assembled.
    let palette = pgsSegment(type: 0x14, payload: [0x00, 0x00] + [0x00, 0x80, 0x80, 0x80, 0xFF])
    // Object definition segment, first and last in its sequence, claiming the largest dimensions the
    // 16 bit width and height fields allow.
    let object = pgsSegment(type: 0x15, payload: [0x00, 0x00, 0x00, 0xC0] + [0x00, 0x00, 0x04] +
        [0xFF, 0xFF, 0xFF, 0xFF] + [0x00, 0x00])

    let stream = Data(presentation + palette + object + pgsSegment(type: 0x80, payload: []))

    do {
        _ = try stream.withUnsafeBytes { try PGS($0) }
        Issue.record("Expected the oversized object to be rejected")
    } catch macSubtitleOCRError.invalidODSDimensions {
        // Expected: rejected on its dimensions, before anything is decoded for it.
    }
}

/// A decoded subtitle frame paired with the text it should OCR to.
private struct OCRSample: Decodable {
    let source: String
    let width: Int
    let height: Int
    let numberOfColors: Int
    let palette: Data
    let indices: Data
    let text: String
}

private struct OCRSamples: Decodable {
    let frames: [OCRSample]
}

/// Guards OCR accuracy on frames whose glyphs are anti-aliased and outlined.
///
/// The whole-file comparison in `compareOutputs` is dominated by timestamps, so it barely moves when
/// recognition degrades. These frames are compared as text alone, and they cover both a four color
/// VobSub palette and a 256 color PGS one, since the two degrade differently.
///
/// Each frame is a row of unrelated words, so the expected text is the word order the fixture was
/// built with rather than anything a decoder could infer.
@Test func recognizesAntiAliasedFrames() async throws {
    let url = try #require(Bundle.module.url(forResource: "ocr-samples.json", withExtension: nil))
    let samples = try JSONDecoder().decode(OCRSamples.self, from: Data(contentsOf: url)).frames
    #expect(!samples.isEmpty)

    let subtitles = samples.enumerated().map { offset, sample in
        Subtitle(index: offset + 1,
                 startTimestamp: TimeInterval(offset),
                 endTimestamp: TimeInterval(offset) + 1,
                 imageWidth: sample.width,
                 imageHeight: sample.height,
                 imageData: sample.indices,
                 imagePalette: [UInt8](sample.palette),
                 numberOfColors: sample.numberOfColors)
    }

    // One at a time: Vision crashes when it builds recognition engines concurrently.
    let processor = try SubtitleProcessor(for: subtitles, from: 0, withOptions: false, false, "en",
                                          nil, false, false, false, false, makeOutputDirectory(), 1)
    let recognized = try await processor.process().srt.reduce(into: [Int: String]()) { result, subtitle in
        result[subtitle.index] = subtitle.text ?? ""
    }

    for (offset, sample) in samples.enumerated() {
        let actual = recognized[offset + 1] ?? ""
        let score = similarityPercentage(of: sample.text, and: actual)
        #expect(score >= 90.0, "\(sample.source): expected \(sample.text), read \(actual) (\(score)%)")
    }
}

/// Characters drawn as Latin ones are repaired; characters that merely belong to another script are not.
@Test func latinConfusablesAreNormalized() {
    // Cyrillic а and Greek Α are indistinguishable from their Latin counterparts.
    #expect(LatinConfusables.normalize("Eurek\u{0430}") == "Eureka")
    #expect(LatinConfusables.normalize("\u{0391}I") == "AI")

    // Cyrillic Ч and т look nothing like a Latin letter, so guessing at them is not this function's job.
    #expect(LatinConfusables.normalize("\u{0427}\u{0442}\u{0442}") == "\u{0427}\u{0442}\u{0442}")

    // Text already in the Latin script is returned untouched, accents and all.
    #expect(LatinConfusables.normalize("Eureka") == "Eureka")
    #expect(LatinConfusables.normalize("café") == "café")
}

/// Every recognized line carries the other readings the recognizer offered, and none repeats the
/// reading that was chosen.
@Test func alternatesAreOfferedPerLine() async throws {
    let outputPath = try makeOutputDirectory()
    var runner = try macSubtitleOCR.parse([TestFilePaths.sup.path, outputPath, "--json", "--max-threads", "2"])
    await runner.run()

    let data = try Data(contentsOf: URL(fileURLWithPath: "\(outputPath)/track_0.json"))
    let images = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    let lines = images.compactMap { $0["lines"] as? [[String: Any]] }.flatMap(\.self)
    #expect(!lines.isEmpty)

    var linesWithAlternates = 0
    for line in lines {
        let text = try #require(line["text"] as? String)
        let alternates = try #require(line["alternates"] as? [String])
        #expect(!alternates.contains(text))
        #expect(Set(alternates).count == alternates.count)
        if !alternates.isEmpty {
            linesWithAlternates += 1
        }
    }
    #expect(linesWithAlternates > 0)
}

/// Draws `text` as a subtitle frame: white glyphs on a black ground, stored the way a decoder hands
/// one over, as a grayscale palette with the drawn pixels as indices into it.
///
/// The frames in `ocr-samples.json` are real subtitle glyphs because rendered ones are too clean to
/// stand in for anti-aliasing. What the callers here provoke is a recognizer decision about the words
/// or about the size of the frame rather than about the shapes, so drawing the text is enough.
private func renderedSubtitle(_ text: String, index: Int, font fontName: String = "Helvetica",
                              pointSize: CGFloat = 40, padding: Int = 4,
                              transparent: Bool = false) throws -> Subtitle {
    let font = CTFontCreateWithName(fontName as CFString, pointSize, nil)
    let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    // With no padding the frame is cropped to the glyphs' outlines, as a subpicture is cropped to its ink.
    let bounds = CTLineGetBoundsWithOptions(line, padding == 0 ? .useGlyphPathBounds : [])
    let width = Int(bounds.width.rounded(.up)) + 2 * padding
    let height = Int(bounds.height.rounded(.up)) + 2 * padding

    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.textPosition = CGPoint(x: CGFloat(padding) - bounds.minX, y: CGFloat(padding) - bounds.minY)
    CTLineDraw(line, context)

    let pixels = try #require(context.data)
    // A gray level doubles as its own palette index. Opaque, the text sits on black; transparent, the
    // level is the coverage of white text over nothing, as a DVD subpicture is drawn.
    let palette: [UInt8] = (0 ..< 256).flatMap { level -> [UInt8] in
        let gray = UInt8(level)
        return transparent ? [255, 255, 255, gray] : [gray, gray, gray, 255]
    }

    return Subtitle(index: index,
                    startTimestamp: 0,
                    endTimestamp: 1,
                    imageWidth: width,
                    imageHeight: height,
                    imageData: Data(bytes: pixels, count: width * height),
                    imagePalette: palette,
                    numberOfColors: 256)
}

/// Language correction can discard an observation outright rather than return a reading its language
/// model cannot account for, which loses a subtitle holding nothing but a proper noun. Such a frame
/// must still be read: a cue with correct timing and no text at all reads as valid output, so losing
/// one is invisible to anyone not scanning the file for blanks.
@Test func textRejectedByLanguageCorrectionIsStillRead() async throws {
    let subtitle = try renderedSubtitle("APXGP", index: 1)
    let processor = try SubtitleProcessor(for: [subtitle], from: 0, withOptions: false, false, "en",
                                          nil, false, false, false, false, makeOutputDirectory(), 1)
    let recognized = try await processor.process().srt.first?.text ?? ""
    #expect(recognized == "APXGP")
}

/// A frame too small for the recognizer produces nothing at the size it arrives at, and enlarging it
/// is the difference between a reading and a cue with no text. A short line on a DVD subtitle, a lone
/// "Yes." answering a question, is small enough to land there.
@Test func frameTooSmallToRecognizeIsEnlarged() async throws {
    let subtitle = try renderedSubtitle("Wait", index: 1, pointSize: 7)
    let processor = try SubtitleProcessor(for: [subtitle], from: 0, withOptions: false, false, "en",
                                          nil, false, false, false, false, makeOutputDirectory(), 1)
    let recognized = try await processor.process().srt.first?.text ?? ""
    #expect(recognized == "Wait")
}

/// A subpicture is cropped to its ink and drawn over nothing, so its last glyph touches the edge of a
/// transparent frame. Read like that, the recognizer drops the glyph, most often a closing full stop.
@Test func glyphAtTheEdgeOfATransparentFrameIsRead() async throws {
    let subtitle = try renderedSubtitle("OK.", index: 1, pointSize: 28, padding: 0, transparent: true)
    let processor = try SubtitleProcessor(for: [subtitle], from: 0, withOptions: false, false, "en",
                                          nil, false, false, false, false, makeOutputDirectory(), 1)
    let recognized = try await processor.process().srt.first?.text ?? ""
    #expect(recognized == "OK.")
}

/// Revision 3 of the recognizer decides for itself which way up each line is, and settles on upside
/// down for a line that reads as other words that way up: "MOM" turned over is "WOW". Such a line must
/// still be read as drawn, by either recognizer API.
@Test(arguments: [false, true])
func lineReadUpsideDownIsReadAsDrawn(forceOldAPI: Bool) async throws {
    let subtitle = try renderedSubtitle("MOM", index: 1, font: "Times-Roman", pointSize: 72)
    let processor = try SubtitleProcessor(for: [subtitle], from: 0, withOptions: false, false, "en",
                                          nil, false, false, false, forceOldAPI, makeOutputDirectory(), 1)
    let recognized = try await processor.process().srt.first?.text ?? ""
    #expect(recognized == "MOM")
}

@Test func boxesFromThePreparedImageAreMappedBackToTheSubtitle() {
    let prepared = PreparedImage.Geometry(scale: 2, margin: 16)
    #expect(prepared.original(CGRect(x: 16, y: 16, width: 200, height: 40))
        == CGRect(x: 0, y: 0, width: 100, height: 20))
    #expect(prepared.original(CGRect(x: 36, y: 56, width: 10, height: 10))
        == CGRect(x: 10, y: 20, width: 5, height: 5))
}

/// Every line's box is measured from the top of the subtitle, so the lines of a subtitle are listed
/// with their `y` increasing.
@Test func lineBoxesAreMeasuredFromTheTop() async throws {
    let outputPath = try makeOutputDirectory()
    var runner = try macSubtitleOCR.parse([TestFilePaths.sup.path, outputPath, "--json", "--max-threads", "2"])
    await runner.run()

    let data = try Data(contentsOf: URL(fileURLWithPath: "\(outputPath)/track_0.json"))
    let images = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    var multiline = 0
    for image in images {
        let lines = try #require(image["lines"] as? [[String: Any]])
        guard lines.count > 1 else { continue }
        multiline += 1
        let tops = try lines.map { try #require($0["y"] as? Int) }
        #expect(tops == tops.sorted() && Set(tops).count == tops.count, "image \(image["image"] ?? "?"): \(tops)")
    }
    #expect(multiline > 0)
}

private func placed(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                    upright: Bool = true, confidence: Float = 1, alternates: [String] = []) -> PlacedLine {
    let rect = CGRect(x: x, y: y, width: width, height: height)
    return PlacedLine(text: text, confidence: confidence, rect: rect, pageRect: rect, alternates: alternates,
                      upright: upright)
}

/// A line's upward direction, from its bottom left corner to its top left, says which way up it was read.
@Test func rotatedReadingsAreRecognizedFromTheirCorners() {
    // Measured from the bottom left, as Vision reports corners.
    #expect(SubtitleProcessor.isUpright(topLeft: CGPoint(x: 10, y: 90), bottomLeft: CGPoint(x: 10, y: 40)))
    // Slanted text still reads upright.
    #expect(SubtitleProcessor.isUpright(topLeft: CGPoint(x: 18, y: 90), bottomLeft: CGPoint(x: 10, y: 40)))
    // Upside down: the line's top is below its bottom, and its left is on the right.
    #expect(!SubtitleProcessor.isUpright(topLeft: CGPoint(x: 60, y: 2), bottomLeft: CGPoint(x: 60, y: 49)))
    // A quarter turn either way.
    #expect(!SubtitleProcessor.isUpright(topLeft: CGPoint(x: 10, y: 40), bottomLeft: CGPoint(x: 60, y: 40)))
    #expect(!SubtitleProcessor.isUpright(topLeft: CGPoint(x: 60, y: 40), bottomLeft: CGPoint(x: 10, y: 40)))
}

/// Lines are read by position, whatever order the recognizer returned them in.
@Test func linesAreOrderedByPosition() {
    let top = placed("Thank you very much.", x: 0, y: -4, width: 378, height: 34)
    let bottom = placed("Oh!", x: 166, y: 26, width: 43, height: 28)
    #expect(SubtitleProcessor.readingOrder([bottom, top]).map(\.text) == ["Thank you very much.", "Oh!"])

    // The pieces of one displayed row stay side by side, left first, between the rows around them.
    let first = placed("No rules? Yeah, OK, well,", x: 0, y: 0, width: 300, height: 28)
    let left = placed("how", x: 0, y: 30, width: 50, height: 26)
    let right = placed("about I call the council", x: 60, y: 31, width: 280, height: 28)
    #expect(SubtitleProcessor.readingOrder([right, first, left]).map(\.text)
        == ["No rules? Yeah, OK, well,", "how", "about I call the council"])
}

/// A line read upside down takes the text of its second reading and keeps its own place, so it is put
/// where it is drawn among the lines read upright.
@Test func rotatedLinesTakeTheTextOfTheirSecondReading() {
    let rotated = placed("¡40", x: 166, y: 26, width: 43, height: 28, upright: false, confidence: 0.5,
                         alternates: ["140"])
    let top = placed("Thank you very much.", x: 0, y: -4, width: 378, height: 34)
    // The second reading's own box is measured in the crop it was read from.
    let reread = rotated.replacingReading(with: [placed("Oh!", x: 21, y: 14, width: 129, height: 84,
                                                        confidence: 0.9, alternates: ["Oh"])])
    #expect(reread.text == "Oh!")
    #expect(reread.confidence == 0.9)
    #expect(reread.alternates == ["Oh"])
    #expect(reread.rect == rotated.rect)

    let (text, lines) = SubtitleProcessor.assemble([reread, top])
    #expect(text == "Thank you very much.\nOh!")
    #expect(lines.map(\.y) == [0, 26])

    // Read again in pieces, the pieces are joined in the order they were read.
    let pieces = rotated.replacingReading(with: [
        placed("No", x: 60, y: 0, width: 10, height: 10, confidence: 0.9),
        placed("way!", x: 0, y: 0, width: 10, height: 10, confidence: 0.7)
    ])
    #expect(pieces.text == "No\nway!")
    #expect(pieces.confidence == 0.7)

    // With nothing read the second time, the rotated reading is kept.
    let kept = rotated.replacingReading(with: [])
    #expect(kept.text == "¡40")
    #expect(kept.alternates == ["140"])
}

/// A line is read again from the prepared image cropped around it, with room on every side so its
/// glyphs are not flush with the edge, and never beyond the image.
@Test func lineRegionIsPaddedAndKeptInsideTheImage() throws {
    let context = try #require(CGContext(data: nil, width: 300, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGImageAlphaInfo.none.rawValue))
    let page = try PreparedImage(unchanged: #require(context.makeImage()))

    let inside = try #require(page.region(around: CGRect(x: 100, y: 40, width: 60, height: 20)))
    #expect((inside.width, inside.height) == (80, 40))

    let corner = try #require(page.region(around: CGRect(x: 0, y: 85, width: 60, height: 20)))
    #expect((corner.width, corner.height) == (70, 25))

    #expect(page.region(around: .zero) == nil)
}
