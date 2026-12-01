//
// MKVTrackParser.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 9/22/24.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

import Foundation
import os

class MKVTrackParser: MKVFileHandler {
    // MARK: - Properties

    private(set) var tracks: [MKVTrack] = []
    private var codecPrivate = [Int: String]()
    /// The language of every track read, by number: LanguageBCP47, else Language, else English.
    private(set) var languages = [Int: String]()
    /// The number of every track read whose FlagForced is set: every subtitle of it is forced.
    private(set) var forcedTracks = Set<Int>()
    /// The time and BlockDuration of each block read, by track.
    private var blockTimes = [Int: [MKVBlockTime]]()
    /// Nanoseconds per Cluster and Block timestamp tick, from the Segment Info.
    private(set) var timestampScale = defaultTimestampScale
    /// Codec IDs of the subtitle tracks that were passed over because they are not ones asked for.
    private(set) var skippedSubtitleCodecs: [String] = []
    /// The number of every subtitle TrackEntry with a CodecID, whichever codec, in the order the Tracks list them.
    /// FFmpeg makes a stream of each of them in this order, which is how its decoder learns the track numbers.
    private(set) var subtitleTrackEntryNumbers: [Int] = []
    /// What undoes the ContentEncodings of the frames of each track read that has any, by number.
    private var contentDecoders = [Int: MKVContentDecoder]()
    /// Why each track read whose ContentEncodings cannot be undone cannot be decoded, by number.
    private var encodingFailures = [Int: macSubtitleOCRError]()
    /// How many blocks of each track could not be decoded, by number, and why the first of them could not.
    private var blockDecodingFailures = [Int: (count: Int, firstError: macSubtitleOCRError)]()

    // MARK: - Functions

    func parseTracks(for codecs: [String]) throws {
        // A failed read ends the parse as if the file ended there, so it is reported in place of what was read.
        let (subtitleTracks, trackData) = try file.reportingReadErrors {
            let subtitleTracks = try parseTrackEntries(for: codecs)
            // A track whose encoding cannot be undone is not read: it fails when it is decoded.
            let readableTracks = subtitleTracks.filter { encodingFailures[$0.key] == nil }
            return (subtitleTracks, extractTrackData(for: readableTracks) ?? [:])
        }

        let trackNumbers = Set(trackData.keys)
            .union(blockDecodingFailures.keys)
            .union(subtitleTracks.keys.filter { encodingFailures[$0] != nil })
        // Go through the tracks by number, as dictionary order changes from run to run.
        for trackNumber in trackNumbers.sorted() {
            let codecID = subtitleTracks[trackNumber]!
            let data = trackData[trackNumber] ?? Data()
            var failure = encodingFailures[trackNumber]
            if let (count, firstError) = blockDecodingFailures[trackNumber] {
                if data.isEmpty {
                    failure = firstError
                } else {
                    Diagnostics.report("Warning: skipped \(count) block\(count == 1 ? "" : "s") of track \(trackNumber) "
                        + "that could not be decoded: \(firstError)")
                }
            }
            if let failure {
                tracks.append(MKVTrack(trackNumber: trackNumber, codecID: codecID, trackData: Data(),
                                       language: languages[trackNumber], failure: failure))
                continue
            }
            if data.isEmpty {
                Diagnostics.report("Found empty track data for track \(trackNumber), skipping track!")
                continue
            }
            tracks.append(MKVTrack(
                trackNumber: trackNumber,
                codecID: codecID,
                trackData: data,
                idxData: codecPrivate[trackNumber],
                language: languages[trackNumber],
                isForced: forcedTracks.contains(trackNumber),
                blockTimes: blockTimes[trackNumber] ?? []))
        }
    }

    /// Reads the Tracks element, returning the codec ID of each track, by number, whose codec is one of
    /// `codecs`. Reads no Cluster.
    func parseTrackEntries(for codecs: [String]) throws -> [Int: String] {
        guard findElement(withID: EBML.segmentID) as? (UInt64, UInt32) != nil else {
            throw macSubtitleOCRError.invalidInputFile("MKV segment element not found in file")
        }

        guard let (tracksSize, _) = findElement(withID: EBML.tracksID) as? (UInt64, UInt32) else {
            throw macSubtitleOCRError.invalidInputFile("MKV tracks element not found in file")
        }

        let endOfTracksOffset = file.offsetInFile + tracksSize

        var subtitleTracks = [Int: String]()
        while file.offsetInFile < endOfTracksOffset, let (elementID, elementSize) = tryParseElement() {
            if elementID == EBML.trackEntryID {
                logger.debug("Found TrackEntry element")
                let endOfEntryOffset = file.offsetInFile + elementSize
                if let track = parseTrackEntry(for: codecs, until: endOfEntryOffset) {
                    subtitleTracks[track.0] = track.1
                }
                file.seek(toFileOffset: endOfEntryOffset)
            } else if elementID == EBML.chapters {
                break
            } else {
                file.seek(toFileOffset: file.offsetInFile + elementSize)
            }
        }
        return subtitleTracks
    }

