//
//  QuarantineTests.swift
//  ExtractlyTests
//
//  Checks that Extractly keeps macOS's quarantine ("downloaded from the internet")
//  information on extracted files, the way Archive Utility does.
//
//  These tests run inside the real, sandboxed Extractly app, so every file they
//  create gets the App Sandbox's own quarantine flag, exactly as in normal use.
//  Fixtures/plain.zip ships inside the test bundle and has NO quarantine flag.
//

import Foundation
import Testing
@testable import Extractly

private final class BundleToken {}

struct QuarantineTests {

    // MARK: - Helpers

    /// The fixture ZIP: plain/hello.txt and plain/sub/world.txt, no quarantine flag.
    private let plainZip = Bundle(for: BundleToken.self).url(forResource: "plain", withExtension: "zip")!
    /// Nested/Level1/Level2/deep.txt and a minimal Nested/Tiny.app bundle, no quarantine flag.
    private let nestedZip = Bundle(for: BundleToken.self).url(forResource: "nested", withExtension: "zip")!

    private let testProperties: [String: Any] = [
        "LSQuarantineAgentName": "ExtractlyTestBrowser",
        "LSQuarantineType": "LSQuarantineTypeWebDownload",
    ]

    /// Copies `fixture` into `folder` and gives the copy browser-style quarantine information.
    /// - Returns: the copy and its download ID.
    private func makeDownloadedCopy(of fixture: URL, in folder: URL) throws -> (zip: URL, id: String) {
        var zip = folder.appendingPathComponent("downloaded-\(fixture.lastPathComponent)")
        try FileManager.default.copyItem(at: fixture, to: zip)
        var values = URLResourceValues()
        values.quarantineProperties = testProperties
        try zip.setResourceValues(values)
        let id = try #require(eventID(zip), "the test ZIP should have a quarantine download ID")
        return (zip, id)
    }

    private func makeTempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuarantineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// `folder` plus everything inside it.
    private func allItems(in folder: URL) -> [URL] {
        let contents = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? []
        return [folder] + contents
    }

    /// The raw com.apple.quarantine value, or nil if the item has none.
    private func rawQuarantine(_ url: URL) -> String? {
        let size = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard getxattr(url.path, "com.apple.quarantine", &buffer, size, 0, XATTR_NOFOLLOW) == size else { return nil }
        return String(decoding: buffer, as: UTF8.self)
    }

    /// The flag bits at the start of the raw value (e.g. "0287" -> 0x287).
    private func flags(_ url: URL) -> UInt32? {
        rawQuarantine(url)?.split(separator: ";").first.flatMap { UInt32($0, radix: 16) }
    }

    /// The App Sandbox marks every file a sandboxed app creates with this bit.
    private let sandboxBit: UInt32 = 0x0002

    private func eventID(_ url: URL) -> String? {
        QuarantineMetadata.properties(of: url)?["LSQuarantineEventIdentifier"] as? String
    }

    private func agentName(_ url: URL) -> String? {
        QuarantineMetadata.properties(of: url)?["LSQuarantineAgentName"] as? String
    }

    // MARK: - Tests

