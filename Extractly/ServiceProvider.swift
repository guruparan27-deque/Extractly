//
//  ServiceProvider.swift
//  Extractly
//
//  Handles Finder's right-click "Extractly: Extract To…" (macOS Services):
//  1. receive the ZIP Finder hands us
//  2. show the native macOS folder picker
//  3. extract the ZIP into the chosen folder (any disk, including external drives)
//

import AppKit
import os

private let log = Logger(subsystem: "com.extractly.Extractly", category: "Services")

/// macOS calls methods on this object when the user picks one of our
/// Services menu items. The method name must match NSMessage in Info.plist.
final class ServiceProvider: NSObject {

    /// The folder picker currently on screen (kept so it isn't freed while open).
    private var openPanel: NSOpenPanel?
    /// The shared state shown in the menu bar and the progress window.
    private let status = ExtractionStatus.shared
    /// The small progress / result window.
    private let progressWindow = ExtractionProgressWindow()

    /// The running extraction's progress (nil when idle). Cancelling it stops the extraction.
    private var currentProgress: Progress?
    /// Decides what happens when the app is asked to quit (see TerminationCoordinator).
    private(set) lazy var termination = TerminationCoordinator(actions: makeTerminationActions())

    // MARK: - Services entry point

    /// Called for "Extractly: Extract To…".
    /// - pboard: a pasteboard (like a private clipboard) holding the selected files.
    /// - error: where we can write a message if something goes wrong.
    ///
    /// Important: this must return quickly. Finder waits for it, so the folder
    /// picker is shown *after* we return (DispatchQueue.main.async).
    @objc func extractZip(_ pboard: NSPasteboard,
                          userData: String?,
                          error: AutoreleasingUnsafeMutablePointer<NSString>) {
        log.notice("Service called. Pasteboard types: \(pboard.types?.map(\.rawValue) ?? [], privacy: .public)")

        // Get the file locations (URLs) Finder handed us.
        let urls = pboard.readObjects(forClasses: [NSURL.self],
                                      options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []

        // Quitting (macOS is waiting for our answer): don't start anything new.
        guard !termination.isReplyPending else {
            log.notice("Quitting: ignoring new Services request.")
            return
        }
        guard let zipURL = urls.first else {
            log.error("No file URL received from Finder.")
            error.pointee = "Extractly did not receive any file." as NSString
            return
        }
        // One extraction at a time keeps the interface simple.
        guard !status.isExtracting else {
            log.notice("Busy: ignoring \(zipURL.path, privacy: .private(mask: .hash))")
            NSSound.beep()
            DispatchQueue.main.async {
                self.progressWindow.bringToFront()   // show the extraction in progress
            }
            return
        }
        if urls.count > 1 {
            log.notice("\(urls.count) files selected; only the first is extracted in this version.")
        }
        log.notice("Received ZIP: \(zipURL.path, privacy: .private(mask: .hash))")

        DispatchQueue.main.async {
            self.chooseDestination(for: zipURL)
        }
    }

    // MARK: - Step 2: native folder picker

    private func chooseDestination(for zipURL: URL) {
        openPanel?.cancel(nil)   // close an earlier picker, if one is still open

        let panel = NSOpenPanel()
        panel.title = "Extract To"
        panel.message = "Choose where to extract “\(zipURL.lastPathComponent)”"
        panel.prompt = "Extract Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true      // shows a "New Folder" button
        panel.allowsMultipleSelection = false
        panel.directoryURL = zipURL.deletingLastPathComponent()  // start next to the ZIP
        panel.level = .floating

        NSApp.activate()                       // only a polite request on macOS 14+
        // begin(…) shows the picker WITHOUT freezing the app (unlike runModal),
        // so Finder's Services requests keep working while it's open.
        panel.begin { [weak self] response in
            guard let self else { return }
            self.openPanel = nil
            guard response == .OK, let folder = panel.url else {
                log.notice("Folder picker cancelled.")
                return
            }
            self.extract(zipURL, into: folder)
        }
        panel.orderFrontRegardless()           // show it even if Extractly isn't active
        openPanel = panel
    }

    // MARK: - Step 3: extract

    private func extract(_ zipURL: URL, into folder: URL) {
        log.notice("Extracting \(zipURL.path, privacy: .private(mask: .hash)) into \(folder.path, privacy: .private(mask: .hash))")

        // ZIPFoundation reports its progress here; progress.cancel() stops it.
        let progress = Progress(totalUnitCount: 1)
        currentProgress = progress
        termination.extractionStarted()   // macOS may not end the app without asking now
        status.begin(zipName: zipURL.lastPathComponent)
        progressWindow.show(status: status, onCancel: {
            log.notice("Cancel requested.")
            progress.cancel()
        })

        // Copy the progress into the status 10 times a second (smooth, but cheap).
        // .common mode keeps it updating even while a menu is open.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [status] _ in
            MainActor.assumeIsolated { status.fraction = progress.fractionCompleted }
        }
        RunLoop.main.add(timer, forMode: .common)

        Task {
            // Run the unzip on a background thread so the app stays responsive.
            let result = await Task.detached {
                Result { try ExtractionService.extract(zipURL: zipURL, into: folder, progress: progress) }
            }.value
            // At this point ZIPFoundation has stopped writing AND ExtractionService has
            // finished its clean-up (extract() only returns after both).
            timer.invalidate()
            currentProgress = nil

            // Always tell the coordinator (it re-allows sudden termination). If a quit is
            // pending, it now finishes quitting: reply to macOS, or explain a failed clean-up.
            let quitPending = termination.isReplyPending
            termination.extractionFinished(Self.quitEnd(for: result))
            if quitPending { return }   // quitting: skip the usual window/notification

            // Back on the main thread: report the outcome.
            switch result {
            case .success(let outputFolder):
                log.notice("Extracted to \(outputFolder.path, privacy: .private(mask: .hash))")
                status.finish(.succeeded(outputFolder))
                progressWindow.close(after: 4)
                if AppSettings.showInFinder {
                    NSWorkspace.shared.activateFileViewerSelecting([outputFolder])
                }
                Notifier.post(title: "Extraction complete",
                              body: "“\(zipURL.lastPathComponent)” was extracted to “\(outputFolder.lastPathComponent)”.",
                              folder: outputFolder)

            case .failure(let error as ExtractionError) where error.wasCancelled && error.leftoverFolder == nil:
                log.notice("Extraction cancelled; temporary files removed.")
                status.finish(.cancelled)
                progressWindow.close(after: 2)

            case .failure(let error):
                // ExtractionService already turned the error into a plain-English message;
                // the technical details go to the log for troubleshooting.
                let details = (error as? ExtractionError)?.technicalDetails ?? String(describing: error)
                let code = (error as? ExtractionError)?.errorCode ?? error.logSummary
                log.error("Extraction failed (\(code, privacy: .public)): \(details, privacy: .private)")
                status.finish(.failed(error.localizedDescription))
                // The window stays open until the user closes it.
                Notifier.post(title: "Couldn’t extract “\(zipURL.lastPathComponent)”",
                              body: error.localizedDescription)
            }
        }
    }

