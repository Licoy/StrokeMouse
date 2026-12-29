import CoreGraphics
import Foundation

struct GestureMatchResult: Sendable {
    let profile: GestureProfile
    let score: Double
    let usesSecondaryAction: Bool
}

@MainActor
protocol GesturePermissionProviding: AnyObject {
    var isAccessibilityTrusted: Bool { get }
    func refresh()
}

extension PermissionManager: GesturePermissionProviding {}

protocol MouseGestureEventSource: AnyObject {
    var canIdentifyMagicMouseSender: Bool { get }
    var magicMousePress: MagicMousePressFilter { get }
    var watchedButtons: Set<MouseTriggerButton> { get set }
    var onEvent: ((MouseEventTap.EventKind, UInt64) -> Void)? { get set }
    /// Receives the Quartz location and modifier flags of the down edge so the
    /// owner can decide from the target application before the event is
    /// swallowed.
    var shouldCapture:
        ((MouseTriggerButton, CGPoint, CGEventFlags)
            -> MouseEventTap.CaptureDecision)? {
        get set
    }
    /// Left clicks only enter the tap while some gesture has a secondary action.
    var interceptsChordClicks: Bool { get set }
    var interceptsScroll: Bool { get set }
    var shouldCaptureScroll: ((MouseWheelDirection, CGPoint) -> Bool)? { get set }
    var isActive: Bool { get }

    func start() -> Bool
    func stop()
    func replayScroll(_ event: CGEvent)
    func isCurrentEventGeneration(_ generation: UInt64) -> Bool
    func replayClick(
        button: MouseTriggerButton,
        location: CGPoint
    ) -> Bool
}

extension MouseEventTap: MouseGestureEventSource {
    var canIdentifyMagicMouseSender: Bool { SMTrackpadPrepareEventSender() }
}

protocol ModifierGestureEventSource: AnyObject {
    var watchedKeys: Set<GestureModifierKey> { get set }
    var onEvent:
        (@Sendable (
            ModifierFlagsStateMachine.Event,
            CGPoint,
            UInt64
        ) -> Void)? {
            get set
        }
    var isActive: Bool { get }

    func start() -> Result<Void, ModifierEventTapError>
    func stop()
    func isCurrentEventGeneration(_ generation: UInt64) -> Bool
}

extension ModifierEventTap: ModifierGestureEventSource {}

protocol TrackpadClickEventSource: AnyObject {
    var magicMousePress: MagicMousePressFilter { get }
    /// Armed presses can only be swallowed while this is true; otherwise the
    /// tap is listen-only.
    var interceptsPresses: Bool { get set }
    /// Synchronous on the tap thread; the argument tells whether the
    /// installed tap can swallow this press.
    var onPress:
        ((Bool) -> TrackpadClickEventTap.PressDecision)? { get set }
    var isActive: Bool { get }

    func start() -> Bool
    func stop()
}

extension TrackpadClickEventTap: TrackpadClickEventSource {}

struct GestureRuntimeConfiguration: Equatable, Sendable {
    var revision: UInt64
    var isEnabled: Bool
    var profiles: [GestureProfile]
    var minimumStrokeDistance: CGFloat
    var pathMatchThreshold: Double
    var showsHUD: Bool
    var hudColorMode: HUDColorMode
    /// Live HUD badge naming the gesture releasing now would run.
    var showsLiveMatchHint: Bool = false
    var directTrackpadEnabled: Bool
    /// Compiled app policies and groups consulted on every session begin.
    var appRules: GestureAppRules = .empty
    var ambiguityResolution: GestureAmbiguityResolution = .reject
    /// Nil keeps pointer return disabled.
    var pointerReturnTiming: PointerReturnTiming? = nil
    /// Nil keeps Trackpad Draw release-only.
    var trackpadDrawDwellMs: Double? = nil
}

enum GestureRuntimeConfigurationError: Error, Equatable, Sendable {
    case duplicateProfileID(UUID)
    case invalidDrawnPath(UUID)
    case invalidTrackpadDrawDwellMs(Double)
}

enum GestureRuntimeLifecycle: Equatable, Sendable {
    case stopped
    case awaitingAccessibility
    case listening
    case suppressed
    case degraded
}

enum GestureInputFailure: Equatable, Sendable {
    case accessibilityRequired
    case mouseEventTapCreationFailed
    case modifierEventTapCreationFailed
    case multitouchFrameworkUnavailable
    case multitouchSymbolMissing(String)
    case multitouchDeviceUnavailable
    case multitouchPartial
    case magicMouseSender
    case multitouchInvalidDimensions
    case multitouchInvalidFrame
    case multitouchStartFailed(String)
    case trackpadClickTapCreationFailed
}