    func extractTrackData(for tracks: [Int: String]) -> [Int: Data]? {
        file.seek(toFileOffset: 0)

        // Step 1: Locate the Segment element
        guard let segmentSize = locateSegment() else { return nil }
        let segmentDataOffset = file.offsetInFile
        let segmentEndOffset = segmentDataOffset + segmentSize
        logger.debug("Found Segment, Size: \(segmentSize), End Offset: \(segmentEndOffset)")

        timestampScale = readTimestampScale(segmentDataOffset: segmentDataOffset, segmentEndOffset: segmentEndOffset)
            ?? defaultTimestampScale
        // swiftformat:disable:next redundantSelf
        logger.debug("Timestamp scale: \(self.timestampScale) ns")
        file.seek(toFileOffset: segmentDataOffset)

        var trackData = [Int: Data]()
        blockTimes = [:]
        blockDecodingFailures = [:]

        // Step 2: Parse Clusters within the Segment
        while file.offsetInFile < segmentEndOffset {
            let startOffset = file.offsetInFile
            defer {
                // Stop rather than spin if an iteration read nothing.
                if file.offsetInFile <= startOffset {
                    file.seek(toFileOffset: segmentEndOffset)
                }
            }

            guard let clusterSize = locateNextCluster(before: min(segmentEndOffset, endOfFile)) else { break }
            let clusterEndOffset = file.offsetInFile + clusterSize
            // Whatever stops the reading of the Cluster, go on from its end, or from the next Cluster.
            defer { resumeAfterCluster(endingAt: clusterEndOffset, before: min(segmentEndOffset, endOfFile)) }

            // Step 3: Extract the cluster timestamp
            guard let clusterTimestamp = extractClusterTimestamp() else {
                logger.warning("Failed to extract cluster timestamp, skipping cluster.")
                continue
            }

            // Step 4: Parse Blocks (SimpleBlock or Block) within each Cluster
            parseBlocks(until: clusterEndOffset, for: tracks, with: clusterTimestamp, into: &trackData)
        }

        return trackData
    }

    // MARK: - Methods

    /// Moves to the data of the next Cluster before `endOffset` and returns its size, or returns `nil` if there
    /// is none.
    ///
    /// The top-level elements before it are skipped by their sizes. One that cannot be read, has an ID that is
    /// not a Segment child, or does not end within the Segment, is taken as damage: the next well-formed
    /// Cluster header after its start is searched for byte by byte, and the elements are skipped from there.
    /// As in `tryParseElement`, a Cluster size that is unknown or runs past the end of the file is cut there.
    private func locateNextCluster(before endOffset: UInt64) -> UInt64? {
        while file.offsetInFile < endOffset {
            let offset = file.offsetInFile
            if let (elementID, elementSize) = ebmlParser.readEBMLElement() {
                let dataOffset = file.offsetInFile
                if elementID == EBML.cluster {
                    guard dataOffset < endOfFile else { return nil }
                    let remaining = endOfFile - dataOffset
                    return min(elementSize ?? remaining, remaining)
                }
                if EBML.segmentChildren.contains(elementID), let elementSize,
                   case let (elementEndOffset, false) = dataOffset.addingReportingOverflow(elementSize),
                   elementEndOffset <= endOffset {
                    file.seek(toFileOffset: elementEndOffset)
                    continue
                }
            }
            logger.debug("Damaged top-level element at \(offset), searching for the next Cluster")
            // The search starts past the damage, so each pass moves forward.
            guard let clusterOffset = findNextCluster(from: offset + 1, before: endOffset) else { return nil }
            file.seek(toFileOffset: clusterOffset)
        }
        return nil
    }

