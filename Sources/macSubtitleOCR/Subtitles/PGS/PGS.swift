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
    struct Area: Equatable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    // MARK: - Lifecycle

    init(_ url: URL, forcedOnly: Bool = false) throws {
        self.forcedOnly = forcedOnly
        let data = try Data(contentsOf: url)
        // Every segment of a .sup starts with the "PG" magic. Without it, as in FFmpeg, which then finds
        // no subtitles, the file is not read as one: its bytes would otherwise be taken for segments and
        // give a track with no subtitles, or garbage ones.
        guard data.isEmpty || data.starts(with: [0x50, 0x47]) else {
            throw macSubtitleOCRError.invalidInputFile(
                "\(url.path) is not a PGS subtitle stream: it does not start with the \"PG\" magic")
        }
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
            Diagnostics.report("Found empty PGS buffer, skipping track!")
            return
        }
        // The subtitle on screen, until a display set takes it down or replaces it, and its pixels once
        // they have been decoded to compare it with the next display set.
        var showing: Subtitle?
        var showingImage: DecodedSubtitleImage?
        while offset + pgsHeaderLength <= buffer.count {
            logger.debug("Parsing subtitle at offset: \(offset)")
            let (isComposed, shown) = parseNextSubtitle(buffer, &offset)
            guard let subtitle = shown else {
                // A display set with a presentation composition that shows nothing, such as a clear, takes
                // the caption down. Segments with no presentation composition, such as a stray end segment,
                // change nothing on screen.
                if isComposed {
                    showing = nil
                    showingImage = nil
                }
                continue
            }

            // The next presentation composition takes the caption down or replaces it, so it ends there,
            // whatever segments come before it. With none after it, as at the end of the stream, its end
            // is unknown, as in FFmpeg, and is filled in from the MKV block duration or when the SRT is
            // written.
            let endTimestamp = nextPresentationTimestamp(in: buffer, from: offset)

            // Streams send the caption on screen again, typically as an acquisition point, so that a
            // player starting there can show it. The screen does not change, so the caption goes on. The
            // caption on screen is always the last subtitle.
            var image: DecodedSubtitleImage?
            if let showing, PGS.showsSameImage(subtitle, as: showing, &image, showingImage: &showingImage) {
                subtitles[subtitles.count - 1] = showing.ending(at: endTimestamp)
                continue
            }

            subtitles.append(subtitle.ending(at: endTimestamp))
            showing = subtitle
            showingImage = image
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
                Diagnostics.report("Segment of length \(segmentLength) extends past the end of the stream, " +
                    "abandoning remaining segments!")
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
                    Diagnostics.report("Skipping PGS palette segment of invalid length \(segmentLength)")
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
                    Diagnostics.report("Skipping PGS object segment of invalid length \(segmentLength)")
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
        return makeSubtitle(shown, pds, startTimestamp)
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
        Diagnostics.report("Skipping \(ods.objectWidth)x\(ods.objectHeight) PGS object: \(problem)")
        return false
    }

    /// Builds the subtitle for a display set from the objects its composition shows, in composition order,
    /// or nil if the composition crops the object it shows down to nothing.
    ///
    /// Several objects are drawn onto one image at their composition positions. A single object, or
    /// objects the composition does not place within the video, keep the image of the first object alone.
    /// A composition that crops an object shows only that part of it, at the composition position. The
    /// subtitle is forced if any object drawn onto it is.
    ///
    /// The objects are not decoded here: the subtitle keeps them, with the palette, encoded until OCR
    /// reads it. Only its size and place are worked out now, as drawing it would make them.
    private func makeSubtitle(_ shown: [(composition: CompositionObject, ods: ODS)], _ pds: PDS,
                              _ startTimestamp: TimeInterval?) -> Subtitle? {
        if shown.count > 1 {
            var objects: [PGSImage.Object] = []
            for (composition, object) in shown {
                guard object.objectWidth > 0, object.objectHeight > 0 else { continue }
                var area = Area(x: 0, y: 0, width: object.objectWidth, height: object.objectHeight)
                if let crop = composition.crop {
                    guard let visible = visibleArea(of: object, croppedTo: crop) else { continue }
                    area = visible
                }
                guard composition.x + area.width <= videoWidth, composition.y + area.height <= videoHeight
                else { continue }
                // An object decodes to every one of its pixels unless it has no data at all.
                guard object.encodedDataLength > 0 else { continue }
                objects.append(PGSImage.Object(ods: object, x: composition.x, y: composition.y,
                                               crop: composition.crop == nil ? nil : area,
                                               isForced: composition.isForced))
            }
            if !objects.isEmpty {
                // Laid out as `SubtitleTimeline.composite` draws the objects when the image is decoded.
                let minX = objects.map(\.x).min()!
                let minY = objects.map(\.y).min()!
                return Subtitle(
                    index: subtitles.count + 1,
                    startTimestamp: startTimestamp,
                    imageXOffset: minX,
                    imageYOffset: minY,
                    imageWidth: objects.map { $0.x + $0.width }.max()! - minX,
                    imageHeight: objects.map { $0.y + $0.height }.max()! - minY,
                    isForced: objects.contains(where: \.isForced),
                    encodedImage: PGSImage(objects: objects, palette: pds.palette, composited: true))
            }
        }

        let (position, ods) = shown[0]
        var area: Area?
        if let crop = position.crop {
            guard let visible = visibleArea(of: ods, croppedTo: crop) else { return nil }
            area = visible
        }
        let object = PGSImage.Object(ods: ods, x: position.x, y: position.y, crop: area, isForced: position.isForced)
        return Subtitle(
            index: subtitles.count + 1,
            startTimestamp: startTimestamp,
            imageXOffset: position.x,
            imageYOffset: position.y,
            imageWidth: object.width,
            imageHeight: object.height,
            imagePalette: pds.palette,
            numberOfColors: 256,
            isForced: position.isForced,
            encodedImage: PGSImage(objects: [object], palette: pds.palette, composited: false))
    }

    /// The part of an object a composition's crop rectangle shows, clamped to the object, or nil with a
    /// warning when that leaves nothing to show.
    private func visibleArea(of ods: ODS, croppedTo crop: Area) -> Area? {
        let x = min(crop.x, ods.objectWidth)
        let y = min(crop.y, ods.objectHeight)
        let width = min(crop.x + crop.width, ods.objectWidth) - x
        let height = min(crop.y + crop.height, ods.objectHeight) - y
        guard width > 0, height > 0 else {
            Diagnostics.report("Skipping \(ods.objectWidth)x\(ods.objectHeight) PGS object: " +
                "its \(crop.width)x\(crop.height) crop at (\(crop.x), \(crop.y)) leaves nothing to show")
            return nil
        }
        return Area(x: x, y: y, width: width, height: height)
    }

    /// Copies `area` out of the palette indices of an object `width` pixels wide, which must hold every
    /// line of the area.
    static func crop(_ indices: Data, width: Int, to area: Area) -> Data {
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

extension PGS {
    /// Whether `next` draws the same pixels in the same place as `showing`, so that showing it changes
    /// nothing.
    ///
    /// Only the colors the pixels show count, as in the images FFmpeg's frames are composited into, so a
    /// palette update changing colors no pixel uses leaves the caption as it is, and one changing the
    /// colors on screen, such as a step of a fade, shows a new image.
    ///
    /// The same objects shown with the same palette draw the same pixels, which settles the usual case, a
    /// display set sent again, without decoding. Otherwise both images are decoded to compare them, and
    /// kept in `image` and `showingImage` so that neither is decoded more than once here.
    fileprivate static func showsSameImage(_ next: Subtitle, as showing: Subtitle,
                                           _ image: inout DecodedSubtitleImage?,
                                           showingImage: inout DecodedSubtitleImage?) -> Bool {
        guard showing.imageXOffset == next.imageXOffset, showing.imageYOffset == next.imageYOffset,
              showing.imageWidth == next.imageWidth, showing.imageHeight == next.imageHeight
        else { return false }
        if let encoded = next.encodedImage as? PGSImage, let shownEncoded = showing.encodedImage as? PGSImage,
           encoded == shownEncoded {
            return true
        }
        if showingImage == nil {
            showingImage = showing.decodedImage()
        }
        image = next.decodedImage()
        guard let image, let showingImage else { return false }
        if image.palette == showingImage.palette, image.indices == showingImage.indices {
            return true
        }
        guard image.indices.count == showingImage.indices.count else { return false }
        let colors = shownColors(image.palette)
        let otherColors = shownColors(showingImage.palette)
        return zip(image.indices, showingImage.indices).allSatisfy { colors[Int($0)] == otherColors[Int($1)] }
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

/// The bitmap of a PGS display set, left encoded until it is read: the objects its composition shows, as
/// they were defined and placed when it was shown, and the palette it was shown with.
///
/// Objects and palettes persist through an epoch and are replaced by later display sets, so the image
/// holds its own copies of those in effect when it was shown rather than looking them up when decoded.
struct PGSImage: EncodedSubtitleImage, Equatable {
    /// One object of the display set and where its composition places it.
    struct Object: Equatable {
        let ods: ODS
        let x: Int
        let y: Int
        /// The part of the object shown, when the composition crops it.
        let crop: PGS.Area?
        let isForced: Bool

        var width: Int {
            crop?.width ?? ods.objectWidth
        }

        var height: Int {
            crop?.height ?? ods.objectHeight
        }

        /// The palette indices of the part of the object shown.
        ///
        /// The decoder only throws when the object's size overflows, which its 16 bit dimensions cannot.
        func indices() -> Data? {
            guard var indices = try? ods.decodeRLEData() else { return nil }
            guard let crop else { return indices }
            let size = ods.objectWidth * ods.objectHeight
            if indices.count < size {
                indices.append(Data(count: size - indices.count)) // Index 0 is transparent.
            }
            return PGS.crop(indices, width: ods.objectWidth, to: crop)
        }
    }

    let objects: [Object]
    let palette: [UInt8]
    /// Whether the objects are drawn onto one image at their positions, rather than one object shown alone.
    let composited: Bool

    func decode() -> DecodedSubtitleImage? {
        guard composited else {
            return objects.first?.indices().map {
                DecodedSubtitleImage(indices: $0, palette: palette, numberOfColors: 256)
            }
        }
        var rects: [DecodedSubtitleFrame.Rect] = []
        for object in objects {
            guard let indices = object.indices() else { return nil }
            rects.append(DecodedSubtitleFrame.Rect(x: object.x, y: object.y, width: object.width,
                                                   height: object.height, indices: indices, palette: palette,
                                                   isForced: object.isForced))
        }
        let composite = SubtitleTimeline.composite(rects)
        guard let indices = composite.imageData, let palette = composite.imagePalette,
              let numberOfColors = composite.numberOfColors
        else { return nil }
        return DecodedSubtitleImage(indices: indices, palette: palette, numberOfColors: numberOfColors)
    }
}
