//
// Subtitle.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 9/19/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import CoreGraphics
import Foundation

/// A subtitle's bitmap as its stream encodes it, decoded only when its pixels are read.
///
/// Decoding waits for the OCR task that reads the subtitle, so a track's bitmaps are decoded in parallel
/// and only those being read are held in memory, rather than every bitmap of the track from parsing to
/// the end of OCR. Everything the decoder needs, such as the palette and objects in effect when the
/// subtitle was shown, is captured when it is parsed, so decoding later draws exactly the pixels decoding
/// then would have.
protocol EncodedSubtitleImage: Sendable {
    /// The bitmap's palette indices, one per pixel, with the palette they index, or nil if it cannot be
    /// decoded.
    func decode() -> DecodedSubtitleImage?
}

/// A subtitle bitmap's palette indices, one per pixel, and the RGBA palette they index.
struct DecodedSubtitleImage: Equatable {
    let indices: Data
    let palette: [UInt8]
    let numberOfColors: Int
}

/// One subtitle: when it is shown and its bitmap, or, once read, its text.
///
/// A subtitle is a value that never changes once it is made, so it is safe to share between the tasks that
/// read a track. Whatever a decoder works out along the way, such as the line offsets of a VobSub bitmap, stays
/// with the decoder, and a decoder that learns more of a subtitle later, such as its end time, makes a new one.
struct Subtitle: Sendable {
    let index: Int
    let text: String?
    let startTimestamp: TimeInterval?
    let imageXOffset: Int?
    let imageYOffset: Int?
    let imageWidth: Int?
    let imageHeight: Int?
    let endTimestamp: TimeInterval?
    /// Whether the stream marks the subtitle as forced: one to show even with subtitles turned off, such as
    /// a translation of a sign or of dialogue in another language. A PGS display set is forced if any object
    /// it shows is, a VobSub subpicture if it has the forced display command, and every subtitle of a
    /// Matroska track with FlagForced set.
    let isForced: Bool
    /// The bitmap still encoded, when its pixels are decoded only as they are read. The image properties
    /// given directly take precedence over it.
    let encodedImage: (any EncodedSubtitleImage)?

    private let storedImageData: Data?
    private let storedImagePalette: [UInt8]?
    private let storedNumberOfColors: Int?

    /// The palette indices, one per pixel. A subtitle with an encoded image decodes it on each read.
    var imageData: Data? {
        storedImageData ?? encodedImage?.decode()?.indices
    }

    /// The RGBA palette the image indexes. A subtitle with an encoded image whose palette is not given
    /// directly decodes it on each read.
    var imagePalette: [UInt8]? {
        storedImagePalette ?? encodedImage?.decode()?.palette
    }

    var numberOfColors: Int? {
        storedNumberOfColors ?? encodedImage?.decode()?.numberOfColors
    }

    init(index: Int, text: String? = nil, startTimestamp: TimeInterval? = nil, endTimestamp: TimeInterval? = nil,
         imageXOffset: Int? = nil, imageYOffset: Int? = nil, imageWidth: Int? = nil, imageHeight: Int? = nil,
         imageData: Data? = nil, imagePalette: [UInt8]? = nil, numberOfColors: Int? = nil, isForced: Bool = false,
         encodedImage: (any EncodedSubtitleImage)? = nil) {
        self.index = index
        self.text = text
        self.startTimestamp = startTimestamp
        self.endTimestamp = endTimestamp
        self.imageXOffset = imageXOffset
        self.imageYOffset = imageYOffset
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        storedImageData = imageData
        storedImagePalette = imagePalette
        storedNumberOfColors = numberOfColors
        self.isForced = isForced
        self.encodedImage = encodedImage
    }

    /// The subtitle numbered `index` instead.
    func numbered(_ index: Int) -> Subtitle {
        copy(index: index, endTimestamp: endTimestamp, isForced: isForced)
    }

    /// The subtitle ending at `endTimestamp` instead, or with no known end when it is nil.
    func ending(at endTimestamp: TimeInterval?) -> Subtitle {
        copy(index: index, endTimestamp: endTimestamp, isForced: isForced)
    }

    /// The subtitle marked as forced.
    func forced() -> Subtitle {
        copy(index: index, endTimestamp: endTimestamp, isForced: true)
    }

    private func copy(index: Int, endTimestamp: TimeInterval?, isForced: Bool) -> Subtitle {
        Subtitle(index: index, text: text, startTimestamp: startTimestamp, endTimestamp: endTimestamp,
                 imageXOffset: imageXOffset, imageYOffset: imageYOffset, imageWidth: imageWidth,
                 imageHeight: imageHeight, imageData: storedImageData, imagePalette: storedImagePalette,
                 numberOfColors: storedNumberOfColors, isForced: isForced, encodedImage: encodedImage)
    }

