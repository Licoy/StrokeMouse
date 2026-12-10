import CoreGraphics
import Foundation
import XCTest
@testable import StrokeMouse

/// Replays a real Magic Mouse recording (see `MagicMouseTraceFixture.json`)
/// through the frame segmenter, the classifier and the press arbiter, the same
/// chain the runtime uses, and checks what a user would have triggered.
final class MagicMouseTraceReplayTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Frame: Decodable {
            let s: Int
            let t: Double
            let L: Int
            let R: Int
            /// [id, state, x, y]
            let c: [[Double]]
        }
        let aspect: Double
        let steps: [String: String]
        let frames: [Frame]
    }

    private enum Outcome: Equatable, CustomStringConvertible {
        case tap(Int)
        case swipe(Int, TrackpadSwipeDirection)
        case pinch(TrackpadPinchDirection)
        case tipTap(TipTapSide)
        case click(Int)
        case rejected(String)

        var description: String {
            switch self {
            case .tap(let n): return "tap\(n)"
            case .swipe(let n, let d): return "swipe\(n)\(d)"
            case .pinch(let d): return "pinch-\(d)"
            case .tipTap(let s): return "tipTap-\(s)"
            case .click(let n): return "click\(n)"
            case .rejected(let r): return "rejected(\(r))"
            }
        }

        var isRecognition: Bool {
            if case .rejected = self { return false }
            return true
        }
    }

    // MARK: Expectations

    func testSingleFingerScrollTriggersNothing() throws {
        XCTAssertEqual(try recognitions(step: 3), [])
    }

    func testPlainLeftAndRightClicksTriggerNothing() throws {
        XCTAssertEqual(try recognitions(step: 15), [])
    }

    func testThreeFingerSwipeDownRecognizedThreeTimes() throws {
        XCTAssertEqual(
            try recognitions(step: 6),
            Array(repeating: .swipe(3, .down), count: 3)
        )
    }

    func testTwoFingerSwipesDownThenUp() throws {
        XCTAssertEqual(
            try recognitions(step: 8),
            [.swipe(2, .down), .swipe(2, .down), .swipe(2, .up), .swipe(2, .up)]
        )
    }

    func testTwoFingerTapsRecognizedThreeTimes() throws {
        XCTAssertEqual(
            try recognitions(step: 9),
            Array(repeating: .tap(2), count: 3)
        )
    }

    func testThreeFingerTapsRecognizeAtLeastTwoOfThree() throws {
        let taps = try recognitions(step: 5).filter { $0 == .tap(3) }
        XCTAssertGreaterThanOrEqual(taps.count, 2)
    }

    func testFourFingerTapsThenFourFingerClicks() throws {
        let outcomes = try recognitions(step: 14)
        XCTAssertEqual(outcomes.filter { $0 == .tap(4) }.count, 3)
        XCTAssertEqual(outcomes.filter { $0 == .click(4) }.count, 3)
    }

    func testPinchInTwiceThenOutTwice() throws {
        XCTAssertEqual(
            try recognitions(step: 11),
            [.pinch(.inward), .pinch(.inward), .pinch(.outward), .pinch(.outward)]
        )
    }

    func testTipTapLeftRecognizedThreeTimes() throws {
        XCTAssertEqual(
            try recognitions(step: 13),
            Array(repeating: .tipTap(.left), count: 3)
        )
    }

    func testTipTapRightRecognizedTwiceThenPressedAttemptRejected() throws {
        XCTAssertEqual(
            try recognitions(step: 12),
            [.tipTap(.right), .tipTap(.right)]
        )
        XCTAssertTrue(
            try replay(step: 12).contains(.rejected("physicallyPressed")),
            "The accidental press must reject the third attempt"
        )
    }

    func testThreeFingerClicksAllCountThreeFingers() throws {
        XCTAssertEqual(
            try recognitions(step: 4),
            Array(repeating: .click(3), count: 6)
        )
    }

    func testTwoFingerClicksAllCountTwoFingers() throws {
        XCTAssertEqual(
            try recognitions(step: 10),
            Array(repeating: .click(2), count: 3)
        )
    }

    func testSloppyThreeFingerSwipesNeverReportWrongDirection() throws {
        let outcomes = try recognitions(step: 7)
        print("magic-mouse step 7 recognitions: \(outcomes)")
        let allowed: [TrackpadSwipeDirection] = [.up, .left, .right]
        for outcome in outcomes {
            switch outcome {
            case .swipe(let fingers, let direction):
                XCTAssertEqual(fingers, 3)
                XCTAssertTrue(allowed.contains(direction), "\(outcome)")
            case .tap, .pinch, .tipTap, .click:
                XCTFail("Unexpected \(outcome) during step 7")
            case .rejected:
                break
            }
        }
    }

    // MARK: Harness

    private func recognitions(step: Int) throws -> [Outcome] {
        try replay(step: step).filter(\.isRecognition)
    }

    private func replay(step: Int) throws -> [Outcome] {
        let fixture = try Self.loadFixture()
        let aspect = CGFloat(fixture.aspect)
        var segmenter = MagicMouseFrameSegmenter()
        let arbiter = TrackpadPressArbiter(policy: .magicMouse)
        var classifier = TrackpadGestureClassifier(policy: .magicMouse)
        var outcomes: [Outcome] = []

        var sequenceID: UInt64 = 0
        var inSequence = false
        var restingAtBegin: [TrackpadTouchContact] = []
        var centroid = CGPoint.zero
        var pressed = false
        var terminal = false
        var previousButtons = false
        // Only the click steps configure click gestures; elsewhere a press
        // merely marks its sequence.
        let armed: Set<Int> = [4, 10, 14].contains(step) ? [2, 3, 4] : []

        for raw in fixture.frames where raw.s == step {
            let frame = TrackpadTouchFrame(
                timestamp: raw.t,
                contacts: raw.c.map {
                    TrackpadTouchContact(
                        id: Int($0[0]),
                        phase: $0[1] == 3 ? .began : ($0[1] == 4 ? .moved : .ended),
                        position: CGPoint(x: $0[2], y: $0[3])
                    )
                },
                device: .magicMouse,
                surfaceAspect: aspect
            )
            let buttons = raw.L == 1 || raw.R == 1
            let risingEdge = buttons && !previousButtons
            previousButtons = buttons

            let virtualFrames = segmenter.process(frame)
            for virtual in virtualFrames {
                let active = virtual.contacts.filter(\.phase.isActive)
                if !active.isEmpty, !inSequence {
                    sequenceID += 1
                    inSequence = true
                    classifier = TrackpadGestureClassifier(policy: .magicMouse)
                    restingAtBegin = virtual.restingContacts
                    pressed = false
                    terminal = false
                }
                let recordedPressed = arbiter.record(virtual, sequenceID: sequenceID)
                if inSequence, !active.isEmpty {
                    arbiter.arm(sequenceID: sequenceID, fingerCounts: armed)
                }
                pressed = pressed || recordedPressed
                if !active.isEmpty {
                    centroid = CGPoint(
                        x: active.map(\.position.x).reduce(0, +) / CGFloat(active.count),
                        y: active.map(\.position.y).reduce(0, +) / CGFloat(active.count)
                    )
                }
                if let event = classifier.process(virtual), !terminal {
                    terminal = true
                    switch event {
                    case .recognized where pressed:
                        outcomes.append(.rejected("physicallyPressed"))
                    case .recognized(.tap(let fingers)) where fingers == 1:
                        if restingAtBegin.count == 1, let rest = restingAtBegin.first {
                            outcomes.append(.tipTap(centroid.x < rest.position.x ? .left : .right))
                        } else {
                            outcomes.append(.rejected("tap1WithoutRestingFinger"))
                        }
                    case .recognized(.tap(let fingers)):
                        outcomes.append(.tap(fingers))
                    case .recognized(.swipe(let fingers, let direction)):
                        outcomes.append(.swipe(fingers, direction))
                    case .recognized(.pinch(let fingers, let direction)):
                        outcomes.append(fingers == 2 ? .pinch(direction) : .rejected("pinch\(fingers)"))
                    case .recognized(.rotate):
                        outcomes.append(.rejected("rotate"))
                    case .rejected(let reason):
                        outcomes.append(.rejected("\(reason)"))
                    }
                }
                if active.isEmpty {
                    inSequence = false
                }
            }
            if risingEdge {
                switch arbiter.press(button: raw.L == 1 ? .left : .right, canSwallow: true) {
                case .unrelated:
                    break
                case .observed:
                    pressed = true
                case .click(let press):
                    pressed = true
                    terminal = true
                    outcomes.append(.click(press.fingers))
                }
            }
        }
        return outcomes
    }

    private static func loadFixture() throws -> Fixture {
        let url = try XCTUnwrap(
            Bundle(for: MagicMouseTraceReplayTests.self).url(
                forResource: "MagicMouseTraceFixture",
                withExtension: "json"
            )
        )
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }
}
