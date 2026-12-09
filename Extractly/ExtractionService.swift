//
//  ExtractionService.swift
//  Extractly
//
//  The "unzipping" logic, kept separate from any UI so the Services menu,
//  the app window and (later) "Open With" can all reuse it.
//

import Foundation
import os
import ZIPFoundation

nonisolated private let log = Logger(subsystem: "com.extractly.Extractly", category: "Extraction")

extension Error {
    /// The error's domain and code only, e.g. "NSCocoaErrorDomain 513". It never contains
    /// file paths, so it is safe to log publicly. Log the full error with `privacy: .private`.
    nonisolated var logSummary: String {
        let error = self as NSError
        return "\(error.domain) \(error.code)"
    }
}

/// An extraction problem, with a plain-English message for the user
/// and the technical details for the log.
nonisolated struct ExtractionError: LocalizedError {
    /// Shown to the user.
    let message: String
    /// The original error, for the log (Console / Terminal).
    let technicalDetails: String
    /// True when the user pressed Cancel (not really an error).
    var wasCancelled = false
    /// Set when the incomplete files could NOT be removed: where they still are.
    var leftoverFolder: URL? = nil
    /// The original error's domain and code, without file paths (safe for public logs).
    var errorCode = ""

    var errorDescription: String? { message }
}