    // MARK: - Quitting safely

    /// For applicationShouldTerminate(_:): see TerminationCoordinator.
    func shouldTerminate(reason: String) -> NSApplication.TerminateReply {
        termination.shouldTerminate(reason: reason)
    }

    /// How an extraction's result matters for quitting.
    private static func quitEnd(for result: Result<URL, Error>) -> TerminationCoordinator.ExtractionEnd {
        switch result {
        case .success:
            return .completed
        case .failure(let error as ExtractionError) where error.leftoverFolder != nil:
            return .cleanupFailed(leftover: error.leftoverFolder!)
        case .failure:
            return .cleanedUp   // ExtractionService verified the temporary folder is gone
        }
    }

    /// The real side effects behind TerminationCoordinator.
    private func makeTerminationActions() -> TerminationCoordinator.Actions {
        TerminationCoordinator.Actions(
            askUser: { [weak self] completion in
                self?.askToQuitDuringExtraction(completion)
            },
            dismissQuestion: { [weak self] in
                self?.progressWindow.dismissSheet()
            },
            cancelExtraction: { [weak self] in
                self?.currentProgress?.cancel()   // the same cooperative cancel as the Cancel button
            },
            showCleanupFailure: { [weak self] leftover, done in
                guard let self else { done(); return }
                self.showCleanupFailureBeforeQuitting(leftover: leftover, then: done)
            },
            reply: { shouldTerminate in
                NSApp.reply(toApplicationShouldTerminate: shouldTerminate)
            },
            disableSuddenTermination: { ProcessInfo.processInfo.disableSuddenTermination() },
            enableSuddenTermination: { ProcessInfo.processInfo.enableSuddenTermination() }
        )
    }

    /// The existing question, shown as a sheet on the progress window (never blocks the app).
    private func askToQuitDuringExtraction(_ completion: @escaping @MainActor (TerminationCoordinator.Answer) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Extraction is still in progress. Quit and cancel extraction?"
        alert.informativeText = "The partially extracted files will be removed. Your original ZIP file isn’t changed."
        alert.addButton(withTitle: "Keep Extracting")   // first button = default (Return)
        alert.addButton(withTitle: "Quit and Cancel")
        progressWindow.presentSheet(alert) { response in
            completion(response == .alertSecondButtonReturn ? .quitAndCancel : .keepExtracting)
        }
    }

    /// The existing critical alert for a failed clean-up; `done` runs after the user reads it.
    private func showCleanupFailureBeforeQuitting(leftover: URL, then done: @escaping @MainActor () -> Void) {
        status.finish(.failed("Extractly couldn’t remove the partially extracted files."))
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Extractly couldn’t remove the partially extracted files."
        alert.informativeText = "They are in this hidden folder, which you can delete yourself "
            + "(press ⌘⇧. in Finder to show hidden files):\n\(leftover.path)"
        alert.addButton(withTitle: "Quit")
        progressWindow.presentSheet(alert) { _ in done() }
    }
}
