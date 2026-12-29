import Foundation

enum GestureInputSource: Equatable, Sendable {
    case mouse(MouseTriggerButton)
    case modifier(GestureModifierKey)
    case multitouch
    /// Surface gestures of a Magic Mouse. Never claims the gate: fingers
    /// rest on the mouse while its buttons and pointer drive other sources.
    case magicMouse

    /// Sources fed by the private touch device rather than the event taps.
    var isTouchDevice: Bool {
        self == .multitouch || self == .magicMouse
    }
}

enum GestureInputMatcher {
    static func matches(
        source: GestureInputSource,
        input: GestureInput
    ) -> Bool {
        switch (source, input) {
        case (.mouse(let button), .drawn(let drawn)):
            guard case .mouse(let trigger) = drawn.activation else {
                return false
            }
            return button == trigger.button
        case (.mouse(.right), .mouseCombination(let gesture)):
            return gesture.isValid
        case (.mouse(let button), .mouseButton(let gesture)):
            return button == gesture.button
                && MouseButtonGesture.supportedButtons.contains(button)
        case (.modifier(let key), .drawn(let drawn)):
            switch drawn.activation {
            case .modifier(let configured):
                return key == configured
            case .mouse:
                return drawn.trackpadModifierKey == key
            }
        case (.multitouch, .trackpad):
            return true
        case (.magicMouse, .magicMouse):
            return true
        default:
            return false
        }
    }
}

struct GestureInputAdmissionContext: Equatable, Sendable {
    let configuration: GestureRuntimeConfiguration
    let isDiagnostic: Bool
    let isSuppressed: Bool

    func accepts(_ source: GestureInputSource) -> Bool {
        guard configuration.isEnabled || isDiagnostic,
              !isSuppressed
        else {
            return false
        }
        switch source {
        case .mouse(let button):
            return configuration.profiles.contains { profile in
                profile.isEnabled
                    && GestureInputMatcher.matches(
                        source: .mouse(button),
                        input: profile.input
                    )
            }
        case .modifier(let key):
            if isDiagnostic { return true }
            return configuration.profiles.contains { profile in
                profile.isEnabled
                    && GestureInputMatcher.matches(
                        source: .modifier(key),
                        input: profile.input
                    )
            }
        case .multitouch, .magicMouse:
            guard configuration.directTrackpadEnabled else { return false }
            return isDiagnostic || configuration.profiles.contains {
                $0.isEnabled
                    && GestureInputMatcher.matches(source: source, input: $0.input)
            }
        }
    }
}

struct GestureInputAdmission: Equatable, Sendable {
    let id: UInt64
    let epoch: UInt64
    let source: GestureInputSource
    let context: GestureInputAdmissionContext
}

