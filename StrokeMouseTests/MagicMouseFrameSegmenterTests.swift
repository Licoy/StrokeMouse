import CoreGraphics
import XCTest
@testable import StrokeMouse

final class MagicMouseFrameSegmenterTests: XCTestCase {
    private let aspect: CGFloat = 2

    private func frame(
        _ timestamp: TimeInterval,
        _ contacts: [(Int, CGFloat, CGFloat, TrackpadTouchPhase)]
    ) -> TrackpadTouchFrame {
        TrackpadTouchFrame(
            timestamp: timestamp,
            contacts: contacts.map {
                TrackpadTouchContact(
                    id: $0.0,
                    phase: $0.3,
                    position: CGPoint(x: $0.1, y: $0.2)
                )
            },
            device: .magicMouse,
            deviceID: 11,
            senderID: 22,
            surfaceAspect: aspect
        )
    }

    /// Finger 1 rests, then finger 2 lands: returns the segmenter after the
    /// landing frame at 0.60 s plus its outputs.
    private func landingOnRestingFinger()
        -> (MagicMouseFrameSegmenter, [TrackpadTouchFrame])
    {
        var segmenter = MagicMouseFrameSegmenter()
        var time = 0.0
        while time < 0.55 {
            _ = segmenter.process(frame(time, [(1, 0.3, 0.2, .moved)]))
            time += 0.05
        }
        let outputs = segmenter.process(frame(0.6, [
            (1, 0.3, 0.2, .moved),
            (2, 0.6, 0.2, .began),
        ]))
        return (segmenter, outputs)
    }

    func testPassThroughCorrectsAspectOnly() {
        var segmenter = MagicMouseFrameSegmenter()
        let outputs = segmenter.process(frame(1, [
            (1, 0.3, 0.2, .began),
            (2, 0.5, 0.3, .began),
        ]))

        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(outputs[0].contacts.map(\.id), [1, 2])
        XCTAssertEqual(outputs[0].contacts[0].position.y, 0.4, accuracy: 1e-9)
        XCTAssertEqual(outputs[0].contacts[1].position.y, 0.6, accuracy: 1e-9)
        XCTAssertEqual(outputs[0].contacts[0].position.x, 0.3, accuracy: 1e-9)
        XCTAssertTrue(outputs[0].restingContacts.isEmpty)
        XCTAssertEqual(outputs[0].device, .magicMouse)
    }

    func testFingersThatRestWithoutNewLandingPassThroughForAPress() {
        var segmenter = MagicMouseFrameSegmenter()
        var time = 0.0
        _ = segmenter.process(frame(time, [
            (1, 0.2, 0.2, .began), (2, 0.3, 0.2, .began), (3, 0.4, 0.2, .began),
        ]))
        while time < 1 {
            time += 0.05
            let outputs = segmenter.process(frame(time, [
                (1, 0.2, 0.2, .moved), (2, 0.3, 0.2, .moved), (3, 0.4, 0.2, .moved),
            ]))
            XCTAssertEqual(outputs.count, 1)
            XCTAssertEqual(outputs[0].contacts.count, 3)
            XCTAssertTrue(outputs[0].restingContacts.isEmpty)
        }
    }

    func testNewFingerOnRestingFingersHidesThemBehindCancelAndEmptyFrames() {
        let (_, outputs) = landingOnRestingFinger()

        XCTAssertEqual(outputs.count, 3)
        XCTAssertEqual(outputs[0].contacts.map(\.id), [1])
        XCTAssertEqual(outputs[0].contacts.map(\.phase), [.cancelled])
        XCTAssertTrue(outputs[1].contacts.isEmpty)
        XCTAssertEqual(outputs[2].contacts.map(\.id), [2])
        XCTAssertEqual(outputs[2].contacts.map(\.phase), [.began])
        XCTAssertEqual(outputs[2].restingContacts.map(\.id), [1])
        XCTAssertEqual(outputs[2].restingContacts[0].position.y, 0.4, accuracy: 1e-9)
        XCTAssertEqual(Set(outputs.map(\.timestamp)), [0.6])
        XCTAssertTrue(outputs.allSatisfy {
            $0.deviceID == 11 && $0.senderID == 22 && $0.surfaceAspect == aspect
        })
    }

    func testHiddenFingersStayOutOfLaterFramesButAreReported() {
        var (segmenter, _) = landingOnRestingFinger()
        let outputs = segmenter.process(frame(0.65, [
            (1, 0.3, 0.2, .moved),
            (2, 0.62, 0.2, .moved),
        ]))

        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(outputs[0].contacts.map(\.id), [2])
        XCTAssertEqual(outputs[0].restingContacts.map(\.id), [1])
    }

