//
//  ExtractionStatus.swift
//  Extractly
//
//  The app's current extraction state, shared by the menu-bar popover and the
//  progress window. `@Observable` means SwiftUI views redraw automatically
//  whenever a value here changes.
//

import Foundation
import Observation

@Observable
final class ExtractionStatus {
    static let shared = ExtractionStatus()

    enum Phase: Equatable {
        case ready
        case extracting
        case succeeded(URL)      // the folder that holds the extracted files
        case failed(String)      // the user-friendly error message
        case cancelled
    }

    private(set) var phase: Phase = .ready
    /// Name of the ZIP being (or last) extracted, e.g. "Photos.zip".
    private(set) var zipName = ""
    /// 0.0 … 1.0
    var fraction: Double = 0

    var isExtracting: Bool { phase == .extracting }

    /// One short line for the menu-bar popover.
    var summary: String {
        isExtracting ? "Extracting “\(zipName)” — \(Int(fraction * 100))%" : "Ready"
    }

    func begin(zipName: String) {
        self.zipName = zipName
        fraction = 0
        phase = .extracting
    }

    func finish(_ phase: Phase) {
        if case .succeeded = phase { fraction = 1 }
        self.phase = phase
    }
}
