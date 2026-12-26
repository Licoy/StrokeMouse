import CoreGraphics
import Foundation

/// A physical press made while fingers rested on a multitouch surface.
struct TrackpadPress: Equatable, Sendable {
    let sequenceID: UInt64
    let fingers: Int
    let centroid: CGPoint
    var device: MultitouchDeviceKind = .trackpad
    var deviceID: UInt64 = 0
}

enum TrackpadPressResolution: Equatable, Sendable {
    /// No live sequence on the corresponding device.
    case unrelated
    /// The sequence was pressed, but the press is not an armed click gesture.
    case observed
    case click(TrackpadPress)
}

/// Correlates physical button edges with the current contact sequence.
///
/// Frames are recorded on the runtime input queue; `press` runs on the click
/// tap thread, so every entry point only takes this lock.
final class TrackpadPressArbiter: @unchecked Sendable {
    private struct Sequence {
        let id: UInt64
        let device: MultitouchDeviceKind
        let deviceID: UInt64
        var senderID: UInt64?
        let landedAt: TimeInterval
        var lastLandingAt: TimeInterval
        var active: [Int: CGPoint]
        var origins: [Int: CGPoint]
        var maximumTravel: CGFloat = 0
        var hasLifted = false
        var armedFingerCounts: Set<Int> = []
        var wasPressed = false

        mutating func updateTrackpadContacts(
            _ contacts: [Int: CGPoint], timestamp: TimeInterval
        ) {
            if active.keys.contains(where: { contacts[$0] == nil }) {
                hasLifted = true
            }
            for (id, point) in contacts {
                if let origin = origins[id] {
                    maximumTravel = max(
                        maximumTravel,
                        hypot(point.x - origin.x, point.y - origin.y)
                    )
                } else {
                    origins[id] = point
                    lastLandingAt = timestamp
                }
            }
            active = contacts
        }
    }

    private static let timeTolerance: TimeInterval = 1e-9

    private let policy: TrackpadRecognitionPolicy
    private let lock = NSLock()
    private var sequence: Sequence?

    init(policy: TrackpadRecognitionPolicy = .init()) {
        self.policy = policy
    }

    /// Returns whether the frame's sequence has been physically pressed. The
    /// release frame still reports it so the lift can reject a tap.
    func record(_ frame: TrackpadTouchFrame, sequenceID: UInt64) -> Bool {
        var active = Dictionary(
            frame.contacts.filter(\.phase.isActive).map {
                ($0.id, $0.position)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        // Parked fingers count towards a press, but cannot keep an ended
        // gesture armed. Count each physical contact at most once.
        if frame.device == .magicMouse, !active.isEmpty {
            for contact in frame.restingContacts where contact.phase.isActive {
                active[contact.id] = contact.position
            }
        }
        return lock.withLock {
            guard !active.isEmpty else {
                let wasPressed = sequence?.id == sequenceID
                    && sequence?.device == frame.device
                    && sequence?.deviceID == frame.deviceID
                    && sequence?.wasPressed == true
                sequence = nil
                return wasPressed
            }
            guard var current = sequence, current.id == sequenceID,
                  current.device == frame.device, current.deviceID == frame.deviceID
            else {
                sequence = Sequence(
                    id: sequenceID,
                    device: frame.device,
                    deviceID: frame.deviceID,
                    senderID: frame.senderID,
                    landedAt: frame.timestamp,
                    lastLandingAt: frame.timestamp,
                    active: active,
                    origins: frame.device == .trackpad ? active : [:]
                )
                return false
            }
            if current.device == .magicMouse {
                // Losing identity must not transfer an armed press to a new sender.
                if current.senderID != frame.senderID { current.senderID = nil }
                current.active = active
            } else {
                current.updateTrackpadContacts(active, timestamp: frame.timestamp)
            }
            sequence = current
            return current.wasPressed
        }
    }

    /// Finger counts whose press the target application turns into a click
    /// gesture. Set once the sequence's target is known.
    func arm(sequenceID: UInt64, fingerCounts: Set<Int>) {
        lock.withLock {
            guard sequence?.id == sequenceID else { return }
            sequence?.armedFingerCounts = fingerCounts
        }
    }

    /// Classifies a left-button down. Every press marks its sequence so the
    /// lift never also yields a tap; only a grouped, resting, armed contact
    /// set may become a click, and only when the tap can swallow the edge.
    func press(canSwallow: Bool) -> TrackpadPressResolution {
        lock.withLock {
            guard var current = sequence, current.device == .trackpad else {
                return .unrelated
            }
            current.wasPressed = true
            sequence = current
            let fingers = current.active.count
            guard canSwallow,
                  current.armedFingerCounts.contains(fingers),
                  !current.hasLifted,
                  current.lastLandingAt - current.landedAt
                      <= policy.maximumLandingSpread + Self.timeTolerance,
                  current.maximumTravel <= policy.maximumPressTravel
            else {
                return .observed
            }
            return Self.click(current)
        }
    }

    /// Either button can press a Magic Mouse. Unlike a trackpad, parked
    /// fingers may leave and return, so use the current surface count.
    func pressMagicMouse(senderID: UInt64, canSwallow: Bool) -> TrackpadPressResolution {
        lock.withLock {
            guard senderID != 0, var current = sequence,
                  current.device == .magicMouse, current.senderID == senderID
            else { return .unrelated }
            current.wasPressed = true
            sequence = current
            let fingers = current.active.count
            guard canSwallow, (2...4).contains(fingers),
                  current.armedFingerCounts.contains(fingers)
            else { return .observed }
            return Self.click(current)
        }
    }

    private static func click(_ current: Sequence) -> TrackpadPressResolution {
        let fingers = current.active.count
        let sum = current.active.values.reduce(CGPoint.zero) {
            CGPoint(x: $0.x + $1.x, y: $0.y + $1.y)
        }
        return .click(TrackpadPress(
            sequenceID: current.id,
            fingers: fingers,
            centroid: CGPoint(x: sum.x / CGFloat(fingers), y: sum.y / CGFloat(fingers)),
            device: current.device,
            deviceID: current.deviceID
        ))
    }

    func reset() {
        lock.withLock { sequence = nil }
    }
}