    func testRestingNeedsDurationAndStillness() {
        var young = MagicMouseFrameSegmenter()
        _ = young.process(frame(0, [(1, 0.3, 0.2, .began)]))
        let youngOutputs = young.process(frame(0.1, [
            (1, 0.3, 0.2, .moved), (2, 0.6, 0.2, .began),
        ]))
        XCTAssertEqual(youngOutputs.count, 1)
        XCTAssertEqual(youngOutputs[0].contacts.map(\.id), [1, 2])
        XCTAssertTrue(youngOutputs[0].restingContacts.isEmpty)

        var drifting = MagicMouseFrameSegmenter()
        _ = drifting.process(frame(0, [(1, 0.3, 0.2, .began)]))
        _ = drifting.process(frame(0.2, [(1, 0.34, 0.2, .moved)]))
        let driftingOutputs = drifting.process(frame(0.6, [
            (1, 0.34, 0.2, .moved), (2, 0.6, 0.2, .began),
        ]))
        XCTAssertEqual(driftingOutputs.count, 1)
        XCTAssertEqual(driftingOutputs[0].contacts.map(\.id), [1, 2])
    }

    func testNewFingerWhileVisibleFingersAreNotAllRestingPassesThrough() {
        var segmenter = MagicMouseFrameSegmenter()
        _ = segmenter.process(frame(0, [(1, 0.3, 0.2, .began)]))
        _ = segmenter.process(frame(0.1, [(1, 0.3, 0.2, .moved), (2, 0.6, 0.2, .began)]))
        // Neither finger has rested yet, so finger 3 joins an ordinary sequence.
        let outputs = segmenter.process(frame(0.15, [
            (1, 0.3, 0.2, .moved), (2, 0.6, 0.2, .moved), (3, 0.8, 0.2, .began),
        ]))
        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(outputs[0].contacts.map(\.id), [1, 2, 3])
    }

    func testHiddenFingerLiftingProducesNoEvent() {
        var (segmenter, _) = landingOnRestingFinger()
        _ = segmenter.process(frame(0.65, [
            (1, 0.3, 0.2, .moved), (2, 0.62, 0.2, .moved),
        ]))
        let outputs = segmenter.process(frame(0.7, [
            (1, 0.3, 0.2, .ended), (2, 0.62, 0.2, .moved),
        ]))
        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(outputs[0].contacts.map(\.id), [2])
        XCTAssertTrue(outputs[0].restingContacts.isEmpty)

        // The visible finger lifts afterwards, ending the sequence normally.
        let end = segmenter.process(frame(0.75, [(2, 0.62, 0.2, .ended)]))
        XCTAssertEqual(end.count, 1)
        XCTAssertFalse(end[0].contacts.contains(where: \.phase.isActive))
    }

    func testHiddenFingerThatMovesFarJoinsTheGestureAndCancelsTheVisibleSequence() {
        var (segmenter, _) = landingOnRestingFinger()
        let outputs = segmenter.process(frame(0.7, [
            (1, 0.3, 0.23, .moved),
            (2, 0.62, 0.2, .moved),
        ]))

        XCTAssertEqual(outputs.count, 1)
        let byID = Dictionary(uniqueKeysWithValues: outputs[0].contacts.map { ($0.id, $0.phase) })
        XCTAssertEqual(byID[2], .cancelled)
        XCTAssertEqual(byID[1]?.isActive, true)
        XCTAssertTrue(outputs[0].restingContacts.isEmpty)

        let later = segmenter.process(frame(0.75, [
            (1, 0.3, 0.22, .moved), (2, 0.62, 0.2, .moved),
        ]))
        XCTAssertEqual(later[0].contacts.map(\.id), [1, 2])
        XCTAssertTrue(later[0].restingContacts.isEmpty)
    }

    func testHiddenFingersReturnAsASequenceAfterTheUnhideDelay() {
        var (segmenter, _) = landingOnRestingFinger()
        let lift = segmenter.process(frame(0.7, [
            (1, 0.3, 0.2, .moved), (2, 0.62, 0.2, .ended),
        ]))
        XCTAssertEqual(lift.count, 1)
        XCTAssertFalse(lift[0].contacts.contains(where: \.phase.isActive))
        XCTAssertEqual(lift[0].restingContacts.map(\.id), [1])

        XCTAssertTrue(segmenter.process(frame(1.0, [(1, 0.3, 0.2, .moved)])).isEmpty)
        let revived = segmenter.process(frame(1.2, [(1, 0.3, 0.2, .moved)]))
        XCTAssertEqual(revived.count, 1)
        XCTAssertEqual(revived[0].contacts.map(\.id), [1])
        XCTAssertEqual(revived[0].contacts.map(\.phase), [.began])
        XCTAssertTrue(revived[0].restingContacts.isEmpty)
    }

