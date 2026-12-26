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

    func testMagicMouseProfilesRequireV9() {
        let profile = GestureProfile(
            name: "MM",
            input: .magicMouse(.tipTap(.right))
        )
        XCTAssertEqual(
            GestureConfigFile.requiredVersion(for: [profile]),
            9
        )
    }

    func testConfigFileRoundTripKeepsMagicMouseProfiles() throws {
        let profile = GestureProfile(
            name: "MM",
            input: .magicMouse(.click(.two, .double))
        )
        let file = GestureConfigFile(
            version: Constants.magicMouseConfigVersion,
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

    func testCategoryAndImages() {
        for gesture in allGestures {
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
        for gesture in allGestures {
            let conflicts = [
                MagicMouseGesture.swipe(.two, .left), .swipe(.two, .right), .tap(.two, .double),
            ]
            if !conflicts.contains(gesture) {
                XCTAssertNil(gesture.systemConflictHintKey, "\(gesture)")
            }
        }
    }

    func testTouchSequencesCannotBeWrittenToDrawingLogs() {
        for source in [GestureInputSource.magicMouse, .multitouch] {
            let diagnostic = GestureDrawDiagnostic(
                source: source, path: [.zero], evaluation: nil, outcome: .cancelled
            )
            XCTAssertThrowsError(try GestureTestLogEntry(
                sessionID: UUID(), cancelledDiagnostic: diagnostic
            )) {
                XCTAssertEqual($0 as? GestureTestLogEntryError, .unsupportedSource)
            }
        }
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
                hudColorMode: .fixed,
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

    func testTopologyChangeInvalidatesBothTouchKindsButPreservesDrawing() throws {
        let gate = GestureSessionGate()
        gate.updateContext(context(profiles: [mouseProfile, trackpadProfile, drawProfile]))
        let magic = try XCTUnwrap(gate.transientAdmission(.magicMouse))
        let trackpad = try XCTUnwrap(gate.claim(.multitouch))
        gate.release(trackpad)
        let mouse = try XCTUnwrap(gate.claim(.mouse(.right)))
        gate.invalidateTouchInputs()
        XCTAssertFalse(gate.isValid(magic))
        XCTAssertFalse(gate.isValid(trackpad))
        XCTAssertTrue(gate.isValid(mouse))
        XCTAssertEqual(gate.activeSource, .mouse(.right))
    }
}
