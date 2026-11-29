//
// MKVFileHandler.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/12/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import Foundation
import os

class MKVFileHandler {
    // MARK: - Properties

    /// The file, mapped into memory and read through its cursor.
    let file: MappedFile
    let endOfFile: UInt64
    let logger = Logger(subsystem: "com.ecdye.macSubtitleOCR", category: "MKV")
    let ebmlParser: EBMLParser

    // MARK: - Lifecycle

    init(filePath: String) throws {
        guard FileManager.default.fileExists(atPath: filePath) else {
            throw macSubtitleOCRError.fileReadError("File does not exist at path: \(filePath)")
        }
        file = try MappedFile(path: filePath)
        endOfFile = file.count
        ebmlParser = EBMLParser(file: file)
    }

    // MARK: - Functions

    func locateSegment() -> UInt64? {
        if let (segmentSize, _) = findElement(withID: EBML.segmentID) as? (UInt64, UInt32) {
            return segmentSize
        }
        return nil
    }

    /// Find EBML element by ID, avoiding Cluster header
    func findElement(withID targetID: UInt32, _ tgtID2: UInt32? = nil, avoidCluster: Bool = true) -> (UInt64?, UInt32?) {
        var previousOffset = file.offsetInFile
        while let (elementID, elementSize) = tryParseElement() {
            guard file.offsetInFile < endOfFile else { return (nil, nil) }

            if elementID == EBML.cluster, avoidCluster {
                logger.debug("Encountered Cluster: seeking back to before the cluster header")
                file.seek(toFileOffset: previousOffset)
                return (nil, nil)
            }

            if elementID == targetID || (tgtID2 != nil && elementID == tgtID2!) {
                return (elementSize, elementID)
            } else {
                logger.debug("\(elementID.hex()) != \(targetID.hex()), skipping element")
                file.seek(toFileOffset: file.offsetInFile + elementSize)
            }
            previousOffset = file.offsetInFile
        }
        return (nil, nil)
    }

    /// Reads the next element header, or returns `nil` at the end of the file.
    ///
    /// An unknown size, or one that runs past the end of a truncated file, is taken to end at the end of
    /// the file.
    func tryParseElement() -> (elementID: UInt32, elementSize: UInt64)? {
        guard file.offsetInFile < endOfFile,
              let (elementID, elementSize) = ebmlParser.readEBMLElement()
        else { return nil }
        let remaining = endOfFile - min(file.offsetInFile, endOfFile)
        return (elementID, min(elementSize ?? remaining, remaining))
    }
}
