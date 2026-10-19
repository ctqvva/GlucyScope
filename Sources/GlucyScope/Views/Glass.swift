import SwiftUI

// MARK: - Liquid Glass adoption (macOS 26+, untouched on Sonoma/Sequoia)
//
// Wrappers around the macOS 26 glass APIs so the deployment target can stay
// at macOS 14. On older systems every helper is a pass-through that keeps
// the existing custom chrome.

public extension View {
    /// Glass button: `.glass` on macOS 26+, link styling below.
    @ViewBuilder func adaptiveGlassButton(tint: Color? = nil) -> some View {
        if #available(macOS 26, *) {
            if let tint {
                self.buttonStyle(.glass).tint(tint)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            self.buttonStyle(.link)
        }
    }
}

/// Capsule pill chrome: real glass on macOS 26+, ultra-thin material below.
public struct GlassCapsuleChrome: ViewModifier {
    let stroke: Color

    public init(stroke: Color) {
        self.stroke = stroke
    }

    public func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content
                .background(Capsule().fill(.ultraThinMaterial))
                .overlay(Capsule().stroke(stroke.opacity(0.4), lineWidth: 0.5))
        }
    }
}

public extension View {
    func glassCapsule(stroke: Color) -> some View {
        modifier(GlassCapsuleChrome(stroke: stroke))
    }
}
