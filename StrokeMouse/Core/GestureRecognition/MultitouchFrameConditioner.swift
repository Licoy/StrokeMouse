import Foundation

/// Latches one device per contact sequence and segments Magic Mouse frames.
///
/// Called only on the runtime input-core queue, which serializes every use,
/// so the lock exists to keep `reset` safe from stop paths on other queues.
final class MultitouchFrameConditioner: @unchecked Sendable {
    private let lock = NSLock()
    private var latched: MultitouchDeviceKind?
    private var segmenter = MagicMouseFrameSegmenter()

    /// Frames to feed to admission, in order. A sequence belongs to the
    /// device whose contact began it; the other device is ignored until
    /// every finger is up.
    func process(_ frame: TrackpadTouchFrame) -> [TrackpadTouchFrame] {
        lock.lock()
        defer { lock.unlock() }
        let hasActiveContact = frame.contacts.contains(where: \.phase.isActive)
        if let latched, latched != frame.device {
            return []
        }
        if latched == nil, hasActiveContact {
            latched = frame.device
        }
        let output = frame.device == .magicMouse
            ? segmenter.process(frame)
            : [frame]
        if !hasActiveContact {
            latched = nil
        }
        return output
    }

    func reset() {
        lock.lock()
        latched = nil
        segmenter.reset()
        lock.unlock()
    }
}
