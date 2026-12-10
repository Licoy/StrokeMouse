import CoreGraphics
import Foundation

enum TrackpadTouchPhase: Sendable {
    case began
    case moved
    case resting
    case ended
    case cancelled

    var isActive: Bool {
        switch self {
        case .began, .moved, .resting:
            return true
        case .ended, .cancelled:
            return false
        }
    }
}

struct TrackpadTouchContact: Equatable, Sendable {
    let id: Int
    let phase: TrackpadTouchPhase
    let position: CGPoint
}

enum MultitouchDeviceKind: Equatable, Sendable {
    case trackpad
    case magicMouse
}

struct TrackpadTouchFrame: Equatable, Sendable {
    let timestamp: TimeInterval
    let contacts: [TrackpadTouchContact]
    let device: MultitouchDeviceKind
    /// Sensor surface height divided by width.
    let surfaceAspect: CGFloat
    /// Contacts that are parked and take no part in the current gesture;
    /// only populated for Magic Mouse.
    let restingContacts: [TrackpadTouchContact]

    init(
        timestamp: TimeInterval,
        contacts: [TrackpadTouchContact],
        device: MultitouchDeviceKind = .trackpad,
        surfaceAspect: CGFloat = 1,
        restingContacts: [TrackpadTouchContact] = []
    ) {
        self.timestamp = timestamp
        self.contacts = contacts
        self.device = device
        self.surfaceAspect = surfaceAspect
        self.restingContacts = restingContacts
    }
}

enum TrackpadSwipeDirection: Equatable, Sendable {
    case up
    case down
    case left
    case right
}

enum TrackpadPinchDirection: Equatable, Sendable {
    case inward
    case outward
}

enum TrackpadRotationDirection: Equatable, Sendable {
    case clockwise
    case counterclockwise
}

enum TrackpadGestureClassification: Equatable, Sendable {
    case tap(fingers: Int)
    case swipe(fingers: Int, direction: TrackpadSwipeDirection)
    case pinch(fingers: Int, direction: TrackpadPinchDirection)
    case rotate(fingers: Int, direction: TrackpadRotationDirection)
}

enum TrackpadGestureRejection: Equatable, Sendable {
    case invalidFrame
    case interrupted
    case contactSetChanged
    case landingSpreadExceeded
    case formingTimedOut
    case releaseTimedOut
    case durationExceeded
    case unsupported
    case ambiguous
    /// The trackpad was physically pressed: a click or an app drag, never a
    /// touch gesture.
    case physicallyPressed
}

enum TrackpadClassifierEvent: Equatable, Sendable {
    case recognized(TrackpadGestureClassification)
    case rejected(TrackpadGestureRejection)
}

struct TrackpadGestureMetrics: Equatable, Sendable {
    let fingerCount: Int
    let duration: TimeInterval
    let translationX: CGFloat
    let translationY: CGFloat
    let scale: CGFloat
    let rotationRadians: CGFloat
    let strongestToSecondRatio: CGFloat?
}

struct TrackpadRecognitionPolicy: Equatable, Sendable {
    var stableContactDuration: TimeInterval = 0.060
    var formingTimeout: TimeInterval = 0.180
    var maximumLandingSpread: TimeInterval = 0.100
    var groupedReleaseDuration: TimeInterval = 0.120
    var maximumGestureDuration: TimeInterval = 2.0
    /// Covers staggered landing and release of four or five fingers.
    var maximumTapDuration: TimeInterval = 0.300
    var maximumTapTravel: CGFloat = 0.025
    /// Contacts may shift slightly while the press itself flattens them.
    var maximumPressTravel: CGFloat = 0.03
    var minimumSwipeDistance: CGFloat = 0.12
    var swipeAxisRatio: CGFloat = 1.5
    var minimumBaselineRadius: CGFloat = 0.03
    var minimumScaleChange: CGFloat = 0.18
    var minimumRotationRadians: CGFloat = .pi / 12
    var dominanceRatio: CGFloat = 1.30
    var maximumTranslationResidual: CGFloat = 0.45
    var maximumSimilarityResidual: CGFloat = 0.30
    /// Finger counts a contact sequence may hold to form a session.
    var sessionFingerRange: ClosedRange<Int> = 2...5
    /// Finger counts that may lock the contact set once stable. A lone Magic
    /// Mouse finger must not lock: the second finger of a gesture lands later.
    var lockFingerRange: ClosedRange<Int> = 2...5
    var tapFingerRange: ClosedRange<Int> = 3...5
    var swipeFingerRange: ClosedRange<Int> = 3...5
    /// Finger counts allowed to pinch or rotate.
    var transformFingerRange: ClosedRange<Int> = 2...5
    var allowsRotation = true

    /// Magic Mouse: coordinates are in surface-width units, fingers rest on
    /// the surface while the mouse is held, and one finger only serves TipTap.
    static let magicMouse: Self = {
        var policy = Self()
        policy.sessionFingerRange = 1...4
        policy.lockFingerRange = 2...4
        policy.tapFingerRange = 1...4
        policy.swipeFingerRange = 2...4
        policy.transformFingerRange = 2...2
        policy.allowsRotation = false
        policy.maximumLandingSpread = 0.16
        policy.formingTimeout = 0.25
        // The last of up to 0.16 s of staggered landings plus this stays
        // inside the forming timeout, and a second finger that lands late
        // is not mistaken for a changed contact set.
        policy.stableContactDuration = 0.09
        policy.groupedReleaseDuration = 0.15
        policy.maximumTapDuration = 0.40
        policy.maximumTapTravel = 0.04
        policy.minimumSwipeDistance = 0.10
        return policy
    }()
}
