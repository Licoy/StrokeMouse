import ApplicationServices
import AppKit
import CoreGraphics
import Foundation
import OSLog

/// Active CGEventTap wrapper that reserves configured trigger-button gestures.
///
/// Important design constraints (esp. macOS 14):
/// - Use `.defaultTap` only for trigger down/up (plus left down/up while a
///   secondary action or left-click combination is configured, and wheel ticks
///   while a wheel combination is configured). Continuous movement must bypass
///   the filtering tap so macOS can update the cursor independently of this process.
/// - Wheel combinations move the whole tap to the HID layer, ahead of session-level
///   scroll utilities, and fall back to the session layer if HID is refused.
/// - Run the tap on a dedicated CFRunLoop thread so main-thread UI work cannot stall
///   cursor delivery.
final class MouseEventTap: @unchecked Sendable {
    private final class CallbackContext {
        weak var owner: MouseEventTap?

        init(owner: MouseEventTap) {
            self.owner = owner
        }
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.strokemouse.app",
        category: "MouseEventTap"
    )

    struct Sample {
        let location: CGPoint
        let timestamp: TimeInterval
    }

    enum EventKind {
        case buttonDown(MouseTriggerButton, CGPoint)
        case buttonUp(MouseTriggerButton, CGPoint)
        /// Left button pressed while this trigger's chord-capable gesture is held.
        case chordClick(MouseTriggerButton)
        case scroll(MouseWheelDirection, CGPoint, CGEvent)
        case interrupted(MouseTriggerButton, CGPoint)
        case drained(MouseTriggerButton)
    }

    enum CaptureDecision: Equatable {
        case passThrough
        /// `acceptsChordClick` swallows left clicks made while this press is held.
        case capture(acceptsChordClick: Bool)
    }

    static let tapOptions: CGEventTapOptions = .defaultTap
    /// Reserve physical wheel input before session-level smooth-scroll utilities
    /// consume it and post tagged animation frames. Keep button edges in the same
    /// tap so the held-right session is armed before its first wheel event. The
    /// session layer stays as a fallback so a refused HID tap cannot take down
    /// every mouse gesture.
    static func tapLocations(includingScroll: Bool) -> [CGEventTapLocation] {
        includingScroll ? [.cghidEventTap, .cgSessionEventTap] : [.cgSessionEventTap]
    }
    static let slowCaptureDecisionMilliseconds: UInt64 = 50
    static let replayEventMarker: Int64 = 0x5354524F4B454D4F
    static let combinationReplayMarker: Int64 = 0x53544D434F4D424F
    static let combinationInspectedMarker: Int64 = 0x53544D434845434B

    /// Trigger-button edges only. All continuous movement stays outside the tap so
    /// the system updates the cursor without entering this process.
    static var eventsOfInterestMask: CGEventMask {
        let rightDown = CGEventMask(1) << CGEventType.rightMouseDown.rawValue
        let rightUp = CGEventMask(1) << CGEventType.rightMouseUp.rawValue
        let otherDown = CGEventMask(1) << CGEventType.otherMouseDown.rawValue
        let otherUp = CGEventMask(1) << CGEventType.otherMouseUp.rawValue
        return rightDown | rightUp | otherDown | otherUp
    }

    /// Left edges, installed only while some gesture has a secondary action.
    /// Left dragged events stay outside the tap like all other movement.
    static var chordClickMask: CGEventMask {
        let leftDown = CGEventMask(1) << CGEventType.leftMouseDown.rawValue
        let leftUp = CGEventMask(1) << CGEventType.leftMouseUp.rawValue
        return leftDown | leftUp
    }