    /// Leaves the file at the end of a Cluster whose reading has stopped, for whatever reason, so that the
    /// elements after it are read from their start.
    ///
    /// A Cluster whose size is known ends at that size. One of unknown size, or one whose size runs to or past
    /// the end of the file, ends at the next Cluster: if the file is not already at one, the Cluster was cut
    /// short by damage, and the next Cluster ID before `endOffset` is searched for byte by byte.
    private func resumeAfterCluster(endingAt clusterEndOffset: UInt64, before endOffset: UInt64) {
        // tryParseElement cuts an unknown size, or one past the end of the file, at the end of the file.
        guard clusterEndOffset >= endOfFile else {
            file.seek(toFileOffset: clusterEndOffset)
            return
        }

        let offset = file.offsetInFile
        guard offset < endOffset else { return }
        if tryParseElement()?.elementID == EBML.cluster {
            file.seek(toFileOffset: offset)
            return
        }
        logger.debug("Cluster of unknown size stopped at \(offset), searching for the next Cluster")
        file.seek(toFileOffset: findNextCluster(from: offset + 1, before: endOffset) ?? endOffset)
    }

    /// Returns the offset of the first well-formed Cluster header whose ID lies between `startOffset` and
    /// `endOffset`, found by its ID at any byte offset, or `nil` if there is none.
    private func findNextCluster(from startOffset: UInt64, before endOffset: UInt64) -> UInt64? {
        let clusterID = withUnsafeBytes(of: EBML.cluster.bigEndian) { Array($0) }
        var searchStart = startOffset
        while let candidate = file.firstOffset(of: clusterID, from: searchStart, before: endOffset) {
            file.seek(toFileOffset: candidate)
            if tryParseElement() != nil {
                logger.debug("Found Cluster at \(candidate)")
                return candidate
            }
            searchStart = candidate + 1
        }
        return nil
    }

    /// Reads every child of a TrackEntry, which may come in any order, and records the track's language and
    /// VobSub index once the whole entry is read.
    private func parseTrackEntry(for codecs: [String], until endOfEntryOffset: UInt64) -> (Int, String)? {
        var trackNumber: Int?
        var trackType: UInt64?
        var codecID: String?
        var language: String?
        var languageBCP47: String?
        var privateData: Data?
        var isForced = false
        var encodings: [MKVContentEncoding] = []

        while file.offsetInFile < endOfEntryOffset, let (elementID, elementSize) = tryParseElement() {
            let endOfElementOffset = file.offsetInFile + elementSize
            switch elementID {
            case EBML.trackNumberID:
                trackNumber = readUnsignedInteger(ofSize: elementSize).flatMap { $0 > 0 ? Int(exactly: $0) : nil }
                logger.debug("Found track number: \(String(describing: trackNumber))")
            case EBML.trackTypeID:
                trackType = readUnsignedInteger(ofSize: elementSize)
                logger.debug("Found track type: \(String(describing: trackType))")
            case EBML.codecID:
                codecID = readString(ofSize: elementSize)
                logger.debug("Found codec ID: \(String(describing: codecID))")
            case EBML.language:
                language = readString(ofSize: elementSize)
                logger.debug("Found language: \(String(describing: language))")
            case EBML.languageBCP47:
                languageBCP47 = readString(ofSize: elementSize)
                logger.debug("Found BCP 47 language: \(String(describing: languageBCP47))")
            case EBML.codecPrivate:
                privateData = file.readData(ofLength: Int(elementSize))
            case EBML.flagForced:
                isForced = readUnsignedInteger(ofSize: elementSize).map { $0 != 0 } ?? false
            case EBML.contentEncodings:
                encodings = readContentEncodings(until: endOfElementOffset)
            default:
                break
            }
            file.seek(toFileOffset: endOfElementOffset)
        }

        guard let trackNumber, let codecID else { return nil }
        if trackType == 0x11 { // TrackType subtitle
            subtitleTrackEntryNumbers.append(trackNumber)
        }

        // LanguageBCP47 takes precedence over Language when both are present. A track with neither is in
        // English: that is Language's default in the Matroska spec, and what FFmpeg reports for it.
        let trackLanguage = languageBCP47 ?? language ?? "eng"
        languages[trackNumber] = trackLanguage
        if isForced {
            forcedTracks.insert(trackNumber)
        }

        contentDecoders[trackNumber] = nil
        encodingFailures[trackNumber] = nil
        if !encodings.isEmpty {
            do {
                let decoder = try MKVContentDecoder(encodings)
                if decoder.decodesFrames {
                    contentDecoders[trackNumber] = decoder
                }
                if decoder.decodesPrivateData, let data = privateData {
                    privateData = try decoder.decodePrivateData(data)
                }
            } catch {
                encodingFailures[trackNumber] = error
            }
        }

        if codecID == "S_VOBSUB", let privateData = privateData.flatMap(string(from:)) {
            var idx = "# VobSub index file, v7 (do not modify this line!)\n" + privateData
            idx.append("langidx: 0\n")
            idx.append("\nid: \(trackLanguage), index: 0")
            codecPrivate[trackNumber] = idx
        }

        if codecs.contains(codecID) {
            return (trackNumber, codecID)
        }
        if codecID.hasPrefix("S_") {
            skippedSubtitleCodecs.append(codecID)
        }
        return nil
    }