    // MARK: - Functions

    /// The image's palette indices and palette, decoding an encoded image once for all of them, or nil if
    /// any of them is missing.
    func decodedImage() -> DecodedSubtitleImage? {
        let decoded = storedImageData != nil && storedImagePalette != nil && storedNumberOfColors != nil
            ? nil
            : encodedImage?.decode()
        guard let indices = storedImageData ?? decoded?.indices,
              let palette = storedImagePalette ?? decoded?.palette,
              let numberOfColors = storedNumberOfColors ?? decoded?.numberOfColors
        else { return nil }
        return DecodedSubtitleImage(indices: indices, palette: palette, numberOfColors: numberOfColors)
    }

    /// The image to read, decoding an encoded image, or nil if the subtitle has none.
    ///
    /// The decoded pixels belong to the image source alone, so they are freed once it has been read.
    func makeImageSource() -> SubtitleImageSource? {
        guard let imageWidth, imageWidth > 0, let image = decodedImage() else {
            return nil
        }

        let availableHeight = image.indices.count / imageWidth
        let resolvedHeight = min(imageHeight ?? availableHeight, availableHeight)
        guard resolvedHeight > 0 else {
            return nil
        }

        return SubtitleImageSource(width: imageWidth,
                                   height: resolvedHeight,
                                   imageData: image.indices,
                                   imagePalette: image.palette,
                                   numberOfColors: image.numberOfColors)
    }
}

struct SubtitleImageSource {
    let width: Int
    let height: Int
    let imageData: Data
    let imagePalette: [UInt8]
    let numberOfColors: Int

    // MARK: - Methods

    /// The RGBA pixel each palette index is drawn as, in memory order, and whether it is visible.
    ///
    /// Every pixel depends only on its palette index, so the whole conversion is worked out once per
    /// index rather than once per pixel. An index whose palette entry has alpha is ink and counts toward
    /// the crop. Invert rather than flatten ink to a single color: subtitle glyphs are anti-aliased and
    /// usually carry an outline, and forcing every visible pixel to one value fattens the strokes until
    /// counters close up and OCR misreads them. Transparent entries, and indices with no palette entry
    /// at all, become opaque white so the glyphs sit on a plain background.
    ///
    /// `invert` is the `--invert` option, which turns inversion off: the colors are inverted when it is false.
    private func pixelTable(_ invert: Bool) -> (colors: [UInt32], visible: [Bool]) {
        var colors = [UInt32](repeating: UInt32.max, count: 256)
        var visible = [Bool](repeating: false, count: 256)
        for colorIndex in 0 ..< min(max(numberOfColors, 0), 256) {
            let paletteOffset = colorIndex * 4
            guard paletteOffset + 3 < imagePalette.count else { break }
            let alpha = imagePalette[paletteOffset + 3]
            guard alpha > 0 else { continue }
            var red = imagePalette[paletteOffset]
            var green = imagePalette[paletteOffset + 1]
            var blue = imagePalette[paletteOffset + 2]
            if !invert {
                red = 255 - red
                green = 255 - green
                blue = 255 - blue
            }
            let pixel = UInt32(red) | UInt32(green) << 8 | UInt32(blue) << 16 | UInt32(alpha) << 24
            colors[colorIndex] = pixel.littleEndian
            visible[colorIndex] = true
        }
        return (colors, visible)
    }

    /// Converts the palette indices to a CGImage cropped to the visible pixels, or nil if there are none.
    func createImage(_ invert: Bool) -> CGImage? {
        let pixelCount = width * height
        guard width > 0, height > 0, imageData.count >= pixelCount else {
            return nil
        }

        let (colors, visible) = pixelTable(invert)
        var minX = width
        var maxX = -1
        var minY = height
        var maxY = -1
        var croppedData = Data()

        imageData.withUnsafeBytes { (indices: UnsafeRawBufferPointer) in
            let indices = indices.bindMemory(to: UInt8.self)
            visible.withUnsafeBufferPointer { visible in
                for y in 0 ..< height {
                    let row = y * width
                    var first = 0
                    while first < width, !visible[Int(indices[row + first])] {
                        first += 1
                    }
                    guard first < width else { continue }
                    var last = width - 1
                    while !visible[Int(indices[row + last])] {
                        last -= 1
                    }
                    minX = min(minX, first)
                    maxX = max(maxX, last)
                    minY = min(minY, y)
                    maxY = y
                }
            }
            guard maxX >= 0 else { return }

            let croppedWidth = maxX - minX + 1
            let croppedHeight = maxY - minY + 1
            croppedData = Data(count: croppedWidth * croppedHeight * 4)
            croppedData.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                let output = output.bindMemory(to: UInt32.self)
                colors.withUnsafeBufferPointer { colors in
                    var outputIndex = 0
                    for y in minY ... maxY {
                        let row = y * width
                        for x in minX ... maxX {
                            output[outputIndex] = colors[Int(indices[row + x])]
                            outputIndex += 1
                        }
                    }
                }
            }
        }

