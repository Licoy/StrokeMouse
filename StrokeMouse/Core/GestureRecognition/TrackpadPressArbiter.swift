import CoreGraphics
import Foundation

/// The physical button behind a press edge.
enum TrackpadPressButton: Equatable, Sendable {
    case left
    case right
}

/// A physical press made while a grouped set of fingers rested on the trackpad.
struct TrackpadPress: Equatable, Sendable {
    let sequenceID: UInt64
    let fingers: Int
    let centroid: CGPoint
    var device: MultitouchDeviceKind = .trackpad
}

enum TrackpadPressResolution: Equatable, Sendable {
    /// No finger is on the trackpad: an ordinary pointer click.
    case unrelated
    /// The sequence was pressed, but the press is not an armed click gesture.
    case observed
    case click(TrackpadPress)
}

/// Correlates left-button edges with the current contact sequence.
///
/// Frames are recorded on the runtime input queue; `press` runs on the click
/// tap thread, so every entry point only takes this lock.
final class TrackpadPressArbiter: @unchecked Sendable {
    private struct Sequence {
        let id: UInt64
        let landedAt: TimeInterval
        var lastLandingAt: TimeInterval
        var active: [Int: CGPoint]
        var origins: [Int: CGPoint]
        var maximumTravel: CGFloat = 0
        var hasLifted = false
        var armedFingerCounts: Set<Int> = []
        var wasPressed = false
        var device: MultitouchDeviceKind = .trackpad
        /// Magic Mouse only: parked fingers that still touch the surface.
        var resting: [CGPoint] = []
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
        let active = Dictionary(
            frame.contacts.filter(\.phase.isActive).map {
                ($0.id, $0.position)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        return lock.withLock {
            guard !active.isEmpty else {
                let wasPressed = sequence?.id == sequenceID
                    && sequence?.wasPressed == true
                sequence = nil
                return wasPressed
            }
            guard var current = sequence, current.id == sequenceID else {
                sequence = Sequence(
                    id: sequenceID,
                    landedAt: frame.timestamp,
                    lastLandingAt: frame.timestamp,
                    active: active,
                    origins: active,
                    device: frame.device,
                    resting: frame.restingContacts.map(\.position)
                )
                return false
            }
            if current.active.keys.contains(where: { active[$0] == nil }) {
                current.hasLifted = true
            }
            for (id, point) in active {
                if let origin = current.origins[id] {
                    current.maximumTravel = max(
                        current.maximumTravel,
                        hypot(point.x - origin.x, point.y - origin.y)
                    )
                } else {
                    current.origins[id] = point
                    current.lastLandingAt = frame.timestamp
                }
            }
            current.active = active
            current.resting = frame.restingContacts.map(\.position)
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

    /// Classifies a button down. Every press marks its sequence so the lift
    /// never also yields a tap; only an armed contact set may become a click,
    /// and only when the tap can swallow the edge.
    ///
    /// Trackpad: left button only, and the fingers must be grouped, resting
    /// and unmoved. Magic Mouse: either button, and only the number of
    /// fingers on the surface at that instant counts, because fingers briefly
    /// leave and return while the mouse is pressed.
    func press(
        button: TrackpadPressButton = .left,
        canSwallow: Bool
    ) -> TrackpadPressResolution {
        lock.withLock {
            guard var current = sequence else { return .unrelated }
            if current.device == .trackpad, button == .right {
                // A two-finger secondary click belongs to the system.
                return .unrelated
            }
            current.wasPressed = true
            sequence = current
            if current.device == .magicMouse {
                let surface = Array(current.active.values) + current.resting
                let fingers = surface.count
                guard canSwallow,
                      current.armedFingerCounts.contains(fingers)
                else {
                    return .observed
                }
                return .click(TrackpadPress(
                    sequenceID: current.id,
                    fingers: fingers,
                    centroid: Self.centroid(of: surface),
                    device: .magicMouse
                ))
            }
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
            return .click(TrackpadPress(
                sequenceID: current.id,
                fingers: fingers,
                centroid: Self.centroid(of: Array(current.active.values))
            ))
        }
    }

    private static func centroid(of points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        let sum = points.reduce(CGPoint.zero) {
            CGPoint(x: $0.x + $1.x, y: $0.y + $1.y)
        }
        return CGPoint(
            x: sum.x / CGFloat(points.count),
            y: sum.y / CGFloat(points.count)
        )
    }

    func reset() {
        lock.withLock { sequence = nil }
    }
}
