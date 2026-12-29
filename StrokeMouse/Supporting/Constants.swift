import Foundation

enum Constants {
    static let appName = "StrokeMouse"
    static let bundleID = "com.strokemouse.app"
    static let supportDirectoryName = "StrokeMouse"
    /// Previous Application Support folder name (pre-rename migration).
    static let legacySupportDirectoryName = "BetterMouse"
    static let configFileName = "gestures.json"
    static let legacyConfigBackupFileName = "gestures.json.v1.bak"
    static let gestureTestLogFileName = "gesture-test-log.jsonl"
    /// Keep libraries without Fn shortcuts readable by existing v2 releases.
    static let configVersion = 2
    static let fnShortcutConfigVersion = 3
    static let extendedActionsConfigVersion = 4
    static let maximizeWindowConfigVersion = 5
    static let selectionURLConfigVersion = 6
    static let edgeDrawingConfigVersion = 7
    static let windowLayoutConfigVersion = 8
    static let magicMouseConfigVersion = 9

    /// Public repository (About → GitHub).
    static let githubURL = URL(string: "https://github.com/Licoy/StrokeMouse")!
    /// Latest release page for manual download fallback when in-app update fails.
    static let githubReleasesURL = URL(string: "https://github.com/Licoy/StrokeMouse/releases/latest")!
    /// Base URL for Sparkle appcast assets on GitHub Releases.
    static let githubReleasesLatestDownloadBase =
        "https://github.com/Licoy/StrokeMouse/releases/latest/download"

    /// GitHub Issues 新建页
    static let githubIssuesURL = URL(string: "https://github.com/Licoy/StrokeMouse/issues/new")!
    /// License 文件（GitHub blob 页面）
    static let licenseURL = URL(string: "https://github.com/Licoy/StrokeMouse/blob/main/LICENSE")!

    /// Minimum path length (points) before a gesture is considered intentional.
    static let defaultMinStrokeDistance: CGFloat = 40
    static let defaultTrackpadDrawDwellMs = 300.0
    static let trackpadDrawDwellRange: ClosedRange<Double> = 150...800
    /// Douglas–Peucker simplification epsilon in normalized space.
    static let pathSimplifyEpsilon: CGFloat = 0.02
    /// Free-path template match acceptance threshold (0...1, higher is better).
    static let freePathMatchThreshold: Double = 0.70
    static let freePathMatchThresholdRange: ClosedRange<Double> = 0.60...0.85
    static let freePathMatchThresholdStep: Double = 0.01
    /// Minimum score lead over second-best to accept (when ≥2 candidates).
    static let freePathMinLeadOverSecond: Double = 0.06
    /// Arc-length samples per path while matching (see `ElasticPathMatcher`).
    static let freePathSampleCount = 64
    /// Preserve extra detail in newly recorded free-path templates.
    static let freePathRecordingSampleCount = 128

    static let defaultHUDLineWidth: CGFloat = 4
    static let defaultHUDStartPointRadius: CGFloat = 7
    static let defaultHUDLineColorHex = "#3B82F6FF" // blue
    /// Default trail color for unrecognized strokes.
    /// Amber avoids clashing with the fixed red start-point marker.
    static let defaultHUDMismatchLineColorHex = "#F59E0BFF"

    /// Evaluate live viability every N accepted samples while drawing.
    static let liveViabilityEvalEveryNSamples = 4
    /// Consecutive unlikely evals required before the HUD switches color.
    static let liveViabilityUnlikelyHysteresisCount = 3
    /// Live hope threshold is `matchThreshold - offset`, then clamped.
    static let liveViabilityHopeThresholdOffset = 0.15
    static let liveViabilityHopeThresholdRange: ClosedRange<Double> = 0.45...0.75
    /// Consecutive identical accepted evals before the HUD names the gesture.
    static let liveMatchStableEvalCount = 2
    /// Longest gesture name shown in the live match badge.
    static let liveMatchBadgeNameLimit = 32

    /// Most chords one shortcut action may post in order.
    static let shortcutSequenceMaxSteps = 4
    /// Pause between sequence chords so the target handles each one first.
    static let shortcutSequenceStepDelay: Duration = .milliseconds(50)
    /// Longest an action waits for the press-time window captured off the
    /// event-tap thread before it reports the target as unavailable.
    static let gestureWindowCaptureTimeout: TimeInterval = 2

