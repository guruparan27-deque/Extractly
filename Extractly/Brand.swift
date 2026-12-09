//
//  Brand.swift
//  Extractly
//
//  Extractly's icon and shared layout sizes, used by the menu bar, the popover
//  and the progress window so they always look consistent.
//

import SwiftUI

enum Brand {
    /// The SF Symbol used everywhere for Extractly (menu bar, popover, progress window).
    static let symbol = "archivebox"

    /// Shared layout sizes.
    static let iconSize: CGFloat = 36       // icon tile / status icon frame
    static let iconSpacing: CGFloat = 12    // gap between icon and text
    static let padding: CGFloat = 16        // inner margin of the popover and windows
}

/// The Extractly icon on a subtle rounded tile.
struct BrandIcon: View {
    var body: some View {
        Image(systemName: Brand.symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.tint)
            .frame(width: Brand.iconSize, height: Brand.iconSize)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