        guard maxX >= 0, let provider = CGDataProvider(data: croppedData as CFData) else { return nil }
        // Subtitle palettes carry straight alpha, so `premultipliedLast` is not what the buffer holds.
        // It composites to the same pixels regardless: wherever alpha is partial these palettes pin the
        // color to black or white, and both readings agree at either end. Recognition does not agree,
        // though. Vision reads the two differently despite the identical pixels, and declaring the
        // straight alpha it really is reads measurably worse, so the buffer is described this way on
        // purpose.
        let bitmapInfo = CGBitmapInfo.byteOrder32Big
            .union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        let croppedWidth = maxX - minX + 1
        return CGImage(
            width: croppedWidth,
            height: maxY - minY + 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: croppedWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent)
    }
}

extension [Subtitle] {
    /// The forced subtitles, in order, for `--forced-only`.
    ///
    /// The others are left out entirely, so a forced subtitle with no end time from its stream is not cut
    /// short by one of them when the SRT is written, as with FFmpeg's `forced_subs_only` for VobSub. A PGS
    /// display set mixing forced and other objects is already decoded with only its forced objects.
    ///
    /// Each keeps its index, its position among all of the track's subtitles, so its `--save-images` PNG
    /// and its JSON entry are numbered as they are without `--forced-only`. The SRT numbers its cues itself.
    func forcedSubtitles() -> [Subtitle] {
        filter(\.isForced)
    }

    /// How far apart one cue's end and the next one's start may be and still count as touching: one frame
    /// at the slowest common rate, 23.976 frames a second.
    static let touchingTolerance: TimeInterval = 1001.0 / 24000.0

    /// The subtitles in order, with every run of consecutive cues showing the same text back to back merged
    /// into one cue spanning them all, renumbered from 1.
    ///
    /// A caption that fades in or out through PGS palette updates is one display set per step of the fade,
    /// each the same bitmap in other colors, so it reads as the same text several times over, one cue straight
    /// after another. Two cues are merged only when all of these hold:
    ///
    /// - their text is the same once runs of whitespace, line breaks included, are taken as one space and
    ///   the ends are trimmed, and it is not empty: a cue with no text is a gap the SRT writer leaves out,
    ///   and merging across it would show the text through the gap;
    /// - the first has a known end, and the second starts within `touchingTolerance` of it;
    /// - the second has a known end, so the merged cue ends where it did. A cue with no end is given a
    ///   default duration from its own start when the SRT is written, and from the earlier start of a
    ///   merged cue that would take it down sooner;
    /// - both are forced, or neither is.
    ///
    /// The merged cue keeps the first cue's text and everything else of it but its end.
    func mergingRepeatedCues() -> [Subtitle] {
        var merged: [Subtitle] = []
        for subtitle in sorted(by: { $0.index < $1.index }) {
            if let previous = merged.last, previous.continues(into: subtitle) {
                merged[merged.count - 1] = previous.ending(at: subtitle.endTimestamp)
            } else {
                merged.append(subtitle)
            }
        }
        return merged.enumerated().map { position, subtitle in subtitle.numbered(position + 1) }
    }
}

private extension Subtitle {
    /// Whether `next`, the cue after this one, shows the same text straight after it, so the two are one
    /// caption. See `mergingRepeatedCues()`.
    func continues(into next: Subtitle) -> Bool {
        guard isForced == next.isForced,
              let end = endTimestamp, let nextStart = next.startTimestamp, next.endTimestamp != nil,
              abs(nextStart - end) <= [Subtitle].touchingTolerance,
              let text = text.map(Self.normalizingWhitespace), !text.isEmpty,
              let nextText = next.text.map(Self.normalizingWhitespace)
        else { return false }
        return text == nextText
    }

    /// `text` with every run of whitespace, line breaks included, as one space, and none at either end.
    static func normalizingWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
