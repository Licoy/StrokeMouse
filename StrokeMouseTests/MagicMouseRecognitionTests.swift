import CoreGraphics
import XCTest
@testable import StrokeMouse

final class MagicMouseRecognitionTests: XCTestCase {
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
        XCTAssertEqual(event, .rejected(.unsupported))
    }

    func testPinchNeedsExactlyTwoFingersOnMagicMouse() {
        XCTAssertEqual(pinch(fingers: 2, endScale: 1.6), .recognized(.pinch(fingers: 2, direction: .outward)))
        XCTAssertEqual(pinch(fingers: 3, endScale: 1.6), .rejected(.unsupported))
    }

    func testSmallRadiusRotationCannotMasqueradeAsTap() {
        var classifier = TrackpadGestureClassifier(policy: .magicMouse)
        let start = [1: CGPoint(x: 0.46, y: 0.5), 2: CGPoint(x: 0.54, y: 0.5)]
        let end = [1: CGPoint(x: 0.465, y: 0.48), 2: CGPoint(x: 0.535, y: 0.52)]
        XCTAssertNil(classifier.process(frame(0, start)))
        XCTAssertNil(classifier.process(frame(0.12, end)))
        XCTAssertEqual(classifier.process(frame(0.18, [:])), .rejected(.unsupported))
    }

    func testStaggeredPairCanJoinAfterSingleFingerWouldHaveLocked() {
        var classifier = TrackpadGestureClassifier(policy: .magicMouse)
        let first = [1: CGPoint(x: 0.44, y: 0.5)]
        XCTAssertNil(classifier.process(frame(0, first)))
        XCTAssertNil(classifier.process(frame(0.12, first)))
        XCTAssertNil(classifier.process(frame(0.15, points(2))))
        XCTAssertNil(classifier.process(frame(0.24, points(2))))
        XCTAssertEqual(classifier.process(frame(0.30, [:])), .recognized(.tap(fingers: 2)))
    }

    func testTwoFingerDoubleTapRequiresSamePhysicalDevice() {
        var resolver = TrackpadTapSequenceResolver(doubleClickInterval: 0.3, fingerRange: 2...4)
        let first = TrackpadTap(deviceID: 1, fingers: 2, centroid: .zero, timestamp: 1)
        let other = TrackpadTap(deviceID: 2, fingers: 2, centroid: .zero, timestamp: 1.1)
        let last = TrackpadTap(deviceID: 2, fingers: 2, centroid: .zero, timestamp: 1.2)
        XCTAssertEqual(resolver.register(first, availability: .singleAndDouble), [])
        XCTAssertEqual(resolver.register(other, availability: .singleAndDouble), [.single(first)])
        XCTAssertEqual(resolver.register(last, availability: .singleAndDouble),
                       [.double(first: other, second: last)])

        var trackpad = TrackpadTapSequenceResolver(doubleClickInterval: 0.3)
        XCTAssertEqual(trackpad.register(first, availability: .singleOnly), [.invalidTimestamp])
    }

    func testEverySwipeDirectionForTwoToFourFingers() {
        let deltas: [(CGFloat, CGFloat, TrackpadSwipeDirection)] = [
            (0.14, 0, .right), (-0.14, 0, .left), (0, 0.14, .up), (0, -0.14, .down),
        ]
        for count in 2...4 {
            for (dx, dy, direction) in deltas {
                var classifier = TrackpadGestureClassifier(policy: .magicMouse)
                let start = points(count)
                let end = start.mapValues { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                XCTAssertNil(classifier.process(frame(0, start)))
                XCTAssertNil(classifier.process(frame(0.15, end)))
                XCTAssertEqual(classifier.process(frame(0.2, [:])),
                               .recognized(.swipe(fingers: count, direction: direction)))
            }
        }
        XCTAssertEqual(run(.magicMouse, fingers: 5, travel: 0.3, duration: 0.2),
                       .rejected(.unsupported))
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

final class MultitouchFrameConditionerTests: XCTestCase {
    private func input(
        _ id: UInt64, _ phase: TrackpadTouchPhase, _ device: MultitouchDeviceKind = .magicMouse
    ) -> TrackpadTouchFrame {
        TrackpadTouchFrame(
            timestamp: 1,
            contacts: [.init(id: 1, phase: phase, position: .zero)],
            device: device, deviceID: id, senderID: id + 100
        )
    }

    func testSameKindContactsAndLiftsCannotMoveBetweenDevices() {
        for kind: MultitouchDeviceKind in [.trackpad, .magicMouse] {
            let conditioner = MultitouchFrameConditioner()
            let first = input(1, .began, kind)
            let other = input(2, .began, kind)
            XCTAssertEqual(conditioner.process(first), [first])
            XCTAssertTrue(conditioner.process(other).isEmpty)
            XCTAssertTrue(conditioner.process(input(2, .ended, kind)).isEmpty)
            XCTAssertTrue(conditioner.process(other).isEmpty)
            XCTAssertEqual(conditioner.process(input(1, .ended, kind)).count, 1)
            XCTAssertTrue(conditioner.process(input(2, .moved, kind)).isEmpty)
            XCTAssertTrue(conditioner.process(input(2, .ended, kind)).isEmpty)
            XCTAssertEqual(conditioner.process(other), [other])
        }
    }

    func testDisabledRestingMouseDoesNotBlockTrackpadOrStartMidstream() {
        let conditioner = MultitouchFrameConditioner()
        let trackpad = input(2, .began, .trackpad)
        let mouse = input(1, .began)
        XCTAssertTrue(conditioner.process(mouse, isEnabled: false).isEmpty)
        XCTAssertEqual(conditioner.process(trackpad), [trackpad])
        XCTAssertTrue(conditioner.process(input(1, .moved), isEnabled: false).isEmpty)
        XCTAssertEqual(conditioner.process(input(2, .ended, .trackpad)).count, 1)
        XCTAssertTrue(conditioner.process(input(1, .moved)).isEmpty)
        XCTAssertTrue(conditioner.process(input(1, .ended)).isEmpty)
        XCTAssertEqual(conditioner.process(mouse), [mouse])
    }

    func testRejectedOwnerReleasesStreamAndResetClearsIgnoredDevices() {
        let conditioner = MultitouchFrameConditioner()
        let mouse = input(1, .began)
        let trackpad = input(2, .began, .trackpad)
        XCTAssertEqual(conditioner.process(mouse), [mouse])
        conditioner.discardSequence(from: mouse)
        XCTAssertTrue(conditioner.process(input(1, .moved)).isEmpty)
        XCTAssertEqual(conditioner.process(trackpad), [trackpad])
        conditioner.reset()
        XCTAssertEqual(conditioner.process(mouse), [mouse])
    }
}
