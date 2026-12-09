//
//  QuarantineMetadata.swift
//  Extractly
//
//  macOS marks downloaded files with "quarantine" information (which app downloaded
//  it, when, and a download ID). Gatekeeper uses it to check apps and scripts before
//  they are first opened. Archive Utility copies a ZIP's quarantine information onto
//  everything it extracts; this does the same for Extractly.
//
//  Safety rules:
//  - Only ever ADDS or REPLACES quarantine information, never removes it.
//  - If the ZIP has none, nothing is changed: the files keep the quarantine flag
//    the App Sandbox gives every file Extractly creates.
//  - Links are skipped, so nothing outside the extracted folder is ever touched.
//  - Failures are logged, never thrown: extraction must not fail because of this.
//  - An item only counts as "updated" when reading it back shows the ZIP's download ID.
//

import Foundation
import os

nonisolated private let log = Logger(subsystem: "com.extractly.Extractly", category: "Quarantine")

nonisolated enum QuarantineMetadata {

    /// How an apply pass went.
    struct Result: Equatable {
        /// Read back afterwards: the item now carries the ZIP's download ID.
        var confirmed = 0
        /// macOS accepted the change, but reading back did NOT show the download ID.
        var notConfirmed = 0
        /// macOS refused the change.
        var failed = 0
        /// Already had the download ID, so left alone (only in the after-rename pass).
        var alreadyPresent = 0
    }

    private static let eventIDKey = "LSQuarantineEventIdentifier"

    /// The quarantine information of `url`, or nil if it has none (or can't be read).
    static func properties(of url: URL) -> [String: Any]? {
        guard let properties = try? url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties,
              !properties.isEmpty
        else { return nil }
        return properties
    }

    /// The download ID in `url`'s quarantine information, if any. Always read fresh.
    static func downloadID(of url: URL) -> String? {
        properties(of: URL(fileURLWithPath: url.path))?[eventIDKey] as? String
    }

    // MARK: - Used by ExtractionService

    /// Step 1, before the final rename: copy the ZIP's information onto the hidden
    /// temporary folder and everything in it.
    @discardableResult
    static func applyBeforeRename(_ properties: [String: Any]?, to tempFolder: URL) -> Result {
        guard let properties else {
            log.notice("ZIP has no quarantine information; keeping the sandbox's own quarantine flags.")
            return Result()
        }
        let result = apply(properties, toFolderAndContents: tempFolder)
        report(result, stage: "before rename")
        return result
    }

    /// Step 2, after the final rename: items that still don't show the ZIP's download ID
    /// get another attempt (some folders only accept it once they have their final name).
    @discardableResult
    static func completeAfterRename(_ properties: [String: Any]?, in finalFolder: URL) -> Result {
        guard let properties else { return Result() }
        let result = apply(properties, toFolderAndContents: finalFolder, onlyWhereMissing: true)
        report(result, stage: "after rename")
        return result
    }

    /// Copies the quarantine information of `zipURL` onto `folder` and everything inside it.
    @discardableResult
    static func copy(from zipURL: URL, toFolderAndContents folder: URL) -> Result {
        applyBeforeRename(properties(of: zipURL), to: folder)
    }

    // MARK: - Core

    /// Applies `properties` to `folder` and every item inside it (links excluded).
    /// - Parameter onlyWhereMissing: skip items that already carry the download ID.
    @discardableResult
    static func apply(_ properties: [String: Any], toFolderAndContents folder: URL,
                      onlyWhereMissing: Bool = false) -> Result {
        let expectedID = properties[eventIDKey] as? String
        var result = Result()

        func applyTo(_ item: URL) {
            if onlyWhereMissing, let expectedID, downloadID(of: item) == expectedID {
                result.alreadyPresent += 1
                return
            }
            do {
                var values = URLResourceValues()
                values.quarantineProperties = properties
                var target = URL(fileURLWithPath: item.path)   // fresh URL: no cached values
                try target.setResourceValues(values)
            } catch {
                result.failed += 1
                // Keep going: the item still has the sandbox's own quarantine flag.
                log.error("Couldn't copy quarantine information (\(error.logSummary, privacy: .public)) to \(item.lastPathComponent, privacy: .private(mask: .hash)): \(error, privacy: .private)")
                return
            }
            // Only count it as updated if reading it back proves it.
            if let expectedID, downloadID(of: item) == expectedID {
                result.confirmed += 1
            } else {
                result.notConfirmed += 1
            }
        }

        applyTo(folder)
        let keys: [URLResourceKey] = [.isSymbolicLinkKey]
        if let enumerator = FileManager().enumerator(at: folder, includingPropertiesForKeys: keys) {
            for case let item as URL in enumerator {
                // Never follow links: changing a link's target could reach outside the folder.
                if (try? item.resourceValues(forKeys: Set(keys)).isSymbolicLink) == true { continue }
                applyTo(item)
            }
        }
        return result
    }

    // MARK: - Logging helpers

    private static func report(_ result: Result, stage: String) {
        let message = "Quarantine (\(stage)): \(result.confirmed) confirmed, \(result.alreadyPresent) already had it, "
            + "\(result.notConfirmed) not confirmed, \(result.failed) refused"
        if result.notConfirmed + result.failed > 0 {
            log.error("\(message, privacy: .public). Unconfirmed items keep the sandbox's quarantine flag.")
        } else {
            log.notice("\(message, privacy: .public)")
        }
    }
}
