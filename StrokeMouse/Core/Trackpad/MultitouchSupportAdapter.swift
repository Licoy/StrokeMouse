import CoreGraphics
import Foundation
import OSLog

enum MultitouchSupportAdapterError: Error, Equatable, Sendable {
    case frameworkUnavailable
    case missingSymbol(String)
    case deviceUnavailable
    case invalidDimensions
    case startFailed
    case invalidFrame
    case resourceUnavailable(String?)
}

extension MultitouchSupportAdapterError: CustomStringConvertible {
    var description: String {
        switch self {
        case .frameworkUnavailable:
            return "MultitouchSupport framework unavailable"
        case let .missingSymbol(symbol):
            return "Missing MultitouchSupport symbol: \(symbol)"
        case .deviceUnavailable:
            return "Multitouch device unavailable"
        case .invalidDimensions:
            return "Multitouch device returned invalid dimensions"
        case .startFailed:
            return "Multitouch device did not enter running state"
        case .invalidFrame:
            return "MultitouchSupport returned an invalid contact frame"
        case let .resourceUnavailable(detail):
            return detail.map { "Multitouch bridge resource unavailable: \($0)" }
                ?? "Multitouch bridge resource unavailable"
        }
    }
}

enum MultitouchDeviceState: Equatable, Sendable {
    case listening
    case waitingForDevices
    case degraded(MultitouchSupportAdapterError)
}

struct MultitouchDeviceObservation: Sendable {
    var waitsForDevices = false
    var willChange: @Sendable () -> Void = {}
    var didChange: @Sendable (MultitouchDeviceState) -> Void = { _ in }
}

protocol MultitouchSupportFrameSource: AnyObject, Sendable {
    func start(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void,
        devices: MultitouchDeviceObservation,
        onFailure: @escaping @Sendable (MultitouchSupportAdapterError) -> Void
    ) throws

    func stop()
}

enum MultitouchSupportBridgeProbe {
    static func verify(frameworkPath: String? = nil) throws {
        var bridgeError = SMTrackpadBridgeError()
        let succeeded = withFrameworkPath(frameworkPath) { path in
            SMTrackpadBridgeProbe(path, &bridgeError)
        }
        guard succeeded else {
            throw MultitouchSupportAdapterError(bridgeError: bridgeError)
        }
    }
}