    @Test("A quarantined (downloaded) ZIP passes its quarantine information to every extracted item")
    func quarantinedZip() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }

        // A "downloaded" ZIP: copy the fixture and give it browser-style quarantine information.
        let zip = work.appendingPathComponent("downloaded.zip")
        try FileManager.default.copyItem(at: plainZip, to: zip)
        var values = URLResourceValues()
        values.quarantineProperties = [
            "LSQuarantineAgentName": "ExtractlyTestBrowser",
            "LSQuarantineType": "LSQuarantineTypeWebDownload",
        ]
        var zipURL = zip
        try zipURL.setResourceValues(values)

        let zipEventID = try #require(eventID(zip), "the test ZIP should have a quarantine event ID")
        let zipAgent = agentName(zip)

        let destination = work.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let output = try ExtractionService.extract(zipURL: zip, into: destination)

        let items = allItems(in: output)
        #expect(items.count == 5)   // plain/, plain/hello.txt, plain/sub/, plain/sub/world.txt + the output folder
        for item in items {
            #expect(rawQuarantine(item) != nil, "\(item.lastPathComponent) must be quarantined")
            #expect(eventID(item) == zipEventID, "\(item.lastPathComponent) should carry the ZIP's download ID")
            #expect(agentName(item) == zipAgent, "\(item.lastPathComponent) should name the ZIP's downloader")
            #expect((flags(item) ?? 0) & sandboxBit != 0, "\(item.lastPathComponent) must keep the sandbox's protection bit")
        }
    }

    @Test("A ZIP without quarantine information leaves the sandbox's own quarantine flags untouched")
    func nonQuarantinedZip() throws {
        try #require(QuarantineMetadata.properties(of: plainZip) == nil, "the fixture must not be quarantined")

        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }

        let output = try ExtractionService.extract(zipURL: plainZip, into: work)

        let items = allItems(in: output)
        #expect(items.count == 5)
        for item in items {
            // Still protected: the sandbox flag was not removed or replaced.
            #expect(rawQuarantine(item) != nil, "\(item.lastPathComponent) must keep the sandbox's quarantine flag")
            #expect((flags(item) ?? 0) & sandboxBit != 0, "\(item.lastPathComponent) must keep the sandbox's protection bit")
            #expect(eventID(item) == nil, "nothing should have been copied from a ZIP without quarantine information")
        }
    }

    @Test("Copying from a ZIP without quarantine information changes nothing")
    func copyWithoutInformationIsANoOp() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        let before = rawQuarantine(file)

        let result = QuarantineMetadata.copy(from: plainZip, toFolderAndContents: work)

        #expect(result == QuarantineMetadata.Result())   // nothing attempted, nothing claimed
        #expect(rawQuarantine(file) == before)
    }

    @Test("Links are skipped, so nothing outside the extracted folder is changed")
    func linksAreNotFollowed() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }

        let outside = work.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        let outsideBefore = rawQuarantine(outside)

        let folder = work.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"),
                                                   withDestinationURL: outside)

        let downloadID = UUID().uuidString
        QuarantineMetadata.apply(["LSQuarantineAgentName": "ExtractlyTestBrowser",
                                  "LSQuarantineType": "LSQuarantineTypeWebDownload",
                                  "LSQuarantineEventIdentifier": downloadID],
                                 toFolderAndContents: folder)

        #expect(rawQuarantine(outside) == outsideBefore, "the link's target must not be modified")
        #expect(eventID(folder) == downloadID, "the folder itself should be updated")
    }

    // MARK: - Folders, nested folders and app bundles

    @Test("Nested folders and an app bundle all get the ZIP's download ID, and keep sandbox protection")
    func nestedFoldersAndAppBundle() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let (zip, zipID) = try makeDownloadedCopy(of: nestedZip, in: work)

        let destination = work.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let output = try ExtractionService.extract(zipURL: zip, into: destination)

        let items = allItems(in: output)
        #expect(items.count == 10)   // output folder + 9 ZIP entries (6 folders incl. Tiny.app, 3 files)
        let folders = items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        #expect(folders.count == 7)
        for item in items {
            #expect(eventID(item) == zipID, "\(item.path.replacingOccurrences(of: output.path, with: "…")) should carry the ZIP's download ID")
            #expect((flags(item) ?? 0) & sandboxBit != 0, "\(item.lastPathComponent) must keep the sandbox's protection bit")
        }
        // The app bundle is intact: its executable is still executable.
        let executable = output.appendingPathComponent("Nested/Tiny.app/Contents/MacOS/tiny")
        #expect(FileManager.default.isExecutableFile(atPath: executable.path))
    }

    @Test("Only items whose download ID is read back are reported as confirmed")
    func reportsOnlyConfirmedItems() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let folder = work.appendingPathComponent("tree", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("a/b/file.txt"))

        var properties = testProperties
        properties["LSQuarantineEventIdentifier"] = UUID().uuidString
        let result = QuarantineMetadata.apply(properties, toFolderAndContents: folder)

        // tree/, a/, b/, file.txt
        #expect(result == QuarantineMetadata.Result(confirmed: 4, notConfirmed: 0, failed: 0, alreadyPresent: 0))
    }

    @Test("Refused or unverifiable changes are never reported as confirmed")
    func neverOverReports() throws {
        var properties = testProperties
        properties["LSQuarantineEventIdentifier"] = UUID().uuidString

        // 1. macOS refuses: the item doesn't exist.
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)")
        let refused = QuarantineMetadata.apply(properties, toFolderAndContents: missing)
        #expect(refused == QuarantineMetadata.Result(confirmed: 0, notConfirmed: 0, failed: 1, alreadyPresent: 0))

        // 2. macOS accepts, but there is no download ID to check against, so it can't be confirmed.
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        let unverifiable = QuarantineMetadata.apply(testProperties, toFolderAndContents: file)
        #expect(unverifiable.confirmed == 0)
        #expect(unverifiable.notConfirmed == 1)
        #expect(rawQuarantine(file) != nil, "the item must still be quarantined")
    }

    @Test("The after-rename pass only retries items that are still missing the download ID")
    func afterRenamePassOnlyRetriesMissingItems() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let folder = work.appendingPathComponent("final", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("sub/one.txt"))

        var properties = testProperties
        let id = UUID().uuidString
        properties["LSQuarantineEventIdentifier"] = id
        QuarantineMetadata.apply(properties, toFolderAndContents: folder)   // final/, sub/, one.txt

        // A new item appears without the information.
        try Data("y".utf8).write(to: folder.appendingPathComponent("sub/two.txt"))
        let result = QuarantineMetadata.completeAfterRename(properties, in: folder)

        #expect(result == QuarantineMetadata.Result(confirmed: 1, notConfirmed: 0, failed: 0, alreadyPresent: 3))
        #expect(eventID(folder.appendingPathComponent("sub/two.txt")) == id)
    }

    @Test("The after-rename pass does nothing for a ZIP without quarantine information")
    func afterRenamePassWithoutInformation() throws {
        let work = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        let before = rawQuarantine(file)

        let result = QuarantineMetadata.completeAfterRename(nil, in: work)

        #expect(result == QuarantineMetadata.Result())
        #expect(rawQuarantine(file) == before)
    }
}
