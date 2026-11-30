//
// PGS.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 9/2/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import Foundation
import os

struct PGS {
    // MARK: - Properties

    private(set) var subtitles = [Subtitle]()
    private let logger = Logger(subsystem: "com.ecdye.macSubtitleOCR", category: "PGS")
    private let pgsHeaderLength = 13

    /// Video dimensions from the most recent presentation composition segment.
    private var videoWidth = 0
    private var videoHeight = 0

    /// The objects and palettes defined so far in the current epoch, by ID.
    ///
    /// They last until a presentation composition that is not a normal case starts over, so a display set
    /// can show objects defined earlier without sending them again, and one that only sends a palette
    /// changes the colors of what is on screen. Like FFmpeg, an acquisition point or epoch continue starts
    /// over too, as those resend everything they show. An object or palette defined again replaces the one
    /// with its ID, whatever its version.
    private var epochObjects: [UInt16: ODS] = [:]
    private var epochPalettes: [UInt8: PDS] = [:]

    /// Whether only forced objects are shown, for `--forced-only`.
    ///
    /// As with FFmpeg's `forced_subs_only`, which leaves the other objects of a display set fully
    /// transparent, a display set shows only its forced objects, and one with none takes down the caption
    /// on screen.
    private let forcedOnly: Bool

    /// Where a presentation composition segment places one object on screen.
    private struct CompositionObject {
        let objectID: UInt16
        let x: Int
        let y: Int
        /// The part of the object shown, relative to its top left corner, when the composition crops it.
        let crop: Area?
        /// Whether the object is forced, shown even with subtitles turned off.
        let isForced: Bool
    }

    /// A rectangle within an object.
    private struct Area {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    // MARK: - Lifecycle

    init(_ url: URL, forcedOnly: Bool = false) throws {
        self.forcedOnly = forcedOnly
        let data = try Data(contentsOf: url)
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            parseData(buffer)
        }
    }

    init(_ buffer: UnsafeRawBufferPointer, forcedOnly: Bool = false) throws {
        self.forcedOnly = forcedOnly
        parseData(buffer)
    }

    // MARK: - Methods

    private mutating func parseData(_ buffer: UnsafeRawBufferPointer) {
        var offset = 0
        guard buffer.count > pgsHeaderLength else {
            print("Found empty PGS buffer, skipping track!")
            return
        }
        // The subtitle on screen, until a display set takes it down or replaces it.
        var showing: Subtitle?
        while offset + pgsHeaderLength <= buffer.count {
            logger.debug("Parsing subtitle at offset: \(offset)")
            let (isComposed, shown) = parseNextSubtitle(buffer, &offset)
            guard let subtitle = shown else {
                // A display set with a presentation composition that shows nothing, such as a clear, takes
                // the caption down. Segments with no presentation composition, such as a stray end segment,
                // change nothing on screen.
                if isComposed {
                    showing = nil
                }
                continue
            }

            // The next presentation composition takes the caption down or replaces it, so it ends there,
            // whatever segments come before it. With none after it, as at the end of the stream, its end
            // is unknown, as in FFmpeg, and is filled in from the MKV block duration or when the SRT is
            // written.
            let endTimestamp = nextPresentationTimestamp(in: buffer, from: offset)

            // Streams send the caption on screen again, typically as an acquisition point, so that a
            // player starting there can show it. The screen does not change, so the caption goes on.
            if let showing, showing.showsSameImage(as: subtitle) {
                showing.endTimestamp = endTimestamp
                continue
            }

            subtitle.endTimestamp = endTimestamp
            subtitles.append(subtitle)
            showing = subtitle
        }
    }

