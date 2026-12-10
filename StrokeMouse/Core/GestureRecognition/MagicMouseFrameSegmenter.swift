import CoreGraphics
import Foundation

struct MagicMouseSegmenterPolicy: Equatable, Sendable {
    /// A contact is parked once it has lain this long...
    var restingMinimumDuration: TimeInterval = 0.30
    /// ...without ever travelling further than this (surface-width units).
    var restingMaximumTravel: CGFloat = 0.03
    /// Hidden contacts become a gesture sequence again after this long
    /// without a new finger, so a pressed or tapped hand still has a session.
    var unhideDelay: TimeInterval = 0.5
}

/// Keeps fingers that merely rest on a Magic Mouse out of the gesture being
/// performed, so the ordinary classifier and session logic apply unchanged.
///
/// Raw frames in, zero to three virtual frames out. Hidden contacts are
/// reported through `restingContacts`; a cancelled and an empty frame precede
/// a new sequence so the classifier can never read the parked fingers as a
/// tap. Coordinates are corrected to surface-width units on both axes.
struct MagicMouseFrameSegmenter: Sendable {
    private struct Track {
        let origin: CGPoint
        let downAt: TimeInterval
        var position: CGPoint
        var maximumTravel: CGFloat = 0
    }

    let policy: MagicMouseSegmenterPolicy
    private var tracks: [Int: Track] = [:]
    private var hidden: Set<Int> = []
    /// Contacts the classifier currently sees, with their latest positions.
    private var visible: [Int: CGPoint] = [:]
    private var visibleLiftedAt: TimeInterval?

    init(policy: MagicMouseSegmenterPolicy = .init()) {
        self.policy = policy
    }

    mutating func reset() {
        tracks = [:]
        hidden = []
        visible = [:]
        visibleLiftedAt = nil
    }