    /// Reads TimestampScale from the Segment Info, or returns `nil` if there is none or it is zero. Leaves
    /// the file offset at the start of the Segment data.
    ///
    /// Info usually comes before the first Cluster, but may be anywhere in the Segment. Past the first
    /// Cluster, the Info entry of a SeekHead found before it is followed if there is one; otherwise, or if it
    /// does not lead to Info, the top-level elements are skipped one by one by their sizes until Info is
    /// found. A Cluster of unknown size cannot be skipped, so the search stops there.
    private func readTimestampScale(segmentDataOffset: UInt64, segmentEndOffset: UInt64) -> UInt64? {
        defer { file.seek(toFileOffset: segmentDataOffset) }
        let endOffset = min(segmentEndOffset, endOfFile)
        var infoSeekPosition: UInt64?
        var passedCluster = false

        file.seek(toFileOffset: segmentDataOffset)
        while file.offsetInFile < endOffset, let (elementID, elementSize) = ebmlParser.readEBMLElement() {
            let dataOffset = file.offsetInFile
            switch elementID {
            case EBML.segmentInfo:
                let endOfInfoOffset = min(dataOffset + (elementSize ?? endOffset), endOffset)
                return readTimestampScale(until: endOfInfoOffset)
            case EBML.seekHead where !passedCluster && infoSeekPosition == nil:
                if let elementSize {
                    infoSeekPosition = readInfoSeekPosition(until: min(dataOffset + elementSize, endOffset))
                }
            case EBML.cluster where !passedCluster:
                passedCluster = true
                if let infoSeekPosition,
                   let scale = readTimestampScale(atSeekPosition: infoSeekPosition,
                                                  segmentDataOffset: segmentDataOffset, endOffset: endOffset) {
                    return scale
                }
            default:
                break
            }
            guard let elementSize else {
                logger.debug("Element \(elementID.hex()) of unknown size before Segment Info, using default scale")
                return nil
            }
            file.seek(toFileOffset: dataOffset + elementSize)
        }
        return nil
    }

    /// Reads TimestampScale from the Info element that a SeekHead places at `seekPosition` bytes into the
    /// Segment data, or returns `nil` if there is no Info element there.
    private func readTimestampScale(atSeekPosition seekPosition: UInt64, segmentDataOffset: UInt64,
                                    endOffset: UInt64) -> UInt64? {
        let (infoOffset, overflow) = segmentDataOffset.addingReportingOverflow(seekPosition)
        guard !overflow, infoOffset < endOffset else {
            logger.debug("SeekHead Info position \(seekPosition) is past the end of the Segment")
            return nil
        }
        file.seek(toFileOffset: infoOffset)
        guard let (elementID, elementSize) = ebmlParser.readEBMLElement(), elementID == EBML.segmentInfo else {
            logger.debug("SeekHead Info position \(seekPosition) does not hold Segment Info")
            return nil
        }
        let dataOffset = file.offsetInFile
        return readTimestampScale(until: min(dataOffset + (elementSize ?? endOffset), endOffset))
    }

    /// Reads the children of a Segment Info element up to `endOfInfoOffset` and returns its TimestampScale,
    /// or `nil` if there is none or it is zero.
    private func readTimestampScale(until endOfInfoOffset: UInt64) -> UInt64? {
        while file.offsetInFile < endOfInfoOffset, let (elementID, elementSize) = tryParseElement() {
            let endOfElementOffset = file.offsetInFile + elementSize
            if elementID == EBML.timestampScale {
                return readUnsignedInteger(ofSize: elementSize).flatMap { $0 > 0 ? $0 : nil }
            }
            file.seek(toFileOffset: endOfElementOffset)
        }
        return nil
    }