    /// Reads one display set, up to and including its end segment, and returns whether it has a
    /// presentation composition and the subtitle it shows.
    ///
    /// The presentation composition says which objects are shown, where, and with which palette. They may
    /// have been defined in this display set or earlier in the epoch. Several objects, such as a caption at
    /// the top of the screen and another at the bottom, are drawn onto one image at their positions, so OCR
    /// reads them top to bottom. Display sets that show nothing, such as the one clearing the screen,
    /// return no subtitle.
    ///
    /// A segment with no payload, which a damaged stream can have, is passed over without ending the
    /// display set, as in FFmpeg. Even a presentation composition with no payload changes nothing, although
    /// FFmpeg, reading a 0x0 video size from past its end, then rejects the objects that follow it.
    private mutating func parseNextSubtitle(_ buffer: UnsafeRawBufferPointer,
                                            _ offset: inout Int) -> (isComposed: Bool, subtitle: Subtitle?) {
        var compositionObjects: [CompositionObject] = []
        var paletteID: UInt8 = 0
        var pendingObject: (id: UInt16, ods: ODS)?
        // The display set is presented at its presentation composition, as in FFmpeg.
        var startTimestamp: TimeInterval?

        while true {
            // A segment may end exactly at the end of the stream, as the last end segment does.
            guard offset + pgsHeaderLength <= buffer.count else {
                break // End of data
            }

            let segmentType = buffer[offset + 10]
            let segmentLength = getSegmentLength(from: buffer, offset: offset)
            let segmentTimestamp = getSegmentTimestamp(from: buffer, offset: offset)
            offset += pgsHeaderLength

            // End of display set
            guard segmentType != 0x80 else { break }
            guard segmentLength != 0 else { continue }

            guard offset + segmentLength <= buffer.count else {
                print("Segment of length \(segmentLength) extends past the end of the stream, " +
                    "abandoning remaining segments!", to: &stderr)
                offset = buffer.count
                break
            }

            // Parse the segment based on the type (0x14 for PDS, 0x15 for ODS, 0x16 for PCS, 0x17 for WDS)
            //
            // The segment lies wholly within the stream, so a palette or object segment that cannot be read is
            // skipped on its own and parsing goes on at the next segment header. Only the display sets showing
            // that palette or object can lose anything by it: without them they show nothing.
            switch segmentType {
            case 0x14:
                do {
                    let pds = try PDS(buffer, offset, segmentLength, videoHeight: videoHeight,
                                      updating: epochPalettes[buffer[offset]])
                    epochPalettes[pds.id] = pds
                } catch {
                    print("Skipping PGS palette segment of invalid length \(segmentLength)", to: &stderr)
                }
                offset += segmentLength
            case 0x15:
                do {
                    guard segmentLength >= 4 else {
                        throw macSubtitleOCRError.invalidODSDataLength(length: segmentLength)
                    }
                    let objectID = buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self).bigEndian
                    let sequenceFlag = buffer[offset + 3]
                    var isComplete = sequenceFlag & 0x40 != 0
                    if sequenceFlag & 0x80 == 0, var object = pendingObject, object.id == objectID {
                        // A later fragment of the object being read.
                        try object.ods.appendSegment(buffer, offset, segmentLength)
                        pendingObject = object
                    } else {
                        // The object is defined again, so the earlier definition is gone even if this one
                        // cannot be read.
                        epochObjects[objectID] = nil
                        pendingObject = try (objectID, ODS(buffer, offset, segmentLength))
                        // A segment that continues nothing is taken as a whole object, as it always was.
                        isComplete = isComplete || sequenceFlag & 0x80 == 0
                    }
                    offset += segmentLength
                    if isComplete, let object = pendingObject {
                        if checkObjectDimensions(of: object.ods) {
                            epochObjects[object.id] = object.ods
                        }
                        pendingObject = nil
                    }
                } catch {
                    // The object this segment starts or continues is incomplete, so it is dropped as well.
                    print("Skipping PGS object segment of invalid length \(segmentLength)", to: &stderr)
                    pendingObject = nil
                    offset += segmentLength
                    continue
                }
            case 0x16:
                // Presentation Composition Segment: the video descriptor bounds the size of every object in
                // the display set, the composition state says whether the epoch's objects and palettes are
                // kept, and the composition objects place them on screen.
                if segmentLength >= 4 {
                    videoWidth = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self).bigEndian)
                    videoHeight = Int(buffer.loadUnaligned(fromByteOffset: offset + 2, as: UInt16.self).bigEndian)
                }
                if segmentLength >= 8, buffer[offset + 7] & 0xC0 != 0 {
                    epochObjects.removeAll()
                    epochPalettes.removeAll()
                }
                paletteID = segmentLength >= 10 ? buffer[offset + 9] : 0
                compositionObjects = parseCompositionObjects(buffer, offset, segmentLength)
                startTimestamp = segmentTimestamp
                offset += segmentLength
            case 0x17:
                offset += segmentLength
            default:
                logger.warning("Unknown segment type: \(segmentType.hex()), skipping...")
                offset += segmentLength
                continue
            }
        }

        guard let startTimestamp else { return (false, nil) }
        return (true, makeSubtitle(compositionObjects, paletteID, startTimestamp))
    }

    /// Builds the subtitle a presentation composition shows, or nil if it shows nothing.
    private func makeSubtitle(_ compositionObjects: [CompositionObject], _ paletteID: UInt8,
                              _ startTimestamp: TimeInterval) -> Subtitle? {
        guard let pds = epochPalettes[paletteID] else { return nil }
        let composed = forcedOnly ? compositionObjects.filter(\.isForced) : compositionObjects
        let shown = composed.compactMap { composition in
            epochObjects[composition.objectID].map { (composition: composition, ods: $0) }
        }
        guard !shown.isEmpty else { return nil }
        do {
            return try makeSubtitle(shown, pds, startTimestamp)
        } catch {
            // Like an object that fails its size checks, a display set that cannot be decoded shows nothing,
            // and the rest of the stream is still read.
            print("Skipping PGS display set at \(startTimestamp) s: \(error)", to: &stderr)
            return nil
        }
    }

    /// The largest video, and so the largest object, accepted in either dimension. Blu-ray PGS is at
    /// most 1920x1080 and UHD Blu-ray 3840x2160, so this leaves room without letting the 16 bit fields
    /// ask for a bitmap of gigabytes.
    static let maximumVideoDimension = 4096

    /// Whether an object can be decoded: it must fit both the video it is composited onto and the PGS
    /// size limit, and its RLE data must be long enough to describe its lines.
    ///
    /// Decoding fills a buffer of `objectWidth * objectHeight`, both of which are 16 bit fields, and the
    /// same stream declares the video size, so neither alone bounds the memory a stream can ask for.
    /// Every line of a PGS bitmap ends with a 2 byte end-of-line code, so data shorter than twice the
    /// height cannot describe the object. An object that fails is not kept, with a warning, so it is left
    /// out of the display sets showing it, and a display set left with no objects shows nothing. Empty
    /// objects are left to the placeholder path that already handles them.
    private func checkObjectDimensions(of ods: ODS) -> Bool {
        let limit = PGS.maximumVideoDimension
        var problem: String?
        if videoWidth > limit || videoHeight > limit {
            problem = "the \(videoWidth)x\(videoHeight) video exceeds the \(limit)x\(limit) limit"
        } else if ods.objectWidth > limit || ods.objectHeight > limit {
            problem = "it exceeds the \(limit)x\(limit) limit"
        } else if videoWidth > 0, videoHeight > 0,
                  ods.objectWidth > videoWidth || ods.objectHeight > videoHeight {
            problem = "it does not fit the \(videoWidth)x\(videoHeight) video"
        } else if ods.objectWidth > 0, ods.objectHeight > 0, ods.encodedDataLength < 2 * ods.objectHeight {
            problem = "its \(ods.encodedDataLength) bytes of RLE data cannot describe \(ods.objectHeight) lines"
        }
        guard let problem else { return true }
        print("Skipping \(ods.objectWidth)x\(ods.objectHeight) PGS object: \(problem)", to: &stderr)
        return false
    }

    /// Builds the subtitle for a display set from the objects its composition shows, in composition order,
    /// or nil if the composition crops the object it shows down to nothing.
    ///
    /// Several objects are drawn onto one image at their composition positions. A single object, or
    /// objects the composition does not place within the video, keep the image of the first object alone.
    /// A composition that crops an object shows only that part of it, at the composition position. The
    /// subtitle is forced if any object drawn onto it is.
    private func makeSubtitle(_ shown: [(composition: CompositionObject, ods: ODS)], _ pds: PDS,
                              _ startTimestamp: TimeInterval?) throws -> Subtitle? {
        if shown.count > 1 {
            var rects: [DecodedSubtitleFrame.Rect] = []
            for (composition, object) in shown {
                guard object.objectWidth > 0, object.objectHeight > 0 else { continue }
                var area = Area(x: 0, y: 0, width: object.objectWidth, height: object.objectHeight)
                if let crop = composition.crop {
                    guard let visible = visibleArea(of: object, croppedTo: crop) else { continue }
                    area = visible
                }
                guard composition.x + area.width <= videoWidth, composition.y + area.height <= videoHeight
                else { continue }
                let indices = try object.decodeRLEData()
                guard indices.count >= object.objectWidth * object.objectHeight else { continue }
                rects.append(DecodedSubtitleFrame.Rect(
                    x: composition.x, y: composition.y, width: area.width, height: area.height,
                    indices: composition.crop == nil ? indices : PGS.crop(indices, width: object.objectWidth, to: area),
                    palette: pds.palette, isForced: composition.isForced))
            }
            if !rects.isEmpty {
                let subtitle = SubtitleTimeline.composite(rects)
                subtitle.index = subtitles.count + 1
                subtitle.startTimestamp = startTimestamp
                return subtitle
            }
        }

        let (position, ods) = shown[0]
        let subtitle: Subtitle
        if let crop = position.crop {
            guard let area = visibleArea(of: ods, croppedTo: crop) else { return nil }
            var indices = try ods.decodeRLEData()
            let size = ods.objectWidth * ods.objectHeight
            if indices.count < size {
                indices.append(Data(count: size - indices.count)) // Index 0 is transparent.
            }
            subtitle = Subtitle(
                index: subtitles.count + 1,
                startTimestamp: startTimestamp,
                imageXOffset: position.x,
                imageYOffset: position.y,
                imageWidth: area.width,
                imageHeight: area.height,
                imageData: PGS.crop(indices, width: ods.objectWidth, to: area),
                imagePalette: pds.palette,
                numberOfColors: 256)
        } else {
            subtitle = try Subtitle(
                index: subtitles.count + 1,
                startTimestamp: startTimestamp,
                imageXOffset: position.x,
                imageYOffset: position.y,
                imageWidth: ods.objectWidth,
                imageHeight: ods.objectHeight,
                imageData: ods.decodeRLEData(),
                imagePalette: pds.palette,
                numberOfColors: 256)
        }
        subtitle.isForced = position.isForced
        return subtitle
    }

    /// The part of an object a composition's crop rectangle shows, clamped to the object, or nil with a
    /// warning when that leaves nothing to show.
    private func visibleArea(of ods: ODS, croppedTo crop: Area) -> Area? {
        let x = min(crop.x, ods.objectWidth)
        let y = min(crop.y, ods.objectHeight)
        let width = min(crop.x + crop.width, ods.objectWidth) - x
        let height = min(crop.y + crop.height, ods.objectHeight) - y
        guard width > 0, height > 0 else {
            print("Skipping \(ods.objectWidth)x\(ods.objectHeight) PGS object: its \(crop.width)x\(crop.height) " +
                "crop at (\(crop.x), \(crop.y)) leaves nothing to show", to: &stderr)
            return nil
        }
        return Area(x: x, y: y, width: width, height: height)
    }

    /// Copies `area` out of the palette indices of an object `width` pixels wide, which must hold every
    /// line of the area.
    private static func crop(_ indices: Data, width: Int, to area: Area) -> Data {
        var cropped = Data(capacity: area.width * area.height)
        for line in area.y ..< area.y + area.height {
            let start = indices.startIndex + line * width + area.x
            cropped.append(indices[start ..< start + area.width])
        }
        return cropped
    }

    /// Reads where the presentation composition segment at `offset` places each object.
    ///
    /// The payload is the video width (2 bytes), height (2), frame rate (1), composition number (2),
    /// composition state (1), palette update flag (1), palette ID (1) and number of composition objects
    /// (1), followed by each composition object: object ID (2), window ID (1), flags (1), x (2) and y (2).
    /// When the flags have the object cropped bit (0x80) set, the cropping rectangle follows: x (2), y (2),
    /// width (2) and height (2), relative to the object. The forced on bit (0x40) marks the object as
    /// forced, shown even with subtitles turned off, and adds nothing to read.
    private func parseCompositionObjects(_ buffer: UnsafeRawBufferPointer, _ offset: Int,
                                         _ segmentLength: Int) -> [CompositionObject] {
        guard segmentLength >= 11 else { return [] }
        let count = Int(buffer[offset + 10])
        var position = offset + 11
        let end = offset + segmentLength
        var compositionObjects: [CompositionObject] = []
        for _ in 0 ..< count {
            guard position + 8 <= end else { break }
            func field(_ index: Int) -> Int {
                Int(buffer.loadUnaligned(fromByteOffset: position + 2 * index, as: UInt16.self).bigEndian)
            }
            let flags = buffer[position + 3]
            let isCropped = flags & 0x80 != 0
            guard !isCropped || position + 16 <= end else { break }
            compositionObjects.append(CompositionObject(
                objectID: UInt16(field(0)), x: field(2), y: field(3),
                crop: isCropped ? Area(x: field(4), y: field(5), width: field(6), height: field(7)) : nil,
                isForced: flags & 0x40 != 0))
            position += isCropped ? 16 : 8
        }
        return compositionObjects
    }

    /// The presentation timestamp of the first presentation composition segment at or after `offset`,
    /// passing over any other segments and any with no payload, or nil if there is none. A missing end
    /// timestamp is filled in from the MKV block duration, or when the SRT is written.
    private func nextPresentationTimestamp(in buffer: UnsafeRawBufferPointer, from offset: Int) -> TimeInterval? {
        var offset = offset
        while offset + pgsHeaderLength <= buffer.count {
            let segmentLength = getSegmentLength(from: buffer, offset: offset)
            if buffer[offset + 10] == 0x16, segmentLength != 0 {
                return getSegmentTimestamp(from: buffer, offset: offset)
            }
            offset += pgsHeaderLength + segmentLength
        }
        return nil
    }

    /// Reads the presentation timestamp from the segment header at `offset`, or nil if the header is
    /// not fully present.
    private func getSegmentTimestamp(from pointer: UnsafeRawBufferPointer, offset: Int) -> TimeInterval? {
        guard offset >= 0, offset + pgsHeaderLength <= pointer.count else { return nil }
        return TimeInterval(pointer.loadUnaligned(fromByteOffset: offset + 2, as: UInt32.self).bigEndian) / 90000
    }

    private func getSegmentLength(from pointer: UnsafeRawBufferPointer, offset: Int) -> Int {
        Int(pointer.loadUnaligned(fromByteOffset: offset + 11, as: UInt16.self).bigEndian)
    }
}