/// `nonisolated` = this code may run on a background thread, so a big ZIP
/// never freezes the app (the app's default is "main thread only").
nonisolated enum ExtractionService {

    /// Extracts `zipURL` into a NEW folder inside `destinationFolder`.
    ///
    /// Example: extracting "Photos.zip" into "/Volumes/USB" creates
    /// "/Volumes/USB/Photos" (or "Photos 2", "Photos 3"… if that name is taken),
    /// so existing files are never overwritten.
    ///
    /// How it stays safe if something goes wrong:
    /// 1. Unzip into a HIDDEN temporary folder (".Extractly-….partial") first.
    /// 2. Only when every file is extracted, rename it to the real name.
    ///    A rename on the same disk is instant, so a visible "Photos" folder
    ///    always means a COMPLETE extraction.
    /// 3. If anything fails, delete the temporary folder. If even that fails,
    ///    the error message says so and where it is.
    ///
    /// - Parameter progress: optional. ZIPFoundation updates it while extracting
    ///   (for a progress bar), and calling `progress.cancel()` stops the extraction;
    ///   the temporary folder is then removed like any other failure.
    /// - Returns: the folder that now holds the extracted files.
    /// - Throws: `ExtractionError` with a user-friendly message.
    static func extract(zipURL: URL, into destinationFolder: URL, progress: Progress? = nil) throws -> URL {
        // Ask the sandbox to let us use these user-chosen locations.
        // (Harmless if access was already granted.)
        let zipAccess = zipURL.startAccessingSecurityScopedResource()
        let folderAccess = destinationFolder.startAccessingSecurityScopedResource()
        defer {
            if zipAccess { zipURL.stopAccessingSecurityScopedResource() }
            if folderAccess { destinationFolder.stopAccessingSecurityScopedResource() }
        }

        let fileManager = FileManager()

        // Before touching the destination at all: check the ZIP (read-only).
        // ZIPFoundation silently stops at the first password-protected entry, so
        // without this check part of the ZIP could go missing while the
        // extraction still looked successful. A rejected ZIP changes nothing.
        let zipFingerprint: ZipPreflight.Fingerprint
        do {
            zipFingerprint = try ZipPreflight.fingerprint(of: zipURL)
            try ZipPreflight.check(zipURL)
        } catch {
            throw friendlyError(for: error)   // nothing was created, nothing to clean up
        }

        // 0. Tidy up temporary folders left behind by earlier extractions that were
        //    interrupted (app quit, crash, drive unplugged). Very cautious; see below.
        let removed = removeAbandonedTempFolders(in: destinationFolder)
        if removed > 0 {
            log.notice("Removed \(removed) abandoned temporary folder(s) in \(destinationFolder.path, privacy: .private(mask: .hash))")
        }

        // 1. Create the hidden temporary folder. "withIntermediateDirectories: false"
        //    means this fails (instead of reusing a folder) if the name already
        //    exists, so the clean-up below can only ever delete OUR folder.
        let tempName = tempPrefix + UUID().uuidString + tempSuffix
        let tempFolder = destinationFolder.appendingPathComponent(tempName, isDirectory: true)
        activeTempNames.withLock { _ = $0.insert(tempName) }   // registered BEFORE it exists
        defer { activeTempNames.withLock { _ = $0.remove(tempName) } }
        do {
            try fileManager.createDirectory(at: tempFolder, withIntermediateDirectories: false)
        } catch {
            throw friendlyError(for: error)   // nothing was created, nothing to clean up
        }

        // Hold a lock on the temporary folder for as long as this extraction runs.
        // macOS releases it automatically if the app quits or crashes, which is how
        // a later clean-up can tell "abandoned" from "still being extracted".
        let lock = lockFolder(tempFolder)
        defer { if let lock { close(lock) } }

        do {
            // 2. Unzip into the temporary folder. ZIPFoundation also refuses entries
            //    that try to escape it (a known ZIP attack called "zip-slip").
            try fileManager.unzipItem(at: zipURL, to: tempFolder, progress: progress)

            // Cancelled right after the last file? Still treat it as cancelled.
            if progress?.isCancelled == true { throw Archive.ArchiveError.cancelledOperation }

            // The ZIP must be the same file that was checked above. If it was replaced or
            // modified meanwhile, the check no longer applies: fail (and clean up below).
            guard (try? ZipPreflight.fingerprint(of: zipURL)) == zipFingerprint else {
                throw ZipPreflight.Problem.changedDuringExtraction
            }

            // Keep the ZIP's "downloaded from the internet" information (like Archive
            // Utility), applied while still hidden so the visible folder is never without it.
            // Best effort: it never fails the extraction and never removes protection.
            let quarantine = QuarantineMetadata.properties(of: zipURL)
            QuarantineMetadata.applyBeforeRename(quarantine, to: tempFolder)

            // 3. Everything extracted: give it its real name.
            let baseName = zipURL.deletingPathExtension().lastPathComponent
            let finalFolder = try moveIntoPlace(tempFolder, baseName: baseName, in: destinationFolder)

            // Second attempt for anything that didn't accept the information before the
            // rename (never throws, so a finished extraction is never reported as failed).
            QuarantineMetadata.completeAfterRename(quarantine, in: finalFolder)
            return finalFolder
        } catch {
            // Something failed: remove the incomplete files.
            let problem = friendlyError(for: error)
            do {
                try fileManager.removeItem(at: tempFolder)
                // Double-check that it is really gone before reporting a clean result.
                if fileManager.fileExists(atPath: tempFolder.path) {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tempFolder.path])
                }
            } catch let cleanupError {
                log.error("Cleanup failed (\(cleanupError.logSummary, privacy: .public)) for \(tempFolder.path, privacy: .private(mask: .hash)): \(cleanupError, privacy: .private)")
                throw ExtractionError(
                    message: problem.message + "\n\n"
                        + "Extractly also couldn't remove the incomplete files. They are in this hidden folder, "
                        + "which you can delete (press ⌘⇧. in Finder to show hidden files):\n"
                        + tempFolder.path,
                    technicalDetails: problem.technicalDetails + " | cleanup failed: \(cleanupError)",
                    wasCancelled: problem.wasCancelled,
                    leftoverFolder: tempFolder,
                    errorCode: problem.errorCode)
            }
            throw problem
        }
    }

    // MARK: - Temporary folders

    private static let tempPrefix = ".Extractly-"
    private static let tempSuffix = ".partial"

    /// Names of temporary folders that extractions in THIS app are using right now.
    private static let activeTempNames = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Opens `folder` and takes an exclusive lock on it.
    /// Returns the open file handle (keep it open to keep the lock), or nil if the
    /// folder is already locked by someone else, isn't a real folder (e.g. a link),
    /// or the drive doesn't support locks.
    private static func lockFolder(_ folder: URL) -> Int32? {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// True only for names exactly like ".Extractly-<UUID>.partial".
    private static func isTempFolderName(_ name: String) -> Bool {
        guard name.hasPrefix(tempPrefix), name.hasSuffix(tempSuffix) else { return false }
        let middle = name.dropFirst(tempPrefix.count).dropLast(tempSuffix.count)
        return UUID(uuidString: String(middle)) != nil
    }

    /// Deletes temporary folders left in `folder` by earlier extractions that never
    /// finished. A folder is only deleted if ALL of these are true:
    /// - its name is exactly ".Extractly-<UUID>.partial" (so never a user's folder)
    /// - it is a real folder, not a link pointing somewhere else
    /// - it is on a local drive (on network drives another Mac could be using it)
    /// - it was created more than a minute ago
    /// - no extraction in this app is using it
    /// - nobody holds its lock (an active extraction always does)
    /// Anything uncertain is left alone. Only looks directly inside `folder`.
    /// - Returns: how many folders were removed.
    @discardableResult
    static func removeAbandonedTempFolders(in folder: URL) -> Int {
        let fileManager = FileManager()
        guard (try? folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { return 0 }

        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey]
        guard let items = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else {
            return 0
        }

        var removed = 0
        for item in items where isTempFolderName(item.lastPathComponent) {
            guard let values = try? item.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true,
                  values.isSymbolicLink != true,
                  let created = values.creationDate, created < Date().addingTimeInterval(-60),
                  !activeTempNames.withLock({ $0.contains(item.lastPathComponent) }),
                  let lock = lockFolder(item)
            else { continue }   // anything uncertain is left alone
            defer { close(lock) }   // hold the lock while deleting
            do {
                try fileManager.removeItem(at: item)
                removed += 1
            } catch {
                log.error("Could not remove abandoned temporary folder (\(error.logSummary, privacy: .public)): \(error, privacy: .private)")
            }
        }
        return removed
    }

    /// Renames the finished temporary folder to "<name>", or "<name> 2",
    /// "<name> 3"… whichever is free (the same naming Finder uses).
    private static func moveIntoPlace(_ tempFolder: URL, baseName: String, in folder: URL) throws -> URL {
        let fileManager = FileManager()
        let name = baseName.isEmpty ? "Extracted" : baseName
        var number = 1
        while true {
            let candidate = folder.appendingPathComponent(number == 1 ? name : "\(name) \(number)",
                                                          isDirectory: true)
            if !fileManager.fileExists(atPath: candidate.path) {
                do {
                    try fileManager.moveItem(at: tempFolder, to: candidate)
                    return candidate
                } catch CocoaError.fileWriteFileExists {
                    // Someone created that name a moment ago: try the next number.
                }
            }
            number += 1
        }
    }

    /// Turns technical errors into messages a user can act on.
    private static func friendlyError(for error: Error) -> ExtractionError {
        let details = String(describing: error)
        func make(_ message: String) -> ExtractionError {
            ExtractionError(message: message, technicalDetails: details, errorCode: error.logSummary)
        }

        if let error = error as? ExtractionError { return error }

        // Problems found by the check that runs before extraction (ZipPreflight).
        if let problem = error as? ZipPreflight.Problem {
            switch problem {
            case .encryptedEntries:
                return make("This ZIP is password-protected. Extractly can't extract "
                            + "password-protected ZIPs yet, so nothing was extracted.")
            case .notAZip:
                return make("This file isn't a valid ZIP archive, or it is incomplete (for example, an unfinished download).")
            case .multiPart:
                return make("This is one part of a split (multi-part) ZIP. Extractly can't extract "
                            + "split ZIPs, so nothing was extracted.")
            case .unsupportedZIP64Layout:
                return make("This large-format (ZIP64) archive is laid out in a way Extractly can't read yet, "
                            + "so nothing was extracted.")
            case .malformed, .unreadableEntries:
                return make("This ZIP is damaged or contains items Extractly can't read, "
                            + "so nothing was extracted.")
            case .changedDuringExtraction:
                return make("The ZIP file changed while it was being extracted, so nothing was extracted. "
                            + "Please try again.")
            }
        }

        // Errors reported by ZIPFoundation about the ZIP file itself.
        if let archiveError = error as? Archive.ArchiveError {
            switch archiveError {
            case .unreadableArchive, .missingEndOfCentralDirectoryRecord:
                return make("This file isn't a valid ZIP archive, or it is incomplete (for example, an unfinished download).")
            case .invalidCRC32:
                return make("The ZIP file is damaged: some of its contents failed the integrity check.")
            case .uncontainedSymlink:
                return make("The ZIP contains a link that points outside the destination folder. It was blocked for safety.")
            case .cancelledOperation:
                return ExtractionError(message: "The extraction was cancelled.",
                                       technicalDetails: details, wasCancelled: true,
                                       errorCode: error.logSummary)
            default:
                return make("The ZIP file is damaged or uses a format Extractly doesn't support "
                            + "(password-protected ZIPs aren't supported yet).")
            }
        }

        // Errors reported by macOS while reading or writing files.
        let nsError = error as NSError
        switch (nsError.domain, nsError.code) {
        case (NSCocoaErrorDomain, CocoaError.fileWriteFileExists.rawValue):
            return make("The ZIP contains two files with the same name (or names that differ only in "
                        + "upper/lower case), so it can't be extracted safely.")
        case (NSCocoaErrorDomain, CocoaError.fileReadInvalidFileName.rawValue):
            return make("The ZIP contains a file path that points outside the destination folder. It was blocked for safety.")
        case (NSCocoaErrorDomain, CocoaError.fileWriteOutOfSpace.rawValue),
             (NSPOSIXErrorDomain, Int(ENOSPC)):
            return make("There isn't enough free space on the destination drive.")
        case (NSCocoaErrorDomain, CocoaError.fileWriteVolumeReadOnly.rawValue),
             (NSPOSIXErrorDomain, Int(EROFS)):
            return make("The destination drive is read-only.")
        case (NSCocoaErrorDomain, CocoaError.fileWriteNoPermission.rawValue),
             (NSPOSIXErrorDomain, Int(EACCES)),
             (NSPOSIXErrorDomain, Int(EPERM)):
            return make("Extractly doesn't have permission to write there. Try choosing a different folder.")
        case (NSCocoaErrorDomain, CocoaError.fileWriteInvalidFileName.rawValue),
             (NSPOSIXErrorDomain, Int(EILSEQ)),
             (NSPOSIXErrorDomain, Int(ENAMETOOLONG)):
            return make("The ZIP contains a file name the destination drive can't store "
                        + "(some USB drive formats don't allow certain characters or very long names).")
        case (NSCocoaErrorDomain, CocoaError.fileReadNoSuchFile.rawValue),
             (NSPOSIXErrorDomain, Int(ENOENT)):
            return make("The ZIP file or the destination folder is no longer available. Was a drive disconnected?")
        default:
            return make("Something unexpected went wrong: \(error.localizedDescription)")
        }
    }
}