    func testNewFingerBeforeTheUnhideDelayStartsAnotherVirtualSequence() {
        var (segmenter, _) = landingOnRestingFinger()
        _ = segmenter.process(frame(0.7, [
            (1, 0.3, 0.2, .moved), (2, 0.62, 0.2, .ended),
        ]))
        let outputs = segmenter.process(frame(1.0, [
            (1, 0.3, 0.2, .moved), (3, 0.6, 0.2, .began),
        ]))

        XCTAssertEqual(outputs.count, 1, "The earlier sequence is already closed")
        XCTAssertEqual(outputs[0].contacts.map(\.id), [3])
        XCTAssertEqual(outputs[0].restingContacts.map(\.id), [1])
    }

    func testAllFingersUpEmitsAnEmptyFrameAndClearsState() {
        var (segmenter, _) = landingOnRestingFinger()
        let outputs = segmenter.process(frame(0.8, [
            (1, 0.3, 0.2, .ended), (2, 0.62, 0.2, .ended),
        ]))
        XCTAssertEqual(outputs.count, 1)
        XCTAssertFalse(outputs[0].contacts.contains(where: \.phase.isActive))
        XCTAssertTrue(outputs[0].restingContacts.isEmpty)

        let fresh = segmenter.process(frame(2, [
            (7, 0.3, 0.2, .began), (8, 0.4, 0.2, .began),
        ]))
        XCTAssertEqual(fresh.count, 1)
        XCTAssertEqual(fresh[0].contacts.map(\.id), [7, 8])
    }

    func testResetForgetsHiddenFingers() {
        var (segmenter, _) = landingOnRestingFinger()
        segmenter.reset()
        let outputs = segmenter.process(frame(5, [(2, 0.6, 0.2, .moved)]))
        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(outputs[0].contacts.map(\.id), [2])
        XCTAssertTrue(outputs[0].restingContacts.isEmpty)
    }

    func testLiftFrameKeepsTheLastTouchingPosition() {
        var segmenter = MagicMouseFrameSegmenter()
        _ = segmenter.process(frame(0, [(1, 0.3, 0.2, .began), (2, 0.5, 0.2, .began)]))
        let outputs = segmenter.process(frame(0.1, [
            (1, 0.9, 0.9, .ended), (2, 0.9, 0.9, .ended),
        ]))
        XCTAssertEqual(outputs[0].contacts.map(\.position.x), [0.3, 0.5])
        XCTAssertEqual(outputs[0].contacts[0].position.y, 0.4, accuracy: 1e-9)
    }

    func testMovingRestingFingerCancelsMissingParticipantInsteadOfTapping() {
        var (segmenter, _) = landingOnRestingFinger()
        var classifier = TrackpadGestureClassifier(policy: .magicMouse)
        let visible = segmenter.process(frame(0.62, [
            (1, 0.3, 0.2, .moved), (2, 0.6, 0.2, .moved),
        ]))
        XCTAssertNil(classifier.process(visible[0]))
        let moved = segmenter.process(frame(0.7, [(1, 0.4, 0.2, .moved)]))
        XCTAssertEqual(classifier.process(moved[0]), .rejected(.interrupted))
        XCTAssertNil(classifier.process(frame(0.8, [])))
    }

    func testPolicyDefaults() {
        let policy = MagicMouseSegmenterPolicy()
        XCTAssertEqual(policy.restingMinimumDuration, 0.30)
        XCTAssertEqual(policy.restingMaximumTravel, 0.03)
        XCTAssertEqual(policy.unhideDelay, 0.5)
    }

    func testConditionerLatchesTheDeviceThatStartedTheSequence() {
        let conditioner = MultitouchFrameConditioner()
        let trackpad = TrackpadTouchFrame(
            timestamp: 0,
            contacts: [TrackpadTouchContact(id: 1, phase: .began, position: .zero)]
        )
        XCTAssertEqual(conditioner.process(trackpad).count, 1)
        XCTAssertTrue(conditioner.process(frame(0.1, [(1, 0.3, 0.2, .began)])).isEmpty)

        XCTAssertTrue(conditioner.process(frame(0.15, [(1, 0.3, 0.2, .ended)])).isEmpty)
        let empty = TrackpadTouchFrame(timestamp: 0.2, contacts: [])
        XCTAssertEqual(conditioner.process(empty).count, 1)
        XCTAssertEqual(conditioner.process(frame(0.3, [(1, 0.3, 0.2, .began)])).count, 1)
        XCTAssertTrue(conditioner.process(trackpad).isEmpty)
    }
}