    /// Buttons that arm gesture capture. Unwatched mouse input is not in the mask
    /// (left) or is ignored in `handle` (unwatched right/other).
    var watchedButtons: Set<MouseTriggerButton> {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return watchedButtonsStorage
        }
        set {
            stateLock.lock()
            watchedButtonsStorage = newValue
            stateLock.unlock()
        }
    }

    /// Read by `start()`; a running tap is reinstalled when this changes.
    var interceptsChordClicks: Bool {
        get { stateLock.withLock { interceptsChordClicksStorage } }
        set { stateLock.withLock { interceptsChordClicksStorage = newValue } }
    }

    var interceptsScroll: Bool {
        get { stateLock.withLock { interceptsScrollStorage } }
        set { stateLock.withLock { interceptsScrollStorage = newValue } }
    }
    var shouldCaptureScroll: ((MouseWheelDirection, CGPoint) -> Bool)? {
        get { stateLock.withLock { shouldCaptureScrollStorage } }
        set { stateLock.withLock { shouldCaptureScrollStorage = newValue } }
    }
    /// Set while installed at the HID layer: every device tick was already judged
    /// here before it reaches `ScrollEventTap`, so the session bridge skips it.
    var inspectsWheelAtHID: Bool {
        get { stateLock.withLock { inspectsWheelAtHIDStorage } }
        set { stateLock.withLock { inspectsWheelAtHIDStorage = newValue } }
    }
    private var interceptsScrollStorage = false
    private var inspectsWheelAtHIDStorage = false
    private var shouldCaptureScrollStorage: ((MouseWheelDirection, CGPoint) -> Bool)?
    private var installedScroll = false

    private var watchedButtonsStorage: Set<MouseTriggerButton> = [.right]
    private var interceptsChordClicksStorage = false
    private var capturedButtons: Set<MouseTriggerButton> = []
    /// Captured buttons whose session turns a left click into a chord.
    private var chordClickButtons: Set<MouseTriggerButton> = []
    /// A swallowed left down still owes its up to this tap.
    private var swallowsChordClickUp = false
    private var blockedButtonsUntilUp: Set<MouseTriggerButton> = []
    // True initially keeps the pure `handle` seam usable before a real tap is
    // installed; no system callback can exist until `start()` succeeds.
    private var acceptingEvents = true
    private var eventGeneration: UInt64 = 0
    private var onEventStorage: ((EventKind, UInt64) -> Void)?
    private var shouldCaptureStorage:
        ((MouseTriggerButton, CGPoint, CGEventFlags) -> CaptureDecision)?
    private let stateLock = NSLock()
    let magicMousePress: MagicMousePressFilter
    private let buttonStateProvider:
        @Sendable (MouseTriggerButton) -> Bool

    private let controlQueue = DispatchQueue(label: "com.strokemouse.app.eventtap.control")
    private var port: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var isRunning = false
    private var installedChordClicks = false
    private var callbackContext: Unmanaged<CallbackContext>?
    /// Signaled when the tap thread leaves `CFRunLoopRun`.
    private var threadExitSemaphore: DispatchSemaphore?

    var onEvent: ((EventKind, UInt64) -> Void)? {
        get { stateLock.withLock { onEventStorage } }
        set { stateLock.withLock { onEventStorage = newValue } }
    }
    /// Synchronous arbitration on the tap thread. A rejected down/up pair is
    /// passed through untouched, which is required when another input source
    /// owns the session or the target application has no candidate gesture.
    var shouldCapture:
        ((MouseTriggerButton, CGPoint, CGEventFlags) -> CaptureDecision)?
    {
        get { stateLock.withLock { shouldCaptureStorage } }
        set { stateLock.withLock { shouldCaptureStorage = newValue } }
    }

    var isActive: Bool {
        controlQueue.sync { isRunning }
    }

    init(
        senderIDProvider: @escaping MagicMousePressFilter.SenderIDProvider = {
            SMTrackpadEventSenderID($0)
        },
        buttonStateProvider: @escaping @Sendable (
            MouseTriggerButton
        ) -> Bool = { button in
            CGEventSource.buttonState(
                .combinedSessionState,
                button: MouseEventTap.cgMouseButton(for: button)
            )
        }
    ) {
        magicMousePress = MagicMousePressFilter(senderIDProvider: senderIDProvider)
        self.buttonStateProvider = buttonStateProvider
    }

    func start() -> Bool {
        let includesChordClicks = interceptsChordClicks
        let includesScroll = interceptsScroll
        let maskChanged = controlQueue.sync {
            isRunning && (installedChordClicks != includesChordClicks || installedScroll != includesScroll)
        }
        if maskChanged {
            stop()
        }
        return controlQueue.sync {
            guard !isRunning else { return true }
            guard AXIsProcessTrusted() else { return false }

            guard waitForThreadExitLocked() else { return false }
            stateLock.withLock {
                eventGeneration &+= 1
                capturedButtons = []
                chordClickButtons = []
                swallowsChordClickUp = false
                blockedButtonsUntilUp = []
            }

            let ready = DispatchSemaphore(value: 0)
            let exitSem = DispatchSemaphore(value: 0)
            threadExitSemaphore = exitSem
            var installed = false

            let thread = Thread { [weak self] in
                guard self != nil else {
                    ready.signal()
                    exitSem.signal()
                    return
                }
                if let self {
                    installed = self.installTapOnCurrentRunLoop(
                        includingChordClicks: includesChordClicks,
                        includingScroll: includesScroll
                    )
                }
                ready.signal()
                if installed {
                    CFRunLoopRun()
                    self?.teardownTapOnCurrentRunLoop()
                }
                exitSem.signal()
            }
            thread.name = "com.strokemouse.app.eventtap"
            thread.qualityOfService = .userInteractive
            self.thread = thread
            thread.start()

            ready.wait()
            isRunning = installed
            installedChordClicks = includesChordClicks
            installedScroll = includesScroll
            if installed { MouseCombinationScrollBridge.shared.install(self) }
            stateLock.withLock {
                acceptingEvents = installed
            }
            if !installed {
                _ = waitForThreadExitLocked()
            }
            return installed
        }
    }

    func stop() {
        MouseCombinationScrollBridge.shared.remove(self)
        controlQueue.sync {
            defer { magicMousePress.reset() }
            guard isRunning || runLoop != nil || thread != nil else { return }

            stateLock.withLock {
                acceptingEvents = false
                eventGeneration &+= 1
                capturedButtons = []
                chordClickButtons = []
                swallowsChordClickUp = false
                blockedButtonsUntilUp = []
            }
            // Disable first so WindowServer stops waiting on this filter.
            if let port {
                CGEvent.tapEnable(tap: port, enable: false)
            }
            if let runLoop {
                CFRunLoopStop(runLoop)
            }

            let didExit = waitForThreadExitLocked()
            guard didExit else {
                isRunning = false
                return
            }

            port = nil
            runLoopSource = nil
            runLoop = nil
            thread = nil
            isRunning = false
        }
    }

    deinit {
        stop()
    }

    /// Re-inject a normal click after a captured trigger press produced no gesture.
    @discardableResult
    func replayClick(button: MouseTriggerButton, location: CGPoint) -> Bool {
        guard let events = Self.makeReplayEvents(button: button, location: location) else {
            return false
        }
        DispatchQueue.main.async {
            events.down.post(tap: .cghidEventTap)
            events.up.post(tap: .cghidEventTap)
        }
        return true
    }

    func replayScroll(_ event: CGEvent) {
        Self.makeScrollReplayEvent(from: event)?.post(tap: .cgSessionEventTap)
    }

    /// A fresh event with the swallowed tick's deltas. Re-posting the original
    /// would carry the pointer location from when it was swallowed, and
    /// WindowServer applies a stale point as the pointer position.
    static func makeScrollReplayEvent(from original: CGEvent) -> CGEvent? {
        let sample = ScrollEventSample(event: original)
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: sample.isContinuous ? .pixel : .line,
            wheelCount: 2,
            wheel1: Int32(clamping: sample.lineDeltaY),
            wheel2: Int32(clamping: sample.lineDeltaX),
            wheel3: 0
        ) else {
            return nil
        }
        event.flags = sample.flags
        event.setIntegerValueField(
            .scrollWheelEventIsContinuous,
            value: sample.isContinuous ? 1 : 0
        )
        // Line, then fixed, then point, then accelerated / raw: writing an
        // earlier field can make WindowServer rewrite a later one.
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: sample.lineDeltaY)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: sample.lineDeltaX)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: sample.fixedDeltaY)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: sample.fixedDeltaX)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: sample.pointDeltaY)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: sample.pointDeltaX)
        event.setIntegerValueField(
            .scrollWheelEventAcceleratedDeltaAxis1,
            value: sample.acceleratedDeltaY
        )
        event.setIntegerValueField(
            .scrollWheelEventAcceleratedDeltaAxis2,
            value: sample.acceleratedDeltaX
        )
        event.setIntegerValueField(.scrollWheelEventRawDeltaAxis1, value: sample.rawDeltaY)
        event.setIntegerValueField(.scrollWheelEventRawDeltaAxis2, value: sample.rawDeltaX)
        event.setIntegerValueField(.eventSourceUserData, value: combinationReplayMarker)
        return event
    }

    func isCurrentEventGeneration(_ generation: UInt64) -> Bool {
        stateLock.withLock {
            acceptingEvents && eventGeneration == generation
        }
    }

    static func makeReplayEvents(
        button: MouseTriggerButton,
        location: CGPoint
    ) -> (down: CGEvent, up: CGEvent)? {
        let (downType, upType, cgButton, buttonNumber) = eventTypes(for: button)
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(
            mouseEventSource: source,
            mouseType: downType,
            mouseCursorPosition: location,
            mouseButton: cgButton
        ), let up = CGEvent(
            mouseEventSource: source,
            mouseType: upType,
            mouseCursorPosition: location,
            mouseButton: cgButton
        ) else {
            return nil
        }

        if button != .right {
            down.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
            up.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        }
        down.setIntegerValueField(.eventSourceUserData, value: replayEventMarker)
        up.setIntegerValueField(.eventSourceUserData, value: replayEventMarker)
        return (down, up)
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let interruptionBase: (
                buttons: Set<MouseTriggerButton>,
                generation: UInt64
            )? = stateLock.withLock {
                guard acceptingEvents else { return nil }
                eventGeneration &+= 1
                let interruptedButtons = capturedButtons
                capturedButtons = []
                // A swallowed left down keeps owing its up across re-enable.
                chordClickButtons = []
                if let port {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
                return (interruptedButtons, eventGeneration)
            }
            guard let interruptionBase else {
                return Unmanaged.passUnretained(event)
            }
            // A disabled filter lets presses reach the app untouched; keep it visible.
            Self.logger.error(
                "Mouse event tap disabled (\(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)); re-enabled, interrupted \(interruptionBase.buttons.count) captured button(s)"
            )
            // Sample only after re-enabling. A release before this sample is
            // observed here; one after it is delivered as the queued up edge.
            let stillPressed = Set(interruptionBase.buttons.filter {
                buttonStateProvider($0)
            })
            let interruption: [EventKind]? = stateLock.withLock {
                guard acceptingEvents,
                      eventGeneration == interruptionBase.generation
                else {
                    return nil
                }
                blockedButtonsUntilUp.formUnion(stillPressed)
                let alreadyReleased =
                    interruptionBase.buttons.subtracting(stillPressed)
                return interruptionBase.buttons.map {
                    .interrupted($0, event.location)
                } + alreadyReleased.map(EventKind.drained)
            }
            if let interruption {
                for kind in interruption {
                    onEvent?(kind, interruptionBase.generation)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Replayed short clicks must reach the target without re-arming capture.
        let marker = event.getIntegerValueField(.eventSourceUserData)
        if marker == Self.replayEventMarker || marker == Self.combinationReplayMarker {
            return Unmanaged.passUnretained(event)
        }

        // Right presses have a single owner at either tap location. An
        // unclaimed press continues through ordinary drawing arbitration.
        if type == .rightMouseDown {
            let canSwallow: Bool? = stateLock.withLock {
                guard acceptingEvents else { return nil }
                return !capturedButtons.contains(.right) && !blockedButtonsUntilUp.contains(.right)
            }
            guard let canSwallow else { return Unmanaged.passUnretained(event) }
            if magicMousePress.swallowDown(event, canSwallow: canSwallow) { return nil }
        } else if type == .rightMouseUp, magicMousePress.swallowUp(event) {
            return nil
        }

        if type == .scrollWheel {
            // Scroll enhancement consults this for every tick, combinations or not:
            // bail out on locked state before reading fields or copying.
            let current = stateLock.withLock {
                (acceptingEvents && interceptsScrollStorage, eventGeneration, shouldCaptureScrollStorage)
            }
            guard current.0, let shouldCaptureScroll = current.2 else {
                return Unmanaged.passUnretained(event)
            }
            // Trigger from untagged device/driver input. Scroll utilities may repost many
            // frames with reversed deltas; treating those as new wheel input can
            // make both physical directions execute the same combination.
            guard event.getIntegerValueField(.eventSourceUserData) == 0,
                  event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
                  event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
                  event.getIntegerValueField(.scrollWheelEventMomentumOptionPhase) == 0
            else { return Unmanaged.passUnretained(event) }
            let delta = Self.combinationWheelDirection(ScrollEventSample(event: event))
            guard delta != 0 else { return Unmanaged.passUnretained(event) }
            let direction: MouseWheelDirection = delta > 0 ? .up : .down
            guard shouldCaptureScroll(direction, event.location),
                  isCurrentEventGeneration(current.1),
                  let copy = event.copy()
            else {
                return Unmanaged.passUnretained(event)
            }
            onEvent?(.scroll(direction, event.location, copy), current.1)
            return nil
        }

        let location = event.location
        let button = resolveButton(type: type, event: event)
        var kind: EventKind?
        var deliveryGeneration: UInt64?
        var swallow = false

        stateLock.lock()
        guard acceptingEvents else {
            stateLock.unlock()
            return Unmanaged.passUnretained(event)
        }
        switch type {
        case .leftMouseDown:
            if let owner = chordClickButtons.first {
                swallowsChordClickUp = true
                kind = .chordClick(owner)
                deliveryGeneration = eventGeneration
                swallow = true
            } else {
                // A fresh press proves any up still owed was lost while the
                // tap was disabled; never swallow an unrelated click's up.
                swallowsChordClickUp = false
            }
        case .leftMouseUp:
            if swallowsChordClickUp {
                swallowsChordClickUp = false
                swallow = true
            }
        case .rightMouseDown, .otherMouseDown:
            if let button,
               watchedButtonsStorage.contains(button),
               !blockedButtonsUntilUp.contains(button)
            {
                stateLock.unlock()
                let started = DispatchTime.now()
                let decision = shouldCapture?(button, location, event.flags)
                    ?? .capture(acceptsChordClick: false)
                let milliseconds = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
                if milliseconds >= Self.slowCaptureDecisionMilliseconds {
                    // Long decisions approach WindowServer's tap timeout.
                    Self.logger.notice(
                        "Mouse capture decision took \(milliseconds) ms (button=\(String(describing: button), privacy: .public))"
                    )
                }
                stateLock.lock()
                if acceptingEvents,
                   case .capture(let acceptsChordClick) = decision,
                   !blockedButtonsUntilUp.contains(button)
                {
                    capturedButtons.insert(button)
                    if acceptsChordClick {
                        chordClickButtons.insert(button)
                    } else {
                        chordClickButtons.remove(button)
                    }
                    kind = .buttonDown(button, location)
                    deliveryGeneration = eventGeneration
                    swallow = true
                }
            }
        case .rightMouseUp, .otherMouseUp:
            if let button {
                if blockedButtonsUntilUp.remove(button) != nil {
                    kind = .drained(button)
                    deliveryGeneration = eventGeneration
                    break
                }
                if capturedButtons.remove(button) != nil {
                    chordClickButtons.remove(button)
                    kind = .buttonUp(button, location)
                    deliveryGeneration = eventGeneration
                    swallow = true
                }
            }
        default:
            break
        }
        stateLock.unlock()

        if let kind, let deliveryGeneration {
            onEvent?(kind, deliveryGeneration)
        }
        if swallow {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    static func combinationWheelDirection(_ sample: ScrollEventSample) -> Int {
        if sample.isContinuous {
            for value in [sample.fixedDeltaY, Double(sample.pointDeltaY)]
                where value.isFinite && value != 0 {
                return value > 0 ? 1 : -1
            }
        }
        return ScrollEventClassifier.axisDirection(sample, vertical: true)
    }

    // MARK: - Tap thread install

    private func installTapOnCurrentRunLoop(
        includingChordClicks: Bool,
        includingScroll: Bool
    ) -> Bool {
        if !SMTrackpadPrepareEventSender() {
            Self.logger.notice("Magic Mouse press sender unavailable; right clicks cannot be attributed")
        }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let context = Unmanaged<CallbackContext>
                .fromOpaque(refcon)
                .takeUnretainedValue()
            guard let tap = context.owner else {
                return Unmanaged.passUnretained(event)
            }
            return tap.handle(type: type, event: event)
        }

        let retainedContext = Unmanaged.passRetained(
            CallbackContext(owner: self)
        )
        let mask = Self.eventsOfInterestMask
            | (includingChordClicks ? Self.chordClickMask : 0)
            | (includingScroll ? CGEventMask(1) << CGEventType.scrollWheel.rawValue : 0)
        var created: (port: CFMachPort, location: CGEventTapLocation)?
        for location in Self.tapLocations(includingScroll: includingScroll) {
            if let eventTap = CGEvent.tapCreate(
                tap: location,
                place: .headInsertEventTap,
                options: Self.tapOptions,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: retainedContext.toOpaque()
            ) {
                created = (eventTap, location)
                break
            }
            if location == .cghidEventTap {
                Self.logger.error(
                    "HID mouse event tap creation failed; falling back to the session layer"
                )
            }
        }
        guard let created else {
            retainedContext.release()
            return false
        }
        let eventTap = created.port
        inspectsWheelAtHID = includingScroll && created.location == .cghidEventTap

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        let current = CFRunLoopGetCurrent()
        CFRunLoopAddSource(current, source, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)

        port = eventTap
        runLoopSource = source
        runLoop = current
        callbackContext = retainedContext
        return true
    }

    private func teardownTapOnCurrentRunLoop() {
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
        }
        inspectsWheelAtHID = false
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        }
        port = nil
        runLoopSource = nil
        runLoop = nil
        let retainedContext = callbackContext
        callbackContext = nil
        retainedContext?.release()
    }

    /// Caller must be on `controlQueue`.
    private func waitForThreadExitLocked() -> Bool {
        guard let threadExitSemaphore else { return true }
        // Bound wait so a stuck runloop cannot deadlock control forever.
        guard threadExitSemaphore.wait(timeout: .now() + 2.0) == .success
        else {
            Self.logger.error(
                "Mouse event-tap thread did not stop within 2 seconds"
            )
            return false
        }
        self.threadExitSemaphore = nil
        thread = nil
        return true
    }

    private func resolveButton(type: CGEventType, event: CGEvent) -> MouseTriggerButton? {
        switch type {
        case .rightMouseDown, .rightMouseUp:
            return .right
        case .otherMouseDown, .otherMouseUp:
            let number = event.getIntegerValueField(.mouseEventButtonNumber)
            switch number {
            case 2: return .middle
            case 3: return .sideBack
            case 4: return .sideForward
            default: return nil
            }
        default:
            // Left is never a trigger; it only arrives as a chord click.
            return nil
        }
    }

    private static func eventTypes(
        for button: MouseTriggerButton
    ) -> (CGEventType, CGEventType, CGMouseButton, Int64) {
        switch button {
        case .right:
            return (.rightMouseDown, .rightMouseUp, .right, 1)
        case .middle:
            return (.otherMouseDown, .otherMouseUp, .center, 2)
        case .sideBack:
            return (.otherMouseDown, .otherMouseUp, .center, 3)
        case .sideForward:
            return (.otherMouseDown, .otherMouseUp, .center, 4)
        }
    }

    private static func cgMouseButton(
        for button: MouseTriggerButton
    ) -> CGMouseButton {
        switch button {
        case .right:
            return .right
        case .middle:
            return .center
        case .sideBack:
            return CGMouseButton(rawValue: 3)!
        case .sideForward:
            return CGMouseButton(rawValue: 4)!
        }
    }
}