    /// Initial smooth-scroll tuning. Step, duration, and acceleration are clamped
    /// to these ranges; frame timing stays fixed.
    static let scrollStepRange: ClosedRange<Double> = 20...240
    static let scrollStepIncrement = 10.0
    static let scrollDurationRangeMs: ClosedRange<Double> = 80...600
    static let scrollDurationIncrementMs = 20.0
    static let scrollAccelerationRange: ClosedRange<Double> = 0...1
    static let scrollAccelerationIncrement = 0.05
    static let scrollFrameInterval: TimeInterval = 1.0 / 120.0
    static let scrollComboWindow: TimeInterval = 0.12
    static let scrollAccelerationGain = 0.25
    static let scrollComboLimit = 12
    /// End the glide once less than half a pixel remains. A time deadline
    /// dumped the last ~2% in one frame.
    static let scrollStopDistance: Double = 0.5

    /// About two full acceleration combos at the current step. A fixed 4000pt
    /// cap let one 120Hz frame emit roughly 480pt.
    static func scrollRemainingDistanceCap(stepPixels: Double) -> Double {
        stepPixels * Double(scrollComboLimit) * 2
    }
}

enum PreferenceKey {
    static let gesturesEnabled = "gesturesEnabled"
    static let triggerButton = "triggerButton"
    static let minStrokeDistance = "minStrokeDistance"
    static let trackpadDrawDwellEnabled = "trackpadDrawDwellEnabled"
    static let trackpadDrawDwellMs = "trackpadDrawDwellMs"
    static let matchThreshold = "matchThreshold"
    static let ambiguityResolution = "ambiguityResolution"
    static let returnPointer = "returnPointer"
    static let pointerReturnTiming = "pointerReturnTiming"
    static let appearance = "appearanceMode"
    static let menuBarIconStyle = "menuBarIconStyle"
    static let language = "languageOverride"
    static let hideDockIcon = "hideDockIcon"
    static let hideMenuBarIcon = "hideMenuBarIcon"
    /// Bundle IDs pinned in the gestures sidebar (may have zero gestures yet).
    static let pinnedGestureAppBundleIds = "pinnedGestureAppBundleIds"
    static let hasCompletedOnboarding = "hasCompletedOnboarding"
    /// Permissions page auto-opened once for an onboarded user launching without Accessibility.
    static let didShowLostAccessibilityPermissions = "didShowLostAccessibilityPermissions"
    static let showGestureHUD = "showGestureHUD"
    static let includeGestureHUDInCaptures = "includeGestureHUDInCaptures"
    static let directTrackpadEnabled = "directTrackpadEnabled"
    static let acceptedExperimentalTrackpadRisk = "acceptedExperimentalTrackpadRisk"
    static let hudLineColor = "hudLineColor"
    static let hudLineWidth = "hudLineWidth"
    static let hudShowStartPoint = "hudShowStartPoint"
    static let hudStartPointRadius = "hudStartPointRadius"
    static let showMatchToast = "showMatchToast"
    static let showMissToast = "showMissToast"
    static let hudColorMode = "hudColorMode"
    static let showLiveMismatchFeedback = "showLiveMismatchFeedback"
    static let showLiveMatchHint = "showLiveMatchHint"
    static let hudMismatchLineColor = "hudMismatchLineColor"
    static let automaticallyChecksForUpdates = "automaticallyChecksForUpdates"
    static let scrollEnhancementEnabled = "scrollEnhancementEnabled"
    static let scrollReverseMouseVertical = "scrollReverseMouseVertical"
    static let scrollReverseMouseHorizontal = "scrollReverseMouseHorizontal"
    static let scrollReverseTrackpadVertical = "scrollReverseTrackpadVertical"
    static let scrollReverseTrackpadHorizontal = "scrollReverseTrackpadHorizontal"
    static let scrollSmoothEnabled = "scrollSmoothEnabled"
    static let scrollSmoothPreset = "scrollSmoothPreset"
    static let scrollSmoothCustomStep = "scrollSmoothCustomStep"
    static let scrollSmoothCustomDurationMs = "scrollSmoothCustomDurationMs"
    static let scrollSmoothCustomAcceleration = "scrollSmoothCustomAcceleration"
    static let scrollExcludedBundleIds = "scrollExcludedBundleIds"
}
