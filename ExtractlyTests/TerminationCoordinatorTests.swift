//
//  TerminationCoordinatorTests.swift
//  ExtractlyTests
//
//  Tests the quit / logout / restart / shutdown rules with FAKE actions: nothing is
//  shown, nothing is cancelled, and no real reply is sent to macOS.
//

import AppKit
import Testing
@testable import Extractly

/// Records what the coordinator asks the app to do, and lets each test play the user.
@MainActor
private final class FakeQuitActions {
    var questionsShown = 0
    var questionsDismissed = 0
    var cancelRequests = 0
    var suddenTerminationDisabled = 0
    var suddenTerminationEnabled = 0
    var replies: [Bool] = []
    var cleanupFailuresShown: [URL] = []

    /// The question's completion, while the question is "on screen".
    private var questionCompletion: ((TerminationCoordinator.Answer) -> Void)?
    /// The clean-up failure alert's completion, while it is "on screen".
    private var cleanupAlertCompletion: (() -> Void)?

    var actions: TerminationCoordinator.Actions {
        TerminationCoordinator.Actions(
            askUser: { completion in
                self.questionsShown += 1
                self.questionCompletion = completion
            },
            dismissQuestion: {
                self.questionsDismissed += 1
                // Like NSWindow.endSheet: the sheet's completion runs with its first button.
                self.answer(.keepExtracting)
            },
            cancelExtraction: { self.cancelRequests += 1 },
            showCleanupFailure: { leftover, completion in
                self.cleanupFailuresShown.append(leftover)
                self.cleanupAlertCompletion = completion
            },
            reply: { self.replies.append($0) },
            disableSuddenTermination: { self.suddenTerminationDisabled += 1 },
            enableSuddenTermination: { self.suddenTerminationEnabled += 1 }
        )
    }

    /// The user clicks a button in the question (no-op if it isn't on screen).
    func answer(_ answer: TerminationCoordinator.Answer) {
        let completion = questionCompletion
        questionCompletion = nil
        completion?(answer)
    }

    /// The user clicks "Quit" in the clean-up failure alert.
    func acknowledgeCleanupFailure() {
        let completion = cleanupAlertCompletion
        cleanupAlertCompletion = nil
        completion?()
    }

    var suddenTerminationBalanced: Bool { suddenTerminationDisabled == suddenTerminationEnabled }
}

@MainActor
struct TerminationCoordinatorTests {

    private let leftover = URL(fileURLWithPath: "/tmp/.Extractly-00000000-0000-0000-0000-000000000000.partial")

    private func make() -> (TerminationCoordinator, FakeQuitActions) {
        let fake = FakeQuitActions()
        return (TerminationCoordinator(actions: fake.actions), fake)
    }

    // MARK: - No extraction

    @Test("No extraction running: quit, logout, restart and shutdown proceed at once")
    func noExtractionTerminatesNow() {
        let (coordinator, fake) = make()
        for reason in ["quit", "logout", "restart", "shutdown"] {
            #expect(coordinator.shouldTerminate(reason: reason) == .terminateNow)
        }
        #expect(fake.questionsShown == 0)
        #expect(fake.replies.isEmpty)
        #expect(!coordinator.isReplyPending)
    }

    // MARK: - Asking

    @Test("Extraction running: macOS is told to wait and the question is shown once")
    func extractionRunningAsksAndWaits() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()