    /// Reads the Seek entries of a SeekHead up to `endOfSeekHeadOffset` and returns the SeekPosition of the
    /// one for the Segment Info, or `nil` if there is none.
    private func readInfoSeekPosition(until endOfSeekHeadOffset: UInt64) -> UInt64? {
        while file.offsetInFile < endOfSeekHeadOffset, let (elementID, elementSize) = tryParseElement() {
            let endOfSeekOffset = min(file.offsetInFile + elementSize, endOfSeekHeadOffset)
            if elementID == EBML.seek {
                var seekID: UInt64?
                var seekPosition: UInt64?
                while file.offsetInFile < endOfSeekOffset, let (childID, childSize) = tryParseElement() {
                    let endOfChildOffset = file.offsetInFile + childSize
                    if childID == EBML.seekID {
                        seekID = readUnsignedInteger(ofSize: childSize)
                    } else if childID == EBML.seekPosition {
                        seekPosition = readUnsignedInteger(ofSize: childSize)
                    }
                    file.seek(toFileOffset: endOfChildOffset)
                }
                if seekID == UInt64(EBML.segmentInfo), let seekPosition {
                    return seekPosition
                }
            }
            file.seek(toFileOffset: endOfSeekOffset)
        }
        return nil
    }

    /// Reads an EBML unsigned integer element of `size` bytes, or returns `nil` if it is empty or too wide.
    private func readUnsignedInteger(ofSize size: UInt64) -> UInt64? {
        guard (1 ... 8).contains(size) else { return nil }
        return readFixedLengthNumber(from: file, length: Int(size))
    }

    /// Reads an ASCII string element of `size` bytes, dropping any null padding.
    private func readString(ofSize size: UInt64) -> String? {
        string(from: file.readData(ofLength: Int(size)))
    }

    /// `data` as an ASCII string, dropping any null padding.
    private func string(from data: Data) -> String? {
        var data = data
        data.removeNullBytes()
        return String(data: data, encoding: .ascii)
    }

    /// Reads the ContentEncoding children of a ContentEncodings element up to `endOffset`.
    private func readContentEncodings(until endOffset: UInt64) -> [MKVContentEncoding] {
        var encodings: [MKVContentEncoding] = []
        while file.offsetInFile < endOffset, let (elementID, elementSize) = tryParseElement() {
            let endOfElementOffset = min(file.offsetInFile + elementSize, endOffset)
            if elementID == EBML.contentEncoding {
                encodings.append(readContentEncoding(until: endOfElementOffset))
            }
            file.seek(toFileOffset: endOfElementOffset)
        }
        return encodings
    }

    /// Reads the children of a ContentEncoding up to `endOffset`, taking the Matroska default for any that
    /// is missing or empty.
    private func readContentEncoding(until endOffset: UInt64) -> MKVContentEncoding {
        var encoding = MKVContentEncoding()
        while file.offsetInFile < endOffset, let (elementID, elementSize) = tryParseElement() {
            let endOfElementOffset = min(file.offsetInFile + elementSize, endOffset)
            switch elementID {
            case EBML.contentEncodingOrder:
                encoding.order = readUnsignedInteger(ofSize: elementSize) ?? 0
            case EBML.contentEncodingScope:
                encoding.scope = readUnsignedInteger(ofSize: elementSize) ?? 1
            case EBML.contentEncodingType:
                encoding.type = readUnsignedInteger(ofSize: elementSize) ?? 0
            case EBML.contentEncryption:
                encoding.isEncrypted = true
            case EBML.contentCompression:
                readContentCompression(until: endOfElementOffset, into: &encoding)
            default:
                break
            }
            file.seek(toFileOffset: endOfElementOffset)
        }
        return encoding
    }

    /// Reads the children of a ContentCompression up to `endOffset` into `encoding`.
    private func readContentCompression(until endOffset: UInt64, into encoding: inout MKVContentEncoding) {
        while file.offsetInFile < endOffset, let (elementID, elementSize) = tryParseElement() {
            let endOfElementOffset = min(file.offsetInFile + elementSize, endOffset)
            if elementID == EBML.contentCompAlgo {
                encoding.compressionAlgorithm = readUnsignedInteger(ofSize: elementSize) ?? 0
            } else if elementID == EBML.contentCompSettings {
                encoding.compressionSettings = file.readData(ofLength: Int(endOfElementOffset - file.offsetInFile))
            }
            file.seek(toFileOffset: endOfElementOffset)
        }
    }

    /// Reads the Cluster Timestamp, an unsigned integer, or returns `nil` if it is missing or wider than 8 bytes.
    private func extractClusterTimestamp() -> UInt64? {
        guard let (timestampElementSize, _) = findElement(withID: EBML.timestamp) as? (UInt64, UInt32) else {
            return nil
        }
        let endOfElementOffset = file.offsetInFile + timestampElementSize
        guard timestampElementSize <= 8,
              let timestamp = readFixedLengthNumber(from: file, length: Int(timestampElementSize))
        else {
            file.seek(toFileOffset: endOfElementOffset)
            return nil
        }
        return timestamp
    }

