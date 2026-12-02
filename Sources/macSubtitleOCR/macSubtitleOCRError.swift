//
// macSubtitleOCRError.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 9/16/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import Foundation

enum macSubtitleOCRError: Error {
    case fileReadError(_ string: String)
    case fileCreationError
    case fileWriteError
    case ffmpegError(_ string: String)
    case invalidInputFile(_ string: String)
    case invalidRLE(_ string: String)
    case invalidODSDataLength(length: Int)
    case invalidPDSDataLength(length: Int)
    case invalidODSDimensions(_ string: String)
    case invalidVobSubSubpicture(_ string: String)
    /// The output directory cannot be written into.
    case invalidOutputDirectory(_ string: String)
    /// `--track` or `--output-name` do not fit the tracks the input has.
    case invalidTrackSelection(_ string: String)
    /// A Matroska track is compressed or encrypted in a way the internal decoder cannot undo.
    case unsupportedContentEncoding(_ string: String)
    /// A Matroska block could not be decompressed.
    case contentDecodingFailed(_ string: String)
    /// A track has no subtitles to recognize.
    case noSubtitles
    /// No text was recognized in any of a track's subtitles, so it has no cue to write.
    case noRecognizedText
}

extension macSubtitleOCRError: CustomStringConvertible {
    /// What went wrong, as told to the user when a subtitle or a track is skipped because of it.
    var description: String {
        switch self {
        case let .fileReadError(string), let .ffmpegError(string), let .invalidInputFile(string),
             let .invalidRLE(string), let .invalidODSDimensions(string), let .invalidVobSubSubpicture(string),
             let .invalidOutputDirectory(string), let .invalidTrackSelection(string),
             let .unsupportedContentEncoding(string), let .contentDecodingFailed(string):
            string
        case .fileCreationError:
            "Failed to create a file"
        case .fileWriteError:
            "Failed to write a file"
        case let .invalidODSDataLength(length):
            "Invalid PGS object segment length \(length)"
        case let .invalidPDSDataLength(length):
            "Invalid PGS palette segment length \(length)"
        case .noSubtitles:
            "it has no subtitles"
        case .noRecognizedText:
            "no text was recognized in any of its subtitles"
        }
    }
}

/// So that `localizedDescription`, which is what is printed of an error that is not caught as a
/// `macSubtitleOCRError`, gives the description rather than "The operation couldn't be completed".
extension macSubtitleOCRError: LocalizedError {
    var errorDescription: String? {
        description
    }
}
