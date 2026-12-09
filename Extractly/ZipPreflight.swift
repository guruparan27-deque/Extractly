//
//  ZipPreflight.swift
//  Extractly
//
//  A read-only check of a ZIP's table of contents (its "central directory"),
//  done BEFORE anything is extracted.
//
//  Why it exists: ZIPFoundation 0.9.21 silently STOPS reading an archive at the
//  first password-protected (encrypted) entry, without any error. Everything from
//  that entry on would be missing, and the extraction would still look successful.
//  This check finds such entries first, and also confirms that ZIPFoundation can
//  read exactly as many entries as the ZIP says it contains.
//
//  How a ZIP ends (simplified):
//    [file data…] [central directory: one header per entry]
//    [ZIP64 end record + ZIP64 locator]   ← only in "ZIP64" archives (very large ZIPs)
//    [end-of-central-directory record]    ← says where the central directory is
//
//  Nothing in the file is trusted: every count, size and offset is checked
//  against the real file size before it is used.
//

import Foundation
import ZIPFoundation

nonisolated enum ZipPreflight {

    /// What the check found in a ZIP that is safe to extract.
    nonisolated struct Report: Equatable {
        /// Number of entries (files, folders, links) listed in the central directory.
        let entryCount: UInt64
        /// True if the ZIP uses the ZIP64 format.
        let usesZIP64: Bool
    }

    /// Why a ZIP was rejected. None of these contain file paths, so they are safe to log.
    nonisolated enum Problem: Error, Equatable {
        /// No end-of-central-directory record: not a ZIP, or cut off.
        case notAZip
        /// One or more entries are password-protected (encrypted).
        case encryptedEntries(count: UInt64)
        /// A split ("multi-part") ZIP, e.g. .z01, .z02… parts.
        case multiPart
        /// The table of contents is inconsistent or points outside the file.
        case malformed(reason: String)
        /// A valid ZIP64 layout that ZIPFoundation 0.9.21 can't read (it would extract
        /// nothing): a ZIP64 record with extensible data, or one at the very start of
        /// the file, while the standard end record only holds "see ZIP64" markers.
        case unsupportedZIP64Layout
        /// ZIPFoundation can read a different number of entries than the ZIP lists.
        case unreadableEntries(listed: UInt64, readable: UInt64)
        /// The ZIP file was modified while it was being extracted.
        case changedDuringExtraction
    }

    /// Size, modification date and file number: used to notice if the ZIP
    /// is replaced or modified while it is being extracted.
    nonisolated struct Fingerprint: Equatable {
        let size: UInt64
        let modificationDate: Date?
        let fileNumber: UInt64
    }

    // MARK: - Public entry points

    /// Full check used before extraction:
    /// 1. reads the central directory (and rejects encrypted entries), then
    /// 2. confirms ZIPFoundation can read every one of those entries.
    /// - Throws: `Problem`, or a file-reading / ZIPFoundation error.
    @discardableResult
    static func check(_ url: URL) throws -> Report {
        let report = try inspect(url)
        // ZIPFoundation stops at the first entry it can't read (see the top of this file),
        // so counting what it reads tells us whether it would extract everything.
        var readable: UInt64 = 0
        for _ in try Archive(url: url, accessMode: .read) { readable += 1 }
        guard readable == report.entryCount else {
            throw Problem.unreadableEntries(listed: report.entryCount, readable: readable)
        }
        return report
    }

    /// Reads and validates the central directory only (no ZIPFoundation involved).
    /// - Throws: `Problem.encryptedEntries` if any entry is encrypted, or another `Problem`.
    static func inspect(_ url: URL) throws -> Report {
        let reader = try Reader(url: url)
        defer { reader.close() }

        // 1. Find the end-of-central-directory record, the same way ZIPFoundation does,
        //    so both look at the very same table of contents.
        let eocdOffset = try findEndOfCentralDirectory(reader)
        let eocd = try reader.bytes(at: eocdOffset, count: 22)
        let commentLength = UInt64(eocd.le(UInt16.self, at: 20))
        guard eocdOffset + 22 + commentLength <= reader.size else {
            throw Problem.malformed(reason: "end record comment runs past the end of the file")
        }

        var diskNumber = UInt64(eocd.le(UInt16.self, at: 4))
        var centralDirectoryDisk = UInt64(eocd.le(UInt16.self, at: 6))
        var entriesOnThisDisk = UInt64(eocd.le(UInt16.self, at: 8))
        var entryCount = UInt64(eocd.le(UInt16.self, at: 10))
        var directorySize = UInt64(eocd.le(UInt32.self, at: 12))
        var directoryOffset = UInt64(eocd.le(UInt32.self, at: 16))
        var directoryMustEndBy = eocdOffset

        // 2. ZIP64: a 20-byte "locator" directly before the end record points to the
        //    ZIP64 end record. That record is 56 bytes, optionally followed by an
        //    "extensible data sector", and must end exactly where the locator starts.
        var usesZIP64 = false
        if eocdOffset >= 20,
           let locator = try? reader.bytes(at: eocdOffset - 20, count: 20),
           locator.le(UInt32.self, at: 0) == 0x07064b50 {
            usesZIP64 = true
            let locatorOffset = eocdOffset - 20
            // A single-file ZIP64 archive is "disk 0 of 1" (some tools write 0 disks).
            guard locator.le(UInt32.self, at: 4) == 0, locator.le(UInt32.self, at: 16) <= 1 else {
                throw Problem.multiPart
            }

            // Follow the locator to the record (it may start at offset 0).
            let recordOffset = locator.le(UInt64.self, at: 8)
            guard recordOffset <= locatorOffset, locatorOffset - recordOffset >= 56 else {
                throw Problem.malformed(reason: "ZIP64 end record lies outside the file")
            }
            let record = try reader.bytes(at: recordOffset, count: 56)
            guard record.le(UInt32.self, at: 0) == 0x06064b50 else {
                throw Problem.malformed(reason: "bad ZIP64 end record signature")
            }
            // The size field counts everything after its own first 12 bytes:
            // 44 fixed bytes plus any extensible data. It must end exactly at the locator.
            let recordSize = record.le(UInt64.self, at: 4)
            guard recordSize >= 44, recordSize == locatorOffset - recordOffset - 12 else {
                throw Problem.malformed(reason: "ZIP64 end record size doesn't match its position")
            }

            let zip64Values = [UInt64(record.le(UInt32.self, at: 16)),   // disk number
                               UInt64(record.le(UInt32.self, at: 20)),   // central directory disk
                               record.le(UInt64.self, at: 24),           // entries on this disk
                               record.le(UInt64.self, at: 32),           // entries in total
                               record.le(UInt64.self, at: 40),           // central directory size
                               record.le(UInt64.self, at: 48)]           // central directory offset
            let standardValues = [diskNumber, centralDirectoryDisk, entriesOnThisDisk,
                                  entryCount, directorySize, directoryOffset]
            // "All bits set" in a standard field means "see the ZIP64 record".
            let markers: [UInt64] = [0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF_FFFF, 0xFFFF_FFFF]
            // Each standard field holds either the same value or that marker.
            for index in zip64Values.indices
            where standardValues[index] != zip64Values[index] && standardValues[index] != markers[index] {
                throw Problem.malformed(reason: "standard and ZIP64 end records disagree")
            }

            // ZIPFoundation 0.9.21 does NOT follow the locator: it only uses a ZIP64 record
            // that sits exactly 56 bytes before the locator, and only if the locator starts
            // after byte 56. Otherwise it uses the standard values. Make sure it will read
            // the same table of contents as this check, or refuse the ZIP.
            let zipFoundationSeesARecord = locatorOffset > 56
                && (try? reader.bytes(at: locatorOffset - 56, count: 4))?.le(UInt32.self, at: 0) == 0x06064b50
            if zipFoundationSeesARecord {
                guard locatorOffset - 56 == recordOffset else {
                    throw Problem.malformed(reason: "a second ZIP64 end record is hidden in the extensible data")
                }
            } else {
                // ZIPFoundation will use the standard values: they must be the real ones.
                guard standardValues == zip64Values else { throw Problem.unsupportedZIP64Layout }
            }

            diskNumber = zip64Values[0]
            centralDirectoryDisk = zip64Values[1]
            entriesOnThisDisk = zip64Values[2]
            entryCount = zip64Values[3]
            directorySize = zip64Values[4]
            directoryOffset = zip64Values[5]
            directoryMustEndBy = recordOffset
        }

        // 3. Validate the numbers before trusting them.
        guard diskNumber == 0, centralDirectoryDisk == 0 else { throw Problem.multiPart }
        guard entriesOnThisDisk == entryCount else {
            throw Problem.malformed(reason: "entry counts disagree")
        }
        let (directoryEnd, overflow) = directoryOffset.addingReportingOverflow(directorySize)
        guard !overflow, directoryEnd <= directoryMustEndBy else {
            throw Problem.malformed(reason: "central directory lies outside the file")
        }
        // Each header is at least 46 bytes, so the count can't exceed what fits.
        // (This also stops absurd counts from causing a very long loop.)
        guard entryCount <= directorySize / 46 else {
            throw Problem.malformed(reason: "more entries listed than the central directory can hold")
        }

        // 4. Walk every central directory header, staying inside the directory.
        var position = directoryOffset
        var encrypted: UInt64 = 0
        for _ in 0..<entryCount {
            guard directoryEnd - position >= 46 else {
                throw Problem.malformed(reason: "central directory header cut off")
            }
            let header = try reader.bytes(at: position, count: 46)
            guard header.le(UInt32.self, at: 0) == 0x02014b50 else {
                throw Problem.malformed(reason: "bad central directory header signature")
            }
            let flags = header.le(UInt16.self, at: 8)
            let method = header.le(UInt16.self, at: 10)
            // Bit 0: encrypted. Bit 6: "strong" encryption. Method 99: AES (WinZip).
            if flags & 0x0001 != 0 || flags & 0x0040 != 0 || method == 99 {
                encrypted += 1
            }
            let variableLength = UInt64(header.le(UInt16.self, at: 28))   // file name
                + UInt64(header.le(UInt16.self, at: 30))                  // extra field
                + UInt64(header.le(UInt16.self, at: 32))                  // comment
            guard directoryEnd - position - 46 >= variableLength else {
                throw Problem.malformed(reason: "central directory header runs past the directory")
            }
            position += 46 + variableLength
        }
        // The headers must fill the directory exactly: nothing missing, nothing hidden.
        guard position == directoryEnd else {
            throw Problem.malformed(reason: "central directory size doesn't match its entries")
        }

        if encrypted > 0 { throw Problem.encryptedEntries(count: encrypted) }
        return Report(entryCount: entryCount, usesZIP64: usesZIP64)
    }

    /// The ZIP's current size, modification date and file number.
    static func fingerprint(of url: URL) throws -> Fingerprint {
        let attributes = try FileManager().attributesOfItem(atPath: url.path)
        return Fingerprint(size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
                           modificationDate: attributes[.modificationDate] as? Date,
                           fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }

    // MARK: - Helpers

    /// Finds the LAST end-of-central-directory signature that starts at least 22 bytes
    /// before the end of the file. ZIPFoundation 0.9.21 picks the same one
    /// (`Archive.scanForEndOfCentralDirectoryRecord`).
    private static func findEndOfCentralDirectory(_ reader: Reader) throws -> UInt64 {
        guard reader.size >= 22 else { throw Problem.notAZip }
        let signature = Data([0x50, 0x4b, 0x05, 0x06])
        let chunkSize: UInt64 = 64 * 1024
        // Search the bytes before `end`; a signature may start at size - 22 at the latest.
        var end = reader.size - 22 + 4
        while end >= 4 {
            let start = end > chunkSize ? end - chunkSize : 0
            let chunk = try reader.bytes(at: start, count: Int(end - start))
            if let range = chunk.range(of: signature, options: .backwards) {
                return start + UInt64(range.lowerBound - chunk.startIndex)
            }
            guard start > 0 else { break }
            end = start + 3   // overlap, so a signature split between chunks is still found
        }
        throw Problem.notAZip
    }

    /// Reads exact byte ranges from the ZIP; never reads past the end of the file.
    private final class Reader {
        let size: UInt64
        private let handle: FileHandle

        init(url: URL) throws {
            handle = try FileHandle(forReadingFrom: url)
            size = try handle.seekToEnd()
        }

        func bytes(at offset: UInt64, count: Int) throws -> Data {
            guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
                throw Problem.malformed(reason: "read past the end of the file")
            }
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: count) ?? Data()
            guard data.count == count else {
                throw Problem.malformed(reason: "file ended early")
            }
            return data
        }

        func close() { try? handle.close() }
    }
}

private extension Data {
    /// Reads a little-endian integer (ZIP files store numbers this way) at `offset`.
    nonisolated func le<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        for index in 0..<MemoryLayout<T>.size {
            value |= T(self[startIndex + offset + index]) << (8 * index)
        }
        return value
    }
}