    private func parseBlocks(until clusterEndOffset: UInt64, for tracks: [Int: String], with clusterTimestamp: UInt64,
                             into trackData: inout [Int: Data]) {
        // A Block must end within its Cluster, which may itself be cut short by the end of the file.
        let endOffset = min(clusterEndOffset, endOfFile)
        while file.offsetInFile < clusterEndOffset {
            // swiftformat:disable:next redundantSelf
            logger.debug("Looking for Block at Offset: \(self.file.offsetInFile)/\(clusterEndOffset)")

            guard let found = findBlockTypeAndSize(until: endOffset) else { break }
            let (blockSize, blockStartOffset, groupEndOffset) = (found.blockSize, found.blockStartOffset,
                                                                 found.groupEndOffset)

            // A Block must also end within its BlockGroup, when the end of the group is known.
            let blockLimit = groupEndOffset ?? endOffset
            let (blockEndOffset, overflow) = blockStartOffset.addingReportingOverflow(blockSize)
            guard !overflow, blockEndOffset <= blockLimit else {
                logger.debug("Block at \(blockStartOffset) of size \(blockSize) runs past its parent, skipping")
                file.seek(toFileOffset: groupEndOffset ?? max(endOffset, blockStartOffset))
                continue
            }

            // The header of track number, timestamp and flags must fit in the block, or the block is skipped.
            guard let (blockTrackNumber, blockTimestamp) = readTrackNumber(from: file),
                  file.offsetInFile <= blockEndOffset,
                  let payloadSize = Int(exactly: blockEndOffset - file.offsetInFile)
            else {
                logger.debug("Block at \(blockStartOffset) of size \(blockSize) is too short for its header, skipping")
                file.seek(toFileOffset: groupEndOffset ?? blockEndOffset)
                continue
            }

            let pts = calculateAbsolutePTS(clusterTimestamp, blockTimestamp, timestampScale: timestampScale)
            let start: TimeInterval
            switch tracks[blockTrackNumber] {
            case "S_HDMV/PGS":
                guard let frame = readFrame(ofSize: payloadSize, for: blockTrackNumber) else {
                    file.seek(toFileOffset: groupEndOffset ?? blockEndOffset)
                    continue
                }
                appendPGSBlock(frame, at: pts, to: &trackData[blockTrackNumber, default: Data()])
                // The decoder reads the PTS back from the 32 bits a PGS header holds.
                start = TimeInterval(UInt32(truncatingIfNeeded: pts)) / 90000
            case "S_VOBSUB":
                guard let frame = readFrame(ofSize: payloadSize, for: blockTrackNumber) else {
                    file.seek(toFileOffset: groupEndOffset ?? blockEndOffset)
                    continue
                }
                appendVobSubBlock(frame, at: pts, for: blockTrackNumber,
                                  to: &trackData[blockTrackNumber, default: Data()])
                // The decoder reads the PTS back from the 33 bits a PES header holds.
                start = TimeInterval(pts & 0x1_FFFF_FFFF) / 90000
            default:
                file.seek(toFileOffset: groupEndOffset ?? blockEndOffset)
                continue
            }
            // BlockDuration may come before or after the Block in its group.
            var durationTicks = found.duration
            if found.inGroup, durationTicks == nil {
                file.seek(toFileOffset: blockEndOffset)
                durationTicks = readBlockDuration(until: blockLimit, stopAtNonChild: groupEndOffset == nil)
            }
            blockTimes[blockTrackNumber, default: []].append(MKVBlockTime(start: start,
                                                                          duration: seconds(of: durationTicks)))
            // Skip the rest of the block, all of it if it is for a different track, and the rest of its group.
            file.seek(toFileOffset: groupEndOffset ?? blockEndOffset)
        }
    }

    /// Reads the frame of a block, its `payloadSize` bytes after the header, and undoes the track's
    /// ContentEncodings on it. Returns `nil`, and counts the block as one that could not be decoded, if they
    /// cannot be undone.
    ///
    /// Each frame is read and decoded on its own, so a compressed track is never held whole in memory.
    private func readFrame(ofSize payloadSize: Int, for trackNumber: Int) -> Data? {
        let frame = file.readData(ofLength: payloadSize)
        guard let decoder = contentDecoders[trackNumber] else { return frame }
        do {
            return try decoder.decodeFrame(frame)
        } catch {
            // swiftformat:disable:next redundantSelf
            logger.debug("Block of track \(trackNumber) before \(self.file.offsetInFile) not decoded: \(error)")
            blockDecodingFailures[trackNumber, default: (count: 0, firstError: error)].count += 1
            return nil
        }
    }

