import CoreGraphics
import XCTest
@testable import StrokeMouse

// MARK: - Configuration model

final class MagicMouseConfigurationTests: XCTestCase {
    private var allGestures: [MagicMouseGesture] {
        var gestures: [MagicMouseGesture] = []
        for fingers in MagicMouseFingerCount.allCases {
            for count in TapCount.allCases {
                gestures.append(.tap(fingers, count))
                gestures.append(.click(fingers, count))
            }
            for direction in CardinalDirection.allCases {
                gestures.append(.swipe(fingers, direction))
            }
        }
        for direction in PinchDirection.allCases {
            gestures.append(.pinch(direction))
        }
        for side in TipTapSide.allCases {
            gestures.append(.tipTap(side))
        }
        return gestures
    }

    func testThereAreTwentyEightGesturesAndEachRoundTrips() throws {
        XCTAssertEqual(allGestures.count, 28)
        XCTAssertEqual(Set(allGestures).count, 28)
        for gesture in allGestures {
            let data = try JSONEncoder().encode(GestureInput.magicMouse(gesture))
            XCTAssertEqual(
                try JSONDecoder().decode(GestureInput.self, from: data),
                .magicMouse(gesture)
            )
            let direct = try JSONEncoder().encode(gesture)
            XCTAssertEqual(
                try JSONDecoder().decode(MagicMouseGesture.self, from: direct),
                gesture
            )
        }
    }

