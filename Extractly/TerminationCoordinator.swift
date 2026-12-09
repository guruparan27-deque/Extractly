//
//  TerminationCoordinator.swift
//  Extractly
//
//  Decides what happens when Extractly is asked to quit: ⌘Q, Quit Extractly in the
//  menu bar, or macOS logging out, restarting or shutting down.
//
//  - No extraction running: quit straight away.
//  - Extraction running: ask the user, and tell macOS to WAIT (.terminateLater).
//    · "Keep Extracting"  → reply NO: the quit / logout / restart / shutdown is cancelled.
//    · "Quit and Cancel"  → cancel, wait until the temporary files are cleaned up,
//                           then reply YES: macOS carries on with the ORIGINAL request.
//    · Clean-up failed    → explain (critical alert), then reply YES.
//    · Extraction finished on its own while asking → nothing to protect: reply YES.
//
//  Exactly one reply is sent per waiting request. While a reply is pending, Extractly's own
//  Quit commands are ignored (see QuitGate), because AppKit would otherwise quit
//  immediately without asking again.
//

import AppKit
import CoreServices
import os

private let log = Logger(subsystem: "com.extractly.Extractly", category: "Termination")

@MainActor
final class TerminationCoordinator {

    enum State: Equatable {
        /// Nothing pending.
        case idle
        /// macOS is waiting; the "Quit and cancel extraction?" question is on screen.
        case asking
        /// macOS is waiting; the extraction was cancelled and we wait for its clean-up.
        case waitingForCleanup
        /// macOS is waiting; the clean-up failed and the critical alert is on screen.
        case showingCleanupFailure
    }

    enum Answer { case keepExtracting, quitAndCancel }

    /// How an extraction ended, as far as quitting is concerned.
    enum ExtractionEnd: Equatable {
        /// Finished successfully: the output is complete and must be kept.
        case completed
        /// Cancelled or failed, and its temporary folder was removed (verified).
        case cleanedUp
        /// Cancelled or failed, and its temporary folder could NOT be removed.
        case cleanupFailed(leftover: URL)
    }

    /// The side effects, supplied by the app (and by fakes in tests).
    struct Actions {
        /// Show the question; call the completion exactly once with the user's answer.
        var askUser: (_ completion: @escaping @MainActor (Answer) -> Void) -> Void
        /// Close the question if it is still on screen (its completion may be called).
        var dismissQuestion: () -> Void
        /// Request cooperative cancellation of the running extraction.
        var cancelExtraction: () -> Void
        /// Show the clean-up failure; call the completion once the user has read it.
        var showCleanupFailure: (_ leftover: URL, _ completion: @escaping @MainActor () -> Void) -> Void
        /// Answer macOS (NSApp.reply(toApplicationShouldTerminate:)).
        var reply: (_ shouldTerminate: Bool) -> Void
        /// ProcessInfo.disableSuddenTermination / enableSuddenTermination.
        var disableSuddenTermination: () -> Void
        var enableSuddenTermination: () -> Void
    }

    private(set) var state: State = .idle
    private(set) var isExtractionRunning = false
    private let actions: Actions

    init(actions: Actions) {
        self.actions = actions
    }

    /// True while macOS is waiting for our answer. New quit requests are ignored meanwhile.
    var isReplyPending: Bool { state != .idle }

    // MARK: - Extraction lifecycle (called by ServiceProvider)

    /// An extraction has started. While it runs, macOS may not end the app without asking.
    func extractionStarted() {
        guard !isExtractionRunning else { return }
        isExtractionRunning = true
        actions.disableSuddenTermination()
    }

    /// An extraction has completely ended: ZIPFoundation stopped and its clean-up is done.
    func extractionFinished(_ end: ExtractionEnd) {
        guard isExtractionRunning else { return }
        isExtractionRunning = false
        actions.enableSuddenTermination()

        switch state {
        case .idle, .showingCleanupFailure:
            return
        case .asking:
            // It ended on its own while the question was open. Close the question first
            // (changing state so its answer is ignored), then carry on quitting.
            state = .waitingForCleanup
            actions.dismissQuestion()
            log.notice("Quit: extraction ended while asking; continuing to quit.")
            finishQuitting(after: end)
        case .waitingForCleanup:
            finishQuitting(after: end)
        }
    }