final class GestureSessionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var currentContext: GestureInputAdmissionContext?
    private var activeAdmission: GestureInputAdmission?
    private var drainingSource: GestureInputSource?
    private var nextAdmissionID: UInt64 = 0
    private var cancelledModifierThrough: UInt64 = 0
    private var pointerReturnID: UInt64?
    private var drawEpoch: UInt64 = 0
    private var multitouchEpoch: UInt64 = 0
    private var drawInputsEnabled = true
    private var trackpadEnabled = false
    private var magicMouseEnabled = false

    func acceptsFrames(from device: MultitouchDeviceKind) -> Bool {
        lock.withLock { device == .magicMouse ? magicMouseEnabled : trackpadEnabled }
    }

    /// A topology reset invalidates even released sequences awaiting delivery
    /// and transient Magic Mouse admissions. Keep unrelated drawings alive.
    var touchEpoch: UInt64 { lock.withLock { multitouchEpoch } }

    func invalidateTouchInputs() {
        lock.withLock {
            multitouchEpoch &+= 1
            if activeAdmission?.source.isTouchDevice == true { activeAdmission = nil }
            if drainingSource?.isTouchDevice == true { drainingSource = nil }
        }
    }

    var activeSource: GestureInputSource? {
        lock.lock()
        defer { lock.unlock() }
        return activeAdmission?.source ?? drainingSource
    }

    func updateContext(_ context: GestureInputAdmissionContext) {
        lock.lock()
        // Configuration changes and entering diagnostics or suppression cancel
        // pending pointer movement without changing a frozen action target.
        pointerReturnID = nil
        currentContext = context
        // A press already queued for main cannot become executable again
        // just because a pause, suppression or diagnostic session ended.
        if !context.configuration.isEnabled || context.isSuppressed || context.isDiagnostic {
            cancelledModifierThrough = nextAdmissionID
        }
        trackpadEnabled = context.accepts(.multitouch)
        magicMouseEnabled = context.accepts(.magicMouse)
        lock.unlock()
    }

    func invalidatePointerReturn() {
        lock.withLock { pointerReturnID = nil }
    }

    /// Even a complete second input still waiting on the main queue supersedes
    /// the first draw. Check the tap-side admission, not just the visible session.
    func canReturnPointer(for admissionID: UInt64) -> Bool {
        lock.withLock { pointerReturnID == admissionID && activeAdmission == nil }
    }

    func claim(_ proposed: GestureInputSource) -> GestureInputAdmission? {
        lock.lock()
        defer { lock.unlock() }
        guard proposed != .magicMouse, drawInputsEnabled || proposed.isTouchDevice else {
            return nil
        }
        guard drainingSource == nil else { return nil }
        if let activeAdmission {
            return activeAdmission.source == proposed
                ? activeAdmission
                : nil
        }
        guard let admission = makeAdmissionLocked(proposed) else {
            return nil
        }
        activeAdmission = admission
        return admission
    }

    /// Freezes the current context for instantaneous input (one wheel tick)
    /// without becoming the active session. Nothing is held, so nothing can
    /// leak or block other sources, and `isValid` still rejects it after a reset.
    func transientAdmission(
        _ proposed: GestureInputSource
    ) -> GestureInputAdmission? {
        lock.lock()
        defer { lock.unlock() }
        guard drawInputsEnabled || proposed.isTouchDevice,
              drainingSource == nil,
              activeAdmission == nil
        else {
            return nil
        }
        return makeAdmissionLocked(proposed)
    }

    private func makeAdmissionLocked(
        _ proposed: GestureInputSource
    ) -> GestureInputAdmission? {
        guard let currentContext, currentContext.accepts(proposed) else {
            return nil
        }
        nextAdmissionID &+= 1
        pointerReturnID = proposed.isTouchDevice ? nil : nextAdmissionID
        return GestureInputAdmission(
            id: nextAdmissionID,
            epoch: epoch(for: proposed),
            source: proposed,
            context: currentContext
        )
    }

    func admission(for source: GestureInputSource) -> GestureInputAdmission? {
        lock.lock()
        defer { lock.unlock() }
        guard activeAdmission?.source == source else { return nil }
        return activeAdmission
    }

    func release(_ completed: GestureInputAdmission) {
        lock.lock()
        defer { lock.unlock() }
        guard activeAdmission?.id == completed.id,
              activeAdmission?.source == completed.source
        else {
            return
        }
        activeAdmission = nil
    }

    /// A completed drawing still owns the physical hold. A dwell competes
    /// with the tap's release and cancellation under the same lock. Keep the
    /// pointer return valid for a dwell, unlike an interrupted input.
    @discardableResult
    func drainModifier(_ key: GestureModifierKey, dwellAdmissionID: UInt64? = nil) -> Bool {
        lock.withLock {
            guard let activeAdmission, activeAdmission.source == .modifier(key) else { return false }
            if let dwellAdmissionID {
                guard activeAdmission.id == dwellAdmissionID,
                      dwellAdmissionID > cancelledModifierThrough else { return false }
            } else {
                pointerReturnID = nil
            }
            self.activeAdmission = nil
            drainingSource = .modifier(key)
            return true
        }
    }

    func releaseModifier(_ key: GestureModifierKey) {
        lock.withLock {
            if activeAdmission?.source == .modifier(key) { activeAdmission = nil }
            if drainingSource == .modifier(key) { drainingSource = nil }
        }
    }

    @discardableResult
    func interrupt(_ source: GestureInputSource) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if drainingSource == source {
            return true
        }
        guard drainingSource == nil,
              activeAdmission?.source == source
        else {
            return false
        }
        advanceEpoch(for: source)
        activeAdmission = nil
        drainingSource = source
        return true
    }

    @discardableResult
    func completeDrain(_ source: GestureInputSource) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard drainingSource == source else { return false }
        drainingSource = nil
        return true
    }

    @discardableResult
    func forceRelease(_ completed: GestureInputSource) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeAdmission?.source == completed
                || drainingSource == completed
        else {
            return false
        }
        advanceEpoch(for: completed)
        activeAdmission = nil
        drainingSource = nil
        return true
    }

    func isValid(_ admission: GestureInputAdmission) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .modifier = admission.source, !admission.context.isDiagnostic,
           admission.id <= cancelledModifierThrough { return false }
        return admission.epoch == epoch(for: admission.source)
    }

    /// Rejects new drawn-input claims and invalidates any draw admission that
    /// has already left the input-core queue but has not reached the main actor.
    /// Multitouch admissions remain valid because Accessibility is unrelated to
    /// the private touch device lifecycle.
    func disableAndInvalidateDrawInputs() {
        lock.lock()
        guard drawInputsEnabled else {
            lock.unlock()
            return
        }
        drawInputsEnabled = false
        pointerReturnID = nil
        drawEpoch &+= 1
        if let activeAdmission,
           !activeAdmission.source.isTouchDevice
        {
            self.activeAdmission = nil
        }
        if let drainingSource,
           !drainingSource.isTouchDevice
        {
            self.drainingSource = nil
        }
        lock.unlock()
    }

    func enableDrawInputs() {
        lock.lock()
        drawInputsEnabled = true
        lock.unlock()
    }

    @discardableResult
    func reset() -> Bool {
        lock.lock()
        let hadActiveAdmission =
            activeAdmission != nil || drainingSource != nil
        drawEpoch &+= 1
        pointerReturnID = nil
        multitouchEpoch &+= 1
        activeAdmission = nil
        drainingSource = nil
        lock.unlock()
        return hadActiveAdmission
    }

    private func epoch(for source: GestureInputSource) -> UInt64 {
        source.isTouchDevice ? multitouchEpoch : drawEpoch
    }

    private func advanceEpoch(for source: GestureInputSource) {
        if source.isTouchDevice {
            multitouchEpoch &+= 1
        } else {
            pointerReturnID = nil
            drawEpoch &+= 1
        }
    }
}