final class MultitouchSupportAdapter: @unchecked Sendable {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.strokemouse.app",
        category: "MultitouchSupport"
    )

    private let source: MultitouchSupportFrameSource
    private let deliveryQueue: DispatchQueue
    private let lifecycleLock = NSRecursiveLock()
    private let stateLock = NSLock()

    private var generation: UInt64 = 0
    private var deviceRevision: UInt64 = 0
    private var currentDevices: MultitouchDeviceState?
    private var deviceHandler: (@Sendable (MultitouchDeviceState) -> Void)?
    private var running = false
    private var frameHandler: (@Sendable (TrackpadTouchFrame) -> Void)?
    private var failureHandler:
        (@Sendable (MultitouchSupportAdapterError) -> Void)?
    private var storedLastFailure: MultitouchSupportAdapterError?

    init(
        source: MultitouchSupportFrameSource = CMultitouchSupportFrameSource(),
        deliveryQueue: DispatchQueue = DispatchQueue(
            label: "com.strokemouse.app.multitouch.delivery"
        )
    ) {
        self.source = source
        self.deliveryQueue = deliveryQueue
    }

    var isRunning: Bool {
        stateLock.withLock { running }
    }

    var lastFailure: MultitouchSupportAdapterError? {
        stateLock.withLock { storedLastFailure }
    }

    /// While waiting, isRunning describes the active hot-plug monitor only.
    var deviceState: MultitouchDeviceState? {
        stateLock.withLock { currentDevices }
    }

    func start(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void
    ) throws {
        try start(onFrame: onFrame) { error in
            Self.logger.error("\(error.description, privacy: .public)")
        }
    }

    func start(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void,
        onFailure: @escaping @Sendable (
            MultitouchSupportAdapterError
        ) -> Void
    ) throws {
        try start(onFrame: onFrame, devices: nil, onFailure: onFailure)
    }

    /// Called at startup and every device rebuild, including listening →
    /// listening. Cancel old sequences on every notification. Changes and
    /// frames share the delivery queue; stop invalidates both.
    func start(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void,
        onDeviceChange: @escaping @Sendable (MultitouchDeviceState) -> Void,
        onFailure: @escaping @Sendable (MultitouchSupportAdapterError) -> Void
    ) throws {
        try start(onFrame: onFrame, devices: onDeviceChange, onFailure: onFailure)
    }

    private func start(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void,
        devices: (@Sendable (MultitouchDeviceState) -> Void)?,
        onFailure: @escaping @Sendable (MultitouchSupportAdapterError) -> Void
    ) throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        let startState: (
            wasRunning: Bool,
            generation: UInt64,
            failure: MultitouchSupportAdapterError?
        ) =
            stateLock.withLock {
            if let storedLastFailure {
                return (false, generation, storedLastFailure)
            }
            frameHandler = onFrame
            failureHandler = onFailure
            deviceHandler = devices
            if running { return (true, generation, nil) }
            generation &+= 1
            running = true
            return (false, generation, nil)
        }
        if let failure = startState.failure {
            throw failure
        }
        guard !startState.wasRunning else { return }
        let activeGeneration = startState.generation

        do {
            try source.start(
                onFrame: { [weak self] frame in
                    self?.enqueue(frame, generation: activeGeneration)
                },
                devices: MultitouchDeviceObservation(
                    waitsForDevices: devices != nil,
                    willChange: { [weak self] in
                        self?.invalidateFrames(generation: activeGeneration)
                    },
                    didChange: { [weak self] state in
                        self?.enqueue(state, generation: activeGeneration)
                    }
                ),
                onFailure: { [weak self] error in
                    self?.enqueue(error, generation: activeGeneration)
                }
            )
        } catch {
            let typedError = error as? MultitouchSupportAdapterError
                ?? .resourceUnavailable(String(describing: error))
            stateLock.withLock {
                guard generation == activeGeneration else { return }
                clearHandlers()
                storedLastFailure = typedError
            }
            source.stop()
            throw typedError
        }
    }

    func stop() {
        lifecycleLock.lock()

        let shouldStop = stateLock.withLock {
            guard running else { return false }
            clearHandlers()
            return true
        }
        if shouldStop {
            source.stop()
        }
        lifecycleLock.unlock()
    }

    func clearFailure() {
        stateLock.withLock {
            storedLastFailure = nil
        }
    }

    deinit {
        stop()
    }

    private func clearHandlers() {
        generation &+= 1
        running = false
        currentDevices = nil
        frameHandler = nil
        deviceHandler = nil
        failureHandler = nil
    }

    private func invalidateFrames(generation: UInt64) {
        stateLock.withLock {
            guard running, self.generation == generation else { return }
            deviceRevision &+= 1
        }
    }

    private func enqueue(_ state: MultitouchDeviceState, generation: UInt64) {
        stateLock.withLock {
            guard running, self.generation == generation else { return }
            currentDevices = state
            deviceRevision &+= 1
        }
        deliveryQueue.async { [weak self] in
            guard let self else { return }
            let handler: (@Sendable (MultitouchDeviceState) -> Void)? =
                stateLock.withLock {
                    guard self.running, self.generation == generation else { return nil }
                    return self.deviceHandler
                }
            handler?(state)
        }
    }

    private func enqueue(
        _ frame: TrackpadTouchFrame,
        generation: UInt64
    ) {
        let revision = stateLock.withLock { deviceRevision }
        deliveryQueue.async { [weak self] in
            guard let self else { return }
            let handler: (@Sendable (TrackpadTouchFrame) -> Void)? =
                stateLock.withLock {
                guard self.running, self.generation == generation,
                      self.deviceRevision == revision else {
                    return nil
                }
                return self.frameHandler
            }
            handler?(frame)
        }
    }

    private func enqueue(
        _ error: MultitouchSupportAdapterError,
        generation: UInt64
    ) {
        invalidateFrames(generation: generation)
        deliveryQueue.async { [weak self] in
            guard let self else { return }
            self.lifecycleLock.lock()
            defer { self.lifecycleLock.unlock() }
            let handler: (
                @Sendable (MultitouchSupportAdapterError) -> Void
            )? = stateLock.withLock {
                guard self.running, self.generation == generation else {
                    return nil
                }
                self.storedLastFailure = error
                let handler = self.failureHandler
                self.clearHandlers()
                return handler
            }
            guard let handler else { return }
            self.source.stop()
            handler(error)
        }
    }

}