    mutating func process(_ frame: TrackpadTouchFrame) -> [TrackpadTouchFrame] {
        let timestamp = frame.timestamp
        let aspect = frame.surfaceAspect.isFinite && frame.surfaceAspect > 0
            ? frame.surfaceAspect
            : 1
        let contacts = frame.contacts.map { contact -> TrackpadTouchContact in
            // A finger rolling off the surface reports a jumped position in
            // its lift frame; keep the last position it held while touching.
            let position = !contact.phase.isActive
                ? tracks[contact.id]?.position
                : nil
            return TrackpadTouchContact(
                id: contact.id,
                phase: contact.phase,
                position: position ?? CGPoint(
                    x: contact.position.x,
                    y: contact.position.y * aspect
                )
            )
        }

        let hiddenBefore = hidden
        let visibleBefore = visible
        var newIDs: [Int] = []
        var reportedActive = Set<Int>()
        for contact in contacts where contact.phase.isActive {
            reportedActive.insert(contact.id)
            if var track = tracks[contact.id] {
                track.position = contact.position
                track.maximumTravel = max(
                    track.maximumTravel,
                    hypot(
                        contact.position.x - track.origin.x,
                        contact.position.y - track.origin.y
                    )
                )
                tracks[contact.id] = track
            } else {
                tracks[contact.id] = Track(
                    origin: contact.position,
                    downAt: timestamp,
                    position: contact.position
                )
                newIDs.append(contact.id)
            }
        }
        for id in Array(tracks.keys) where !reportedActive.contains(id) {
            tracks[id] = nil
        }
        hidden.formIntersection(tracks.keys)

        func virtual(
            _ contacts: [TrackpadTouchContact],
            resting: [TrackpadTouchContact] = []
        ) -> TrackpadTouchFrame {
            TrackpadTouchFrame(
                timestamp: timestamp,
                contacts: contacts,
                device: .magicMouse,
                surfaceAspect: frame.surfaceAspect,
                restingContacts: resting
            )
        }
        func restingContacts() -> [TrackpadTouchContact] {
            hidden.sorted().compactMap { id in
                tracks[id].map {
                    TrackpadTouchContact(
                        id: id,
                        phase: .resting,
                        position: $0.position
                    )
                }
            }
        }
        func commit(_ output: TrackpadTouchFrame) {
            visible = Dictionary(
                output.contacts.filter(\.phase.isActive).map {
                    ($0.id, $0.position)
                },
                uniquingKeysWith: { _, latest in latest }
            )
        }

        // Every finger is up: the virtual sequence ends and nothing survives.
        if tracks.isEmpty {
            let output = virtual(contacts.filter { !hiddenBefore.contains($0.id) })
            reset()
            return [output]
        }

        // A hidden finger that starts to move is part of a gesture after all.
        let moved = hidden.contains {
            (tracks[$0]?.maximumTravel ?? 0) > policy.restingMaximumTravel
        }
        if moved {
            var output: [TrackpadTouchContact]
            if visibleBefore.isEmpty {
                output = contacts.filter(\.phase.isActive)
            } else {
                output = contacts.map { contact in
                    guard visibleBefore[contact.id] != nil else {
                        return contact
                    }
                    return TrackpadTouchContact(
                        id: contact.id,
                        phase: .cancelled,
                        position: contact.position
                    )
                }
                // A contact that vanished without a lift still has to be
                // reported, or the classifier would read a quiet lift.
                for (id, position) in visibleBefore
                where !contacts.contains(where: { $0.id == id }) {
                    output.append(TrackpadTouchContact(
                        id: id,
                        phase: .cancelled,
                        position: position
                    ))
                }
            }
            hidden = []
            visibleLiftedAt = nil
            let result = virtual(output)
            commit(result)
            return [result]
        }

        let aliveVisibleBefore = visibleBefore.keys.filter {
            tracks[$0] != nil && !hiddenBefore.contains($0)
        }
        let allResting = aliveVisibleBefore.allSatisfy { id in
            guard let track = tracks[id] else { return false }
            return timestamp - track.downAt
                    >= policy.restingMinimumDuration
                && track.maximumTravel <= policy.restingMaximumTravel
        }
        if !newIDs.isEmpty,
           allResting,
           !aliveVisibleBefore.isEmpty || !hiddenBefore.isEmpty
        {
            hidden.formUnion(aliveVisibleBefore)
            var outputs: [TrackpadTouchFrame] = []
            if !visibleBefore.isEmpty {
                outputs.append(virtual(
                    visibleBefore.keys.sorted().map {
                        TrackpadTouchContact(
                            id: $0,
                            phase: .cancelled,
                            position: visibleBefore[$0] ?? .zero
                        )
                    }
                ))
                outputs.append(virtual([]))
            }
            let started = virtual(
                contacts.filter {
                    $0.phase.isActive && !hidden.contains($0.id)
                },
                resting: restingContacts()
            )
            outputs.append(started)
            visibleLiftedAt = nil
            commit(started)
            return outputs
        }

        // Fingers rested long enough without anyone joining them: they become
        // the sequence again, so a pressed hand still has a session.
        if newIDs.isEmpty,
           visibleBefore.isEmpty,
           !hidden.isEmpty,
           let liftedAt = visibleLiftedAt,
           timestamp - liftedAt >= policy.unhideDelay - 1e-9
        {
            let revived = hidden.sorted().compactMap { id in
                tracks[id].map {
                    TrackpadTouchContact(
                        id: id,
                        phase: .began,
                        position: $0.position
                    )
                }
            }
            hidden = []
            visibleLiftedAt = nil
            let output = virtual(revived)
            commit(output)
            return [output]
        }

        let output = virtual(
            contacts.filter {
                !hidden.contains($0.id) && !hiddenBefore.contains($0.id)
            },
            resting: restingContacts()
        )
        let hasVisibleContact = output.contacts.contains(where: \.phase.isActive)
        if hasVisibleContact {
            visibleLiftedAt = nil
        } else if !visibleBefore.isEmpty {
            visibleLiftedAt = hidden.isEmpty ? nil : timestamp
        } else {
            // Only hidden fingers moved a little: nothing for the classifier.
            return []
        }
        commit(output)
        return [output]
    }
}