enum GestureInputChannelStatus: Equatable, Sendable {
    case notRequested
    case stopped
    case listening
    case waitingForDevices
    case degraded(GestureInputFailure)
    case failed(GestureInputFailure)

    var receivesInput: Bool {
        switch self {
        case .listening, .degraded: return true
        case .waitingForDevices, .notRequested, .stopped, .failed: return false
        }
    }
}

struct GestureRuntimeInputStatuses: Equatable, Sendable {
    var mouse: GestureInputChannelStatus = .notRequested
    var modifier: GestureInputChannelStatus = .notRequested
    var multitouch: GestureInputChannelStatus = .notRequested
    /// Left-button tap correlating physical presses with touch sequences.
    var trackpadClick: GestureInputChannelStatus = .notRequested

    var isAnyListening: Bool {
        [mouse, modifier, multitouch, trackpadClick].contains(where: \.receivesInput)
    }
}

struct GestureActiveSessionSummary: Equatable, Sendable {
    let source: GestureInputSource
    let configurationRevision: UInt64
    let candidateCount: Int
}

struct GestureDrawDiagnostic {
    let id: UUID
    let source: GestureInputSource
    let path: [CGPoint]
    let evaluation: GestureRecognitionEvaluation?
    let outcome: GestureRuntimeOutcome
    let configurationRevision: UInt64
    /// The left button was clicked while the mouse trigger was held.
    let chordClicked: Bool

    init(
        source: GestureInputSource,
        path: [CGPoint],
        evaluation: GestureRecognitionEvaluation?,
        outcome: GestureRuntimeOutcome,
        id: UUID = UUID(),
        configurationRevision: UInt64 = 0,
        chordClicked: Bool = false
    ) {
        self.id = id
        self.source = source
        self.path = path
        self.evaluation = evaluation
        self.outcome = outcome
        self.configurationRevision = configurationRevision
        self.chordClicked = chordClicked
    }
}

enum GestureRuntimeOutcome: Equatable, Sendable {
    case matched(profileID: UUID, score: Double?)
    case noMatch
    case conflict([UUID])
    case rejected(TrackpadGestureRejection)
    case cancelled
    /// A chord click matched a gesture that has no secondary action.
    case secondaryActionUnavailable(profileID: UUID)
    case actionFailed(String)
}

struct GestureRuntimeState: Equatable, Sendable {
    var lifecycle: GestureRuntimeLifecycle = .stopped
    var inputs = GestureRuntimeInputStatuses()
    var activeSession: GestureActiveSessionSummary?
    var lastOutcome: GestureRuntimeOutcome?
    var configurationRevision: UInt64 = 0
}

/// The part of `GestureRuntimeState` that status UI shows. It changes only when
/// channels start, stop or fail, not on every gesture session.
struct GestureRuntimeChannelStatus: Equatable, Sendable {
    var lifecycle: GestureRuntimeLifecycle = .stopped
    var inputs = GestureRuntimeInputStatuses()
}

enum GestureSuppressionReason: String, Hashable, Sendable {
    case gestureEditor
    case settings
    case userRequested
}

@MainActor
final class GestureCaptureSuppression {
    private var releaseHandler: (() -> Void)?

    init(release: @escaping () -> Void) {
        releaseHandler = release
    }

    func release() {
        let handler = releaseHandler
        releaseHandler = nil
        handler?()
    }

    deinit {
        MainActor.assumeIsolated {
            release()
        }
    }
}

@MainActor
final class GestureDiagnosticSession {
    private var releaseHandler: (() -> Void)?

    init(release: @escaping () -> Void) {
        releaseHandler = release
    }

    func end() {
        let handler = releaseHandler
        releaseHandler = nil
        handler?()
    }

    deinit {
        MainActor.assumeIsolated {
            end()
        }
    }
}

protocol MultitouchFrameSource: AnyObject {
    var isRunning: Bool { get }
    var deviceState: MultitouchDeviceState? { get }

    func start(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void,
        onDeviceChange: @escaping @Sendable (MultitouchDeviceState) -> Void,
        onFailure: @escaping @Sendable (
            MultitouchSupportAdapterError
        ) -> Void
    ) throws

    func stop()
    func clearFailure()
}

extension MultitouchFrameSource {
    func clearFailure() {}
}

extension MultitouchSupportAdapter: MultitouchFrameSource {}