    // MARK: - Quit requests (called by the app delegate)

    /// The answer for applicationShouldTerminate(_:).
    func shouldTerminate(reason: String) -> NSApplication.TerminateReply {
        guard state == .idle else {
            // Not expected: QuitGate ignores new requests while one is pending.
            log.notice("Quit (\(reason, privacy: .public)) requested while another is pending; ignoring it.")
            return .terminateCancel
        }
        guard isExtractionRunning else {
            log.notice("Quit (\(reason, privacy: .public)): no extraction running; quitting now.")
            return .terminateNow
        }
        log.notice("Quit (\(reason, privacy: .public)) during an extraction: asking the user; macOS waits.")
        state = .asking
        actions.askUser { [weak self] answer in self?.userAnswered(answer) }
        return .terminateLater
    }

    // MARK: - Internals

    private func userAnswered(_ answer: Answer) {
        guard state == .asking else { return }   // already resolved (e.g. the extraction ended)
        switch answer {
        case .keepExtracting:
            log.notice("Quit: user chose Keep Extracting; telling macOS not to quit.")
            sendReply(false)
        case .quitAndCancel:
            guard isExtractionRunning else {
                log.notice("Quit: nothing left to cancel; quitting.")
                sendReply(true)
                return
            }
            log.notice("Quit: user chose Quit and Cancel; cancelling and waiting for verified clean-up.")
            state = .waitingForCleanup
            actions.cancelExtraction()
        }
    }

    private func finishQuitting(after end: ExtractionEnd) {
        switch end {
        case .completed:
            // Finished before the cancel took effect: the output is complete and kept.
            log.notice("Quit: extraction completed; its output is kept. Quitting.")
            sendReply(true)
        case .cleanedUp:
            log.notice("Quit: temporary files removed (verified). Quitting.")
            sendReply(true)
        case .cleanupFailed(let leftover):
            log.error("Quit: clean-up FAILED; leftover at \(leftover.path, privacy: .private(mask: .hash)). Explaining before quitting.")
            state = .showingCleanupFailure
            actions.showCleanupFailure(leftover) { [weak self] in self?.sendReply(true) }
        }
    }

    /// Sends the one reply for the pending request.
    private func sendReply(_ shouldTerminate: Bool) {
        guard state != .idle else { return }   // never reply twice
        state = .idle
        actions.reply(shouldTerminate)
    }
}

// MARK: - Quit commands

/// The ONLY place Extractly's own Quit commands (⌘Q / the app's Quit menu item, and
/// "Quit Extractly" in the menu-bar popover) ask macOS to quit.
///
/// While macOS is waiting for Extractly's answer to an earlier quit request, a second
/// NSApp.terminate would make AppKit quit IMMEDIATELY, skipping the question and the
/// clean-up. So requests are ignored until that answer has been sent. (A repeated quit
/// Apple event from logout/restart/shutdown is already ignored by AppKit itself.)
@MainActor
enum QuitGate {
    /// Set by the app delegate: true while a quit reply is pending.
    static var isReplyPending: () -> Bool = { false }
    /// What actually starts quitting (tests replace it so nothing really quits).
    static var terminate: () -> Void = { NSApp.terminate(nil) }

    /// Asks macOS to quit, unless an earlier request is still waiting for its answer.
    /// - Returns: true if the request was passed on.
    @discardableResult
    static func requestQuit() -> Bool {
        if isReplyPending() {
            log.notice("Quit request ignored: waiting for the answer to an earlier one.")
            return false
        }
        terminate()
        return true
    }
}

// MARK: - Why are we quitting?

enum QuitReason {
    /// "logout", "restart", "shutdown", or "quit" (⌘Q, menu Quit, or another app asking).
    /// Read from the quit Apple event macOS sends; used for logging only.
    static func current() -> String {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication)
        else { return "quit" }
        let descriptor = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
            ?? event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        switch descriptor?.enumCodeValue {
        case OSType(kAELogOut), OSType(kAEReallyLogOut):
            return "logout"
        case OSType(kAERestart), OSType(kAEShowRestartDialog):
            return "restart"
        case OSType(kAEShutDown), OSType(kAEShowShutdownDialog):
            return "shutdown"
        default:
            return "quit"
        }
    }
}
