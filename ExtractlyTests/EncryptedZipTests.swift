//
//  EncryptedZipTests.swift
//  ExtractlyTests
//
//  Regression tests for: "a password-protected ZIP is reported as extracted
//  successfully, but its encrypted files are missing".
//
//  Cause: ZIPFoundation 0.9.21 silently STOPS reading an archive at the first
//  encrypted entry. ZipPreflight now checks the ZIP before anything is extracted.
//
//  Fixtures (made with /usr/bin/zip, password "extractly-test"):
//  - encrypted-dir.zip         encrypted-dir/ (not encrypted) + encrypted-dir/secret.txt (encrypted)
//  - encrypted-then-plain.zip  …/secret.txt (encrypted) followed by …/after.txt (NOT encrypted)
//  - zip64-encrypted.zip       ZIP64 format (zip -fz), one encrypted file
//  - zip64-plain.zip           ZIP64 format, nothing encrypted: must still extract
//

import Foundation
import Testing
import ZIPFoundation
@testable import Extractly

private final class BundleToken {}

struct EncryptedZipTests {

    // MARK: - Helpers

    private func fixture(_ name: String) -> URL {
        Bundle(for: BundleToken.self).url(forResource: name, withExtension: "zip")!
    }

    private func makeTempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EncryptedZipTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Every item inside `folder` (hidden ones included): relative path -> file bytes (nil for folders).
    private func snapshot(_ folder: URL) -> [String: Data?] {
        var result: [String: Data?] = [:]
        let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                   options: [])?.compactMap { $0 as? URL } ?? []
        let base = folder.standardizedFileURL.path + "/"
        for item in items {
            let path = item.standardizedFileURL.path.replacingOccurrences(of: base, with: "")
            let isFolder = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            result[path] = isFolder ? nil : (try? Data(contentsOf: item))
        }
        return result
    }

    /// A destination that already has content, including a folder with the ZIP's name.
    private func makeDestinationWithContent(in work: URL, zipName: String) throws -> URL {
        let destination = work.appendingPathComponent("destination", isDirectory: true)
        let existing = destination.appendingPathComponent(zipName, isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: destination.appendingPathComponent("keep.txt"))
        try Data("older extraction".utf8).write(to: existing.appendingPathComponent("old.txt"))
        return destination
    }

    /// Copies `source` into `work/zips/` so its bytes and dates can be compared afterwards.
    private func copyZip(_ source: URL, into work: URL, named name: String? = nil) throws -> URL {
        let zips = work.appendingPathComponent("zips", isDirectory: true)
        try FileManager.default.createDirectory(at: zips, withIntermediateDirectories: true)
        let copy = zips.appendingPathComponent(name ?? source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    private func modificationDate(_ url: URL) throws -> Date? {
        try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Runs an extraction that MUST fail, and checks everything that must stay untouched:
    /// the destination (byte for byte, hidden items included) and the original ZIP.
    /// - Returns: the error, for further checks.
    @discardableResult
    private func expectRejected(_ zip: URL, work: URL,
                                sourceLocation: SourceLocation = #_sourceLocation) throws -> ExtractionError {
        let zipName = zip.deletingPathExtension().lastPathComponent
        let destination = try makeDestinationWithContent(in: work, zipName: zipName)
        let destinationBefore = snapshot(destination)
        let zipBytesBefore = try Data(contentsOf: zip)
        let zipDateBefore = try modificationDate(zip)

        let error = try #require(throws: ExtractionError.self, sourceLocation: sourceLocation) {
            try ExtractionService.extract(zipURL: zip, into: destination)
        }

        // Never success, never "cancelled", nothing left behind.
        #expect(!error.wasCancelled, sourceLocation: sourceLocation)
        #expect(error.leftoverFolder == nil, sourceLocation: sourceLocation)
        // The destination is exactly as it was: no new folder ("<name> 2"), no hidden
        // ".Extractly-….partial" temporary folder, existing files unchanged.
        #expect(snapshot(destination) == destinationBefore, sourceLocation: sourceLocation)
        // The original ZIP is untouched.
        #expect(try Data(contentsOf: zip) == zipBytesBefore, sourceLocation: sourceLocation)
        #expect(try modificationDate(zip) == zipDateBefore, sourceLocation: sourceLocation)
        return error
    }

    // MARK: - The reported bug

    @Test("Unencrypted folder + encrypted file (zip -er) is rejected, not reported as success")
    func encryptedDirectoryZipIsRejected() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try copyZip(fixture("encrypted-dir"), into: work)

        let error = try expectRejected(zip, work: work)
        #expect(error.message.contains("password-protected"))
    }

    @Test("An unencrypted file AFTER an encrypted one is not extracted on its own")
    func encryptedThenPlainIsRejected() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try copyZip(fixture("encrypted-then-plain"), into: work)

        let error = try expectRejected(zip, work: work)
        #expect(error.message.contains("password-protected"))
    }

    @Test("An encrypted ZIP64 archive is rejected")
    func encryptedZIP64IsRejected() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try copyZip(fixture("zip64-encrypted"), into: work)

        #expect(throws: ZipPreflight.Problem.encryptedEntries(count: 1)) { try ZipPreflight.inspect(zip) }
        let error = try expectRejected(zip, work: work)
        #expect(error.message.contains("password-protected"))
    }

    // MARK: - Normal ZIPs still work

    @Test("Standard ZIPs pass the check, and the counts match what ZIPFoundation reads",
          arguments: ["plain", "nested", "zip64-plain"])
    func normalZipsPassTheCheck(name: String) throws {
        let zip = fixture(name)
        let report = try ZipPreflight.check(zip)
        var readable: UInt64 = 0
        for _ in try Archive(url: zip, accessMode: .read) { readable += 1 }
        #expect(report.entryCount == readable)
        #expect(report.entryCount > 0)
        #expect(report.usesZIP64 == (name == "zip64-plain"))
    }

    @Test("A ZIP64 archive without encryption extracts completely")
    func zip64PlainExtracts() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }

        let output = try ExtractionService.extract(zipURL: fixture("zip64-plain"), into: work)
        let contents = snapshot(output)
        #expect(contents.keys.sorted() == ["zip64-plain", "zip64-plain/hello.txt",
                                           "zip64-plain/sub", "zip64-plain/sub/world.txt"])
        #expect(contents["zip64-plain/hello.txt"] == Data("hello zip64\n".utf8))
        #expect(contents["zip64-plain/sub/world.txt"] == Data("world zip64\n".utf8))
        // Only the finished folder is left: no temporary folder.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: work.path)
        #expect(leftovers == [output.lastPathComponent])
    }

    // MARK: - The check reads the table of contents itself (byte-level edits of plain.zip)

    /// Little helper for editing a classic (non-ZIP64) ZIP's table of contents in memory.
    private struct ZipBytes {
        var data: Data
        var eocd: Int { data.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards)!.lowerBound }

        func u16(_ offset: Int) -> Int { Int(data[offset]) | Int(data[offset + 1]) << 8 }
        func u32(_ offset: Int) -> Int { u16(offset) | u16(offset + 2) << 16 }
        mutating func set16(_ offset: Int, _ value: Int) {
            data[offset] = UInt8(value & 0xff); data[offset + 1] = UInt8((value >> 8) & 0xff)
        }
        mutating func set32(_ offset: Int, _ value: Int) {
            set16(offset, value & 0xffff); set16(offset + 2, (value >> 16) & 0xffff)
        }

        /// Offsets of every central directory header.
        var headers: [Int] {
            var result: [Int] = []
            var position = u32(eocd + 16)
            for _ in 0..<u16(eocd + 10) {
                result.append(position)
                position += 46 + u16(position + 28) + u16(position + 30) + u16(position + 32)
            }
            return result
        }
    }

    /// Writes an edited copy of plain.zip into `work`.
    private func editedPlainZip(in work: URL, named name: String, edit: (inout ZipBytes) -> Void) throws -> URL {
        var bytes = ZipBytes(data: try Data(contentsOf: fixture("plain")))
        try #require(bytes.headers.count >= 2, "plain.zip should have several entries")
        edit(&bytes)
        let zips = work.appendingPathComponent("zips", isDirectory: true)
        try FileManager.default.createDirectory(at: zips, withIntermediateDirectories: true)
        let url = zips.appendingPathComponent(name + ".zip")
        try bytes.data.write(to: url)
        return url
    }

    @Test("The encrypted flag on any entry is detected (not tied to one fixture)")
    func encryptedFlagIsDetected() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try editedPlainZip(in: work, named: "flagged") { bytes in
            let header = bytes.headers[1]
            bytes.set16(header + 8, bytes.u16(header + 8) | 0x0001)
        }

        #expect(throws: ZipPreflight.Problem.encryptedEntries(count: 1)) { try ZipPreflight.inspect(zip) }
        let error = try expectRejected(zip, work: work)
        #expect(error.message.contains("password-protected"))
    }

    @Test("AES-encrypted entries (compression method 99) are detected")
    func aesMethodIsDetected() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try editedPlainZip(in: work, named: "aes") { bytes in
            bytes.set16(bytes.headers.last! + 10, 99)
        }
        #expect(throws: ZipPreflight.Problem.encryptedEntries(count: 1)) { try ZipPreflight.inspect(zip) }
        try expectRejected(zip, work: work)
    }

    @Test("Malformed entry counts and offsets are rejected before extraction",
          arguments: ["count too high", "absurd count", "offset outside file", "size mismatch", "truncated"])
    func malformedTableOfContentsIsRejected(kind: String) throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try editedPlainZip(in: work, named: kind) { bytes in
            let eocd = bytes.eocd
            switch kind {
            case "count too high":          // one entry more than really exists
                bytes.set16(eocd + 8, bytes.u16(eocd + 8) + 1)
                bytes.set16(eocd + 10, bytes.u16(eocd + 10) + 1)
            case "absurd count":            // 65535 entries in a tiny directory
                bytes.set16(eocd + 8, 0xffff)
                bytes.set16(eocd + 10, 0xffff)
            case "offset outside file":
                bytes.set32(eocd + 16, bytes.data.count + 1000)
            case "size mismatch":           // directory claims to be bigger than its entries
                bytes.set32(eocd + 12, bytes.u32(eocd + 12) + 1)
                bytes.set32(eocd + 16, bytes.u32(eocd + 16) - 1)
            default:                        // "truncated": the file is cut off
                bytes.data = bytes.data.prefix(bytes.data.count - 30)
            }
        }

        #expect(throws: ZipPreflight.Problem.self) { try ZipPreflight.inspect(zip) }
        try expectRejected(zip, work: work)
    }

    @Test("If ZIPFoundation can't read every listed entry, the extraction fails")
    func unreadableEntryIsRejected() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        // Break the local header of the 2nd entry: the table of contents is fine, but
        // ZIPFoundation stops reading there (the same silent stop as for encryption).
        let zip = try editedPlainZip(in: work, named: "broken-local-header") { bytes in
            let localHeader = bytes.u32(bytes.headers[1] + 42)
            bytes.set32(localHeader, 0)
        }

        _ = try ZipPreflight.inspect(zip)   // the table of contents alone looks fine…
        #expect {                           // …but ZIPFoundation can't read every entry
            try ZipPreflight.check(zip)
        } throws: { error in
            guard case ZipPreflight.Problem.unreadableEntries = error else { return false }
            return true
        }
        let error = try expectRejected(zip, work: work)
        #expect(error.message.contains("damaged"))
    }

    // MARK: - ZIP64 layouts
    //
    // A ZIP64 archive ends with: [ZIP64 end record][locator][standard end record].
    // The record is 56 bytes plus an optional "extensible data sector", and the
    // locator holds the record's real offset. zip64-plain.zip (from `zip -fz`) has no
    // extensible data and writes the "see ZIP64" marker (0xFFFFFFFF) as the standard
    // central directory offset.

    /// Helper for editing a ZIP64 archive's end records in memory.
    private struct Zip64Bytes {
        var data: Data
        var eocd: Int { data.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards)!.lowerBound }
        var locator: Int { eocd - 20 }
        var recordOffset: Int { Int(u64(locator + 8)) }

        func u64(_ offset: Int) -> UInt64 {
            (0..<8).reduce(UInt64(0)) { $0 | UInt64(data[offset + $1]) << (8 * $1) }
        }
        mutating func set64(_ offset: Int, _ value: UInt64) {
            for index in 0..<8 { data[offset + index] = UInt8((value >> (8 * index)) & 0xff) }
        }
        mutating func set32(_ offset: Int, _ value: UInt64) {
            for index in 0..<4 { data[offset + index] = UInt8((value >> (8 * index)) & 0xff) }
        }

        /// Adds extensible data after the record's 56 fixed bytes and updates its size field.
        mutating func addExtensibleData(_ extra: Data) {
            let record = recordOffset
            set64(record + 4, u64(record + 4) + UInt64(extra.count))
            data.insert(contentsOf: extra, at: record + 56)
        }

        /// Replaces the "see ZIP64" marker in the standard end record with the real offset.
        mutating func writeRealStandardOffset() {
            set32(eocd + 16, u64(recordOffset + 48))
        }
    }

    private func editedZip64(_ fixtureName: String, in work: URL, named name: String,
                             edit: (inout Zip64Bytes) -> Void) throws -> URL {
        var bytes = Zip64Bytes(data: try Data(contentsOf: fixture(fixtureName)))
        edit(&bytes)
        let zips = work.appendingPathComponent("zips", isDirectory: true)
        try FileManager.default.createDirectory(at: zips, withIntermediateDirectories: true)
        let url = zips.appendingPathComponent(name + ".zip")
        try bytes.data.write(to: url)
        return url
    }

    /// The exact contents zip64-plain.zip must produce.
    private func expectCompleteZip64Plain(_ output: URL, sourceLocation: SourceLocation = #_sourceLocation) {
        let contents = snapshot(output)
        #expect(contents.keys.sorted() == ["zip64-plain", "zip64-plain/hello.txt",
                                           "zip64-plain/sub", "zip64-plain/sub/world.txt"],
                sourceLocation: sourceLocation)
        #expect(contents["zip64-plain/hello.txt"] == Data("hello zip64\n".utf8), sourceLocation: sourceLocation)
        #expect(contents["zip64-plain/sub/world.txt"] == Data("world zip64\n".utf8), sourceLocation: sourceLocation)
    }

    @Test("Standard ZIP64 archive (record directly before the locator) is read through the locator")
    func standardZIP64() throws {
        let bytes = Zip64Bytes(data: try Data(contentsOf: fixture("zip64-plain")))
        // Make sure this really is the standard layout.
        try #require(bytes.recordOffset == bytes.locator - 56)
        try #require(bytes.u64(bytes.recordOffset + 4) == 44)

        #expect(try ZipPreflight.check(fixture("zip64-plain")) == .init(entryCount: 4, usesZIP64: true))
    }

    @Test("ZIP64 with an extensible data sector is accepted when ZIPFoundation can read it")
    func zip64ExtensibleDataWithRealValues() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try editedZip64("zip64-plain", in: work, named: "zip64-plain") { bytes in
            bytes.addExtensibleData(Data(repeating: 0xAB, count: 24))
            bytes.writeRealStandardOffset()
        }

        #expect(try ZipPreflight.check(zip) == .init(entryCount: 4, usesZIP64: true))
        let destination = work.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let output = try ExtractionService.extract(zipURL: zip, into: destination)
        expectCompleteZip64Plain(output)
    }

    @Test("ZIP64 with an extensible data sector and 'see ZIP64' markers is refused, not extracted empty")
    func zip64ExtensibleDataWithMarkersIsRefused() throws {
        // Valid ZIP, but ZIPFoundation 0.9.21 would read ZERO entries and report no error.
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try editedZip64("zip64-plain", in: work, named: "zip64-plain") { bytes in
            bytes.addExtensibleData(Data(repeating: 0xAB, count: 24))
        }

        #expect(throws: ZipPreflight.Problem.unsupportedZIP64Layout) { try ZipPreflight.inspect(zip) }
        let error = try expectRejected(zip, work: work)
        #expect(error.message.contains("ZIP64"))
    }

    @Test("A second ZIP64 record hidden in the extensible data is refused")
    func zip64HiddenSecondRecordIsRefused() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try editedZip64("zip64-plain", in: work, named: "hidden-record") { bytes in
            // 8 filler bytes + a fake 56-byte record that ends at the locator: ZIPFoundation
            // would use the fake one, the locator points to the real one.
            var fake = Data(count: 56)
            fake.replaceSubrange(0..<4, with: [0x50, 0x4b, 0x06, 0x06])
            fake[4] = 44
            bytes.addExtensibleData(Data(count: 8) + fake)
        }

        #expect {
            try ZipPreflight.inspect(zip)
        } throws: { error in
            guard case ZipPreflight.Problem.malformed = error else { return false }
            return true
        }
        try expectRejected(zip, work: work)
    }

    @Test("Encrypted entries are still rejected in a ZIP64 archive with extensible data")
    func encryptedZIP64WithExtensibleData() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try editedZip64("zip64-encrypted", in: work, named: "zip64-encrypted") { bytes in
            bytes.addExtensibleData(Data(repeating: 0xAB, count: 16))
            bytes.writeRealStandardOffset()
        }

        #expect(throws: ZipPreflight.Problem.encryptedEntries(count: 1)) { try ZipPreflight.inspect(zip) }
        let error = try expectRejected(zip, work: work)
        #expect(error.message.contains("password-protected"))
    }

    /// An empty ZIP64 archive whose ZIP64 record starts at byte 0 (the only way it can).
    /// - Parameter markers: write "see ZIP64" markers in the standard record instead of real zeros.
    private func emptyZip64AtOffsetZero(markers: Bool) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        // ZIP64 end record at offset 0: 56 bytes, no extensible data.
        append(UInt32(0x06064b50)); append(UInt64(44)); append(UInt16(45)); append(UInt16(45))
        append(UInt32(0)); append(UInt32(0))                        // disk numbers
        append(UInt64(0)); append(UInt64(0))                        // entry counts
        append(UInt64(0)); append(UInt64(0))                        // directory size and offset
        // Locator at offset 56, pointing to offset 0.
        append(UInt32(0x07064b50)); append(UInt32(0)); append(UInt64(0)); append(UInt32(1))
        // Standard end record at offset 76.
        append(UInt32(0x06054b50)); append(UInt16(0)); append(UInt16(0))
        append(UInt16(markers ? 0xFFFF : 0)); append(UInt16(markers ? 0xFFFF : 0))
        append(UInt32(markers ? 0xFFFF_FFFF : 0)); append(UInt32(markers ? 0xFFFF_FFFF : 0))
        append(UInt16(0))
        return data
    }

    @Test("Boundary: a ZIP64 record at offset 0 is found through the locator")
    func zip64RecordAtOffsetZero() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = work.appendingPathComponent("empty64.zip")
        try emptyZip64AtOffsetZero(markers: false).write(to: zip)

        #expect(try ZipPreflight.check(zip) == .init(entryCount: 0, usesZIP64: true))
        let destination = work.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let output = try ExtractionService.extract(zipURL: zip, into: destination)
        #expect(output.lastPathComponent == "empty64")
        #expect(snapshot(output).isEmpty)
    }

    @Test("Boundary: a ZIP64 record at offset 0 with 'see ZIP64' markers is refused (ZIPFoundation can't read it)")
    func zip64RecordAtOffsetZeroWithMarkers() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = work.appendingPathComponent("empty64.zip")
        try emptyZip64AtOffsetZero(markers: true).write(to: zip)

        #expect(throws: ZipPreflight.Problem.unsupportedZIP64Layout) { try ZipPreflight.inspect(zip) }
        try expectRejected(zip, work: work)
    }

    @Test("A ZIP64 record with the wrong size or position is rejected",
          arguments: ["size too big", "size too small", "offset past locator", "offset to wrong place"])
    func invalidZip64RecordIsRejected(kind: String) throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = try editedZip64("zip64-plain", in: work, named: "zip64-plain") { bytes in
            let record = bytes.recordOffset
            switch kind {
            case "size too big":    bytes.set64(record + 4, 45)   // would end past the locator
            case "size too small":  bytes.set64(record + 4, 43)   // smaller than the fixed part
            case "offset past locator":
                bytes.set64(bytes.locator + 8, UInt64(bytes.locator + 1))
            default:                bytes.set64(bytes.locator + 8, UInt64(record - 1))   // no signature there
            }
        }

        #expect {
            try ZipPreflight.inspect(zip)
        } throws: { error in
            guard case ZipPreflight.Problem.malformed = error else { return false }
            return true
        }
        try expectRejected(zip, work: work)
    }
}