final class CMultitouchSupportFrameSource: MultitouchSupportFrameSource,
    @unchecked Sendable
{
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.strokemouse.app",
        category: "MultitouchDevices"
    )
    private let frameworkPath: String?
    private let makeMonitor:
        (@escaping @Sendable () -> Void) -> MultitouchDeviceMonitoring
    private let lifecycleLock = NSLock()
    private var bridge: OpaquePointer?
    private var callbackBox: MultitouchSupportCallbackBox?
    private var monitor: MultitouchDeviceMonitoring?

    init(
        frameworkPath: String? = nil,
        makeMonitor: @escaping (
            @escaping @Sendable () -> Void
        ) -> MultitouchDeviceMonitoring = {
            MultitouchDeviceMonitor(onChange: $0)
        }
    ) {
        self.frameworkPath = frameworkPath
        self.makeMonitor = makeMonitor
    }

    var hasBridge: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return bridge != nil
    }

    func start(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void,
        devices: MultitouchDeviceObservation = .init(),
        onFailure: @escaping @Sendable (
            MultitouchSupportAdapterError
        ) -> Void
    ) throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard callbackBox == nil else { return }

        let box = MultitouchSupportCallbackBox(
            onFrame: onFrame,
            devices: devices,
            onFailure: onFailure
        )
        let monitor = makeMonitor { [weak self, weak box] in
            guard let box else { return }
            self?.deviceSetDidChange(box)
        }
        self.callbackBox = box
        self.monitor = monitor
        do {
            // Arm before enumerating so an attachment cannot be lost between
            // observing the empty set and starting to wait for a device.
            if devices.waitsForDevices { try monitor.start() }
            try connect(box, initial: true)
        } catch {
            stopLocked()
            throw error
        }
    }

    func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        monitor?.stop()
        monitor = nil
        destroyBridge()
        callbackBox = nil
    }

    private func deviceSetDidChange(_ box: MultitouchSupportCallbackBox) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard callbackBox === box, !box.failed else { return }
        box.suspendFrames()
        box.devices.willChange()
        destroyBridge()
        guard !box.failed else { return }
        do {
            try connect(box, initial: false)
        } catch {
            stopLocked()
            box.fail(error as? MultitouchSupportAdapterError
                ?? .resourceUnavailable(String(describing: error)))
        }
    }

    private func connect(_ box: MultitouchSupportCallbackBox, initial: Bool) throws {
        var bridgeError = SMTrackpadBridgeError()
        guard let newBridge = withFrameworkPath(frameworkPath, {
            SMTrackpadBridgeCreate($0, &bridgeError)
        }) else {
            let error = MultitouchSupportAdapterError(bridgeError: bridgeError)
            guard error == .deviceUnavailable, !initial || box.devices.waitsForDevices else {
                throw error
            }
            Self.logger.notice("Waiting for a multitouch device to connect")
            box.devices.didChange(.waitingForDevices)
            return
        }
        bridge = newBridge
        if initial && !box.devices.waitsForDevices { try monitor?.start() }
        let started = SMTrackpadBridgeStart(
            newBridge,
            multitouchFrameCallback,
            multitouchFailureCallback,
            Unmanaged.passUnretained(box).toOpaque(),
            &bridgeError
        )
        guard started else {
            throw MultitouchSupportAdapterError(bridgeError: bridgeError)
        }
        let warning = SMTrackpadBridgeWarning(newBridge)
        if Int(warning) == SMTrackpadBridgeErrorCodeNone {
            box.devices.didChange(.listening)
        } else {
            let reason = MultitouchSupportAdapterError(bridgeCode: warning)
            Self.logger.error("Multitouch partially available: \(reason.description, privacy: .public)")
            box.devices.didChange(.degraded(reason))
        }
        box.resumeFrames()
    }

    private func destroyBridge() {
        guard let bridge else { return }
        SMTrackpadBridgeDestroy(bridge)
        self.bridge = nil
    }

    deinit {
        stop()
    }
}

private final class MultitouchSupportCallbackBox: @unchecked Sendable {
    let devices: MultitouchDeviceObservation
    private let lock = NSLock()
    private var acceptingFrames = false
    private var storedFailure = false
    var failed: Bool { lock.withLock { storedFailure } }
    private let onFrame: @Sendable (TrackpadTouchFrame) -> Void
    private let onFailure:
        @Sendable (MultitouchSupportAdapterError) -> Void

    init(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void,
        devices: MultitouchDeviceObservation,
        onFailure: @escaping @Sendable (
            MultitouchSupportAdapterError
        ) -> Void
    ) {
        self.onFrame = onFrame
        self.devices = devices
        self.onFailure = onFailure
    }

