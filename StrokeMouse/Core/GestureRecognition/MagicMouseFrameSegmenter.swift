import CoreGraphics
import Foundation

struct MagicMouseSegmenterPolicy: Equatable, Sendable {
    var restingMinimumDuration: TimeInterval = 0.30
    /// Distances use units of sensor width on both axes.
    var restingMaximumTravel: CGFloat = 0.03
    var unhideDelay: TimeInterval = 0.5
}

/// Splits one physical Magic Mouse contact stream into gestures. A resting
/// hand stays available to the press arbiter, but its fingers do not join
/// the gesture performed by a newly landed finger.
struct MagicMouseFrameSegmenter: Sendable {
    private struct Track {
        let origin: CGPoint
        let downAt: TimeInterval
        var position: CGPoint
        var maximumTravel: CGFloat = 0

        mutating func move(to point: CGPoint) {
            position = point
            maximumTravel = max(
                maximumTravel, hypot(point.x - origin.x, point.y - origin.y)
            )
        }
    }

    let policy: MagicMouseSegmenterPolicy
    private var tracks: [Int: Track] = [:]
    private var hidden: Set<Int> = []
    private var visible: [Int: CGPoint] = [:]
    private var visibleLiftedAt: TimeInterval?

    init(policy: MagicMouseSegmenterPolicy = .init()) {
        self.policy = policy
    }

    mutating func reset() {
        self = Self(policy: policy)
    }

    mutating func process(_ frame: TrackpadTouchFrame) -> [TrackpadTouchFrame] {
        let contacts = correctedContacts(frame)
        let hiddenBefore = hidden
        let landed = updateTracks(contacts, at: frame.timestamp)
        if tracks.isEmpty {
            reset()
            return [frame.segment(contacts.filter { !hiddenBefore.contains($0.id) })]
        }

        if hidden.contains(where: { id in
            guard let track = tracks[id] else { return false }
            return track.maximumTravel > policy.restingMaximumTravel
        }) {
            return [exposeMovingFingers(contacts, frame: frame)]
        }
        if landed, canParkVisibleFingers(at: frame.timestamp) {
            return beginSegment(contacts, frame: frame)
        }
        if !landed, visible.isEmpty, !hidden.isEmpty,
           let liftedAt = visibleLiftedAt,
           frame.timestamp - liftedAt >= policy.unhideDelay - 1e-9 {
            let revived = hiddenContacts(phase: .began)
            hidden.removeAll()
            return [commit(frame.segment(revived))]
        }

        let participants = contacts.filter {
            !hidden.contains($0.id) && !hiddenBefore.contains($0.id)
        }
        // Report the last visible lift once, then suppress stationary updates
        // until the next finger lands or the parked hand becomes visible.
        guard !visible.isEmpty || participants.contains(where: \.phase.isActive) else {
            return []
        }
        return [commit(frame.segment(participants, resting: hiddenContacts()))]
    }

    private func correctedContacts(_ frame: TrackpadTouchFrame) -> [TrackpadTouchContact] {
        frame.contacts.map { contact in
            // Lift coordinates can jump as a finger rolls off the sensor.
            let last = contact.phase.isActive ? nil : tracks[contact.id]?.position
            return TrackpadTouchContact(
                id: contact.id,
                phase: contact.phase,
                position: last ?? CGPoint(
                    x: contact.position.x, y: contact.position.y * frame.surfaceAspect
                )
            )
        }
    }

    private mutating func updateTracks(
        _ contacts: [TrackpadTouchContact], at timestamp: TimeInterval
    ) -> Bool {
        var active: Set<Int> = []
        var landed = false
        for contact in contacts where contact.phase.isActive {
            active.insert(contact.id)
            if tracks[contact.id] != nil {
                tracks[contact.id]?.move(to: contact.position)
            } else {
                tracks[contact.id] = Track(
                    origin: contact.position, downAt: timestamp, position: contact.position
                )
                landed = true
            }
        }
        tracks = tracks.filter { active.contains($0.key) }
        hidden.formIntersection(active)
        return landed
    }

    private func canParkVisibleFingers(at timestamp: TimeInterval) -> Bool {
        let remaining = visible.keys.compactMap { tracks[$0] }
        guard !remaining.isEmpty || !hidden.isEmpty else { return false }
        return remaining.allSatisfy {
            timestamp - $0.downAt >= policy.restingMinimumDuration
                && $0.maximumTravel <= policy.restingMaximumTravel
        }
    }

    private mutating func beginSegment(
        _ contacts: [TrackpadTouchContact], frame: TrackpadTouchFrame
    ) -> [TrackpadTouchFrame] {
        var output: [TrackpadTouchFrame] = []
        if !visible.isEmpty {
            // Cancel before the empty boundary. A quiet lift here would turn
            // a resting hand into a tap.
            output.append(frame.segment(cancelledContacts()))
            output.append(frame.segment([]))
            hidden.formUnion(visible.keys.filter { tracks[$0] != nil })
        }
        let participants = contacts.filter { $0.phase.isActive && !hidden.contains($0.id) }
        output.append(commit(frame.segment(participants, resting: hiddenContacts())))
        return output
    }

    private mutating func exposeMovingFingers(
        _ contacts: [TrackpadTouchContact], frame: TrackpadTouchFrame
    ) -> TrackpadTouchFrame {
        // Cancel all prior participants, even one that disappeared from this
        // physical frame without an explicit lift.
        let exposed = contacts.filter { $0.phase.isActive && visible[$0.id] == nil }
        let output = frame.segment(exposed + cancelledContacts())
        hidden.removeAll()
        return commit(output)
    }

    private func cancelledContacts() -> [TrackpadTouchContact] {
        visible.sorted { $0.key < $1.key }.map { id, point in
            TrackpadTouchContact(id: id, phase: .cancelled, position: point)
        }
    }

    private func hiddenContacts(phase: TrackpadTouchPhase = .resting) -> [TrackpadTouchContact] {
        hidden.sorted().compactMap { id in
            tracks[id].map { TrackpadTouchContact(id: id, phase: phase, position: $0.position) }
        }
    }

    private mutating func commit(_ frame: TrackpadTouchFrame) -> TrackpadTouchFrame {
        visible.removeAll(keepingCapacity: true)
        for contact in frame.contacts where contact.phase.isActive {
            visible[contact.id] = contact.position
        }
        visibleLiftedAt = visible.isEmpty && !hidden.isEmpty ? frame.timestamp : nil
        return frame
    }
}

private extension TrackpadTouchFrame {
    func segment(
        _ contacts: [TrackpadTouchContact], resting: [TrackpadTouchContact] = []
    ) -> Self {
        Self(
            timestamp: timestamp,
            contacts: contacts,
            device: device,
            deviceID: deviceID,
            senderID: senderID,
            surfaceAspect: surfaceAspect,
            restingContacts: resting
        )
    }
}