    func testJSONShape() throws {
        let json = try XCTUnwrap(String(
            data: JSONEncoder().encode(
                GestureInput.magicMouse(.swipe(.three, .down))
            ),
            encoding: .utf8
        ))
        XCTAssertTrue(json.contains("\"magicMouse\""))
        let decoded = try JSONDecoder().decode(GestureInput.self, from: Data(#"""
        {"type":"magicMouse","value":{"type":"tipTap","side":"left"}}
        """#.utf8))
        XCTAssertEqual(decoded, .magicMouse(.tipTap(.left)))
        let pinch = try JSONDecoder().decode(GestureInput.self, from: Data(#"""
        {"type":"magicMouse","value":{"type":"pinch","direction":"inward"}}
        """#.utf8))
        XCTAssertEqual(pinch, .magicMouse(.pinch(.inward)))
    }

    func testFingerCounts() {
        XCTAssertEqual(MagicMouseGesture.tap(.four, .single).fingerCount, 4)
        XCTAssertEqual(MagicMouseGesture.pinch(.inward).fingerCount, 2)
        XCTAssertEqual(MagicMouseGesture.tipTap(.left).fingerCount, 2)
    }

    func testMagicMouseProfilesNeedNoNewConfigVersion() {
        let profile = GestureProfile(
            name: "MM",
            input: .magicMouse(.tipTap(.right))
        )
        XCTAssertEqual(
            GestureConfigFile.requiredVersion(for: [profile]),
            Constants.configVersion
        )
    }

    func testConfigFileRoundTripKeepsMagicMouseProfiles() throws {
        let profile = GestureProfile(
            name: "MM",
            input: .magicMouse(.click(.two, .double))
        )
        let file = GestureConfigFile(
            version: Constants.configVersion,
            gestures: [profile]
        )
        let data = try JSONEncoder().encode(file)
        let decoded = try JSONDecoder().decode(GestureConfigFile.self, from: data)
        XCTAssertEqual(decoded.gestures.first?.input, profile.input)
    }

    func testNewInputKindIsSuppressedByLegacySuppressAll() throws {
        XCTAssertTrue(SuppressedGlobalInputs.all.contains(.magicMouseGesture))
        let legacy = try JSONDecoder().decode(
            SuppressedGlobalInputs.self,
            from: Data(#"["mouseDrawing","trackpadDrawing","touchGesture"]"#.utf8)
        )
        XCTAssertEqual(legacy, .all)
        XCTAssertEqual(GestureInputSource.magicMouse.inputKind, .magicMouseGesture)
    }

    func testMatcherAcceptsEachDeviceOnlyForItsOwnGestures() {
        XCTAssertTrue(GestureInputMatcher.matches(
            source: .magicMouse,
            input: .magicMouse(.pinch(.outward))
        ))
        XCTAssertFalse(GestureInputMatcher.matches(
            source: .magicMouse,
            input: .trackpad(.swipe(.three, .up))
        ))
        XCTAssertFalse(GestureInputMatcher.matches(
            source: .multitouch,
            input: .magicMouse(.pinch(.outward))
        ))
    }
}

// MARK: - Frame segmenter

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

        let empty = TrackpadTouchFrame(timestamp: 0.2, contacts: [])
        XCTAssertEqual(conditioner.process(empty).count, 1)
        XCTAssertEqual(conditioner.process(frame(0.3, [(1, 0.3, 0.2, .began)])).count, 1)
        XCTAssertTrue(conditioner.process(trackpad).isEmpty)
    }
}

// MARK: - Classifier policy

final class MagicMouseClassifierPolicyTests: XCTestCase {
    func testDefaultPolicyKeepsTrackpadValues() {
        let policy = TrackpadRecognitionPolicy()
        XCTAssertEqual(policy.sessionFingerRange, 2...5)
        XCTAssertEqual(policy.lockFingerRange, 2...5)
        XCTAssertEqual(policy.tapFingerRange, 3...5)
        XCTAssertEqual(policy.swipeFingerRange, 3...5)
        XCTAssertEqual(policy.transformFingerRange, 2...5)
        XCTAssertTrue(policy.allowsRotation)
        XCTAssertEqual(policy.maximumLandingSpread, 0.100)
        XCTAssertEqual(policy.formingTimeout, 0.180)
        XCTAssertEqual(policy.groupedReleaseDuration, 0.120)
        XCTAssertEqual(policy.maximumTapDuration, 0.300)
        XCTAssertEqual(policy.maximumTapTravel, 0.025)
        XCTAssertEqual(policy.minimumSwipeDistance, 0.12)
    }

    func testMagicMousePresetValues() {
        let policy = TrackpadRecognitionPolicy.magicMouse
        XCTAssertEqual(policy.sessionFingerRange, 1...4)
        XCTAssertEqual(policy.tapFingerRange, 1...4)
        XCTAssertEqual(policy.swipeFingerRange, 2...4)
        XCTAssertEqual(policy.transformFingerRange, 2...2)
        XCTAssertFalse(policy.allowsRotation)
        XCTAssertEqual(policy.maximumLandingSpread, 0.16)
        XCTAssertEqual(policy.formingTimeout, 0.25)
        XCTAssertEqual(policy.groupedReleaseDuration, 0.15)
        XCTAssertEqual(policy.maximumTapDuration, 0.40)
        XCTAssertEqual(policy.maximumTapTravel, 0.04)
        XCTAssertEqual(policy.minimumSwipeDistance, 0.10)
    }

    func testTwoFingerTapAndSwipeOnlyExistOnMagicMouse() {
        XCTAssertEqual(
            run(.magicMouse, fingers: 2, travel: 0, duration: 0.15),
            .recognized(.tap(fingers: 2))
        )
        XCTAssertEqual(
            run(.init(), fingers: 2, travel: 0, duration: 0.15),
            .rejected(.unsupported)
        )
        XCTAssertEqual(
            run(.magicMouse, fingers: 2, travel: 0.3, duration: 0.2),
            .recognized(.swipe(fingers: 2, direction: .up))
        )
        XCTAssertEqual(
            run(.init(), fingers: 2, travel: 0.3, duration: 0.2),
            .rejected(.unsupported)
        )
    }

    func testOneFingerTapIsRecognizedButOneFingerSwipeIsNot() {
        XCTAssertEqual(
            run(.magicMouse, fingers: 1, travel: 0, duration: 0.12),
            .recognized(.tap(fingers: 1))
        )
        XCTAssertEqual(
            run(.magicMouse, fingers: 1, travel: 0.3, duration: 0.2),
            .rejected(.unsupported)
        )
    }

    func testRotationIsNeverReportedOnMagicMouse() {
        var classifier = TrackpadGestureClassifier(policy: .magicMouse)
        let start: [Int: CGPoint] = [1: CGPoint(x: 0.3, y: 0.5), 2: CGPoint(x: 0.5, y: 0.5)]
        let end: [Int: CGPoint] = [1: CGPoint(x: 0.4, y: 0.4), 2: CGPoint(x: 0.4, y: 0.6)]
        _ = classifier.process(frame(0, start))
        _ = classifier.process(frame(0.1, start))
        _ = classifier.process(frame(0.3, end))
        let event = classifier.process(frame(0.4, [:]))
        if case .recognized(.rotate) = event {
            XCTFail("Rotation must be disabled on Magic Mouse")
        }
    }

    func testPinchNeedsExactlyTwoFingersOnMagicMouse() {
        XCTAssertEqual(pinch(fingers: 2, endScale: 1.6), .recognized(.pinch(fingers: 2, direction: .outward)))
        XCTAssertEqual(pinch(fingers: 3, endScale: 1.6), .rejected(.unsupported))
    }

    // MARK: Helpers

    private func points(_ fingers: Int, y: CGFloat = 0.5, scale: CGFloat = 1) -> [Int: CGPoint] {
        Dictionary(uniqueKeysWithValues: (0..<fingers).map {
            ($0 + 1, CGPoint(x: 0.5 + (CGFloat($0) - CGFloat(fingers - 1) / 2) * 0.12 * scale, y: y))
        })
    }

    private func run(
        _ policy: TrackpadRecognitionPolicy,
        fingers: Int,
        travel: CGFloat,
        duration: TimeInterval
    ) -> TrackpadClassifierEvent? {
        var classifier = TrackpadGestureClassifier(policy: policy)
        _ = classifier.process(frame(0, points(fingers)))
        _ = classifier.process(frame(0.05, points(fingers)))
        _ = classifier.process(frame(duration - 0.02, points(fingers, y: 0.5 + travel)))
        return classifier.process(frame(duration, [:]))
    }

    private func pinch(fingers: Int, endScale: CGFloat) -> TrackpadClassifierEvent? {
        var classifier = TrackpadGestureClassifier(policy: .magicMouse)
        _ = classifier.process(frame(0, points(fingers)))
        _ = classifier.process(frame(0.12, points(fingers)))
        _ = classifier.process(frame(0.3, points(fingers, scale: endScale)))
        return classifier.process(frame(0.4, [:]))
    }

    private func frame(_ timestamp: TimeInterval, _ points: [Int: CGPoint]) -> TrackpadTouchFrame {
        TrackpadTouchFrame(
            timestamp: timestamp,
            contacts: points.sorted { $0.key < $1.key }.map {
                TrackpadTouchContact(id: $0.key, phase: .moved, position: $0.value)
            }
        )
    }
}

// MARK: - Gate and arbiter

final class MagicMouseAdmissionTests: XCTestCase {
    private func context(profiles: [GestureProfile]) -> GestureInputAdmissionContext {
        GestureInputAdmissionContext(
            configuration: GestureRuntimeConfiguration(
                revision: 1,
                isEnabled: true,
                profiles: profiles,
                minimumStrokeDistance: 40,
                pathMatchThreshold: 0.7,
                showsHUD: false,
                showsLiveMismatchFeedback: false,
                directTrackpadEnabled: true
            ),
            isDiagnostic: false,
            isSuppressed: false
        )
    }

    private let trackpadProfile = GestureProfile(
        name: "T",
        input: .trackpad(.swipe(.three, .up))
    )
    private let mouseProfile = GestureProfile(
        name: "M",
        input: .magicMouse(.tap(.two, .single))
    )
    private let drawProfile = GestureProfile(
        name: "D",
        input: .drawn(DrawnGesture(
            activation: .mouse(GestureTrigger(button: .right)),
            points: PathTemplates.up
        ))
    )

    func testAdmissionIsDeviceSpecific() {
        let onlyTrackpad = context(profiles: [trackpadProfile])
        XCTAssertTrue(onlyTrackpad.accepts(.multitouch))
        XCTAssertFalse(onlyTrackpad.accepts(.magicMouse))

        let onlyMouse = context(profiles: [mouseProfile])
        XCTAssertFalse(onlyMouse.accepts(.multitouch))
        XCTAssertTrue(onlyMouse.accepts(.magicMouse))

        var disabled = mouseProfile
        disabled.isEnabled = false
        XCTAssertFalse(context(profiles: [disabled]).accepts(.magicMouse))
    }

    func testMagicMouseSequenceNeverOccupiesTheGate() {
        let gate = GestureSessionGate()
        gate.updateContext(context(profiles: [mouseProfile, drawProfile]))
        let sequences = MultitouchSessionAdmission()
        let frame = TrackpadTouchFrame(
            timestamp: 1,
            contacts: [TrackpadTouchContact(id: 1, phase: .began, position: .zero)],
            device: .magicMouse
        )

        let admitted = sequences.process(frame, gate: gate)

        XCTAssertTrue(admitted.isAccepted)
        XCTAssertEqual(admitted.admission?.source, .magicMouse)
        XCTAssertNil(gate.activeSource)
        XCTAssertNotNil(gate.claim(.mouse(.right)), "Mouse sources still claim")
    }

    func testMagicMouseSequenceIsRejectedWhileAnotherSourceOwnsTheGate() {
        let gate = GestureSessionGate()
        gate.updateContext(context(profiles: [mouseProfile, drawProfile]))
        XCTAssertNotNil(gate.claim(.mouse(.right)))
        let sequences = MultitouchSessionAdmission()
        let frame = TrackpadTouchFrame(
            timestamp: 1,
            contacts: [TrackpadTouchContact(id: 1, phase: .began, position: .zero)],
            device: .magicMouse
        )

        XCTAssertFalse(sequences.process(frame, gate: gate).isAccepted)
    }

    func testTrackpadSequenceStillClaimsTheGate() {
        let gate = GestureSessionGate()
        gate.updateContext(context(profiles: [trackpadProfile, drawProfile]))
        let sequences = MultitouchSessionAdmission()
        let frame = TrackpadTouchFrame(
            timestamp: 1,
            contacts: [TrackpadTouchContact(id: 1, phase: .began, position: .zero)]
        )

        XCTAssertTrue(sequences.process(frame, gate: gate).isAccepted)
        XCTAssertEqual(gate.activeSource, .multitouch)
        XCTAssertNil(gate.claim(.mouse(.right)))
    }

    // MARK: Press arbiter

    private func mouseFrame(
        resting: Int = 0,
        visible: Int
    ) -> TrackpadTouchFrame {
        TrackpadTouchFrame(
            timestamp: 1,
            contacts: (0..<visible).map {
                TrackpadTouchContact(
                    id: 10 + $0,
                    phase: .moved,
                    position: CGPoint(x: 0.1 * Double($0), y: 0.5)
                )
            },
            device: .magicMouse,
            restingContacts: (0..<resting).map {
                TrackpadTouchContact(
                    id: 50 + $0,
                    phase: .resting,
                    position: CGPoint(x: 0.2, y: 0.9)
                )
            }
        )
    }

    func testMagicMousePressCountsVisiblePlusRestingFingers() {
        let arbiter = TrackpadPressArbiter()
        _ = arbiter.record(mouseFrame(resting: 2, visible: 1), sequenceID: 1)
        arbiter.arm(sequenceID: 1, fingerCounts: [3])

        guard case .click(let press) = arbiter.press(button: .left, canSwallow: true) else {
            return XCTFail("Expected a click")
        }
        XCTAssertEqual(press.fingers, 3)
        XCTAssertEqual(press.device, .magicMouse)
    }

    func testMagicMousePressIgnoresLandingSpreadLiftsAndTravel() {
        let arbiter = TrackpadPressArbiter()
        _ = arbiter.record(mouseFrame(visible: 3), sequenceID: 1)
        // A finger leaves and another lands much later, far away.
        var late = mouseFrame(visible: 3)
        late = TrackpadTouchFrame(
            timestamp: 5,
            contacts: [
                TrackpadTouchContact(id: 10, phase: .moved, position: CGPoint(x: 0.9, y: 0.1)),
                TrackpadTouchContact(id: 11, phase: .moved, position: CGPoint(x: 0.8, y: 0.2)),
                TrackpadTouchContact(id: 99, phase: .began, position: CGPoint(x: 0.1, y: 0.3)),
            ],
            device: .magicMouse
        )
        _ = arbiter.record(late, sequenceID: 1)
        arbiter.arm(sequenceID: 1, fingerCounts: [3])

        guard case .click = arbiter.press(button: .left, canSwallow: true) else {
            return XCTFail("Expected a click")
        }
    }

    func testMagicMouseRightPressCanClickAndAlwaysMarksTheSequence() {
        let arbiter = TrackpadPressArbiter()
        _ = arbiter.record(mouseFrame(visible: 2), sequenceID: 1)
        arbiter.arm(sequenceID: 1, fingerCounts: [3])

        XCTAssertEqual(arbiter.press(button: .right, canSwallow: true), .observed)
        XCTAssertTrue(arbiter.record(mouseFrame(visible: 2), sequenceID: 1))

        arbiter.arm(sequenceID: 1, fingerCounts: [2])
        guard case .click = arbiter.press(button: .right, canSwallow: true) else {
            return XCTFail("Right press with armed count should click")
        }
    }

    func testTrackpadRightPressIsNeverMarkedOrSwallowed() {
        let arbiter = TrackpadPressArbiter()
        let frame = TrackpadTouchFrame(
            timestamp: 1,
            contacts: (0..<3).map {
                TrackpadTouchContact(
                    id: $0,
                    phase: .moved,
                    position: CGPoint(x: 0.2 + 0.1 * Double($0), y: 0.4)
                )
            }
        )
        _ = arbiter.record(frame, sequenceID: 1)
        arbiter.arm(sequenceID: 1, fingerCounts: [3])

        XCTAssertEqual(arbiter.press(button: .right, canSwallow: true), .unrelated)
        XCTAssertFalse(arbiter.record(frame, sequenceID: 1), "Not marked pressed")
        guard case .click = arbiter.press(button: .left, canSwallow: true) else {
            return XCTFail("The left press still clicks")
        }
    }
}

// MARK: - Settings catalog and localization

final class MagicMouseCatalogTests: XCTestCase {
    override func tearDown() {
        L10n.apply(.system)
        super.tearDown()
    }

    private func summary(_ gesture: MagicMouseGesture, _ language: LanguageOverride) -> String {
        L10n.apply(language)
        return GestureInput.magicMouse(gesture).displaySummary
    }

    func testEnglishSummariesCoverEveryGestureFamily() {
        XCTAssertEqual(summary(.tap(.three, .single), .english), "3 fingers · Tap")
        XCTAssertEqual(summary(.tap(.two, .double), .english), "2 fingers · Double Tap")
        XCTAssertEqual(summary(.click(.three, .single), .english), "3 fingers · Click")
        XCTAssertEqual(summary(.click(.four, .double), .english), "4 fingers · Double Click")
        XCTAssertEqual(summary(.swipe(.two, .down), .english), "2 fingers · Swipe Down")
        XCTAssertEqual(summary(.pinch(.inward), .english), "2 fingers · Pinch In")
        XCTAssertEqual(summary(.pinch(.outward), .english), "2 fingers · Spread")
        XCTAssertEqual(summary(.tipTap(.left), .english), "Left TipTap")
        XCTAssertEqual(summary(.tipTap(.right), .english), "Right TipTap")
    }

    func testSimplifiedChineseSummariesUseTapAndClickTerms() {
        XCTAssertEqual(summary(.tap(.three, .single), .simplifiedChinese), "3 指 · 轻点")
        XCTAssertEqual(summary(.tap(.two, .double), .simplifiedChinese), "2 指 · 轻点两下")
        XCTAssertEqual(summary(.click(.three, .single), .simplifiedChinese), "3 指 · 点按")
        XCTAssertEqual(summary(.click(.two, .double), .simplifiedChinese), "2 指 · 点按两下")
        XCTAssertEqual(summary(.swipe(.two, .down), .simplifiedChinese), "2 指 · 下滑")
        XCTAssertEqual(summary(.pinch(.inward), .simplifiedChinese), "2 指 · 捏合")
        XCTAssertEqual(summary(.pinch(.outward), .simplifiedChinese), "2 指 · 张开")
        XCTAssertEqual(summary(.tipTap(.left), .simplifiedChinese), "左侧 TipTap")
        XCTAssertEqual(summary(.tipTap(.right), .simplifiedChinese), "右侧 TipTap")
    }

    func testCategoryAndImages() {
        for gesture in MagicMouseGesture.allSamples {
            let input = GestureInput.magicMouse(gesture)
            XCTAssertEqual(input.category, .magicMouse)
            XCTAssertFalse(input.systemImage.isEmpty)
            XCTAssertTrue(input.isTouchSurfaceGesture)
        }
        XCTAssertEqual(GestureInput.trackpad(.tap(.three, .single)).category, .trackpad)
        XCTAssertTrue(GestureInputCategory.allCases.contains(.magicMouse))
        XCTAssertFalse(GestureInput.mouseButton(MouseButtonGesture(button: .middle)).isTouchSurfaceGesture)
    }

    func testSystemConflictHintsOnlyForSwipeSidewaysAndDoubleTap() {
        XCTAssertEqual(
            MagicMouseGesture.swipe(.two, .left).systemConflictHintKey,
            "editor.magicMouse.conflict.swipe"
        )
        XCTAssertEqual(
            MagicMouseGesture.swipe(.two, .right).systemConflictHintKey,
            "editor.magicMouse.conflict.swipe"
        )
        XCTAssertEqual(
            MagicMouseGesture.tap(.two, .double).systemConflictHintKey,
            "editor.magicMouse.conflict.doubleTap"
        )
        for gesture in MagicMouseGesture.allSamples {
            let conflicts = [
                MagicMouseGesture.swipe(.two, .left), .swipe(.two, .right), .tap(.two, .double),
            ]
            if !conflicts.contains(gesture) {
                XCTAssertNil(gesture.systemConflictHintKey, "\(gesture)")
            }
        }
    }

    func testNewStringsExistInEveryLanguage() {
        let keys = [
            "inputKind.magicMouseGesture", "gestures.inputFilter.magicMouse",
            "editor.input.magicMouse", "gestures.add.magicMouse",
            "magicMouse.tipTap.left", "magicMouse.tipTap.right",
            "editor.magicMouse.category.tipTap", "editor.magicMouse.side",
            "editor.magicMouse.tipTapHint", "editor.magicMouse.clickHint",
            "editor.magicMouse.conflict.swipe", "editor.magicMouse.conflict.doubleTap",
        ]
        for language in LanguageOverride.allCases where language != .system {
            L10n.apply(language)
            for key in keys {
                let value = L10n.string(key)
                XCTAssertNotEqual(value, key, "\(language) lacks \(key)")
                XCTAssertFalse(value.isEmpty)
            }
        }
        L10n.apply(.simplifiedChinese)
        XCTAssertEqual(L10n.string("inputKind.magicMouseGesture"), "Magic Mouse 手势")
        L10n.apply(.traditionalChinese)
        XCTAssertEqual(L10n.string("inputKind.magicMouseGesture"), "Magic Mouse 手勢")
        L10n.apply(.english)
        XCTAssertEqual(L10n.string("inputKind.magicMouseGesture"), "Magic Mouse Gestures")
    }
}

private extension MagicMouseGesture {
    static var allSamples: [MagicMouseGesture] {
        var all: [MagicMouseGesture] = []
        for fingers in MagicMouseFingerCount.allCases {
            for count in TapCount.allCases {
                all.append(.tap(fingers, count))
                all.append(.click(fingers, count))
            }
            for direction in CardinalDirection.allCases {
                all.append(.swipe(fingers, direction))
            }
        }
        all += [.pinch(.inward), .pinch(.outward), .tipTap(.left), .tipTap(.right)]
        return all
    }
}