private extension Subtitle {
    /// Whether `other` draws the same pixels in the same place, so that showing it changes nothing.
    ///
    /// Only the colors the pixels show count, as in the images FFmpeg's frames are composited into, so a
    /// palette update changing colors no pixel uses leaves the caption as it is, and one changing the
    /// colors on screen, such as a step of a fade, shows a new image.
    func showsSameImage(as other: Subtitle) -> Bool {
        guard imageXOffset == other.imageXOffset, imageYOffset == other.imageYOffset,
              imageWidth == other.imageWidth, imageHeight == other.imageHeight
        else { return false }
        if imagePalette == other.imagePalette, imageData == other.imageData {
            return true
        }
        guard let data = imageData, let otherData = other.imageData, data.count == otherData.count,
              let palette = imagePalette, let otherPalette = other.imagePalette
        else { return false }
        let colors = Subtitle.shownColors(palette)
        let otherColors = Subtitle.shownColors(otherPalette)
        return zip(data, otherData).allSatisfy { colors[Int($0)] == otherColors[Int($1)] }
    }

    /// The RGBA color each of the 256 palette indices shows, with every fully transparent color, and any
    /// index past the end of the palette, as transparent black.
    private static func shownColors(_ palette: [UInt8]) -> [UInt32] {
        (0 ..< 256).map { index in
            guard index * 4 + 3 < palette.count, palette[index * 4 + 3] != 0 else { return 0 }
            return palette[index * 4 ..< index * 4 + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
    }
}
