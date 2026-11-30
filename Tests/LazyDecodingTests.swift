//
// LazyDecodingTests.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/29/26.
// Copyright © 2026-2026 Ethan Dye. All rights reserved.
//

import Foundation
@testable import macSubtitleOCR
import Testing

// Issue #90: bitmaps are decoded in the OCR task reading them rather than when the track is parsed.

@Test func internalDecodersLeaveBitmapsEncoded() throws {
    let sub = URL(fileURLWithPath: TestFilePaths.sub.path)
    let tracks: [[Subtitle]] = try [
        PGS(URL(fileURLWithPath: TestFilePaths.sup.path)).subtitles,
        VobSub(sub, sub.deletingPathExtension().appendingPathExtension("idx")).subtitles
    ]
    for subtitles in tracks {
        #expect(!subtitles.isEmpty)
        for subtitle in subtitles {
            #expect(subtitle.encodedImage != nil)
            let decoded = try #require(subtitle.decodedImage())
            #expect(decoded.indices == subtitle.imageData)
            #expect(decoded.palette == subtitle.imagePalette)
            #expect(decoded.numberOfColors == subtitle.numberOfColors)
            #expect(subtitle.decodedImage() == decoded)
        }
    }
}

@Test func vobSubValidationFailsExactlyWhereDecodingDoes() {
    for decoder in [
        RLEData(data: Data([0xAA, 0xBB, 0x11, 0x13, 0xEE, 0xEE, 0xEE, 0x12, 0x10]),
                width: 4, height: 4, evenOffset: 2, oddOffset: 7),
        RLEData(data: Data([0x9F, 0xBF, 0xAF]), width: 2, height: 3, evenOffset: 0, oddOffset: 2),
        RLEData(data: Data([0x01, 0x03]), width: 64, height: 1, evenOffset: 0),
        RLEData(data: Data(), width: 4, height: 1, evenOffset: 0),
        RLEData(data: Data([0x11]), width: 0, height: 1, evenOffset: 0),
        RLEData(data: Data([0]), width: 4, height: 1, evenOffset: 0),
        RLEData(data: Data([0x11]), width: 4, height: 1, evenOffset: -1),
        RLEData(data: Data([0x11]), width: 4, height: 2, evenOffset: 0, oddOffset: 1),
        RLEData(data: Data([0x11]), width: 4, height: 2, evenOffset: 0),
        RLEData(data: Data([0x11]), width: 3, height: 1, evenOffset: 0),
        RLEData(data: Data([0x11]), width: Int.max, height: 2, evenOffset: 0)
    ] {
        let decodes = (try? decoder.decodeVobSub()) != nil
        let validates = (try? decoder.validateVobSub()) != nil
        #expect(decodes == validates)
    }
}
