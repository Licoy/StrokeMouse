import Foundation

/// The input-core queue owns processing. The lock also covers resets from
/// lifecycle callbacks. A contact ID is local to one physical device.
final class MultitouchFrameConditioner: @unchecked Sendable {
    private struct Source: Hashable {
        let kind: MultitouchDeviceKind
        let id: UInt64

        init(_ frame: TrackpadTouchFrame) {
            kind = frame.device
            id = frame.deviceID
        }
    }

    private let lock = NSLock()
    private var owner: Source?
    private var ignoredUntilLift: Set<Source> = []
    private var segmenter = MagicMouseFrameSegmenter()

    /// Pass the demand for this device (enabled profiles or diagnostics)
    /// before attempting admission. An unconfigured resting hand must not
    /// claim the stream. An already accepted sequence keeps its frozen policy.
    func process(
        _ frame: TrackpadTouchFrame, isEnabled: Bool = true
    ) -> [TrackpadTouchFrame] {
        lock.lock()
        defer { lock.unlock() }
        let source = Source(frame)
        let active = frame.contacts.contains(where: \.phase.isActive)
        if ignoredUntilLift.contains(source) {
            if !active { ignoredUntilLift.remove(source) }
            return []
        }
        if owner != source {
            guard active else { return [] }
            guard owner == nil, isEnabled else {
                // A suffix from a competing device must never become a tap
                // when the previous owner lifts.
                ignoredUntilLift.insert(source)
                return []
            }
            owner = source
        }
        let output = frame.device == .magicMouse ? segmenter.process(frame) : [frame]
        if !active { owner = nil }
        return output
    }

    /// Call when admission or scope rejects the sequence and runtime state
    /// has been cleared. Do not manufacture a lift for the classifier.
    func discardSequence(from frame: TrackpadTouchFrame) {
        lock.withLock {
            let source = Source(frame)
            guard owner == source else { return }
            owner = nil
            segmenter.reset()
            ignoredUntilLift.insert(source)
        }
    }

    func reset() {
        lock.withLock {
            owner = nil
            ignoredUntilLift.removeAll()
            segmenter.reset()
        }
    }
}
