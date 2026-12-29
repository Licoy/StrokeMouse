import AppKit
import CoreGraphics
import Foundation
import Observation
import OSLog

private final class MultitouchCallbackGeneration: @unchecked Sendable {
    enum StartDecision {
        case accepted(UInt64)
        case failed(GestureInputFailure)
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var failure: GestureInputFailure?

    func begin() -> StartDecision {
        lock.withLock {
            if let failure {
                return .failed(failure)
            }
            generation &+= 1
            return .accepted(generation)
        }
    }

    func invalidate() {
        lock.withLock {
            generation &+= 1
        }
    }

    func fail(
        _ expected: UInt64,
        with newFailure: GestureInputFailure
    ) -> UInt64? {
        lock.withLock {
            guard generation == expected else { return nil }
            failure = newFailure
            generation &+= 1
            return generation
        }
    }

    func isCurrent(_ expected: UInt64) -> Bool {
        lock.withLock { generation == expected }
    }

    var latchedFailure: GestureInputFailure? {
        lock.withLock { failure }
    }

    func clearFailure() {
        lock.withLock {
            failure = nil
        }
    }
}

private final class DrawCallbackGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var isEnabled = false

    func rotate(enabled: Bool) {
        lock.withLock {
            generation &+= 1
            isEnabled = enabled
        }
    }

    var token: UInt64? {
        lock.withLock { isEnabled ? generation : nil }
    }

    func isCurrent(_ token: UInt64) -> Bool {
        lock.withLock { isEnabled && generation == token }
    }
}

/// Hands the target captured while deciding whether to swallow a mouse down
/// to the down edge that follows on the same tap thread, so AX runs once.
private final class PendingMouseCapture: @unchecked Sendable {
    struct Capture {
        let snapshot: GestureTargetSnapshot
        let pendingWindow: DeferredGestureTarget?
        let heldModifiers: Set<GestureModifierKey>
    }

    private let lock = NSLock()
    private var admissionID: UInt64?
    private var capture: Capture?

    func store(_ capture: Capture, for admissionID: UInt64) {
        lock.withLock {
            self.admissionID = admissionID
            self.capture = capture
        }
    }

    func take(for admissionID: UInt64) -> Capture? {
        lock.withLock {
            defer {
                self.admissionID = nil
                capture = nil
            }
            return self.admissionID == admissionID ? capture : nil
        }
    }
}

@MainActor
@Observable
final class GestureRuntime {
    private enum SessionMode {
        case normal
        case diagnostic

        var executesActions: Bool { self == .normal }
        var showsToast: Bool { self == .normal }
    }

    private struct DrawSession {
        let admissionID: UInt64
        let source: GestureInputSource
        let revision: UInt64
        let targeted: [TargetedGesture]
        let preparedTemplates: [TemplateMatcher.PreparedPath]
        let clickQuartzLocation: CGPoint?
        let pointerReturnStart: PointerReturn.Start?
        let origin: CGPoint
        let recognitionPolicy: GestureRecognitionPolicy
        let showsHUD: Bool
        var feedback: LiveGestureMatch.Feedback
        var canShowHUD: Bool { showsHUD && mode == .normal && !combinationTriggered }
        /// False when only button mappings can answer this press: the click
        /// runs the mapping however far the pointer moved.
        let tracksPath: Bool
        var mode: SessionMode
        var path: [CGPoint]
        var isDrawing: Bool
        let dwellDelay: Duration?
        var dwellDeadline: ContinuousClock.Instant?
        /// One live match runs at a time; a tick during it re-runs on the
        /// latest path once it lands.
        var liveMatchInFlight = false
        var liveMatchStale = false
        var samplesSinceLiveEval: Int
        /// Sticky: one left click selects the secondary action at release.
        var chordClicked = false
        var combinationTriggered = false
        var combinationLeftClicked = false
        var wheelRepeatGate = MouseCombinationWheelRepeatGate()
        var dragScroll: MouseDragScrollSession?
        var dragScrollProfileID: UUID?
        var dragScrollClaimed = false
        var movementConflict = false
        var pendingMovementConflict: [UUID]?
        var dragScrollFailed = false
        var dragScrollHasPostedBegin = false
    }

    /// Trackpad taps are three to five fingers, Magic Mouse taps two to four;
    /// which of them can run is decided by the configured gestures.
    nonisolated private static let tapResolverFingerRange = 2...5

    private struct DirectSession {
        let sequenceID: UInt64
        let epoch: UInt64
        let deviceID: UInt64
        let revision: UInt64
        let profiles: [GestureProfile]
        let rules: GestureAppRules
        let snapshot: GestureTargetSnapshot
        let beganAt: TimeInterval
        var mode: SessionMode
        var classifier = TrackpadGestureClassifier()
        let device: MultitouchDeviceKind
        /// Parked fingers when the sequence began (Magic Mouse only).
        var restingContacts: [TrackpadTouchContact] = []
        var centroid = CGPoint.zero
        var terminalEventReceived = false
        /// Sticky once the trackpad is pressed during this contact sequence.
        var physicallyPressed = false
    }

    private struct PendingTapContext {
        let profiles: [GestureProfile]
        let rules: GestureAppRules
        let snapshot: GestureTargetSnapshot
        let tap: TrackpadTap
        let mode: SessionMode
        let device: MultitouchDeviceKind
        let epoch: UInt64
    }

    // Session and sample state changes up to 120 times per second. Observing it
    // directly would re-render every status view on each sample, so views
    // observe `channelStatus` and, while diagnostics run, `diagnosticRevision`.
    @ObservationIgnored
    private(set) var state = GestureRuntimeState() {
        didSet { publishObservedState() }
    }
    @ObservationIgnored
    private(set) var currentPath: [CGPoint] = [] {
        didSet { noteDiagnosticChange() }
    }
    @ObservationIgnored
    private(set) var currentTouches: [TrackpadTouchContact] = [] {
        didSet { noteDiagnosticChange() }
    }
    @ObservationIgnored
    private(set) var lastDrawDiagnostic: GestureDrawDiagnostic? {
        didSet { noteDiagnosticChange() }
    }
    @ObservationIgnored
    private(set) var lastTrackpadMetrics: TrackpadGestureMetrics? {
        didSet { noteDiagnosticChange() }
    }
    /// Vertical scale of the latest touch frame: the sensor aspect for Magic
    /// Mouse (whose y is in width units), 1 for a trackpad.
    @ObservationIgnored
    private(set) var currentTouchSurfaceAspect: CGFloat = 1
    @ObservationIgnored
    private(set) var lastTrackpadOutcome: GestureRuntimeOutcome? {
        didSet { noteDiagnosticChange() }
    }
    @ObservationIgnored private(set) var lastMatch: GestureMatchResult?
    @ObservationIgnored private(set) var lastError: String?
    @ObservationIgnored private(set) var isDrawing = false
    /// Lifecycle and input channel statuses from `state`.
    private(set) var channelStatus = GestureRuntimeChannelStatus()
    /// Bumped when diagnostic data changes while a diagnostic session is
    /// active; diagnostic views read it to observe `state`, `currentPath`,
    /// `currentTouches` and the last diagnostic results.
    private(set) var diagnosticRevision: UInt64 = 0

    private let mouseEventTap: any MouseGestureEventSource
    private let modifierEventTap: any ModifierGestureEventSource
    private let trackpadClickEventTap: any TrackpadClickEventSource
    private let permissionManager: any GesturePermissionProviding
    private let actionExecutor: ActionExecutor
    private let targetCapturer: any GestureTargetCapturing
    private let pointerLocation: () -> CGPoint
    private let pointer: GesturePointer
    private let dragScrollPoster: ScrollEventPosting
    private let dragScrollEventFactory: (MouseDragScrollSession.Frame) -> CGEvent?
    private let wheelActionTime: () -> TimeInterval
    private let multitouchSourceFactory: () -> any MultitouchFrameSource
    private let inputCoreQueue: DispatchQueue
    /// Live match evaluation scales with the candidate count, so it stays
    /// off the main thread that draws the HUD.
    private let liveMatchQueue = DispatchQueue(
        label: "com.strokemouse.app.gesture-runtime.live-match",
        qos: .userInteractive
    )
    private let sessionGate = GestureSessionGate()
    private let combinationEnvironment = MouseCombinationEnvironment()
    private let drawCallbackGeneration = DrawCallbackGeneration()
    private let touchPipeline: TouchPipeline
    private var magicMouseHandler: MagicMousePressFilter.Handler?
    private var magicMouseSenderUnavailable = false
    private var magicMouseRequested = false
    private var cancelledMagicMouseThrough: UInt64 = 0
    private var magicMouseFilters: [MagicMousePressFilter] {
        [mouseEventTap.magicMousePress, trackpadClickEventTap.magicMousePress]
    }
    private let multitouchCallbackGeneration =
        MultitouchCallbackGeneration()
    private var multitouchSource: (any MultitouchFrameSource)?
    private var configuration = GestureRuntimeConfiguration(
        revision: 0,
        isEnabled: false,
        profiles: [],
        minimumStrokeDistance: Constants.defaultMinStrokeDistance,
        pathMatchThreshold: Constants.freePathMatchThreshold,
        showsHUD: true,
        hudColorMode: .fixed,
        directTrackpadEnabled: true
    )
    private var drawSession: DrawSession?
    private var edgeWheelRepeatGate = MouseCombinationWheelRepeatGate(interval: 0.1)
    private var edgeWheelRepeatProfiles: [UUID] = []
    private var directSession: DirectSession?
    private var sampleTimer: Timer?
    private var pendingTapTimer: Timer?
    private let tapDoubleClickInterval: TimeInterval
    private var tapResolver: TrackpadTapSequenceResolver
    private var pendingTapContext: PendingTapContext?
    private var pendingClickTimer: Timer?
    private var clickResolver: TrackpadTapSequenceResolver
    private var pendingClickContext: PendingTapContext?
    private var suppressionTokens = Set<UUID>()
    private var diagnosticTokens = Set<UUID>()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var displayObserver: NSObjectProtocol?
    private var isSystemSleeping = false

    var onMatch: ((GestureMatchResult) -> Void)?

