//
//  ExtractionProgressWindow.swift
//  Extractly
//
//  The small floating window shown while extracting, and for the result
//  (success, cancelled or error). It never blocks the app, so Finder's
//  Services requests are always answered.
//

import AppKit
import SwiftUI

// MARK: - Window

/// Owns the floating window. SwiftUI draws the contents (ExtractionProgressView).
final class ExtractionProgressWindow {
    private var panel: NSPanel?
    private var autoCloseTask: Task<Void, Never>?

    /// Shows the window (or brings it forward if it is already open).
    func show(status: ExtractionStatus, onCancel: @escaping () -> Void) {
        autoCloseTask?.cancel()
        let panel = makePanelIfNeeded(status: status, onCancel: onCancel)
        NSApp.activate()                // only a polite request on macOS 14+
        panel.orderFrontRegardless()    // show it even if Extractly isn't active
    }

    /// Brings the open window forward without changing it.
    func bringToFront() {
        NSApp.activate()
        panel?.orderFrontRegardless()
    }

    /// Shows `alert` as a sheet attached to this window. Unlike a separate modal
    /// dialog, a sheet doesn't freeze the app, so extraction and Finder's Services
    /// requests keep running while the question is on screen.
    ///
    /// The window is created if it doesn't exist yet, so the alert is ALWAYS shown and
    /// `completion` runs only when the user (or dismissSheet()) answers it, never
    /// automatically. beginSheetModal returns at once; the answer always comes later.
    func presentSheet(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        autoCloseTask?.cancel()
        let panel = makePanelIfNeeded()
        NSApp.activate()                // only a polite request on macOS 14+
        panel.orderFrontRegardless()    // show it even if Extractly isn't active
        alert.beginSheetModal(for: panel, completionHandler: completion)
    }

    /// The sheet currently attached to the window, if any (used by tests).
    var attachedSheet: NSWindow? { panel?.attachedSheet }

    /// Returns the window, creating it the first time.
    /// - Parameters:
    ///   - status: what the window displays (the app's shared extraction status).
    ///   - onCancel: the Cancel button's action. When given and the window already exists,
    ///     it replaces the previous action (a new extraction). When nil and the window
    ///     already exists, the current action is kept.
    @discardableResult
    private func makePanelIfNeeded(status: ExtractionStatus = .shared,
                                   onCancel: (() -> Void)? = nil) -> NSPanel {
        if let panel {
            if let onCancel {
                // Same window, new extraction: swap in fresh button actions.
                (panel.contentViewController as? NSHostingController<ExtractionProgressView>)?.rootView =
                    ExtractionProgressView(status: status,
                                           onCancel: onCancel,
                                           onClose: { [weak self] in self?.close() })
            }
            return panel
        }

        let view = ExtractionProgressView(status: status,
                                          onCancel: onCancel ?? {},
                                          onClose: { [weak self] in self?.close() })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = .preferredContentSize   // window follows the content's size

        let panel = NSPanel(contentViewController: host)
        panel.styleMask = [.titled, .closable]
        panel.title = "Extractly"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false                  // stay visible while Finder is active
        panel.level = .floating                          // above other apps' normal windows
        panel.collectionBehavior = [.moveToActiveSpace]  // open on the desktop you are on
        panel.center()
        self.panel = panel
        return panel
    }

    /// Dismisses a sheet that is still open, answering it with its first button.
    func dismissSheet() {
        if let panel, let sheet = panel.attachedSheet {
            panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        }
    }

    /// Closes the window after `seconds`, unless something new is shown first
    /// (or a question is open on it).
    func close(after seconds: Double) {
        autoCloseTask?.cancel()
        autoCloseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, self?.panel?.attachedSheet == nil else { return }
            self?.close()
        }
    }

    func close() {
        autoCloseTask?.cancel()
        panel?.close()
    }
}

// MARK: - Contents

struct ExtractionProgressView: View {
    let status: ExtractionStatus
    let onCancel: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Brand.padding) {
            HStack(alignment: .top, spacing: Brand.iconSpacing) {
                icon
                    .frame(width: Brand.iconSize, height: Brand.iconSize)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    details
                }
                // Same minimum height in every state, so the window doesn't jump
                // in size when extraction finishes.
                .frame(maxWidth: .infinity, minHeight: Self.textMinHeight, alignment: .topLeading)
            }
            HStack {
                Spacer()
                buttons
            }
        }
        .padding(Brand.padding)
        .frame(width: 380)
    }

    /// Height of the text column while extracting (title + bar + percentage).
    private static let textMinHeight: CGFloat = 61

    @ViewBuilder private var icon: some View {
        switch status.phase {
        case .ready, .extracting:
            BrandIcon()
        case .succeeded:
            resultSymbol("checkmark.circle.fill", color: .green)
        case .failed:
            resultSymbol("exclamationmark.triangle.fill", color: .yellow)
        case .cancelled:
            resultSymbol("xmark.circle.fill", color: .secondary)
        }
    }

    /// Result icons fill the same square as the Extractly icon tile.
    private func resultSymbol(_ name: String, color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 28))
            .foregroundStyle(color)
    }

    private var title: String {
        switch status.phase {
        case .ready, .extracting: "Extracting “\(status.zipName)”"
        case .succeeded: "Extraction complete"
        case .failed: "Couldn’t extract “\(status.zipName)”"
        case .cancelled: "Extraction cancelled"
        }
    }

    @ViewBuilder private var details: some View {
        switch status.phase {
        case .ready, .extracting:
            ProgressView(value: status.fraction)
            Text("\(Int(status.fraction * 100))%")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        case .succeeded(let folder):
            Text("Saved to “\(folder.lastPathComponent)” in \(folder.deletingLastPathComponent().lastPathComponent)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
        case .failed(let message):
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)   // wrap long messages
                .textSelection(.enabled)
        case .cancelled:
            Text("No files were left behind.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var buttons: some View {
        switch status.phase {
        case .ready, .extracting:
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
        case .succeeded(let folder):
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
                onClose()
            }
            Button("Done", action: onClose)
                .keyboardShortcut(.defaultAction)
        case .failed, .cancelled:
            Button("Close", action: onClose)
                .keyboardShortcut(.defaultAction)
        }
    }
}
