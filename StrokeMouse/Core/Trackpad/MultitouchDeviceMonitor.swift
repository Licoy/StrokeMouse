import Foundation
import IOKit

protocol MultitouchDeviceMonitoring: AnyObject, Sendable {
    func start()
    func stop()
}

/// Reports changes of the multitouch device set (Bluetooth mice appear and
/// disappear across sleep/wake) through public IOKit matching notifications.
/// Bursts of notifications are coalesced into one `onChange` call.
final class MultitouchDeviceMonitor: MultitouchDeviceMonitoring,
    @unchecked Sendable
{
    static let defaultDebounce: TimeInterval = 0.5

    private final class NotificationContext {
        weak var monitor: MultitouchDeviceMonitor?
        var isPrimed = false
    }

    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private let ioQueue = DispatchQueue(
        label: "com.strokemouse.app.multitouch.device-monitor"
    )
    private let callbackQueue = DispatchQueue(
        label: "com.strokemouse.app.multitouch.device-monitor.callback"
    )
    private let stateLock = NSLock()
    private var isRunning = false
    private var pendingChange: DispatchWorkItem?
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var context: Unmanaged<NotificationContext>?

    init(
        debounce: TimeInterval = MultitouchDeviceMonitor.defaultDebounce,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.debounce = debounce
        self.onChange = onChange
    }

    func start() {
        stateLock.lock()
        guard !isRunning else {
            stateLock.unlock()
            return
        }
        isRunning = true
        stateLock.unlock()
        ioQueue.sync { armNotifications() }
    }

    /// Never waits for `onChange`, so it is safe under the caller's own lock.
    func stop() {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        isRunning = false
        pendingChange?.cancel()
        pendingChange = nil
        stateLock.unlock()
        ioQueue.sync { disarmNotifications() }
    }

    /// Entry point for every device-set notification; also the injection
    /// point for tests, which do not have IOKit notifications to hand.
    func deviceSetDidChange() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isRunning else { return }
        pendingChange?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let shouldFire = self.isRunning
            self.pendingChange = nil
            self.stateLock.unlock()
            if shouldFire {
                self.onChange()
            }
        }
        pendingChange = work
        callbackQueue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    deinit {
        stop()
    }

    // MARK: IOKit (ioQueue only)

    private func armNotifications() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            return
        }
        IONotificationPortSetDispatchQueue(port, ioQueue)
        let context = Unmanaged.passRetained(NotificationContext())
        context.takeUnretainedValue().monitor = self

        var armed: [io_iterator_t] = []
        for notification in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let status = IOServiceAddMatchingNotification(
                port,
                notification,
                IOServiceMatching("AppleMultitouchDevice"),
                multitouchDeviceNotificationCallback,
                context.toOpaque(),
                &iterator
            )
            guard status == KERN_SUCCESS else { continue }
            // Draining is what arms the notification; devices that already
            // exist at this point are not a change.
            Self.drain(iterator)
            armed.append(iterator)
        }
        context.takeUnretainedValue().isPrimed = true
        self.port = port
        self.iterators = armed
        self.context = context
    }

    private func disarmNotifications() {
        for iterator in iterators {
            IOObjectRelease(iterator)
        }
        iterators = []
        if let port {
            IONotificationPortSetDispatchQueue(port, nil)
            IONotificationPortDestroy(port)
        }
        port = nil
        context?.release()
        context = nil
    }

    fileprivate static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            IOObjectRelease(service)
        }
    }

    fileprivate static func handle(
        context: UnsafeMutableRawPointer?,
        iterator: io_iterator_t
    ) {
        guard let context else { return }
        let box = Unmanaged<NotificationContext>
            .fromOpaque(context)
            .takeUnretainedValue()
        drain(iterator)
        if box.isPrimed {
            box.monitor?.deviceSetDidChange()
        }
    }
}

private func multitouchDeviceNotificationCallback(
    context: UnsafeMutableRawPointer?,
    iterator: io_iterator_t
) {
    MultitouchDeviceMonitor.handle(context: context, iterator: iterator)
}