    /// Adds `raw`, the PGS segments of a block's frame, to the track's PGS stream, `stream`, each segment
    /// behind a header carrying the block's 90 kHz presentation timestamp, `pts`.
    private func appendPGSBlock(_ raw: Data, at pts: UInt64, to stream: inout Data) {
        let pgsHeader = Data([0x50, 0x47] + encodePTSForPGS(pts) + [0x00, 0x00, 0x00, 0x00])

        var offset = 0
        while (offset + 3) <= raw.count, let declaredSize = raw.getUInt16BE(at: offset + 1) {
            let segmentSize = min(Int(declaredSize) + 3, raw.count - offset)
            logger.debug("Segment size \(segmentSize) at \(offset) type \(raw[offset].hex())")

            stream.append(pgsHeader)
            stream.append(raw.subdata(in: offset ..< segmentSize + offset))
            offset += segmentSize
        }
    }

    /// Adds `subpicture`, the frame of a block, to the track's VobSub stream, `stream`, at the 90 kHz
    /// presentation timestamp `pts`, and adds it to the track's index.
    private func appendVobSubBlock(_ subpicture: Data, at pts: UInt64, for trackNumber: Int,
                                   to stream: inout Data) {
        let offset = String(format: "%09X", stream.count)
        stream.append(vobSubPacks(of: subpicture, at: pts))
        codecPrivate[trackNumber]?.append("\ntimestamp: \(formatTime(pts)), filepos: \(offset)")
    }

    /// `subpicture` as the 2,048 byte MPEG-2 program stream packs of a VobSub.
    ///
    /// Each pack is a pack header, the header of a private stream 1 PES packet and as much of the
    /// subpicture as fits. Only the first PES header carries the PTS, which leaves 2,019 bytes for the
    /// subpicture in the first pack and 2,024 in each after it.
    private func vobSubPacks(of subpicture: Data, at pts: UInt64) -> Data {
        let packHeader = vobSubPackHeader(systemClockReference: pts)
        var ptsBytes = encodePTSForVobSub(from: pts)
        var chunkStart = subpicture.startIndex
        var remainingSize = subpicture.count
        var packs = Data()
        repeat {
            let chunkSize = min(remainingSize, 2024 - ptsBytes.count)
            // PES length includes the flags, header length, PTS and stream ID after it.
            let pesLength = withUnsafeBytes(of: UInt16(3 + ptsBytes.count + 1 + chunkSize).bigEndian) { Array($0) }
            // swiftformat:disable all
            packs.append(contentsOf: packHeader)                            // PS pack header
            packs.append(contentsOf: [0x00, 0x00, 0x01, 0xBD])              // PES packet start code
            packs.append(contentsOf: pesLength)                             // PES packet length
            packs.append(contentsOf: [0x81,                                 // MPEG-2 PES flags, original
                                      ptsBytes.isEmpty ? 0x00 : 0x80,       // PTS DTS flag
                                      UInt8(ptsBytes.count)])               // PTS data length
            packs.append(contentsOf: ptsBytes)                              // PTS data
            packs.append(vobSubSubstreamID)                                 // Subpicture stream ID
            // swiftformat:enable all
            packs.append(subpicture[chunkStart ..< chunkStart + chunkSize])
            chunkStart += chunkSize
            remainingSize -= chunkSize
            ptsBytes = []
        } while remainingSize > 0
        return packs
    }

    /// Finds the next SimpleBlock, or the Block of the next BlockGroup, before `endOffset`, leaving the file at
    /// the start of the block's data. Returns the block's size and data offset, whether it is in a BlockGroup,
    /// the end of the group when it is known, and the group's BlockDuration if it comes before the Block.
    ///
    /// A BlockGroup with no Block is skipped. The Block is searched for only within its group, which ends at
    /// its size or at `endOffset`, whichever is first. A group of unknown size, or one whose size runs to or
    /// past the end of the file, has no known end, so it also ends at the first element that cannot be in a
    /// BlockGroup, and the search goes on from that element.
    ///
    /// The group's other children are passed over.
    private func findBlockTypeAndSize(until endOffset: UInt64) -> FoundBlock? {
        while file.offsetInFile < endOffset {
            guard case let (elementSize?, elementID?) = findElement(withID: EBML.simpleBlock, EBML.blockGroup)
            else { return nil }
            let dataOffset = file.offsetInFile
            guard elementID == EBML.blockGroup else {
                return FoundBlock(blockSize: elementSize, blockStartOffset: dataOffset)
            }

            // tryParseElement cuts an unknown size, or one past the end of the file, at the end of the file.
            let hasKnownEnd = dataOffset + elementSize < endOfFile
            let groupEndOffset = max(min(dataOffset + elementSize, endOffset), dataOffset)
            if let (blockSize, duration) = findBlock(until: groupEndOffset, stopAtNonChild: !hasKnownEnd) {
                return FoundBlock(blockSize: blockSize, blockStartOffset: file.offsetInFile,
                                  groupEndOffset: hasKnownEnd ? groupEndOffset : nil, inGroup: true,
                                  duration: duration)
            }
            logger.debug("BlockGroup at \(dataOffset) has no Block, skipping")
            if hasKnownEnd {
                file.seek(toFileOffset: groupEndOffset)
            }
        }
        return nil
    }

