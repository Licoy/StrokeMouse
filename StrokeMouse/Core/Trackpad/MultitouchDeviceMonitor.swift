import Foundation
import IOKit

protocol MultitouchDeviceMonitoring: AnyObject, Sendable {
    func start() throws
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
    private let ioQueueKey = DispatchSpecificKey<Void>()
    private let callbackQueue = DispatchQueue(
        label: "com.strokemouse.app.multitouch.device-monitor.callback"
    )
    private let stateLock = NSLock()
    private var isRunning = false
    private var changeRevision: UInt64 = 0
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
        ioQueue.setSpecific(key: ioQueueKey, value: ())
    }

    func start() throws {
        try ioQueue.sync {
            guard !isRunning else { return }
            do {
                try armNotifications()
            } catch {
                disarmNotifications()
                throw error
            }
            stateLock.withLock { isRunning = true }
        }
    }

    /// Never waits for `onChange`, so it is safe under the caller's own lock.
    func stop() {
        // The IOKit callback may release the last reference on ioQueue.
        if DispatchQueue.getSpecific(key: ioQueueKey) != nil {
            stopOnIOQueue()
        } else {
            ioQueue.sync { stopOnIOQueue() }
        }
    }

    private func stopOnIOQueue() {
        guard isRunning else { return }
        stateLock.withLock {
            isRunning = false
            changeRevision &+= 1
            pendingChange?.cancel()
            pendingChange = nil
        }
        disarmNotifications()
    }

    /// Entry point for every device-set notification; also the injection
    /// point for tests, which do not have IOKit notifications to hand.
    func deviceSetDidChange() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isRunning else { return }
        pendingChange?.cancel()
        changeRevision &+= 1
        let revision = changeRevision
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let shouldFire = self.stateLock.withLock {
                guard self.isRunning, self.changeRevision == revision else { return false }
                self.pendingChange = nil
                return true
            }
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

    private func armNotifications() throws {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            throw MultitouchSupportAdapterError.resourceUnavailable("notification-port")
        }
        self.port = port
        IONotificationPortSetDispatchQueue(port, ioQueue)
        let context = Unmanaged.passRetained(NotificationContext())
        self.context = context
        context.takeUnretainedValue().monitor = self

        for notification in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            guard let matching = IOServiceMatching("AppleMultitouchDevice") else {
                throw MultitouchSupportAdapterError.resourceUnavailable("device-matching")
            }
            var iterator: io_iterator_t = 0
            let status = IOServiceAddMatchingNotification(
                port,
                notification,
                matching,
                multitouchDeviceNotificationCallback,
                context.toOpaque(),
                &iterator
            )
            guard status == KERN_SUCCESS, iterator != IO_OBJECT_NULL else {
                throw MultitouchSupportAdapterError.resourceUnavailable(
                    "notification-\(notification)-\(status)"
                )
            }
            // Draining is what arms the notification; devices that already
            // exist at this point are not a change.
            Self.drain(iterator)
            iterators.append(iterator)
        }
        context.takeUnretainedValue().isPrimed = true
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
