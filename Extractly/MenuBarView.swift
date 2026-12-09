//
//  MenuBarView.swift
//  Extractly
//
//  The compact popover shown when you click Extractly's menu-bar icon.
//

import SwiftUI

struct MenuBarView: View {
    private let status = ExtractionStatus.shared
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Icon, name and status
            HStack(spacing: Brand.iconSpacing) {
                BrandIcon()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Extractly")
                        .font(.headline)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(status.isExtracting ? Color.orange : Color.green)
                            .frame(width: 6, height: 6)
                        Text(status.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Text("Quick ZIP extraction, wherever you need it.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()

            HStack {
                Button("Settings…") {
                    // A menu-bar app isn't "active" by default; activate it first so
                    // the Settings window opens in front instead of behind other apps.
                    NSApp.activate()
                    openSettings()
                }
                .keyboardShortcut(",")
                Spacer()
                Button("Quit Extractly") {
                    QuitGate.requestQuit()   // ignored while an earlier quit is still being answered
                }
                .keyboardShortcut("q")
            }
            .controlSize(.small)
        }
        .padding(Brand.padding)
        .frame(width: 280)
    }
}

#Preview {
    MenuBarView()
}