    /// Reads the children of a BlockGroup up to `groupEndOffset` and returns the size of its Block and the
    /// BlockDuration before it, if any, leaving the file at the start of the Block's data, or returns `nil` if
    /// there is no Block. If `stopAtNonChild`, the group ends before the first element that cannot be in a
    /// BlockGroup, and the file is left there.
    private func findBlock(until groupEndOffset: UInt64, stopAtNonChild: Bool) -> (UInt64, UInt64?)? {
        var duration: UInt64?
        while file.offsetInFile < groupEndOffset {
            let childOffset = file.offsetInFile
            guard let (childID, childSize) = tryParseElement() else { return nil }
            let childDataOffset = file.offsetInFile
            if childID == EBML.block {
                return (childSize, duration)
            }
            if stopAtNonChild, !EBML.blockGroupChildren.contains(childID) {
                file.seek(toFileOffset: childOffset)
                return nil
            }
            if childID == EBML.blockDuration {
                duration = readUnsignedInteger(ofSize: childSize)
            }
            file.seek(toFileOffset: childDataOffset + childSize)
        }
        return nil
    }

    /// Reads the children of a BlockGroup after its Block, up to `groupEndOffset`, and returns its
    /// BlockDuration, or `nil` if there is none. If `stopAtNonChild`, the group ends at the first element that
    /// cannot be in a BlockGroup. The file is left wherever the reading stopped.
    private func readBlockDuration(until groupEndOffset: UInt64, stopAtNonChild: Bool) -> UInt64? {
        while file.offsetInFile < groupEndOffset {
            guard let (childID, childSize) = tryParseElement(),
                  !stopAtNonChild || EBML.blockGroupChildren.contains(childID) else { return nil }
            let childDataOffset = file.offsetInFile
            if childID == EBML.blockDuration {
                return readUnsignedInteger(ofSize: childSize)
            }
            file.seek(toFileOffset: childDataOffset + childSize)
        }
        return nil
    }

    /// A BlockDuration of `ticks` TimestampScale units in seconds, or `nil` if there is none or it is zero.
    private func seconds(of ticks: UInt64?) -> TimeInterval? {
        guard let ticks, ticks > 0 else { return nil }
        return TimeInterval(ticks) * TimeInterval(timestampScale) / 1000000000
    }

    /// Reads the track number and timestamp from a Block or SimpleBlock header, leaving the file at the end of
    /// the header, or returns `nil` if the file ends first or the track number is malformed.
    ///
    /// The lacing bits of the flags are logged but not acted on: a laced block, which holds several frames, is
    /// read as one frame. Subtitle tracks are not laced in practice.
    private func readTrackNumber(from file: FileReader) -> (trackNumber: Int, timestamp: Int16)? {
        // A VINT is at most eight bytes, so its value, less the length marker, always fits in Int.
        guard let trackNumber = ebmlParser.readVINT(elementSize: true).map(Int.init),
              // The timestamp is a signed 16-bit offset from the cluster timestamp.
              let timestamp = readFixedLengthNumber(from: file, length: 2).map(Int16.init(truncatingIfNeeded:)),
              let flags = file.readByte()
        else { return nil }

        let lacingFlag = (flags >> 1) & 0x03 // Bits 1 and 2 are the lacing type
        logger.debug("Track number: \(trackNumber), Timestamp: \(timestamp), Lacing type: \(lacingFlag)")
        return (trackNumber, timestamp)
    }
}

/// A block found in a Cluster: where its data is, and the BlockGroup it is in, if any.
private struct FoundBlock {
    var blockSize: UInt64
    var blockStartOffset: UInt64
    /// The end of the block's BlockGroup, when it is in one whose end is known.
    var groupEndOffset: UInt64?
    var inGroup = false
    /// The group's BlockDuration, in TimestampScale units, when it comes before the Block.
    var duration: UInt64?
}
