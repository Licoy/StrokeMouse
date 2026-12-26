import AppKit
import Foundation
import SwiftUI

enum HUDColorMode: String, CaseIterable, Codable, Sendable {
    case fixed
    case viability
    case liveMatch

    init(legacyFeedback: Bool) {
        self = legacyFeedback ? .viability : .fixed
    }

    static func load(from defaults: UserDefaults) -> Self {
        if let raw = defaults.string(forKey: PreferenceKey.hudColorMode) {
            if let mode = Self(rawValue: raw) { return mode }
            NSLog("Invalid HUD color mode, using the previous feedback setting")
        }
        return Self(legacyFeedback: defaults.bool(forKey: PreferenceKey.showLiveMismatchFeedback))
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: PreferenceKey.hudColorMode)
        // Older releases only support opting in to viability feedback.
        defaults.set(self != .fixed, forKey: PreferenceKey.showLiveMismatchFeedback)
    }
}

/// User-configurable stroke style for live HUD and pattern previews.
enum DrawingStyle {
    static var showHUD: Bool {
        get {
            if UserDefaults.standard.object(forKey: PreferenceKey.showGestureHUD) == nil { return true }
            return UserDefaults.standard.bool(forKey: PreferenceKey.showGestureHUD)
        }
        set { UserDefaults.standard.set(newValue, forKey: PreferenceKey.showGestureHUD) }
    }

    static var includeHUDInCaptures: Bool {
        get {
            UserDefaults.standard.bool(
                forKey: PreferenceKey.includeGestureHUDInCaptures
            )
        }
        set {
            UserDefaults.standard.set(
                newValue,
                forKey: PreferenceKey.includeGestureHUDInCaptures
            )
        }
    }

    static var lineWidth: CGFloat {
        get {
            let v = UserDefaults.standard.double(forKey: PreferenceKey.hudLineWidth)
            return v > 0 ? CGFloat(v) : Constants.defaultHUDLineWidth
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: PreferenceKey.hudLineWidth) }
    }

    static var showStartPoint: Bool {
        get {
            if UserDefaults.standard.object(forKey: PreferenceKey.hudShowStartPoint) == nil { return true }
            return UserDefaults.standard.bool(forKey: PreferenceKey.hudShowStartPoint)
        }
        set { UserDefaults.standard.set(newValue, forKey: PreferenceKey.hudShowStartPoint) }
    }

    static var startPointRadius: CGFloat {
        get {
            let v = UserDefaults.standard.double(forKey: PreferenceKey.hudStartPointRadius)
            return v > 0 ? CGFloat(v) : Constants.defaultHUDStartPointRadius
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: PreferenceKey.hudStartPointRadius) }
    }

    /// Stroke color stored as hex `#RRGGBBAA` or `#RRGGBB`.
    static var lineColorHex: String {
        get {
            UserDefaults.standard.string(forKey: PreferenceKey.hudLineColor)
                ?? Constants.defaultHUDLineColorHex
        }
        set { UserDefaults.standard.set(newValue, forKey: PreferenceKey.hudLineColor) }
    }

    static var lineNSColor: NSColor {
        get { color(fromHex: lineColorHex) ?? NSColor.systemBlue }
        set { lineColorHex = hex(from: newValue) }
    }

    static var lineSwiftUIColor: Color {
        get { Color(nsColor: lineNSColor) }
        set {
            #if os(macOS)
            lineNSColor = NSColor(newValue)
            #endif
        }
    }

    /// Toast after a successful gesture match. Default on.
    static var showMatchToast: Bool {
        get {
            if UserDefaults.standard.object(forKey: PreferenceKey.showMatchToast) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: PreferenceKey.showMatchToast)
        }
        set { UserDefaults.standard.set(newValue, forKey: PreferenceKey.showMatchToast) }
    }

    /// Toast after no-match / too-short. Default on. Action errors always show.
    static var showMissToast: Bool {
        get {
            if UserDefaults.standard.object(forKey: PreferenceKey.showMissToast) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: PreferenceKey.showMissToast)
        }
        set { UserDefaults.standard.set(newValue, forKey: PreferenceKey.showMissToast) }
    }

    static var hudColorMode: HUDColorMode {
        get { .load(from: .standard) }
        set { newValue.save(to: .standard) }
    }

    /// Names the gesture releasing now would run beside the stroke head. Default on.
    static var showLiveMatchHint: Bool {
        get {
            if UserDefaults.standard.object(forKey: PreferenceKey.showLiveMatchHint) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: PreferenceKey.showLiveMatchHint)
        }
        set { UserDefaults.standard.set(newValue, forKey: PreferenceKey.showLiveMatchHint) }
    }

    /// Unrecognized trail color shared by both feedback modes.
    static var mismatchLineColorHex: String {
        get {
            UserDefaults.standard.string(forKey: PreferenceKey.hudMismatchLineColor)
                ?? Constants.defaultHUDMismatchLineColorHex
        }
        set { UserDefaults.standard.set(newValue, forKey: PreferenceKey.hudMismatchLineColor) }
    }

    static var mismatchLineNSColor: NSColor {
        get {
            color(fromHex: mismatchLineColorHex)
                ?? (color(fromHex: Constants.defaultHUDMismatchLineColorHex) ?? .systemOrange)
        }
        set { mismatchLineColorHex = hex(from: newValue) }
    }

    static var mismatchLineSwiftUIColor: Color {
        get { Color(nsColor: mismatchLineNSColor) }
        set {
            #if os(macOS)
            mismatchLineNSColor = NSColor(newValue)
            #endif
        }
    }

    /// Start marker is always red (product requirement); only size/visibility is configurable.
    static var startNSColor: NSColor { .systemRed }

    static var startSwiftUIColor: Color { .red }

    static func snapshot(lineColorOverride: NSColor? = nil) -> Snapshot {
        Snapshot(
            lineColor: lineColorOverride ?? lineNSColor,
            lineWidth: lineWidth,
            showStartPoint: showStartPoint,
            startPointRadius: startPointRadius,
            startColor: startNSColor
        )
    }

    struct Snapshot: Equatable, Sendable {
        let lineColor: NSColor
        let lineWidth: CGFloat
        let showStartPoint: Bool
        let startPointRadius: CGFloat
        let startColor: NSColor

        func withLineColor(_ color: NSColor) -> Snapshot {
            Snapshot(
                lineColor: color,
                lineWidth: lineWidth,
                showStartPoint: showStartPoint,
                startPointRadius: startPointRadius,
                startColor: startColor
            )
        }
    }

    // MARK: - Hex helpers

    static func hex(from color: NSColor) -> String {
        let c = color.usingColorSpace(.sRGB) ?? color
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(
            format: "#%02X%02X%02X%02X",
            Int(round(r * 255)),
            Int(round(g * 255)),
            Int(round(b * 255)),
            Int(round(a * 255))
        )
    }

    static func color(fromHex hex: String) -> NSColor? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8 else { return nil }
        var value: UInt64 = 0
        guard Scanner(string: s).scanHexInt64(&value) else { return nil }
        let r, g, b, a: CGFloat
        if s.count == 8 {
            r = CGFloat((value & 0xFF00_0000) >> 24) / 255
            g = CGFloat((value & 0x00FF_0000) >> 16) / 255
            b = CGFloat((value & 0x0000_FF00) >> 8) / 255
            a = CGFloat(value & 0x0000_00FF) / 255
        } else {
            r = CGFloat((value & 0xFF0000) >> 16) / 255
            g = CGFloat((value & 0x00FF00) >> 8) / 255
            b = CGFloat(value & 0x0000FF) / 255
            a = 1
        }
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
}