struct MultitouchAdmission: Equatable, Sendable {
    let sequenceID: UInt64
    let admission: GestureInputAdmission?
    let isBeginning: Bool

    var isAccepted: Bool { admission != nil }
}

/// Latches one arbitration decision for a complete physical contact sequence.
/// A rejected sequence cannot claim again after the current owner releases.
final class MultitouchSessionAdmission: @unchecked Sendable {
    private struct ActiveSequence {
        let id: UInt64
        let admission: GestureInputAdmission?
    }

    private let lock = NSLock()
    private var nextSequenceID: UInt64 = 0
    private var activeSequence: ActiveSequence?

    func process(
        _ frame: TrackpadTouchFrame,
        gate: GestureSessionGate
    ) -> MultitouchAdmission {
        let hasActiveContact = frame.contacts.contains(
            where: \.phase.isActive
        )
        lock.lock()
        defer { lock.unlock() }

        if hasActiveContact {
            if let activeSequence {
                return MultitouchAdmission(
                    sequenceID: activeSequence.id,
                    admission: activeSequence.admission,
                    isBeginning: false
                )
            }
            nextSequenceID &+= 1
            // A Magic Mouse sequence only freezes the context: fingers rest
            // on the surface while buttons and pointer serve other sources.
            let sequence = ActiveSequence(
                id: nextSequenceID,
                admission: frame.device == .magicMouse
                    ? gate.transientAdmission(.magicMouse)
                    : gate.claim(.multitouch)
            )
            activeSequence = sequence
            return MultitouchAdmission(
                sequenceID: sequence.id,
                admission: sequence.admission,
                isBeginning: true
            )
        }

        let completed = activeSequence
        activeSequence = nil
        if let admission = completed?.admission {
            gate.release(admission)
        }
        return MultitouchAdmission(
            sequenceID: completed?.id ?? nextSequenceID,
            admission: completed?.admission,
            isBeginning: false
        )
    }

    @discardableResult
    func reset() -> Bool {
        lock.lock()
        let hadActiveSequence = activeSequence != nil
        activeSequence = nil
        lock.unlock()
        return hadActiveSequence
    }
}