    init(
        permissionManager: any GesturePermissionProviding,
        actionExecutor: ActionExecutor,
        targetCapturer: (any GestureTargetCapturing)? = nil,
        mouseEventTap: any MouseGestureEventSource = MouseEventTap(),
        modifierEventTap: any ModifierGestureEventSource = ModifierEventTap(),
        trackpadClickEventTap: any TrackpadClickEventSource =
            TrackpadClickEventTap(),
        doubleClickInterval: TimeInterval = NSEvent.doubleClickInterval,
        pointerLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation },
        pointer: GesturePointer = .system,
        wheelActionTime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        dragScrollPoster: ScrollEventPosting = CGScrollEventPoster(),
        dragScrollEventFactory: @escaping (MouseDragScrollSession.Frame) -> CGEvent? = {
            CGScrollEventPoster.makeEvent(deltaY: $0.y, deltaX: $0.x, flags: [], phase: $0.phase)
        },
        multitouchSourceFactory: @escaping () -> any MultitouchFrameSource
    ) {
        let resolvedTargetCapturer =
            targetCapturer ?? MacGestureTargetCapturer()
        let inputCoreQueue = DispatchQueue(
            label: "com.strokemouse.app.gesture-runtime.input-core"
        )
        self.permissionManager = permissionManager
        self.actionExecutor = actionExecutor
        self.targetCapturer = resolvedTargetCapturer
        self.dragScrollPoster = dragScrollPoster
        self.dragScrollEventFactory = dragScrollEventFactory
        self.pointerLocation = pointerLocation
        self.pointer = pointer
        self.wheelActionTime = wheelActionTime
        self.mouseEventTap = mouseEventTap
        self.modifierEventTap = modifierEventTap
        self.trackpadClickEventTap = trackpadClickEventTap
        self.multitouchSourceFactory = multitouchSourceFactory
        self.inputCoreQueue = inputCoreQueue
        touchPipeline = TouchPipeline(
            gate: sessionGate,
            target: resolvedTargetCapturer,
            filters: [mouseEventTap.magicMousePress, trackpadClickEventTap.magicMousePress]
        )
        let doubleClickInterval = max(0, doubleClickInterval)
        tapDoubleClickInterval = doubleClickInterval
        tapResolver = TrackpadTapSequenceResolver(
            doubleClickInterval: doubleClickInterval,
            fingerRange: Self.tapResolverFingerRange
        )
        clickResolver = TrackpadTapSequenceResolver(
            doubleClickInterval: doubleClickInterval,
            fingerRange: Self.tapResolverFingerRange
        )
        let pipeline = touchPipeline
        let drawCallbacks = drawCallbackGeneration
        let pendingMouseCapture = PendingMouseCapture()
        let combinationEnvironment = self.combinationEnvironment
        let wheelCaptureQueue = DispatchQueue(label: "com.strokemouse.app.gesture-runtime.wheel-target")
        // The target is resolved before the down edge is swallowed: when the
        // target application has no candidate for this button, the physical
        // down/up pair reaches it untouched (native drag / hold semantics).
        mouseEventTap.shouldCapture = {
            [weak sessionGate] button, location, flags in
            guard let callbackToken = drawCallbacks.token else {
                return .passThrough
            }
            return inputCoreQueue.sync {
                guard drawCallbacks.isCurrent(callbackToken),
                      let sessionGate,
                      let admission = sessionGate.claim(.mouse(button))
                else {
                    return .passThrough
                }
                let displays = combinationEnvironment.displays
                // Location is pure: a press that only edge combinations elsewhere
                // could use passes through before any Accessibility lookup.
                guard admission.context.isDiagnostic
                    || admission.context.configuration.profiles.contains(where: {
                        $0.isEnabled
                            && GestureInputMatcher.matches(source: .mouse(button), input: $0.input)
                            && Self.reachesPress($0.input, at: location, displays: displays)
                    })
                else {
                    sessionGate.release(admission)
                    return .passThrough
                }
                let heldModifiers = ModifierEventTap.supportedKeys(in: flags)
                let reservation = Self.reservationSnapshot(
                    for: admission,
                    at: location,
                    using: resolvedTargetCapturer
                )
                let targeted = Self.targetedCandidates(
                    for: admission,
                    snapshot: reservation.snapshot,
                    heldModifiers: heldModifiers
                ).filter { Self.reachesPress($0.profile.input, at: location, displays: displays) }
                guard admission.context.isDiagnostic || !targeted.isEmpty else {
                    sessionGate.release(admission)
                    return .passThrough
                }
                pipeline.cancelMagicMouse()
                combinationEnvironment.held = button == .right ? targeted : []
                pendingMouseCapture.store(
                    .init(
                        snapshot: reservation.snapshot,
                        pendingWindow: reservation.defersWindow
                            ? Self.deferWindowCapture(
                                for: admission,
                                at: location,
                                using: resolvedTargetCapturer
                            )
                            : nil,
                        heldModifiers: heldModifiers
                    ),
                    for: admission.id
                )
                // Left clicks stay with the app unless a reachable gesture
                // can turn them into its secondary action.
                let allowsDrawSecondary: Bool
                if case .drawn = MouseDragScrollSelection.select(targeted) { allowsDrawSecondary = true }
                else { allowsDrawSecondary = false }
                return .capture(
                    acceptsChordClick: targeted.contains { item in
                        if allowsDrawSecondary && item.profile.acceptsChordClick { return true }
                        if case .mouseCombination(let combo) = item.profile.input {
                            return combo.needsHeldRight && combo.action == .leftClick
                        }
                        return false
                    }
                )
            }
        }
        mouseEventTap.shouldCaptureScroll = { [weak sessionGate] direction, location in
            guard let callbackToken = drawCallbacks.token,
                  drawCallbacks.isCurrent(callbackToken), let sessionGate else { return false }
            // Only locked value-state here; target capture runs on a separate queue.
            if sessionGate.activeSource == .mouse(.right) {
                guard !combinationEnvironment.dragOwnsMovement else { return false }
                return combinationEnvironment.held.contains { item in
                    guard case .mouseCombination(let combo) = item.profile.input else { return false }
                    return combo.needsHeldRight && combo.action.wheelDirection == direction
                }
            }
            // An edge tick is instantaneous: it never holds the session gate.
            // App scope is unknown until the target resolves, so any enabled
            // edge wheel here reserves the tick and an unmatched one is replayed.
            guard let admission = sessionGate.transientAdmission(.mouse(.right)) else { return false }
            return admission.context.configuration.profiles.contains { profile in
                guard profile.isEnabled, case .mouseCombination(let combo) = profile.input else { return false }
                return !combo.needsHeldRight && combo.action.wheelDirection == direction
                    && combo.accepts(location: location, displays: combinationEnvironment.displays)
            }
        }
        mouseEventTap.onEvent = {
            [weak self, weak sessionGate, weak mouseEventTap]
            event, sourceGeneration in
            guard let mouseEventTap else { return }
            if case .scroll(let direction, let location, let original) = event {
                // The tap already swallowed this tick. Every path below runs a
                // combination or replays the tick, so wheel input is never lost.
                guard mouseEventTap.isCurrentEventGeneration(sourceGeneration),
                      drawCallbacks.token != nil
                else {
                    // Post off the tap thread, in order with the other replays on main.
                    DispatchQueue.main.async { mouseEventTap.replayScroll(original) }
                    return
                }
                guard let wheelAdmission = sessionGate?.transientAdmission(.mouse(.right)) else {
                    // A held right button owns the session; its candidates are matched on main.
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.handleMouseEvent(
                                event, admission: nil, snapshot: nil, pendingWindow: nil, heldModifiers: []
                            )
                        }
                    }
                    return
                }
                wheelCaptureQueue.async { [weak self] in
                    let snapshot = Self.captureTargetSnapshot(
                        for: wheelAdmission, at: location, using: resolvedTargetCapturer
                    )
                    DispatchQueue.main.async { [weak self] in
                        self?.handleStandaloneWheel(
                            direction, location: location, original: original,
                            admission: wheelAdmission, snapshot: snapshot
                        )
                    }
                }
                return
            }
            guard mouseEventTap.isCurrentEventGeneration(sourceGeneration)
            else {
                return
            }
            guard let callbackToken = drawCallbacks.token else { return }
            inputCoreQueue.sync {
                guard drawCallbacks.isCurrent(callbackToken),
                      mouseEventTap.isCurrentEventGeneration(sourceGeneration)
                else {
                    return
                }
                let admission: GestureInputAdmission?
                let capture: PendingMouseCapture.Capture?
                switch event {
                case .buttonDown(let button, let location):
                    admission = sessionGate?.admission(
                        for: .mouse(button)
                    )
                    capture = admission.map {
                        if let reserved = pendingMouseCapture.take(for: $0.id) { return reserved }
                        let reservation = Self.reservationSnapshot(
                            for: $0,
                            at: location,
                            using: resolvedTargetCapturer
                        )
                        return .init(
                            snapshot: reservation.snapshot,
                            pendingWindow: reservation.defersWindow
                                ? Self.deferWindowCapture(
                                    for: $0,
                                    at: location,
                                    using: resolvedTargetCapturer
                                )
                                : nil,
                            heldModifiers: []
                        )
                    }
                case .buttonUp(let button, _):
                    combinationEnvironment.held = []
                    if let completed = sessionGate?.admission(
                        for: .mouse(button)
                    ) {
                        sessionGate?.release(completed)
                    }
                    admission = nil
                    capture = nil
                case .scroll, .chordClick:
                    admission = nil
                    capture = nil
                case .interrupted(let button, _):
                    combinationEnvironment.held = []
                    _ = sessionGate?.interrupt(.mouse(button))
                    admission = nil
                    capture = nil
                case .drained(let button):
                    _ = sessionGate?.completeDrain(.mouse(button))
                    admission = nil
                    capture = nil
                }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.handleMouseEvent(
                            event,
                            admission: admission,
                            snapshot: capture?.snapshot,
                            pendingWindow: capture?.pendingWindow,
                            heldModifiers: capture?.heldModifiers ?? []
                        )
                    }
                }
            }
        }
        modifierEventTap.onEvent = {
            [weak self, weak sessionGate, weak modifierEventTap]
            event, quartzLocation, sourceGeneration in
            guard let modifierEventTap else { return }
            guard modifierEventTap.isCurrentEventGeneration(sourceGeneration)
            else {
                return
            }
            guard let callbackToken = drawCallbacks.token else { return }
            inputCoreQueue.sync {
                guard drawCallbacks.isCurrent(callbackToken),
                      modifierEventTap.isCurrentEventGeneration(
                          sourceGeneration
                      )
                else {
                    return
                }
                let admission: GestureInputAdmission?
                let snapshot: GestureTargetSnapshot?
                var pendingWindow: DeferredGestureTarget?
                switch event {
                case .began(let key):
                    let claimed = sessionGate?.claim(.modifier(key))
                    // The window copy runs off this queue: the mouse tap waits
                    // on the input core to decide its next press.
                    let reservation = claimed.map {
                        Self.reservationSnapshot(
                            for: $0,
                            at: quartzLocation,
                            using: resolvedTargetCapturer
                        )
                    }
                    if let claimed, let reservation,
                       !Self.hasCandidates(claimed, snapshot: reservation.snapshot)
                    {
                        // Listen-only: nothing to release to the app, just
                        // skip the session (no HUD) and free the gate.
                        sessionGate?.release(claimed)
                        admission = nil
                        snapshot = nil
                    } else {
                        if claimed != nil { pipeline.cancelMagicMouse() }
                        admission = claimed
                        snapshot = reservation?.snapshot
                        if let claimed, reservation?.defersWindow == true {
                            pendingWindow = Self.deferWindowCapture(
                                for: claimed,
                                at: quartzLocation,
                                using: resolvedTargetCapturer
                            )
                        }
                    }
                case .ended(let key), .drained(let key):
                    sessionGate?.releaseModifier(key)
                    admission = nil
                    snapshot = nil
                case .cancelled(let key):
                    sessionGate?.drainModifier(key)
                    admission = nil
                    snapshot = nil
                case .interrupted(let key):
                    _ = sessionGate?.interrupt(.modifier(key))
                    admission = nil
                    snapshot = nil
                }
                if case .began = event, admission == nil { return }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.handleModifierEvent(
                            event,
                            quartzLocation: quartzLocation,
                            admission: admission,
                            snapshot: snapshot,
                            pendingWindow: pendingWindow
                        )
                    }
                }
            }
        }
        let pressArbiter = touchPipeline.pressArbiter
        let respond: @Sendable (TrackpadPressResolution) -> TrackpadClickEventTap.PressDecision = {
            [weak self] resolution in
            guard case .click(let press) = resolution else { return .passThrough }
            // Queue behind the arming frame. Never reenter either filter.
            inputCoreQueue.async { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.handleTrackpadPress(press)
                }
            }
            return .swallow
        }
        trackpadClickEventTap.onPress = { canSwallow in
            respond(pressArbiter.press(canSwallow: canSwallow))
        }
        magicMouseHandler = { [weak sessionGate] sender, canSwallow in
            respond(pressArbiter.pressMagicMouse(
                senderID: sender, canSwallow: canSwallow && sessionGate?.activeSource == nil
            ))
        }
        for filter in magicMouseFilters {
            filter.onRelease = { [weak self] in
                DispatchQueue.main.async { [weak self] in self?.reconcileChannels() }
            }
        }
        publishAdmissionContext()
        installWorkspaceObservers()
    }

    deinit {
        MainActor.assumeIsolated {
            finishDragScroll(cancelled: true)
            sampleTimer?.invalidate()
            pendingTapTimer?.invalidate()
            pendingClickTimer?.invalidate()
            mouseEventTap.onEvent = nil
            mouseEventTap.shouldCapture = nil
            mouseEventTap.shouldCaptureScroll = nil
            modifierEventTap.onEvent = nil
            trackpadClickEventTap.onPress = nil
            for filter in magicMouseFilters {
                filter.onPress = nil
                filter.onRelease = nil
            }
            mouseEventTap.stop()
            modifierEventTap.stop()
            trackpadClickEventTap.stop()
            multitouchCallbackGeneration.invalidate()
            multitouchSource?.stop()
            if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
            let center = NSWorkspace.shared.notificationCenter
            for observer in workspaceObservers {
                center.removeObserver(observer)
            }
        }
    }

    var isEnabled: Bool { configuration.isEnabled }

    var isListening: Bool {
        channelStatus.inputs.mouse == .listening
            || channelStatus.inputs.modifier == .listening
            || channelStatus.inputs.multitouch.receivesInput
    }

    var matchThreshold: Double { configuration.pathMatchThreshold }

    var statusMessageKey: String {
        switch channelStatus.lifecycle {
        case .stopped: return configuration.isEnabled ? "engine.idle" : "engine.paused"
        case .awaitingAccessibility: return "engine.needPermission"
        case .listening: return "engine.listening"
        case .suppressed: return "engine.suppressed"
        case .degraded: return "engine.degraded"
        }
    }

    @discardableResult
    func apply(
        _ newConfiguration: GestureRuntimeConfiguration
    ) throws -> GestureRuntimeState {
        try Self.validate(newConfiguration)
        let candidate = normalized(newConfiguration)
        if configuration.isEnabled, !candidate.isEnabled {
            cancelDragScrollUntilRelease()
        }
        sessionGate.updateContext(admissionContext(for: candidate))
        configuration = candidate
        state.configurationRevision = configuration.revision
        if !candidate.isEnabled, let session = drawSession,
           case .modifier = session.source, session.mode == .normal {
            finishDraw(source: session.source, quartzLocation: .zero, completion: .cancelled)
            return state
        }
        // Do not write DrawingStyle.showHUD from configuration: apply() is also
        // used by tests / temporary runtime configs with showsHUD: false, and
        // the setter persists to UserDefaults — that would silently turn off the
        // user's "Show Gesture Trail" preference.
        reconcileChannels()
        return state
    }

    func suppress(
        reason: GestureSuppressionReason
    ) -> GestureCaptureSuppression {
        _ = reason
        let token = UUID()
        if suppressionTokens.isEmpty {
            resetPendingTapSequence()
            resetPendingClickSequence()
            downgradeActiveSessionToDiagnostics()
        }
        sessionGate.updateContext(admissionContext(
            for: configuration,
            isSuppressed: true
        ))
        suppressionTokens.insert(token)
        reconcileChannels()
        return GestureCaptureSuppression { [weak self] in
            self?.suppressionTokens.remove(token)
            self?.publishAdmissionContext()
            self?.reconcileChannels()
        }
    }

    private func publishObservedState() {
        let status = GestureRuntimeChannelStatus(
            lifecycle: state.lifecycle,
            inputs: state.inputs
        )
        if status != channelStatus {
            channelStatus = status
        }
        noteDiagnosticChange()
    }

    private func noteDiagnosticChange() {
        guard !diagnosticTokens.isEmpty else { return }
        diagnosticRevision &+= 1
    }

    func beginDiagnostics() -> GestureDiagnosticSession {
        let token = UUID()
        if diagnosticTokens.isEmpty {
            resetPendingTapSequence()
            resetPendingClickSequence()
            downgradeActiveSessionToDiagnostics()
        }
        sessionGate.updateContext(admissionContext(
            for: configuration,
            isDiagnostic: true
        ))
        diagnosticTokens.insert(token)
        currentTouches = []
        lastDrawDiagnostic = nil
        lastTrackpadMetrics = nil
        lastTrackpadOutcome = nil
        state.lastOutcome = nil
        reconcileChannels()
        return GestureDiagnosticSession { [weak self] in
            self?.diagnosticTokens.remove(token)
            self?.publishAdmissionContext()
            self?.reconcileChannels()
        }
    }

    func retryFailedInputs() {
        multitouchSource?.clearFailure()
        multitouchCallbackGeneration.clearFailure()
        if sessionGate.activeSource == nil, !magicMouseFilters.contains(where: \.hasPendingRelease) {
            stopChannels()
        }
        reconcileChannels()
    }

    func accessibilityTrustDidChange(_ isTrusted: Bool) {
        guard !isTrusted else {
            sessionGate.enableDrawInputs()
            reconcileChannels()
            return
        }
        // Close admission before stopping either tap. Their threads can still
        // have an edge in flight while stop waits for the run loop to drain.
        drawCallbackGeneration.rotate(enabled: false)
        sessionGate.disableAndInvalidateDrawInputs()
        finishDragScroll(cancelled: true)
        combinationEnvironment.reset()
        stopSampling()
        drawSession = nil
        currentPath = []
        isDrawing = false
        if let source = state.activeSession?.source,
           !source.isTouchDevice
        {
            state.activeSession = nil
        }
        GestureHUDController.shared.hide()
        cancelMagicMouseInput()
        mouseEventTap.stop()
        modifierEventTap.stop()
        trackpadClickEventTap.stop()
        let demand = inputDemand
        let shouldRequest = (configuration.isEnabled
            || !diagnosticTokens.isEmpty)
            && suppressionTokens.isEmpty
        state.inputs.mouse = demand.mouseButtons.isEmpty && !demand.needsMagicMouse
            ? .notRequested
            : shouldRequest
                ? .failed(.accessibilityRequired)
                : .stopped
        state.inputs.modifier = demand.modifierKeys.isEmpty
            ? .notRequested
            : shouldRequest
                ? .failed(.accessibilityRequired)
                : .stopped
        state.inputs.trackpadClick = !demand.needsTrackpadClicks
            ? .notRequested
            : shouldRequest
                ? .failed(.accessibilityRequired)
                : .stopped
        updateLifecycle()
    }

    func evaluateForTesting(
        path: [CGPoint],
        button: MouseTriggerButton
    ) -> GestureRecognitionEvaluation {
        GestureRecognitionEvaluator.evaluate(
            path: path,
            profiles: configuration.profiles,
            button: button,
            policy: recognitionPolicy
        )
    }

    nonisolated static func shouldAcceptMatch(
        bestScore: Double,
        secondBestScore: Double?
    ) -> Bool {
        GestureRecognitionEvaluator.shouldAccept(
            bestScore: bestScore,
            secondBestScore: secondBestScore
        )
    }

    // MARK: - Configuration and lifecycle

    private static func validate(
        _ configuration: GestureRuntimeConfiguration
    ) throws {
        if let delay = configuration.trackpadDrawDwellMs, !Constants.trackpadDrawDwellRange.contains(delay) {
            throw GestureRuntimeConfigurationError.invalidTrackpadDrawDwellMs(delay)
        }
        var ids = Set<UUID>()
        for profile in configuration.profiles {
            guard ids.insert(profile.id).inserted else {
                throw GestureRuntimeConfigurationError.duplicateProfileID(profile.id)
            }
            if case .mouseCombination(let combo) = profile.input,
               combo.action == .rightGesture, !combo.isValid {
                throw GestureRuntimeConfigurationError.invalidDrawnPath(profile.id)
            }
            guard let drawn = profile.input.recognitionDrawing else { continue }
            guard drawn.allPaths.count <= DrawnGesture.maximumSampleCount,
                  drawn.allPaths.allSatisfy({ path in
                      path.count >= 2
                          && path.allSatisfy { $0.x.isFinite && $0.y.isFinite }
                          && zip(path, path.dropFirst()).contains { lhs, rhs in
                              lhs.x != rhs.x || lhs.y != rhs.y
                          }
                  })
            else {
                throw GestureRuntimeConfigurationError.invalidDrawnPath(profile.id)
            }
        }
    }

    private func normalized(
        _ configuration: GestureRuntimeConfiguration
    ) -> GestureRuntimeConfiguration {
        var result = configuration
        result.minimumStrokeDistance = max(0, configuration.minimumStrokeDistance)
        result.pathMatchThreshold =
            GestureRecognitionPolicy.normalizedMatchThreshold(
                configuration.pathMatchThreshold
            )
        return result
    }

    private func admissionContext(
        for configuration: GestureRuntimeConfiguration,
        isDiagnostic: Bool? = nil,
        isSuppressed: Bool? = nil
    ) -> GestureInputAdmissionContext {
        GestureInputAdmissionContext(
            configuration: configuration,
            isDiagnostic: isDiagnostic ?? !diagnosticTokens.isEmpty,
            isSuppressed: isSuppressed ?? !suppressionTokens.isEmpty
        )
    }

    private func publishAdmissionContext() {
        sessionGate.updateContext(admissionContext(for: configuration))
    }

    private func setMagicMouseHandlers(enabled: Bool) {
        for filter in magicMouseFilters {
            filter.onPress = enabled ? magicMouseHandler : nil
        }
    }

    /// Do not revoke trackpad admission when the mouse loses permission or
    /// its last binding. Invalidate mouse frames already queued for the UI.
    private func cancelMagicMouseInput() {
        setMagicMouseHandlers(enabled: false)
        let pipeline = touchPipeline
        cancelledMagicMouseThrough = inputCoreQueue.sync {
            pipeline.cancelMagicMouse()
            return pipeline.lastMagicMouseSequence
        }
        if directSession?.device == .magicMouse {
            directSession = nil
            currentTouches = []
            if state.activeSession?.source == .magicMouse { state.activeSession = nil }
        }
        if pendingTapContext?.device == .magicMouse { resetPendingTapSequence() }
        if pendingClickContext?.device == .magicMouse { resetPendingClickSequence() }
    }

    private func reconcileChannels() {
        let demand = inputDemand
        let enabled = (configuration.isEnabled || !diagnosticTokens.isEmpty)
            && suppressionTokens.isEmpty
        if magicMouseRequested && (!enabled || !demand.needsMagicMouse) {
            cancelMagicMouseInput()
            magicMouseRequested = false
            magicMouseSenderUnavailable = false
        }
        // Reinstalling a tap drops a paired up. Explicit shutdown, sleep and
        // permission revocation must never wait for a disconnected sender.
        if enabled, configuration.directTrackpadEnabled,
           magicMouseFilters.contains(where: \.hasPendingRelease) { return }
        guard sessionGate.activeSource == nil else { return }

        mouseEventTap.watchedButtons = demand.mouseButtons
        mouseEventTap.interceptsChordClicks = demand.needsChordClicks
        refreshCombinationDisplays()
        mouseEventTap.interceptsScroll = configuration.profiles.contains {
            guard $0.isEnabled, case .mouseCombination(let combo) = $0.input else { return false }
            return combo.isValid && combo.action.wheelDirection != nil
        }
        modifierEventTap.watchedKeys = demand.modifierKeys
        trackpadClickEventTap.interceptsPresses =
            demand.interceptsTrackpadClicks

        guard configuration.isEnabled || !diagnosticTokens.isEmpty else {
            stopChannels()
            state.inputs = GestureRuntimeInputStatuses(
                mouse: demand.mouseButtons.isEmpty ? .notRequested : .stopped,
                modifier: demand.modifierKeys.isEmpty ? .notRequested : .stopped,
                multitouch: demand.needsMultitouch ? .stopped : .notRequested,
                trackpadClick: demand.needsTrackpadClicks
                    ? .stopped
                    : .notRequested
            )
            state.lifecycle = .stopped
            return
        }
        guard suppressionTokens.isEmpty else {
            stopChannels()
            state.inputs = GestureRuntimeInputStatuses(
                mouse: demand.mouseButtons.isEmpty ? .notRequested : .stopped,
                modifier: demand.modifierKeys.isEmpty ? .notRequested : .stopped,
                multitouch: demand.needsMultitouch ? .stopped : .notRequested,
                trackpadClick: demand.needsTrackpadClicks
                    ? .stopped
                    : .notRequested
            )
            state.lifecycle = .suppressed
            return
        }

        permissionManager.refresh()
        drawCallbackGeneration.rotate(
            enabled: permissionManager.isAccessibilityTrusted
                && (!demand.mouseButtons.isEmpty
                    || !demand.modifierKeys.isEmpty)
        )
        if permissionManager.isAccessibilityTrusted {
            sessionGate.enableDrawInputs()
        } else {
            sessionGate.disableAndInvalidateDrawInputs()
        }
        state.inputs.modifier = startModifierIfNeeded(demand.modifierKeys)
        state.inputs.multitouch = isSystemSleeping
            ? (demand.needsMultitouch ? .stopped : .notRequested)
            : startMultitouchIfNeeded(demand.needsMultitouch)
        magicMouseRequested = demand.needsMagicMouse
        let magic = demand.needsMagicMouse && state.inputs.multitouch.receivesInput
        let observePresses = magic && permissionManager.isAccessibilityTrusted
        let canIdentify = observePresses && mouseEventTap.canIdentifyMagicMouseSender
        if observePresses, !canIdentify {
            magicMouseSenderUnavailable = true
            state.inputs.multitouch = .degraded(.magicMouseSender)
        }
        setMagicMouseHandlers(enabled: canIdentify)
        state.inputs.mouse = startMouseIfNeeded(!demand.mouseButtons.isEmpty || magic)
        state.inputs.trackpadClick = startTrackpadClickIfNeeded(
            demand.needsTrackpadClicks
        )
        updateLifecycle()
    }

    private var inputDemand: (
        mouseButtons: Set<MouseTriggerButton>,
        needsChordClicks: Bool,
        modifierKeys: Set<GestureModifierKey>,
        needsMultitouch: Bool,
        needsMagicMouse: Bool,
        needsTrackpadClicks: Bool,
        interceptsTrackpadClicks: Bool
    ) {
        var buttons = Set<MouseTriggerButton>()
        var chordClicks = false
        var modifiers = Set<GestureModifierKey>()
        var direct = false
        var magicMouse = false
        var directTaps = false
        var directClicks = false
        for profile in configuration.profiles where profile.isEnabled {
            chordClicks = chordClicks || profile.acceptsChordClick
            switch profile.input {
            case .drawn(let drawn):
                switch drawn.activation {
                case .mouse(let trigger):
                    buttons.insert(trigger.button)
                    if let key = drawn.trackpadModifierKey {
                        modifiers.insert(key)
                    }
                case .modifier(let key): modifiers.insert(key)
                }
            case .magicMouse(let gesture):
                magicMouse = true
                if case .click = gesture { directClicks = true }
            case .trackpad(let gesture):
                direct = true
                switch gesture {
                case .tap: directTaps = true
                case .click: directClicks = true
                case .swipe, .pinch, .rotate: break
                }
            case .mouseCombination(let combo):
                if combo.isValid {
                    buttons.insert(.right)
                    chordClicks = chordClicks || (combo.needsHeldRight && combo.action == .leftClick)
                }
            case .mouseButton(let gesture):
                if MouseButtonGesture.supportedButtons.contains(gesture.button) {
                    buttons.insert(gesture.button)
                }
            }
        }
        let isDiagnosing = !diagnosticTokens.isEmpty
        if isDiagnosing {
            modifiers.formUnion(GestureModifierKey.allCases)
        }
        let needsMultitouch = (direct || magicMouse || isDiagnosing)
            && configuration.directTrackpadEnabled
        // Taps alone only need presses observed, so a pressed sequence is not
        // mistaken for a tap; swallowing requires a reachable click gesture.
        return (
            buttons,
            chordClicks,
            modifiers,
            needsMultitouch,
            needsMultitouch && (magicMouse || isDiagnosing),
            needsMultitouch && (magicMouse || directTaps || directClicks || isDiagnosing),
            directClicks || isDiagnosing
        )
    }

    private func startMouseIfNeeded(
        _ needed: Bool
    ) -> GestureInputChannelStatus {
        guard needed else {
            mouseEventTap.stop()
            return .notRequested
        }
        guard permissionManager.isAccessibilityTrusted else {
            mouseEventTap.stop()
            return .failed(.accessibilityRequired)
        }
        return mouseEventTap.start()
            ? .listening
            : .failed(.mouseEventTapCreationFailed)
    }

    private func startModifierIfNeeded(
        _ keys: Set<GestureModifierKey>
    ) -> GestureInputChannelStatus {
        guard !keys.isEmpty else {
            modifierEventTap.stop()
            return .notRequested
        }
        guard permissionManager.isAccessibilityTrusted else {
            modifierEventTap.stop()
            return .failed(.accessibilityRequired)
        }
        switch modifierEventTap.start() {
        case .success:
            return .listening
        case .failure(.accessibilityPermissionRequired):
            return .failed(.accessibilityRequired)
        case .failure(.creationFailed):
            return .failed(.modifierEventTapCreationFailed)
        }
    }

    /// Presses only mean something while touch frames are flowing.
    private func startTrackpadClickIfNeeded(
        _ isNeeded: Bool
    ) -> GestureInputChannelStatus {
        guard isNeeded else {
            trackpadClickEventTap.stop()
            return .notRequested
        }
        guard state.inputs.multitouch.receivesInput else {
            trackpadClickEventTap.stop()
            return .stopped
        }
        guard permissionManager.isAccessibilityTrusted else {
            trackpadClickEventTap.stop()
            return .failed(.accessibilityRequired)
        }
        return trackpadClickEventTap.start()
            ? .listening
            : .failed(.trackpadClickTapCreationFailed)
    }

    private struct TouchDelivery: Sendable {
        let frame: TrackpadTouchFrame
        let admission: GestureInputAdmission
        let sequenceID: UInt64
        let snapshot: GestureTargetSnapshot?
        let pressed: Bool
    }

    /// Accessed on the input core. Press handling on tap threads only uses
    /// the arbiter's lock and never waits for target capture or the main actor.
    private final class TouchPipeline: @unchecked Sendable {
        let gate: GestureSessionGate
        let pressArbiter = TrackpadPressArbiter()
        private let admission = MultitouchSessionAdmission()
        private let conditioner = MultitouchFrameConditioner()
        private let target: any GestureTargetCapturing
        private let filters: [MagicMousePressFilter]
        private var receiving = false
        // Only the active owner's first frame is needed to drop its suffix
        // when another source starts a drawing. No trajectory is collected.
        private var activeMagicMouse: TrackpadTouchFrame?
        private(set) var lastMagicMouseSequence: UInt64 = 0

        func cancelMagicMouse() {
            if let activeMagicMouse { discard(activeMagicMouse) }
        }

        init(gate: GestureSessionGate, target: any GestureTargetCapturing, filters: [MagicMousePressFilter]) {
            self.gate = gate
            self.target = target
            self.filters = filters
        }

        func reset(for state: MultitouchDeviceState?) {
            activeMagicMouse = nil
            receiving = state != nil && state != .waitingForDevices
            gate.invalidateTouchInputs()
            admission.reset()
            pressArbiter.reset()
            conditioner.reset()
            for filter in filters {
                if state == nil { filter.reset() } else { filter.devicesChanged() }
            }
        }

        func receive(_ raw: TrackpadTouchFrame, deliver: (TouchDelivery) -> Void) {
            guard receiving else { return }
            let enabled = gate.acceptsFrames(from: raw.device)
            let frames = conditioner.process(raw, isEnabled: enabled)
            if raw.device == .magicMouse, raw.deviceID == activeMagicMouse?.deviceID,
               !raw.contacts.contains(where: \.phase.isActive) { activeMagicMouse = nil }
            for frame in frames {
                let sequence = admission.process(frame, gate: gate)
                guard let input = sequence.admission else {
                    // A segment boundary can also contain an empty frame.
                    if sequence.isBeginning {
                        discard(raw)
                        return
                    }
                    continue
                }
                let pressed = pressArbiter.record(frame, sequenceID: sequence.sequenceID)
                var snapshot: GestureTargetSnapshot?
                if sequence.isBeginning {
                    let location = CGEvent(source: nil)?.location ?? .zero
                    let reservation = GestureRuntime.reservationSnapshot(
                        for: input, at: location, using: target
                    )
                    guard GestureRuntime.hasCandidates(input, snapshot: reservation.snapshot) else {
                        gate.release(input)
                        discard(raw)
                        return
                    }
                    if raw.device == .magicMouse {
                        activeMagicMouse = raw
                        lastMagicMouseSequence = sequence.sequenceID
                    }
                    pressArbiter.arm(
                        sequenceID: sequence.sequenceID,
                        fingerCounts: GestureRuntime.clickFingerCounts(for: input, snapshot: reservation.snapshot)
                    )
                    snapshot = reservation.snapshot
                    if reservation.defersWindow {
                        snapshot?.pendingWindow = GestureRuntime.deferWindowCapture(
                            for: input, at: location, using: target
                        )
                    }
                }
                deliver(TouchDelivery(
                    frame: frame, admission: input, sequenceID: sequence.sequenceID,
                    snapshot: snapshot, pressed: pressed
                ))
            }
        }

        private func discard(_ raw: TrackpadTouchFrame) {
            activeMagicMouse = nil
            conditioner.discardSequence(from: raw)
            admission.reset()
            pressArbiter.reset()
        }
    }

    private func startMultitouchIfNeeded(
        _ isNeeded: Bool
    ) -> GestureInputChannelStatus {
        guard isNeeded else {
            stopMultitouchInput()
            return .notRequested
        }
        if let failure = multitouchCallbackGeneration.latchedFailure {
            return .failed(failure)
        }
        let source = multitouchSource ?? multitouchSourceFactory()
        multitouchSource = source
        if source.isRunning { return deviceStatus(source.deviceState) }
        let pipeline = touchPipeline
        let gate = sessionGate
        let inputCoreQueue = inputCoreQueue
        let callbackGeneration = multitouchCallbackGeneration
        let callbackToken: UInt64
        switch callbackGeneration.begin() {
        case .accepted(let token):
            callbackToken = token
        case .failed(let failure):
            return .failed(failure)
        }
        do {
            try source.start(
                onFrame: { [weak self] frame in
                    inputCoreQueue.sync {
                        guard callbackGeneration.isCurrent(callbackToken) else { return }
                        pipeline.receive(frame) { delivery in
                            DispatchQueue.main.async { [weak self] in
                                guard callbackGeneration.isCurrent(callbackToken),
                                      gate.isValid(delivery.admission) else { return }
                                self?.handleTouchFrame(delivery)
                            }
                        }
                    }
                },
                onDeviceChange: { [weak self] devices in
                    inputCoreQueue.sync {
                        guard callbackGeneration.isCurrent(callbackToken) else { return }
                        pipeline.reset(for: devices)
                        let epoch = gate.touchEpoch
                        DispatchQueue.main.async { [weak self] in
                            guard callbackGeneration.isCurrent(callbackToken),
                                  gate.touchEpoch == epoch else { return }
                            self?.handleDeviceChange(devices)
                        }
                    }
                },
                onFailure: { [weak self] error in
                    inputCoreQueue.sync {
                        let mappedFailure = Self.mapMultitouchError(error)
                        guard let failureGeneration =
                            callbackGeneration.fail(
                                callbackToken,
                                with: mappedFailure
                            )
                        else {
                            return
                        }
                        pipeline.reset(for: nil)
                        DispatchQueue.main.async { [weak self] in
                            MainActor.assumeIsolated {
                                guard callbackGeneration.isCurrent(
                                    failureGeneration
                                ) else {
                                    return
                                }
                                self?.handleMultitouchFailure(error)
                            }
                        }
                    }
                }
            )
            return deviceStatus(source.deviceState)
        } catch {
            let failure = Self.mapMultitouchError(error)
            _ = callbackGeneration.fail(callbackToken, with: failure)
            return .failed(failure)
        }
    }

    nonisolated private static func mapMultitouchError(
        _ error: Error
    ) -> GestureInputFailure {
        guard let error = error as? MultitouchSupportAdapterError else {
            return .multitouchStartFailed(String(describing: error))
        }
        switch error {
        case .frameworkUnavailable:
            return .multitouchFrameworkUnavailable
        case .missingSymbol(let symbol):
            return .multitouchSymbolMissing(symbol)
        case .deviceUnavailable:
            return .multitouchDeviceUnavailable
        case .invalidDimensions:
            return .multitouchInvalidDimensions
        case .invalidFrame:
            return .multitouchInvalidFrame
        case .startFailed, .resourceUnavailable:
            return .multitouchStartFailed(error.description)
        }
    }

    private func deviceStatus(_ devices: MultitouchDeviceState?) -> GestureInputChannelStatus {
        switch devices {
        case .listening:
            return magicMouseSenderUnavailable ? .degraded(.magicMouseSender) : .listening
        case .degraded: return .degraded(.multitouchPartial)
        case .waitingForDevices, nil: return .waitingForDevices
        }
    }

    private func handleDeviceChange(_ devices: MultitouchDeviceState) {
        clearTouchSessions()
        state.inputs.multitouch = deviceStatus(devices)
        if !state.inputs.multitouch.receivesInput {
            setMagicMouseHandlers(enabled: false)
            trackpadClickEventTap.stop()
            if inputDemand.needsTrackpadClicks { state.inputs.trackpadClick = .stopped }
        }
        updateLifecycle()
        reconcileChannels()
    }

    private func handleMultitouchFailure(_ error: MultitouchSupportAdapterError) {
        stopMultitouchInput()
        state.inputs.multitouch = .failed(Self.mapMultitouchError(error))
        trackpadClickEventTap.stop()
        if inputDemand.needsTrackpadClicks { state.inputs.trackpadClick = .stopped }
        updateLifecycle()
        reconcileChannels()
    }

    private func clearTouchSessions() {
        directSession = nil
        magicMouseSenderUnavailable = false
        currentTouches = []
        currentTouchSurfaceAspect = 1
        resetPendingTapSequence()
        resetPendingClickSequence()
        if state.activeSession?.source.isTouchDevice == true {
            state.activeSession = nil
        }
    }

    private func stopMultitouchInput() {
        setMagicMouseHandlers(enabled: false)
        multitouchCallbackGeneration.invalidate()
        multitouchSource?.stop()
        let pipeline = touchPipeline
        inputCoreQueue.sync { pipeline.reset(for: nil) }
        clearTouchSessions()
    }

    private func updateLifecycle() {
        let channels = [
            state.inputs.mouse,
            state.inputs.modifier,
            state.inputs.multitouch,
            state.inputs.trackpadClick,
        ]
        let failures = channels.compactMap { channel -> GestureInputFailure? in
            guard case .failed(let failure) = channel else { return nil }
            return failure
        }
        if case .degraded = state.inputs.multitouch {
            state.lifecycle = .degraded
        } else if failures.isEmpty {
            state.lifecycle = channels.contains(.listening) ? .listening : .stopped
        } else if !channels.contains(.listening),
                  failures.allSatisfy({ $0 == .accessibilityRequired })
        {
            state.lifecycle = .awaitingAccessibility
        } else {
            state.lifecycle = .degraded
        }
    }

    private func stopChannels() {
        setMagicMouseHandlers(enabled: false)
        drawCallbackGeneration.rotate(enabled: false)
        mouseEventTap.stop()
        modifierEventTap.stop()
        trackpadClickEventTap.stop()
        stopMultitouchInput()
        cancelActiveSessions()
    }

    private func cancelActiveSessions() {
        edgeWheelRepeatGate = MouseCombinationWheelRepeatGate(interval: 0.1)
        edgeWheelRepeatProfiles = []
        finishDragScroll(cancelled: true)
        combinationEnvironment.reset()
        stopSampling()
        drawSession = nil
        directSession = nil
        currentPath = []
        currentTouches = []
        isDrawing = false
        state.activeSession = nil
        sessionGate.reset()
        GestureHUDController.shared.hide()
    }

    // MARK: - Drawn gestures

    private func handleMouseEvent(
        _ event: MouseEventTap.EventKind,
        admission: GestureInputAdmission?,
        snapshot: GestureTargetSnapshot?,
        pendingWindow: DeferredGestureTarget?,
        heldModifiers: Set<GestureModifierKey>
    ) {
        switch event {
        case .buttonDown(let button, let quartzLocation):
            guard let admission else { return }
            beginDraw(
                source: .mouse(button),
                quartzLocation: quartzLocation,
                clickQuartzLocation: quartzLocation,
                admission: admission,
                snapshot: snapshot,
                pendingWindow: pendingWindow,
                heldModifiers: heldModifiers
            )
        case .buttonUp(let button, let quartzLocation):
            finishDraw(
                source: .mouse(button),
                quartzLocation: quartzLocation,
                completion: .released
            )
        case .chordClick(let button):
            if button == .right, triggerHeldCombination(action: .leftClick) { return }
            registerChordClick(source: .mouse(button))
        case .scroll(let direction, _, let event):
            let preciseTimestamp: TimeInterval? = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
                ? (event.timestamp == 0 ? ProcessInfo.processInfo.systemUptime : Double(event.timestamp) / 1_000_000_000)
                : nil
            // The hold may have ended before this tick reached main: scroll natively.
            if !triggerHeldCombination(action: direction == .up ? .wheelUp : .wheelDown,
                                       preciseTimestamp: preciseTimestamp) {
                mouseEventTap.replayScroll(event)
            }
        case .interrupted(let button, let quartzLocation):
            finishDraw(
                source: .mouse(button),
                quartzLocation: quartzLocation,
                completion: .cancelled
            )
        case .drained:
            reconcileChannels()
        }
    }

    private func handleModifierEvent(
        _ event: ModifierFlagsStateMachine.Event,
        quartzLocation: CGPoint,
        admission: GestureInputAdmission?,
        snapshot: GestureTargetSnapshot?,
        pendingWindow: DeferredGestureTarget?
    ) {
        switch event {
        case .began(let key):
            guard let admission else { return }
            beginDraw(
                source: .modifier(key),
                quartzLocation: quartzLocation,
                clickQuartzLocation: nil,
                admission: admission,
                snapshot: snapshot,
                pendingWindow: pendingWindow,
                heldModifiers: []
            )
        case .ended(let key):
            finishDraw(
                source: .modifier(key),
                quartzLocation: quartzLocation,
                completion: .released
            )
        case .cancelled(let key):
            finishDraw(
                source: .modifier(key),
                quartzLocation: quartzLocation,
                completion: .cancelled
            )
        case .drained(let key):
            _ = key
            reconcileChannels()
        case .interrupted(let key):
            finishDraw(
                source: .modifier(key),
                quartzLocation: quartzLocation,
                completion: .cancelled
            )
        }
    }

    private func beginDraw(
        source: GestureInputSource,
        quartzLocation: CGPoint,
        clickQuartzLocation: CGPoint?,
        admission: GestureInputAdmission,
        snapshot: GestureTargetSnapshot?,
        pendingWindow: DeferredGestureTarget?,
        heldModifiers: Set<GestureModifierKey>
    ) {
        guard admission.source == source,
              sessionGate.isValid(admission),
              drawSession == nil,
              let snapshot
        else {
            return
        }
        if directSession?.device == .magicMouse {
            directSession = nil
            currentTouches = []
        }
        let frozenConfiguration = admission.context.configuration
        var targeted = Self.targetedCandidates(
            for: admission,
            snapshot: snapshot,
            heldModifiers: heldModifiers
        ).filter {
            Self.reachesPress(
                $0.profile.input,
                at: quartzLocation,
                displays: combinationEnvironment.displays
            )
        }.map { candidate in
            var candidate = candidate
            candidate.pendingWindow = pendingWindow
            return candidate
        }
        // A drawing armed at an edge owns drawing for this hold at its scope
        // tier and any less specific one; a more specific ordinary drawing or
        // drag scroll still wins. Normal mouse drawings remain available
        // everywhere else, including the same shape.
        let edgeTier = targeted.compactMap { item -> GestureScopeTier? in
            guard case .mouseCombination(let combo) = item.profile.input,
                  combo.action == .rightGesture else { return nil }
            return GestureScopeTier(item.profile.scope)
        }.min()
        if let edgeTier {
            targeted.removeAll {
                guard GestureScopeTier($0.profile.scope) >= edgeTier else { return false }
                if case .drawn = $0.profile.input { return true }
                return MouseMovementConflict.isDragScroll($0.profile.input)
            }
        }
        let point = Self.appKitLocation(fromQuartz: quartzLocation)
        let mode: SessionMode = admission.context.isDiagnostic
            || !diagnosticTokens.isEmpty
            || !suppressionTokens.isEmpty
            ? .diagnostic
            : .normal
        if mode == .diagnostic {
            lastDrawDiagnostic = nil
        }
        let tracksPath = mode == .diagnostic || targeted.contains {
            $0.profile.input.recognitionDrawing != nil
        }
        let feedback = LiveGestureMatch.Feedback(
            colorMode: frozenConfiguration.hudColorMode,
            showsHint: frozenConfiguration.showsLiveMatchHint
        )
        let needsTemplates = frozenConfiguration.showsHUD && mode == .normal && feedback.needsViability
        drawSession = DrawSession(
            admissionID: admission.id,
            source: source,
            revision: frozenConfiguration.revision,
            targeted: targeted,
            preparedTemplates: needsTemplates ? Self.viabilityTemplates(for: targeted) : [],
            clickQuartzLocation: clickQuartzLocation,
            pointerReturnStart: tracksPath && mode == .normal
                ? pointer.start(for: admission, at: quartzLocation) : nil,
            origin: point,
            recognitionPolicy: recognitionPolicy(
                for: frozenConfiguration
            ),
            showsHUD: frozenConfiguration.showsHUD,
            feedback: feedback,
            tracksPath: tracksPath,
            mode: mode,
            path: [point],
            isDrawing: false,
            dwellDelay: frozenConfiguration.trackpadDrawDwellMs.map { .milliseconds($0) },
            samplesSinceLiveEval: 0
        )
        if source == .mouse(.right) {
            switch MouseDragScrollSelection.select(targeted) {
            case .drawn: break
            case .drag(let selected):
                if case .mouseCombination(let combo) = selected.profile.input {
                    drawSession?.dragScroll = MouseDragScrollSession(origin: point,
                        configuration: combo.resolvedDragScrollConfiguration)
                    drawSession?.dragScrollProfileID = selected.profile.id
                }
            case .conflict(let ids):
                drawSession?.pendingMovementConflict = ids
            }
        }
        currentPath = drawSession?.dragScroll == nil ? [point] : []
        state.activeSession = GestureActiveSessionSummary(
            source: source,
            configurationRevision: frozenConfiguration.revision,
            candidateCount: targeted.count
        )
        if tracksPath || drawSession?.dragScroll != nil || drawSession?.pendingMovementConflict != nil {
            startSampling()
        }
    }

    private func appendDrawSample(_ point: CGPoint) {
        guard var session = drawSession else { return }
        guard !session.movementConflict, !session.dragScrollFailed else { return }
        if let ids = session.pendingMovementConflict {
            guard !session.combinationTriggered,
                  hypot(point.x - session.origin.x, point.y - session.origin.y) >= MouseDragScrollSession.deadzone
            else { return }
            session.movementConflict = true
            session.combinationTriggered = true
            session.path = []
            drawSession = session
            currentPath = []
            stopSampling()
            recordOutcome(.conflict(ids), source: session.source)
            if session.mode.showsToast { GestureToastController.shared.showMovementConflict() }
            return
        }
        if var drag = session.dragScroll {
            guard !session.combinationTriggered || drag.isActive else { return }
            let frame = drag.sample(point)
            session.dragScroll = drag
            if drag.isActive {
                session.dragScrollClaimed = true
                session.combinationTriggered = true
                session.path = []
                combinationEnvironment.dragOwnsMovement = true
            }
            drawSession = session
            currentPath = []
            if let frame {
                if frame.phase == 1, let profileID = session.dragScrollProfileID,
                   let profile = session.targeted.first(where: { $0.profile.id == profileID })?.profile {
                    lastError = nil
                    let result = GestureMatchResult(profile: profile, score: 1, usesSecondaryAction: false)
                    lastMatch = result
                    recordOutcome(.matched(profileID: profileID, score: nil), source: session.source)
                    onMatch?(result)
                }
                postDragScroll(frame, mode: session.mode, source: session.source)
            }
            return
        }
        if let last = session.path.last,
           hypot(point.x - last.x, point.y - last.y) < 1.5
        {
            return
        }
        session.path.append(point)
        if hypot(point.x - session.origin.x, point.y - session.origin.y)
            >= session.recognitionPolicy.minimumPathLength
        {
            session.isDrawing = true
        }
        if session.canShowHUD, session.isDrawing,
           session.feedback.needsViability || session.feedback.needsMatch
        {
            session.samplesSinceLiveEval += 1
            let n = max(1, Constants.liveViabilityEvalEveryNSamples)
            if session.samplesSinceLiveEval == 1
                || session.samplesSinceLiveEval % n == 0
            {
                evaluateLiveFeedback(&session)
            }
        }
        drawSession = session
        currentPath = session.path
        isDrawing = session.isDrawing
        showDrawHUD(session)
    }

    private static func viabilityTemplates(
        for targeted: [TargetedGesture]
    ) -> [TemplateMatcher.PreparedPath] {
        targeted.flatMap { item -> [TemplateMatcher.PreparedPath] in
            guard let drawn = item.profile.input.recognitionDrawing else { return [] }
            let paths = drawn.allPaths.map { $0.map(\.cgPoint) }
            guard paths.allSatisfy({ $0.count >= 2 }) else { return [] }
            return GestureTemplateCache.shared.preparedPaths(
                id: item.profile.id,
                paths: paths
            )
        }
    }

    private func evaluateLiveFeedback(_ session: inout DrawSession) {
        if session.feedback.needsViability {
            let observed = LiveGestureViability.evaluate(
                path: session.path,
                preparedTemplates: session.preparedTemplates,
                minimumPathLength: session.recognitionPolicy.minimumPathLength,
                matchThreshold: session.recognitionPolicy.matchThreshold
            )
            session.feedback.viability = LiveGestureViability.applyHysteresis(
                current: session.feedback.viability,
                observed: observed
            )
        }
        if session.feedback.needsMatch {
            if session.liveMatchInFlight {
                session.liveMatchStale = true
            } else {
                startLiveMatch(&session)
            }
        }
    }

    private func startLiveMatch(_ session: inout DrawSession) {
        session.liveMatchInFlight = true
        session.liveMatchStale = false
        let id = session.admissionID
        let path = session.path
        let profiles = session.targeted.map(\.profile)
        let policy = session.recognitionPolicy
        liveMatchQueue.async { [weak self] in
            let accepted = LiveGestureMatch.acceptedProfileID(
                path: path,
                profiles: profiles,
                policy: policy
            )
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.applyLiveMatch(accepted, id: id)
                }
            }
        }
    }

    private func applyLiveMatch(_ accepted: UUID?, id: UInt64) {
        // Results for an ended session, or one whose movement now belongs to
        // a combination, must not bring the HUD back.
        guard var session = drawSession,
              session.admissionID == id,
              session.canShowHUD
        else {
            return
        }
        session.liveMatchInFlight = false
        session.feedback.tracker.observe(accepted)
        if session.liveMatchStale {
            startLiveMatch(&session)
        }
        drawSession = session
        showDrawHUD(session)
    }

    private func showDrawHUD(_ session: DrawSession) {
        guard session.canShowHUD, session.path.count >= 2 else { return }
        let liveMatch = session.feedback.badgeProfileID.flatMap { id in
            session.targeted.first { $0.profile.id == id }?.profile
        }
        GestureHUDController.shared.showPath(
            session.path,
            usesMismatchColor: session.feedback.usesMismatchColor,
            badge: LiveGestureMatch.badge(
                for: liveMatch,
                chordClicked: session.chordClicked
            )
        )
    }

    private func registerChordClick(source: GestureInputSource) {
        guard var session = drawSession,
              session.source == source,
              !session.chordClicked,
              !session.dragScrollClaimed, !session.dragScrollFailed,
              !session.movementConflict
        else {
            return
        }
        session.chordClicked = true
        drawSession = session
        showDrawHUD(session)
    }

    private enum DrawCompletion { case released, cancelled, dwell }

    private func finishDraw(
        source: GestureInputSource,
        quartzLocation: CGPoint,
        completion: DrawCompletion
    ) {
        guard let session = drawSession, session.source == source else {
            reconcileChannels()
            return
        }
        if completion == .released,
           (session.tracksPath || session.dragScroll != nil || session.pendingMovementConflict != nil),
           !session.combinationTriggered || session.dragScroll?.isActive == true {
            appendDrawSample(Self.appKitLocation(fromQuartz: quartzLocation))
        }
        finishDragScroll(cancelled: completion == .cancelled)
        let finished = drawSession ?? session
        combinationEnvironment.dragOwnsMovement = false
        stopSampling()
        drawSession = nil
        currentPath = []
        isDrawing = false
        state.activeSession = nil
        GestureHUDController.shared.hide()

        defer { reconcileChannels() }
        guard completion != .cancelled else {
            let outcome: GestureRuntimeOutcome = .cancelled
            state.lastOutcome = outcome
            publishDrawDiagnostic(
                session: finished,
                evaluation: nil,
                outcome: outcome
            )
            return
        }
        if finished.combinationTriggered {
            return
        }
        if !finished.isDrawing, performCombination(
            finished.targeted.filter {
                if case .mouseCombination(let combo) = $0.profile.input {
                    return !combo.needsHeldRight && combo.action == .rightClick
                        && combo.accepts(location: quartzLocation, displays: combinationEnvironment.displays)
                }
                return false
            }, mode: finished.mode, source: source
        ) { return }
        if finished.isDrawing || finished.mode == .diagnostic {
            let pointerReturn = finished.pointerReturnStart.map {
                PointerReturn(start: $0, end: quartzLocation, activityCount: pointer.activityCount())
            }
            recognizeDrawn(finished, pointerReturn: pointerReturn, duringHold: completion == .dwell)
        } else if finished.chordClicked {
            // A chord is deliberate gesture input: replaying the trigger
            // click would open a context menu the user never asked for.
            state.lastOutcome = .cancelled
        } else if performButtonMapping(for: finished) {
            // The click became the mapped action instead of a native click.
        } else if case .mouse(let button) = source,
                  let clickLocation = finished.clickQuartzLocation,
                  !mouseEventTap.replayClick(
                    button: button,
                    location: clickLocation
                  )
        {
            lastError = "Failed to replay mouse click"
            state.lastOutcome = .actionFailed(lastError ?? "")
        }
    }

    private func postDragScroll(_ frame: MouseDragScrollSession.Frame,
                                mode: SessionMode, source: GestureInputSource) {
        guard mode.executesActions else { return }
        guard let event = dragScrollEventFactory(frame) else {
            let message = L10n.string("dragScroll.eventCreationFailed")
            lastError = message
            recordOutcome(.actionFailed(message), source: source)
            GestureToastController.shared.showActionError(message)
            // Stop sampling immediately; the release still owns the swallowed right press.
            stopSampling()
            drawSession?.dragScrollFailed = true
            if frame.phase == 2 {
                finishDragScroll(cancelled: true)
            } else if frame.phase == 1 {
                _ = drawSession?.dragScroll?.finish(cancelled: true)
            }
            return
        }
        dragScrollPoster.post(event)
        if frame.phase == 1 { drawSession?.dragScrollHasPostedBegin = true }
    }

    /// Pausing terminates continuous input immediately while retaining the
    /// swallowed physical press and its paired up until the adapter drains it.
    private func cancelDragScrollUntilRelease() {
        guard let session = drawSession,
              session.dragScroll != nil || session.pendingMovementConflict != nil else { return }
        finishDragScroll(cancelled: true)
        drawSession?.dragScrollClaimed = true
        drawSession?.combinationTriggered = true
        combinationEnvironment.dragOwnsMovement = true
        stopSampling()
        currentPath = []
        GestureHUDController.shared.hide()
        if drawSession?.dragScrollFailed != true {
            recordOutcome(.cancelled, source: session.source)
        }
    }

    private func finishDragScroll(cancelled: Bool) {
        guard var session = drawSession, var drag = session.dragScroll else { return }
        let frame = drag.finish(cancelled: cancelled)
        session.dragScroll = drag
        drawSession = session
        if let frame, session.dragScrollHasPostedBegin {
            postDragScroll(frame, mode: session.mode, source: session.source)
        }
    }

    /// Left clicks fire once per right-button hold; wheel ticks may repeat.
    private func triggerHeldCombination(action: MouseCombinationAction, preciseTimestamp: TimeInterval? = nil) -> Bool {
        guard var session = drawSession, session.source == .mouse(.right),
              !session.dragScrollClaimed, !session.dragScrollFailed, !session.movementConflict else { return false }
        let candidates = session.targeted.filter {
            guard case .mouseCombination(let combo) = $0.profile.input else { return false }
            return combo.needsHeldRight && combo.action == action
        }
        guard !candidates.isEmpty else { return false }
        if action == .leftClick, session.combinationLeftClicked { return true }
        if action == .leftClick { session.combinationLeftClicked = true }
        if !session.wheelRepeatGate.shouldExecute(action: action, preciseTimestamp: preciseTimestamp) {
            drawSession = session
            return true
        }
        session.combinationTriggered = true
        drawSession = session
        stopSampling()
        currentPath = []
        isDrawing = false
        GestureHUDController.shared.hide()
        return performCombination(candidates, mode: session.mode, source: session.source)
    }

    private func handleStandaloneWheel(
        _ direction: MouseWheelDirection, location: CGPoint, original: CGEvent,
        admission: GestureInputAdmission, snapshot: GestureTargetSnapshot
    ) {
        let candidates = Self.targetedCandidates(for: admission, snapshot: snapshot).filter {
            guard case .mouseCombination(let combo) = $0.profile.input else { return false }
            return !combo.needsHeldRight && combo.action.wheelDirection == direction
                && combo.accepts(location: location, displays: combinationEnvironment.displays)
        }
        guard sessionGate.isValid(admission), suppressionTokens.isEmpty, !candidates.isEmpty else {
            // No mapping in this app: replay the tick's deltas. The distinct
            // marker skips combination routing but still permits scroll enhancement.
            mouseEventTap.replayScroll(original)
            return
        }
        let profileIDs = candidates.map(\.profile.id)
        if profileIDs != edgeWheelRepeatProfiles {
            edgeWheelRepeatProfiles = profileIDs
            edgeWheelRepeatGate = MouseCombinationWheelRepeatGate(interval: 0.1)
        }
        // Use processing time rather than replayed event timestamps: a queue of
        // delayed frames must never turn into a sudden burst of media actions.
        guard edgeWheelRepeatGate.shouldExecute(
            action: direction == .up ? .wheelUp : .wheelDown,
            preciseTimestamp: wheelActionTime()
        ) else { return }
        _ = performCombination(candidates, mode: admission.context.isDiagnostic ? .diagnostic : .normal,
                               source: .mouse(.right))
    }

    @discardableResult
    private func performCombination(
        _ candidates: [TargetedGesture], mode: SessionMode, source: GestureInputSource
    ) -> Bool {
        guard let tier = candidates.map({ GestureScopeTier($0.profile.scope) }).min() else { return false }
        let preferred = candidates.filter { GestureScopeTier($0.profile.scope) == tier }
        if preferred.count == 1 {
            perform(preferred[0], action: preferred[0].profile.action, announcesMatch: false,
                    score: nil, mode: mode, source: source)
        } else {
            recordOutcome(.conflict(preferred.map(\.profile.id)), source: source)
            if mode.showsToast { GestureToastController.shared.showCombinationConflict() }
        }
        return true
    }

    /// Runs the button mapping for a press that never became a stroke. Only
    /// the most specific scope tier competes; several mappings there are a
    /// conflict and run nothing. Returns false when no mapping applies.
    private func performButtonMapping(for session: DrawSession) -> Bool {
        let mappings = Self.preferredButtonMappings(session.targeted)
        switch mappings.count {
        case 0:
            return false
        case 1:
            perform(
                mappings[0],
                action: mappings[0].profile.action,
                announcesMatch: false,
                score: nil,
                mode: session.mode,
                source: session.source
            )
        default:
            recordOutcome(
                .conflict(mappings.map(\.profile.id)),
                source: session.source
            )
            if session.mode.showsToast {
                GestureToastController.shared.showButtonMappingConflict()
            }
        }
        return true
    }

    nonisolated private static func preferredButtonMappings(
        _ targeted: [TargetedGesture]
    ) -> [TargetedGesture] {
        let mappings = targeted.filter {
            if case .mouseButton = $0.profile.input { return true }
            return false
        }
        let preferredTier = mappings.map {
            GestureScopeTier($0.profile.scope)
        }.min()
        return mappings.filter {
            GestureScopeTier($0.profile.scope) == preferredTier
        }
    }

    private func recognizeDrawn(_ session: DrawSession, pointerReturn: PointerReturn?, duringHold: Bool) {
        let evaluation = GestureRecognitionEvaluator.evaluateDrawn(
            path: session.path,
            profiles: session.targeted.map(\.profile),
            policy: session.recognitionPolicy
        )
        guard let accepted = evaluation.acceptedCandidate,
              let selected = session.targeted.first(where: {
                  $0.profile.id == accepted.profile.id
              })
        else {
            let outcome: GestureRuntimeOutcome = .noMatch
            state.lastOutcome = outcome
            publishDrawDiagnostic(
                session: session,
                evaluation: evaluation,
                outcome: outcome
            )
            if session.mode.showsToast {
                if evaluation.decision == .tooShort {
                    GestureToastController.shared.showTooShort()
                } else {
                    GestureToastController.shared.showNoMatch()
                }
            }
            return
        }
        // Every candidate competes in both cases so a path always resolves
        // to the same gesture; the chord only chooses which action runs.
        let action: GestureAction
        if session.chordClicked {
            guard let secondaryAction = selected.profile.secondaryAction else {
                let outcome: GestureRuntimeOutcome =
                    .secondaryActionUnavailable(profileID: selected.profile.id)
                state.lastOutcome = outcome
                publishDrawDiagnostic(
                    session: session,
                    evaluation: evaluation,
                    outcome: outcome
                )
                if session.mode.showsToast {
                    GestureToastController.shared.showSecondaryActionMissing(
                        name: selected.profile.name
                    )
                }
                return
            }
            action = secondaryAction
        } else {
            action = selected.profile.action
        }
        perform(
            selected,
            action: action,
            usesSecondaryAction: session.chordClicked,
            score: accepted.score,
            mode: session.mode,
            source: session.source,
            pointerReturn: pointerReturn,
            duringModifierHold: duringHold
        )
        publishDrawDiagnostic(
            session: session,
            evaluation: evaluation,
            outcome: .matched(
                profileID: selected.profile.id,
                score: accepted.score
            )
        )
    }

    private func publishDrawDiagnostic(
        session: DrawSession,
        evaluation: GestureRecognitionEvaluation?,
        outcome: GestureRuntimeOutcome
    ) {
        guard session.mode == .diagnostic else { return }
        lastDrawDiagnostic = GestureDrawDiagnostic(
            source: session.source,
            path: session.path,
            evaluation: evaluation,
            outcome: outcome,
            configurationRevision: session.revision,
            chordClicked: session.chordClicked
        )
    }

    /// Whether a mouse press at this location can reach the input. Only
    /// combinations depend on location; every other input keeps its source match.
    nonisolated private static func reachesPress(
        _ input: GestureInput,
        at quartzLocation: CGPoint,
        displays: [CGRect]
    ) -> Bool {
        guard case .mouseCombination(let combo) = input else { return true }
        return combo.acceptsRightPress(at: quartzLocation, displays: displays)
    }

    /// Candidates for the admission's source after app scope, app groups and
    /// per-application global suppression are applied to the frozen target.
    /// `heldModifiers` are the modifiers down with a mouse press; only button
    /// mappings consult them.
    nonisolated private static func targetedCandidates(
        for admission: GestureInputAdmission,
        snapshot: GestureTargetSnapshot,
        heldModifiers: Set<GestureModifierKey> = []
    ) -> [TargetedGesture] {
        let configuration = admission.context.configuration
        let profiles = configuration.profiles.filter { profile in
            guard profile.isEnabled,
                  GestureInputMatcher.matches(
                      source: admission.source,
                      input: profile.input
                  )
            else {
                return false
            }
            guard case .mouseButton(let gesture) = profile.input else {
                return true
            }
            return gesture.accepts(heldModifiers: heldModifiers)
        }
        return GestureCandidateSelector.prepare(
            profiles: profiles,
            snapshot: snapshot,
            inputKind: admission.source.inputKind,
            rules: configuration.appRules
        )
    }

    /// Diagnostics always record; otherwise a session only starts when the
    /// target application can match at least one gesture.
    nonisolated private static func hasCandidates(
        _ admission: GestureInputAdmission,
        snapshot: GestureTargetSnapshot,
        heldModifiers: Set<GestureModifierKey> = []
    ) -> Bool {
        admission.context.isDiagnostic
            || !targetedCandidates(
                for: admission,
                snapshot: snapshot,
                heldModifiers: heldModifiers
            ).isEmpty
    }

    /// Finger counts whose press this target turns into a click gesture.
    /// Only trackpad diagnostics may capture unconfigured physical presses.
    nonisolated private static func clickFingerCounts(
        for admission: GestureInputAdmission,
        snapshot: GestureTargetSnapshot
    ) -> Set<Int> {
        if admission.context.isDiagnostic, admission.source == .multitouch {
            return Set(StandardFingerCount.allCases.map(\.rawValue))
        }
        return Set(
            targetedCandidates(for: admission, snapshot: snapshot)
                .compactMap { targeted in
                    switch targeted.profile.input {
                    case .trackpad(.click(let fingers, _)): return fingers.rawValue
                    case .magicMouse(.click(let fingers, _)): return fingers.rawValue
                    default: return nil
                    }
                }
        )
    }

    nonisolated private static func targetPolicies(
        for admission: GestureInputAdmission
    ) -> Set<GestureTargetPolicy> {
        Set(admission.context.configuration.profiles.filter { profile in
            guard profile.isEnabled else { return false }
            return GestureInputMatcher.matches(
                source: admission.source,
                input: profile.input
            )
        }.map(\.targetPolicy))
    }

    /// The target that decides a press on the tap thread. With an identifying
    /// capturer this never copies an AX window: waiting on a slow target app
    /// here outlasts WindowServer's tap timeout, the press leaks to the app
    /// and the session is interrupted. `defersWindow` asks the caller to
    /// capture the window with `deferWindowCapture` once the press is accepted.
    nonisolated private static func reservationSnapshot(
        for admission: GestureInputAdmission,
        at quartzLocation: CGPoint,
        using capturer: any GestureTargetCapturing
    ) -> (snapshot: GestureTargetSnapshot, defersWindow: Bool) {
        let policies = targetPolicies(for: admission)
        guard let identifying = capturer as? any GestureTargetIdentifying else {
            return (capturer.capture(policies: policies, at: quartzLocation), false)
        }
        return (identifying.captureIdentity(policies: policies, at: quartzLocation), true)
    }

    nonisolated private static let targetCaptureQueue = DispatchQueue(
        label: "com.strokemouse.app.gesture-runtime.window-target",
        qos: .userInitiated,
        attributes: .concurrent
    )

    nonisolated private static let logger = Logger(
        subsystem: Constants.bundleID,
        category: "GestureRuntime"
    )

    /// Captures the press-time window off the tap thread. Actions wait for it;
    /// past `gestureWindowCaptureTimeout` they run against an unavailable
    /// target and report it rather than hanging on an unresponsive app.
    nonisolated private static func deferWindowCapture(
        for admission: GestureInputAdmission,
        at quartzLocation: CGPoint,
        using capturer: any GestureTargetCapturing
    ) -> DeferredGestureTarget {
        let pending = DeferredGestureTarget()
        let policies = targetPolicies(for: admission)
        let started = DispatchTime.now()
        pending.preparePolicies(policies)
        for policy in policies {
            targetCaptureQueue.async {
                let snapshot = capturer.capture(policies: [policy], at: quartzLocation)
                let milliseconds = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
                if milliseconds >= 100 {
                    logger.notice("Window target capture took \(milliseconds) ms")
                }
                pending.resolve(snapshot, for: policy)
            }
        }
        let timeout = Constants.gestureWindowCaptureTimeout
        targetCaptureQueue.asyncAfter(deadline: started + timeout) {
            let unavailable = GestureTargetSnapshot(
                frontmostWindow: .unavailable(.targetNotCaptured(.frontmostWindow)),
                windowUnderPointer: .unavailable(.targetNotCaptured(.windowUnderPointer))
            )
            if pending.resolve(unavailable) {
                logger.error("Window target capture timed out after \(timeout) s")
            }
        }
        return pending
    }

    nonisolated private static func captureTargetSnapshot(
        for admission: GestureInputAdmission,
        at quartzLocation: CGPoint,
        heldModifiers: Set<GestureModifierKey> = [],
        using capturer: any GestureTargetCapturing
    ) -> GestureTargetSnapshot {
        let policies = targetPolicies(for: admission)
        if let identifying = capturer as? any GestureTargetIdentifying {
            let identity = identifying.captureIdentity(
                policies: policies,
                at: quartzLocation
            )
            // No candidate: keep the physical event, and do not copy an AX window.
            guard Self.hasCandidates(
                admission,
                snapshot: identity,
                heldModifiers: heldModifiers
            ) else {
                return identity
            }
        }
        return capturer.capture(policies: policies, at: quartzLocation)
    }

    /// Count only movement accepted by appendDrawSample (1.5 pt). The
    /// release edge adds its own final point without ever testing a deadline.
    func samplePointer(at now: ContinuousClock.Instant) {
        let point = pointerLocation()
        // If an edge is already queued, its location belongs to this path;
        // the live pointer may have moved on to a new hold.
        if let session = drawSession, case .modifier = session.source, session.dwellDelay != nil,
           sessionGate.admission(for: session.source)?.id != session.admissionID { return }
        let count = drawSession?.path.count
        appendDrawSample(point)
        guard let session = drawSession, case .modifier(let key) = session.source,
              session.mode == .normal, session.isDrawing, let delay = session.dwellDelay else { return }
        if session.path.count != count {
            drawSession?.dwellDeadline = now.advanced(by: delay)
            return
        }
        guard let deadline = session.dwellDeadline, now >= deadline,
              let screen = NSScreen.screens.first,
              sessionGate.drainModifier(key, dwellAdmissionID: session.admissionID) else { return }
        let end = CGPoint(x: point.x, y: screen.frame.maxY - point.y)
        finishDraw(source: session.source, quartzLocation: end, completion: .dwell)
    }

    private func startSampling() {
        stopSampling()
        // The timer fires on the main run loop; sampling inline avoids
        // allocating and scheduling a Task 120 times per second.
        let timer = Timer(timeInterval: 1 / 120, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated {
                self?.samplePointer(at: .now)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sampleTimer = timer
    }

    private func stopSampling() {
        sampleTimer?.invalidate()
        sampleTimer = nil
    }

    // MARK: - Direct touch gestures

    private func handleTouchFrame(_ delivery: TouchDelivery) {
        let frame = delivery.frame
        if frame.device == .magicMouse, delivery.sequenceID <= cancelledMagicMouseThrough { return }
        let activeContacts = frame.contacts.filter(\.phase.isActive)
        if let snapshot = delivery.snapshot {
            beginDirectSession(delivery, contacts: activeContacts, snapshot: snapshot)
        }
        guard var session = directSession,
              session.sequenceID == delivery.sequenceID else { return }
        currentTouchSurfaceAspect = frame.device == .magicMouse ? max(frame.surfaceAspect, 1) : 1
        currentTouches = frame.contacts + frame.restingContacts
        if frame.device == .magicMouse, (frame.senderID ?? 0) == 0, !magicMouseSenderUnavailable {
            magicMouseSenderUnavailable = true
            state.inputs.multitouch = .degraded(.magicMouseSender)
            updateLifecycle()
        }
        if delivery.pressed {
            session.physicallyPressed = true
        }
        if !activeContacts.isEmpty {
            session.centroid = Self.centroid(activeContacts.map(\.position))
        }
        let event = session.classifier.process(frame)
        if let event, !session.terminalEventReceived {
            session.terminalEventReceived = true
            // Rejections before classification have no metrics; clearing them
            // keeps the previous sequence's values from looking like this one.
            lastTrackpadMetrics = session.classifier.lastMetrics
            switch event {
            case .recognized where session.physicallyPressed:
                // A pressed sequence is a click or an app drag, never a
                // touch gesture.
                interruptPendingTapSequence()
                recordOutcome(
                    .rejected(.physicallyPressed),
                    source: .multitouch
                )
            case .recognized(let classification):
                interruptPendingClickSequence()
                if !classification.isTap {
                    interruptPendingTapSequence()
                }
                handleDirectRecognition(
                    classification,
                    session: session,
                    timestamp: frame.timestamp
                )
            case .rejected(let reason):
                interruptPendingTapSequence()
                recordOutcome(.rejected(reason), source: .multitouch)
            }
        }
        directSession = session

        if activeContacts.isEmpty {
            if !session.terminalEventReceived,
               pendingTapContext != nil,
               pendingTapTimer == nil
            {
                interruptPendingTapSequence()
            }
            directSession = nil
            currentTouches = []
            if state.activeSession?.source.isTouchDevice == true { state.activeSession = nil }
            reconcileChannels()
        }
    }

    private func beginDirectSession(
        _ delivery: TouchDelivery,
        contacts: [TrackpadTouchContact],
        snapshot: GestureTargetSnapshot
    ) {
        let frame = delivery.frame
        let admission = delivery.admission
        let frozenConfiguration = admission.context.configuration
        let device = frame.device
        let profiles = frozenConfiguration.profiles.filter {
            guard $0.isEnabled else { return false }
            switch ($0.input, device) {
            case (.trackpad, .trackpad), (.magicMouse, .magicMouse):
                return true
            default:
                return false
            }
        }
        let mode: SessionMode = admission.context.isDiagnostic
            || !diagnosticTokens.isEmpty
            || !suppressionTokens.isEmpty
            ? .diagnostic
            : .normal
        if let tap = pendingTapContext,
           tap.device != device || tap.tap.deviceID != frame.deviceID {
            interruptPendingTapSequence()
        }
        if let click = pendingClickContext,
           click.device != device || click.tap.deviceID != frame.deviceID {
            interruptPendingClickSequence()
        }
        preparePendingTapForContactSequence(startedAt: frame.timestamp)
        directSession = DirectSession(
            sequenceID: delivery.sequenceID,
            epoch: admission.epoch,
            deviceID: frame.deviceID,
            revision: frozenConfiguration.revision,
            profiles: profiles,
            rules: frozenConfiguration.appRules,
            snapshot: snapshot,
            beganAt: frame.timestamp,
            mode: mode,
            classifier: TrackpadGestureClassifier(
                policy: device == .magicMouse ? .magicMouse : .init()
            ),
            device: device,
            restingContacts: frame.restingContacts,
            centroid: Self.centroid(contacts.map(\.position))
        )
        state.activeSession = GestureActiveSessionSummary(
            source: admission.source,
            configurationRevision: frozenConfiguration.revision,
            candidateCount: profiles.count
        )
    }

    private func handleDirectRecognition(
        _ classification: TrackpadGestureClassification,
        session: DirectSession,
        timestamp: TimeInterval
    ) {
        if session.device == .magicMouse {
            handleMagicMouseRecognition(
                classification,
                session: session,
                timestamp: timestamp
            )
            return
        }
        switch classification {
        case .tap(let fingers):
            handleRawTap(fingers: fingers, session: session, timestamp: timestamp)
        case .swipe(let fingers, let direction):
            guard let count = StandardFingerCount(rawValue: fingers) else {
                recordOutcome(.noMatch, source: .multitouch)
                return
            }
            executeDirect(
                .trackpad(.swipe(count, direction.modelValue)),
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot,
                mode: session.mode
            )
        case .pinch(let fingers, let direction):
            guard let count = TransformFingerCount(rawValue: fingers) else {
                recordOutcome(.noMatch, source: .multitouch)
                return
            }
            executeDirect(
                .trackpad(.pinch(count, direction.modelValue)),
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot,
                mode: session.mode
            )
        case .rotate(let fingers, let direction):
            guard let count = TransformFingerCount(rawValue: fingers) else {
                recordOutcome(.noMatch, source: .multitouch)
                return
            }
            executeDirect(
                .trackpad(.rotate(count, direction.modelValue)),
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot,
                mode: session.mode
            )
        }
    }

    private func handleMagicMouseRecognition(
        _ classification: TrackpadGestureClassification,
        session: DirectSession,
        timestamp: TimeInterval
    ) {
        switch classification {
        case .tap(let fingers) where fingers == 1:
            // One finger only matters beside a parked one; it never waits for
            // a second tap.
            interruptPendingTapSequence()
            guard session.restingContacts.count == 1,
                  let resting = session.restingContacts.first,
                  session.centroid.x != resting.position.x
            else {
                recordOutcome(.noMatch, source: .multitouch)
                return
            }
            executeDirect(
                .magicMouse(.tipTap(
                    session.centroid.x < resting.position.x ? .left : .right
                )),
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot,
                mode: session.mode
            )
        case .tap(let fingers):
            handleRawTap(fingers: fingers, session: session, timestamp: timestamp)
        case .swipe(let fingers, let direction):
            guard let count = MagicMouseFingerCount(rawValue: fingers) else {
                recordOutcome(.noMatch, source: .multitouch)
                return
            }
            executeDirect(
                .magicMouse(.swipe(count, direction.modelValue)),
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot,
                mode: session.mode
            )
        case .pinch(2, let direction):
            executeDirect(
                .magicMouse(.pinch(direction.modelValue)),
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot,
                mode: session.mode
            )
        case .pinch, .rotate:
            recordOutcome(.noMatch, source: .multitouch)
        }
    }

    private func handleRawTap(
        fingers: Int, session: DirectSession, timestamp: TimeInterval
    ) {
        guard let single = Self.directTapInput(
            device: session.device,
            fingers: fingers,
            tapCount: .single,
            isClick: false
        ), let double = Self.directTapInput(
            device: session.device,
            fingers: fingers,
            tapCount: .double,
            isClick: false
        ) else {
            interruptPendingTapSequence()
            recordOutcome(.noMatch, source: .multitouch)
            return
        }
        let availability = TrackpadTapAvailability(
            hasSingle: hasDirectMatch(
                single,
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot
            ),
            hasDouble: hasDirectMatch(
                double,
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot
            )
        )
        guard availability.hasSingle || availability.hasDouble else {
            interruptPendingTapSequence()
            recordOutcome(.noMatch, source: .multitouch)
            return
        }
        let current = PendingTapContext(
            profiles: session.profiles,
            rules: session.rules,
            snapshot: session.snapshot,
            tap: TrackpadTap(
                deviceID: session.deviceID,
                fingers: fingers,
                centroid: session.centroid,
                beganAt: session.beganAt,
                timestamp: timestamp
            ),
            mode: session.mode,
            device: session.device,
            epoch: session.epoch
        )
        let previous = pendingTapContext
        let resolutions = tapResolver.register(
            current.tap,
            availability: availability
        )
        if resolutions.contains(.invalidTimestamp) {
            interruptPendingTapSequence()
            recordOutcome(
                .rejected(.invalidFrame),
                source: .multitouch
            )
            return
        }
        var completedDouble = false
        for resolution in resolutions {
            switch resolution {
            case .single(let tap):
                guard let context = tapContext(
                    for: tap,
                    previous: previous,
                    current: current
                ) else {
                    continue
                }
                executeTap(.single, context: context)
            case .double(let first, _):
                completedDouble = true
                guard let context = tapContext(
                    for: first,
                    previous: previous,
                    current: current
                ) else {
                    continue
                }
                executeTap(.double, context: context)
            case .invalidTimestamp:
                break
            }
        }

        if completedDouble {
            pendingTapContext = nil
        } else if availability.hasDouble {
            pendingTapContext = current
        } else {
            pendingTapContext = nil
        }
        schedulePendingTapDeadline()
    }

    private func preparePendingTapForContactSequence(
        startedAt timestamp: TimeInterval
    ) {
        guard let context = pendingTapContext else { return }
        guard timestamp.isFinite,
              timestamp >= context.tap.timestamp
        else {
            interruptPendingTapSequence()
            return
        }
        let deadline = context.tap.timestamp + tapDoubleClickInterval
        if timestamp <= deadline {
            // A possible second tap owns the deadline until its classification
            // completes. Its contact-down time, not its lift time, determines
            // whether it belongs to the double-tap window.
            pendingTapTimer?.invalidate()
            pendingTapTimer = nil
        } else {
            resolvePendingTap(at: timestamp)
        }
    }

    private func schedulePendingTapDeadline() {
        pendingTapTimer?.invalidate()
        pendingTapTimer = nil
        guard let pendingTapContext else { return }
        let interval = tapDoubleClickInterval
        let deadline = pendingTapContext.tap.timestamp + interval + 0.001
        let timer = Timer(timeInterval: interval + 0.001, repeats: false) {
            [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pendingTapTimer = nil
                guard self.directSession == nil else { return }
                self.resolvePendingTap(at: deadline)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingTapTimer = timer
    }

    private func interruptPendingTapSequence() {
        let context = pendingTapContext
        let resolutions = tapResolver.interrupt()
        pendingTapContext = nil
        pendingTapTimer?.invalidate()
        pendingTapTimer = nil
        guard let context else { return }
        if resolutions.contains(where: {
            if case .single(let tap) = $0 {
                return tap == context.tap
            }
            return false
        }) {
            executeTap(.single, context: context)
        }
    }

    private func resetPendingTapSequence() {
        pendingTapTimer?.invalidate()
        pendingTapTimer = nil
        pendingTapContext = nil
        tapResolver = TrackpadTapSequenceResolver(
            doubleClickInterval: tapDoubleClickInterval,
            fingerRange: Self.tapResolverFingerRange
        )
    }

    private func downgradeActiveSessionToDiagnostics() {
        if var session = drawSession {
            finishDragScroll(cancelled: true)
            session = drawSession ?? session
            session.mode = .diagnostic
            drawSession = session
            GestureHUDController.shared.hide()
        }
        if var session = directSession {
            session.mode = .diagnostic
            directSession = session
        }
    }

    private func resolvePendingTap(at timestamp: TimeInterval) {
        guard let context = pendingTapContext else { return }
        let resolutions = tapResolver.advance(to: timestamp)
        if resolutions.contains(.invalidTimestamp) {
            interruptPendingTapSequence()
            recordOutcome(.rejected(.invalidFrame), source: .multitouch)
            return
        }
        pendingTapContext = nil
        pendingTapTimer?.invalidate()
        pendingTapTimer = nil
        guard resolutions.contains(where: {
            if case .single(let tap) = $0 {
                return tap == context.tap
            }
            return false
        }) else {
            recordOutcome(.noMatch, source: .multitouch)
            return
        }
        executeTap(.single, context: context)
    }

    private func executeTap(
        _ tapCount: TapCount,
        context: PendingTapContext,
        isClick: Bool = false
    ) {
        guard sessionGate.touchEpoch == context.epoch else { return }
        guard let input = Self.directTapInput(
            device: context.device,
            fingers: context.tap.fingers,
            tapCount: tapCount,
            isClick: isClick
        ) else {
            recordOutcome(.noMatch, source: .multitouch)
            return
        }
        executeDirect(
            input,
            profiles: context.profiles,
            rules: context.rules,
            snapshot: context.snapshot,
            mode: context.mode
        )
    }

    // MARK: - Physical clicks

    /// Runs at the press itself: the down edge has already been swallowed.
    private func handleTrackpadPress(_ press: TrackpadPress) {
        guard var session = directSession,
              session.epoch == sessionGate.touchEpoch,
              session.device == press.device, session.deviceID == press.deviceID,
              session.sequenceID == press.sequenceID
        else {
            return
        }
        // The press owns this sequence: lifting the fingers afterwards must
        // not also produce a tap or a swipe.
        session.physicallyPressed = true
        session.terminalEventReceived = true
        directSession = session
        interruptPendingTapSequence()
        guard let single = Self.directTapInput(
                  device: press.device,
                  fingers: press.fingers,
                  tapCount: .single,
                  isClick: true
              ),
              let double = Self.directTapInput(
                  device: press.device,
                  fingers: press.fingers,
                  tapCount: .double,
                  isClick: true
              )
        else {
            interruptPendingClickSequence()
            recordOutcome(.noMatch, source: .multitouch)
            return
        }
        let availability = TrackpadTapAvailability(
            hasSingle: hasDirectMatch(
                single,
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot
            ),
            hasDouble: hasDirectMatch(
                double,
                profiles: session.profiles,
                rules: session.rules,
                snapshot: session.snapshot
            )
        )
        guard availability.hasSingle || availability.hasDouble else {
            interruptPendingClickSequence()
            recordOutcome(.noMatch, source: .multitouch)
            return
        }
        // Main-actor time keeps every click timestamp monotonic with the
        // deadline timer, which also runs here.
        let current = PendingTapContext(
            profiles: session.profiles,
            rules: session.rules,
            snapshot: session.snapshot,
            tap: TrackpadTap(
                deviceID: press.deviceID,
                fingers: press.fingers,
                centroid: press.centroid,
                timestamp: ProcessInfo.processInfo.systemUptime
            ),
            mode: session.mode,
            device: press.device,
            epoch: session.epoch
        )
        let previous = pendingClickContext
        let resolutions = clickResolver.register(
            current.tap,
            availability: availability
        )
        if resolutions.contains(.invalidTimestamp) {
            interruptPendingClickSequence()
            recordOutcome(.rejected(.invalidFrame), source: .multitouch)
            return
        }
        var completedDouble = false
        for resolution in resolutions {
            switch resolution {
            case .single(let tap):
                guard let context = tapContext(
                    for: tap,
                    previous: previous,
                    current: current
                ) else {
                    continue
                }
                executeTap(.single, context: context, isClick: true)
            case .double(let first, _):
                completedDouble = true
                guard let context = tapContext(
                    for: first,
                    previous: previous,
                    current: current
                ) else {
                    continue
                }
                executeTap(.double, context: context, isClick: true)
            case .invalidTimestamp:
                break
            }
        }
        pendingClickContext = !completedDouble && availability.hasDouble
            ? current
            : nil
        schedulePendingClickDeadline()
    }

    /// Unlike a tap, a second click arrives at its press, so the deadline is
    /// never deferred by a contact sequence in progress.
    private func schedulePendingClickDeadline() {
        pendingClickTimer?.invalidate()
        pendingClickTimer = nil
        guard pendingClickContext != nil else { return }
        let timer = Timer(
            timeInterval: tapDoubleClickInterval + 0.001,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pendingClickTimer = nil
                self.resolvePendingClick(
                    at: ProcessInfo.processInfo.systemUptime
                )
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingClickTimer = timer
    }

    private func resolvePendingClick(at timestamp: TimeInterval) {
        guard let context = pendingClickContext else { return }
        let resolutions = clickResolver.advance(to: timestamp)
        if resolutions.contains(.invalidTimestamp) {
            interruptPendingClickSequence()
            recordOutcome(.rejected(.invalidFrame), source: .multitouch)
            return
        }
        pendingClickContext = nil
        pendingClickTimer?.invalidate()
        pendingClickTimer = nil
        guard resolutions.contains(.single(context.tap)) else {
            recordOutcome(.noMatch, source: .multitouch)
            return
        }
        executeTap(.single, context: context, isClick: true)
    }

    private func interruptPendingClickSequence() {
        let context = pendingClickContext
        let resolutions = clickResolver.interrupt()
        pendingClickContext = nil
        pendingClickTimer?.invalidate()
        pendingClickTimer = nil
        guard let context,
              resolutions.contains(.single(context.tap))
        else {
            return
        }
        executeTap(.single, context: context, isClick: true)
    }

    private func resetPendingClickSequence() {
        pendingClickTimer?.invalidate()
        pendingClickTimer = nil
        pendingClickContext = nil
        clickResolver = TrackpadTapSequenceResolver(
            doubleClickInterval: tapDoubleClickInterval,
            fingerRange: Self.tapResolverFingerRange
        )
    }

    nonisolated private static func directTapInput(
        device: MultitouchDeviceKind,
        fingers: Int,
        tapCount: TapCount,
        isClick: Bool
    ) -> GestureInput? {
        switch device {
        case .trackpad:
            guard let count = StandardFingerCount(rawValue: fingers) else {
                return nil
            }
            return .trackpad(
                isClick ? .click(count, tapCount) : .tap(count, tapCount)
            )
        case .magicMouse:
            guard let count = MagicMouseFingerCount(rawValue: fingers) else {
                return nil
            }
            return .magicMouse(
                isClick ? .click(count, tapCount) : .tap(count, tapCount)
            )
        }
    }

    private func tapContext(
        for tap: TrackpadTap,
        previous: PendingTapContext?,
        current: PendingTapContext
    ) -> PendingTapContext? {
        if previous?.tap == tap { return previous }
        if current.tap == tap { return current }
        return nil
    }

    private func hasDirectMatch(
        _ gesture: GestureInput,
        profiles: [GestureProfile],
        rules: GestureAppRules,
        snapshot: GestureTargetSnapshot
    ) -> Bool {
        switch DirectTrackpadGestureMatcher().match(
            gesture,
            profiles: profiles,
            snapshot: snapshot,
            rules: rules
        ) {
        case .none: return false
        case .selected, .conflict: return true
        }
    }

    private func executeDirect(
        _ gesture: GestureInput,
        profiles: [GestureProfile],
        rules: GestureAppRules,
        snapshot: GestureTargetSnapshot,
        mode: SessionMode
    ) {
        let source: GestureInputSource
        if case .magicMouse = gesture { source = .magicMouse } else { source = .multitouch }
        switch DirectTrackpadGestureMatcher().match(
            gesture,
            profiles: profiles,
            snapshot: snapshot,
            rules: rules
        ) {
        case .none:
            // Direct no-match is intentionally quiet during normal use.
            recordOutcome(.noMatch, source: source)
        case .conflict(let ids):
            recordOutcome(.conflict(ids), source: source)
        case .selected(var targeted):
            targeted.pendingWindow = snapshot.pendingWindow
            perform(
                targeted,
                action: targeted.profile.action,
                score: nil,
                mode: mode,
                source: source
            )
        }
    }

    // MARK: - Actions

    private func perform(
        _ targeted: TargetedGesture,
        action: GestureAction,
        usesSecondaryAction: Bool = false,
        /// Button mappings fire on every click, so their success stays quiet.
        announcesMatch: Bool = true,
        score: Double?,
        mode: SessionMode,
        source: GestureInputSource,
        pointerReturn: PointerReturn? = nil,
        duringModifierHold: Bool = false
    ) {
        let result = GestureMatchResult(
            profile: targeted.profile,
            score: score ?? 1,
            usesSecondaryAction: usesSecondaryAction
        )
        lastMatch = result
        lastError = nil
        recordOutcome(
            .matched(
                profileID: targeted.profile.id,
                score: score
            ),
            source: source
        )
        onMatch?(result)
        if mode.showsToast, announcesMatch {
            GestureToastController.shared.showMatched(
                name: targeted.profile.name,
                score: score ?? 1,
                usesSecondaryAction: usesSecondaryAction
            )
        }
        guard mode.executesActions else { return }
        // Screen-edge combinations also pass through drawn recognition.
        let request: PointerReturn? = if case .drawn = targeted.profile.input { pointerReturn } else { nil }
        Task { @MainActor [weak self] in
            do {
                let target = action.requiresCapturedTarget ? await targeted.actionTarget() : targeted.target
                if let self, let request, request.start.timing == .beforeAction {
                    self.pointer.restore(request, gate: self.sessionGate)
                }
                try await ShortcutAction.$postingDelivery.withValue(
                    duringModifierHold ? .modifierDwell : ShortcutAction.delivery(for: targeted.profile.input, action: action)
                ) {
                    try await self?.actionExecutor.execute(action, target: target)
                }
                if let self, let request, request.start.timing == .afterAction {
                    self.pointer.restore(request, gate: self.sessionGate)
                }
            } catch {
                self?.lastError = error.localizedDescription
                self?.recordOutcome(
                    .actionFailed(error.localizedDescription),
                    source: source
                )
                GestureToastController.shared.showActionError(
                    error.localizedDescription
                )
            }
        }
    }

    private func recordOutcome(
        _ outcome: GestureRuntimeOutcome,
        source: GestureInputSource
    ) {
        state.lastOutcome = outcome
        if source.isTouchDevice {
            lastTrackpadOutcome = outcome
        }
    }

    private var recognitionPolicy: GestureRecognitionPolicy {
        recognitionPolicy(for: configuration)
    }

    private func recognitionPolicy(
        for configuration: GestureRuntimeConfiguration
    ) -> GestureRecognitionPolicy {
        GestureRecognitionPolicy(
            minimumPathLength: configuration.minimumStrokeDistance,
            matchThreshold: configuration.pathMatchThreshold,
            ambiguityResolution: configuration.ambiguityResolution
        )
    }

    // MARK: - Sleep / wake

    private func refreshCombinationDisplays() {
        combinationEnvironment.displays = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
        }
    }

    private func installWorkspaceObservers() {
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self, weak sessionGate] _ in
            sessionGate?.invalidatePointerReturn()
            Task { @MainActor in self?.refreshCombinationDisplays() }
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSleep() }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleWake() }
        })
    }

    // Internal so lifecycle ordering can be verified without sleeping a test Mac.
    func handleSleep() {
        isSystemSleeping = true
        stopMultitouchInput()
        trackpadClickEventTap.stop()
        if inputDemand.mouseButtons.isEmpty {
            mouseEventTap.stop()
            if state.inputs.mouse == .listening { state.inputs.mouse = .stopped }
        }
        cancelActiveSessions()
        if state.inputs.multitouch.receivesInput || state.inputs.multitouch == .waitingForDevices {
            state.inputs.multitouch = .stopped
        }
        if case .listening = state.inputs.trackpadClick {
            state.inputs.trackpadClick = .stopped
        }
        updateLifecycle()
    }

    func handleWake() {
        isSystemSleeping = false
        guard configuration.isEnabled || !diagnosticTokens.isEmpty,
              suppressionTokens.isEmpty,
              inputDemand.needsMultitouch
        else {
            return
        }
        // Wake is the one automatic, visible lifecycle restart. A failure here
        // is latched again until the user explicitly retries.
        multitouchSource?.clearFailure()
        multitouchCallbackGeneration.clearFailure()
        reconcileChannels()
    }

    // MARK: - Geometry

    nonisolated static func appKitLocation(
        fromQuartz point: CGPoint,
        zeroScreenMaxY: CGFloat
    ) -> CGPoint {
        CGPoint(x: point.x, y: zeroScreenMaxY - point.y)
    }

    private static func appKitLocation(fromQuartz point: CGPoint) -> CGPoint {
        guard let zeroScreen = NSScreen.screens.first else {
            return NSEvent.mouseLocation
        }
        return appKitLocation(
            fromQuartz: point,
            zeroScreenMaxY: zeroScreen.frame.maxY
        )
    }

    private static func centroid(_ points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        let sum = points.reduce(CGPoint.zero) {
            CGPoint(x: $0.x + $1.x, y: $0.y + $1.y)
        }
        return CGPoint(
            x: sum.x / CGFloat(points.count),
            y: sum.y / CGFloat(points.count)
        )
    }
}

private extension TrackpadSwipeDirection {
    var modelValue: CardinalDirection {
        switch self {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        }
    }
}

private extension TrackpadGestureClassification {
    var isTap: Bool {
        if case .tap = self { return true }
        return false
    }
}

private extension TrackpadPinchDirection {
    var modelValue: PinchDirection {
        switch self {
        case .inward: return .inward
        case .outward: return .outward
        }
    }
}

private extension TrackpadRotationDirection {
    var modelValue: RotationDirection {
        switch self {
        case .clockwise: return .clockwise
        case .counterclockwise: return .counterclockwise
        }
    }
}