    func suspendFrames() { lock.withLock { acceptingFrames = false } }
    func resumeFrames() { lock.withLock { acceptingFrames = true } }

    func receive(
        device: SMTrackpadDeviceInfo,
        timestamp: TimeInterval,
        contacts: UnsafePointer<SMTrackpadContact>?,
        count: Int
    ) {
        guard count == 0 || contacts != nil else {
            fail(.invalidFrame)
            return
        }
        var copiedContacts: [TrackpadTouchContact] = []
        copiedContacts.reserveCapacity(count)
        for index in 0..<count {
            let contact = contacts![index]
            guard let phase = TrackpadTouchPhase(bridgePhase: contact.phase)
            else {
                fail(.invalidFrame)
                return
            }
            copiedContacts.append(TrackpadTouchContact(
                id: Int(contact.identifier),
                phase: phase,
                position: CGPoint(x: contact.x, y: contact.y)
            ))
        }
        let frame = TrackpadTouchFrame(
            timestamp: timestamp,
            contacts: copiedContacts,
            device: Int(device.kind) == SMTrackpadDeviceKindMagicMouse
                ? .magicMouse
                : .trackpad,
            deviceID: device.deviceID,
            senderID: device.senderID == 0 ? nil : device.senderID,
            surfaceAspect: CGFloat(device.surfaceAspect)
        )
        lock.withLock {
            if acceptingFrames && !storedFailure { onFrame(frame) }
        }
    }

    func fail(_ error: MultitouchSupportAdapterError) {
        let first = lock.withLock {
            guard !storedFailure else { return false }
            storedFailure = true
            return true
        }
        if first { onFailure(error) }
    }
}

private let multitouchFrameCallback: SMTrackpadFrameCallback = {
    context,
    device,
    timestamp,
    contacts,
    count in
    guard let context else { return }
    Unmanaged<MultitouchSupportCallbackBox>
        .fromOpaque(context)
        .takeUnretainedValue()
        .receive(
            device: device,
            timestamp: timestamp,
            contacts: contacts,
            count: count
        )
}

private let multitouchFailureCallback: SMTrackpadFailureCallback = {
    context,
    code in
    guard let context else { return }
    Unmanaged<MultitouchSupportCallbackBox>
        .fromOpaque(context)
        .takeUnretainedValue()
        .fail(MultitouchSupportAdapterError(bridgeCode: code))
}

private extension TrackpadTouchPhase {
    init?(bridgePhase: SMTrackpadContactPhase) {
        switch Int(bridgePhase) {
        case SMTrackpadContactPhaseBegan:
            self = .began
        case SMTrackpadContactPhaseMoved:
            self = .moved
        case SMTrackpadContactPhaseResting:
            self = .resting
        case SMTrackpadContactPhaseEnded:
            self = .ended
        case SMTrackpadContactPhaseCancelled:
            self = .cancelled
        default:
            return nil
        }
    }
}

private extension MultitouchSupportAdapterError {
    init(bridgeError: SMTrackpadBridgeError) {
        self.init(
            bridgeCode: bridgeError.code,
            detail: bridgeError.detail.map(String.init(cString:))
        )
    }

    init(
        bridgeCode: SMTrackpadBridgeErrorCode,
        detail: String? = nil
    ) {
        switch Int(bridgeCode) {
        case SMTrackpadBridgeErrorCodeFrameworkUnavailable:
            self = .frameworkUnavailable
        case SMTrackpadBridgeErrorCodeMissingSymbol:
            self = .missingSymbol(detail ?? "<unknown>")
        case SMTrackpadBridgeErrorCodeDeviceUnavailable:
            self = .deviceUnavailable
        case SMTrackpadBridgeErrorCodeInvalidDimensions:
            self = .invalidDimensions
        case SMTrackpadBridgeErrorCodeStartFailed:
            self = .startFailed
        case SMTrackpadBridgeErrorCodeInvalidFrame:
            self = .invalidFrame
        default:
            self = .resourceUnavailable(detail)
        }
    }
}

private func withFrameworkPath<Result>(
    _ frameworkPath: String?,
    _ body: (UnsafePointer<CChar>?) -> Result
) -> Result {
    guard let frameworkPath else {
        return body(nil)
    }
    return frameworkPath.withCString(body)
}

private extension NSLock {
    func withLock<Result>(_ body: () -> Result) -> Result {
        lock()
        defer { unlock() }
        return body()
    }
}