        #expect(coordinator.shouldTerminate(reason: "logout") == .terminateLater)
        #expect(fake.questionsShown == 1)
        #expect(coordinator.state == .asking)
        #expect(coordinator.isReplyPending)
        #expect(fake.replies.isEmpty, "no answer to macOS until the user decides")
    }

    @Test("A repeated quit request while one is pending shows no second question and sends no extra reply")
    func repeatedRequestWhilePending() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()
        _ = coordinator.shouldTerminate(reason: "logout")

        #expect(coordinator.shouldTerminate(reason: "quit") == .terminateCancel)
        #expect(coordinator.shouldTerminate(reason: "logout") == .terminateCancel)
        #expect(fake.questionsShown == 1)
        #expect(fake.replies.isEmpty)
        #expect(coordinator.state == .asking, "the original request is still pending")

        fake.answer(.quitAndCancel)
        coordinator.extractionFinished(.cleanedUp)
        #expect(fake.replies == [true], "exactly one reply, for the original request")
    }

    // MARK: - Keep Extracting

    @Test("Keep Extracting: one NO reply, nothing cancelled, and the extraction keeps running")
    func keepExtracting() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()
        _ = coordinator.shouldTerminate(reason: "restart")

        fake.answer(.keepExtracting)

        #expect(fake.replies == [false])
        #expect(fake.cancelRequests == 0)
        #expect(coordinator.state == .idle)
        #expect(coordinator.isExtractionRunning)

        // A later quit request asks again (a fresh pending request).
        #expect(coordinator.shouldTerminate(reason: "quit") == .terminateLater)
        #expect(fake.questionsShown == 2)
    }

    // MARK: - Quit and Cancel

    @Test("Quit and Cancel: cancel, no reply until clean-up is verified, then exactly one YES")
    func quitAndCancelWaitsForCleanup() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()
        _ = coordinator.shouldTerminate(reason: "shutdown")

        fake.answer(.quitAndCancel)
        #expect(fake.cancelRequests == 1)
        #expect(coordinator.state == .waitingForCleanup)
        #expect(fake.replies.isEmpty, "macOS must keep waiting while the clean-up runs")

        coordinator.extractionFinished(.cleanedUp)
        #expect(fake.replies == [true])
        #expect(coordinator.state == .idle)
        #expect(fake.suddenTerminationBalanced)
    }

    @Test("Finished successfully just after Quit and Cancel: the output is kept and quitting continues")
    func completedAfterQuitAndCancel() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()
        _ = coordinator.shouldTerminate(reason: "quit")
        fake.answer(.quitAndCancel)

        coordinator.extractionFinished(.completed)

        #expect(fake.replies == [true])
        #expect(fake.cleanupFailuresShown.isEmpty)
    }

    @Test("Clean-up failed: the failure is explained, and the YES reply waits until the user has read it")
    func cleanupFailureIsExplainedBeforeQuitting() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()
        _ = coordinator.shouldTerminate(reason: "logout")
        fake.answer(.quitAndCancel)

        coordinator.extractionFinished(.cleanupFailed(leftover: leftover))
        #expect(fake.cleanupFailuresShown == [leftover])
        #expect(coordinator.state == .showingCleanupFailure)
        #expect(fake.replies.isEmpty, "never terminate silently after a failed clean-up")

        fake.acknowledgeCleanupFailure()
        #expect(fake.replies == [true])
        #expect(coordinator.state == .idle)
    }

    // MARK: - The extraction ends while the question is open

    @Test("Extraction completes while the question is open: question closed, output kept, one YES reply")
    func completesWhileAsking() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()
        _ = coordinator.shouldTerminate(reason: "logout")

        coordinator.extractionFinished(.completed)

        #expect(fake.questionsDismissed == 1)
        #expect(fake.cancelRequests == 0, "a completed extraction is never cancelled")
        #expect(fake.replies == [true], "the dismissed question's answer must not produce a second reply")

        fake.answer(.keepExtracting)   // a late click changes nothing
        #expect(fake.replies == [true])
    }

    @Test("Extraction fails and can't clean up while the question is open: explained, then one YES reply")
    func cleanupFailsWhileAsking() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()
        _ = coordinator.shouldTerminate(reason: "quit")

        coordinator.extractionFinished(.cleanupFailed(leftover: leftover))
        #expect(fake.questionsDismissed == 1)
        #expect(fake.cleanupFailuresShown == [leftover])
        #expect(fake.replies.isEmpty)

        fake.acknowledgeCleanupFailure()
        #expect(fake.replies == [true])
    }

    // MARK: - Sudden termination

    @Test("Sudden termination is disabled while extracting and re-enabled exactly once afterwards")
    func suddenTerminationBalanced() {
        let (coordinator, fake) = make()

        coordinator.extractionStarted()
        coordinator.extractionStarted()   // repeated: no second disable
        #expect(fake.suddenTerminationDisabled == 1)

        coordinator.extractionFinished(.completed)
        coordinator.extractionFinished(.completed)   // repeated: no second enable
        #expect(fake.suddenTerminationEnabled == 1)

        // Balanced across every quitting path as well.
        for end in [TerminationCoordinator.ExtractionEnd.cleanedUp, .completed, .cleanupFailed(leftover: leftover)] {
            coordinator.extractionStarted()
            _ = coordinator.shouldTerminate(reason: "quit")
            fake.answer(.quitAndCancel)
            coordinator.extractionFinished(end)
            fake.acknowledgeCleanupFailure()
        }
        #expect(fake.suddenTerminationBalanced)
        #expect(!coordinator.isExtractionRunning)
    }

    @Test("Every pending request gets exactly one reply")
    func exactlyOneReplyPerRequest() {
        let (coordinator, fake) = make()
        coordinator.extractionStarted()

        _ = coordinator.shouldTerminate(reason: "quit")
        fake.answer(.keepExtracting)                       // request 1 → NO
        _ = coordinator.shouldTerminate(reason: "logout")
        fake.answer(.quitAndCancel)
        _ = coordinator.shouldTerminate(reason: "quit")    // duplicate while pending
        coordinator.extractionFinished(.cleanedUp)         // request 2 → YES
        coordinator.extractionFinished(.cleanedUp)         // stray call: ignored

        #expect(fake.replies == [false, true])
    }

    // MARK: - Quit commands (QuitGate)

    /// Runs `body` with QuitGate's hooks replaced, then restores the app's real ones.
    private func withFakeQuitGate(pending: @escaping () -> Bool, _ body: (_ terminateCount: () -> Int) -> Void) {
        let originalPending = QuitGate.isReplyPending
        let originalTerminate = QuitGate.terminate
        defer {
            QuitGate.isReplyPending = originalPending
            QuitGate.terminate = originalTerminate
        }
        var count = 0
        QuitGate.isReplyPending = pending
        QuitGate.terminate = { count += 1 }   // never really quits
        body { count }
    }

    @Test("Quit commands are ignored while macOS is still waiting for an earlier answer")
    func quitGateIgnoresWhilePending() {
        withFakeQuitGate(pending: { true }) { terminateCount in
            #expect(QuitGate.requestQuit() == false)
            #expect(QuitGate.requestQuit() == false)
            #expect(terminateCount() == 0)
        }
    }

    @Test("Quit commands quit normally when nothing is pending")
    func quitGatePassesOnWhenIdle() {
        withFakeQuitGate(pending: { false }) { terminateCount in
            #expect(QuitGate.requestQuit() == true)
            #expect(terminateCount() == 1)
        }
    }

    @Test("QuitGate follows the coordinator: blocked while asking or cleaning up, open again after the reply")
    func quitGateFollowsCoordinator() {
        let (coordinator, fake) = make()
        withFakeQuitGate(pending: { coordinator.isReplyPending }) { terminateCount in
            coordinator.extractionStarted()
            #expect(QuitGate.requestQuit())                       // first ⌘Q is passed on…
            _ = coordinator.shouldTerminate(reason: "quit")       // …and macOS asks the coordinator
            #expect(!QuitGate.requestQuit())                      // ⌘Q again while asking: ignored
            fake.answer(.quitAndCancel)
            #expect(!QuitGate.requestQuit())                      // ⌘Q again during clean-up: ignored
            coordinator.extractionFinished(.cleanedUp)
            #expect(fake.replies == [true])
            #expect(terminateCount() == 1)
        }
    }

    @Test("The app's menus contain no raw Quit (terminate:) command; Quit goes through QuitGate")
    func appMenuHasNoRawQuitCommand() throws {
        let mainMenu = try #require(NSApp.mainMenu, "the app should have a main menu")
        var allItems: [NSMenuItem] = []
        func collect(_ menu: NSMenu) {
            for item in menu.items {
                allItems.append(item)
                if let submenu = item.submenu { collect(submenu) }
            }
        }
        collect(mainMenu)

        let rawQuit = allItems.filter { $0.action == #selector(NSApplication.terminate(_:)) }
        #expect(rawQuit.isEmpty, "raw Quit items found: \(rawQuit.map(\.title))")

        let quit = allItems.filter { $0.title == "Quit Extractly" }
        #expect(quit.count == 1)
        #expect(quit.first?.keyEquivalent == "q")
        #expect(quit.first?.keyEquivalentModifierMask == .command)
    }

    // MARK: - Progress window sheets (real window)

    /// Waits (letting the main run loop work) until `condition` is true, or `timeout` passes.
    private func waitUntil(timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    @Test("With no window yet, presentSheet creates the window, shows the sheet, and waits for an answer")
    func presentSheetCreatesWindowAndWaits() async {
        let window = ExtractionProgressWindow()   // never shown: no window exists yet
        defer { window.close() }
        #expect(window.attachedSheet == nil)

        let alert = NSAlert()
        alert.messageText = "Test question"
        var responses: [NSApplication.ModalResponse] = []
        window.presentSheet(alert) { responses.append($0) }

        #expect(await waitUntil { window.attachedSheet === alert.window }, "the sheet should be on a newly created window")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(responses.isEmpty, "no answer may be delivered before the sheet is dismissed")

        window.dismissSheet()
        #expect(await waitUntil { !responses.isEmpty })
        #expect(responses == [.alertFirstButtonReturn], "exactly one answer, from the dismissal")
    }

    @Test("Clean-up failure with a real window: the warning is shown and quitting waits for confirmation")
    func cleanupFailureWarningNeedsConfirmation() async {
        let window = ExtractionProgressWindow()   // no extraction ever showed it
        defer { window.close() }
        var replies: [Bool] = []
        var questionAlert: NSAlert?
        var warningAlert: NSAlert?

        let coordinator = TerminationCoordinator(actions: TerminationCoordinator.Actions(
            askUser: { completion in
                let alert = NSAlert()
                alert.addButton(withTitle: "Keep Extracting")
                alert.addButton(withTitle: "Quit and Cancel")
                questionAlert = alert
                window.presentSheet(alert) { completion($0 == .alertSecondButtonReturn ? .quitAndCancel : .keepExtracting) }
            },
            dismissQuestion: { window.dismissSheet() },
            cancelExtraction: {},
            showCleanupFailure: { _, done in
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.addButton(withTitle: "Quit")
                warningAlert = alert
                window.presentSheet(alert) { _ in done() }
            },
            reply: { replies.append($0) },
            disableSuddenTermination: {},
            enableSuddenTermination: {}
        ))

        coordinator.extractionStarted()
        #expect(coordinator.shouldTerminate(reason: "logout") == .terminateLater)
        #expect(await waitUntil { questionAlert != nil && window.attachedSheet === questionAlert?.window })

        // The extraction fails and can't clean up while the question is open.
        coordinator.extractionFinished(.cleanupFailed(leftover: leftover))

        #expect(await waitUntil { warningAlert != nil && window.attachedSheet === warningAlert?.window },
                "the clean-up warning must be visible")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(replies.isEmpty, "macOS must not be allowed to quit before the user confirms the warning")
        #expect(coordinator.state == .showingCleanupFailure)

        window.dismissSheet()   // the user clicks "Quit"
        #expect(await waitUntil { !replies.isEmpty })
        #expect(replies == [true])
        #expect(coordinator.state == .idle)
    }
}
