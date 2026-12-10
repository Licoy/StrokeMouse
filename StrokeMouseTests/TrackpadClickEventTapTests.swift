import CoreGraphics
import XCTest
@testable import StrokeMouse

final class TrackpadClickEventTapTests: XCTestCase {
    func testMaskHoldsOnlyLeftAndRightEdges() {
        let mask = TrackpadClickEventTap.eventsOfInterestMask

        XCTAssertTrue(maskContains(mask, .leftMouseDown))
        XCTAssertTrue(maskContains(mask, .leftMouseUp))
        XCTAssertTrue(maskContains(mask, .rightMouseDown))
        XCTAssertTrue(maskContains(mask, .rightMouseUp))
        XCTAssertFalse(maskContains(mask, .rightMouseDragged))
        XCTAssertFalse(maskContains(mask, .leftMouseDragged),
                       "Filtering movement can freeze the system cursor")
        XCTAssertFalse(maskContains(mask, .mouseMoved))
        XCTAssertFalse(maskContains(mask, .otherMouseDown))
    }

    func testOnlyClickGesturesInstallAnActiveFilter() {
        XCTAssertEqual(
            TrackpadClickEventTap.tapOptions(interceptsPresses: true),
            .defaultTap
        )
        XCTAssertEqual(
            TrackpadClickEventTap.tapOptions(interceptsPresses: false),
            .listenOnly
        )
    }

    func testSwallowedDownAlsoSwallowsItsPairedUp() throws {
        let tap = TrackpadClickEventTap()
        tap.interceptsPresses = true
        var offeredSwallow: [Bool] = []
        tap.onPress = { canSwallow, _ in
            offeredSwallow.append(canSwallow)
            return .swallow
        }
        let down = try makeEvent(.leftMouseDown)
        let up = try makeEvent(.leftMouseUp)
        let nextUp = try makeEvent(.leftMouseUp)

        XCTAssertNil(tap.handle(type: .leftMouseDown, event: down))
        XCTAssertNil(tap.handle(type: .leftMouseUp, event: up))
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: nextUp))
        XCTAssertEqual(offeredSwallow, [true])
    }

    func testPassedThroughDownKeepsItsUp() throws {
        let tap = TrackpadClickEventTap()
        tap.interceptsPresses = true
        tap.onPress = { _, _ in .passThrough }
        let down = try makeEvent(.leftMouseDown)
        let up = try makeEvent(.leftMouseUp)

        let returnedDown = try XCTUnwrap(
            tap.handle(type: .leftMouseDown, event: down)
        )
        XCTAssertTrue(returnedDown.takeUnretainedValue() === down)
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: up))
    }

    func testListenOnlyTapReportsPressButNeverSwallows() throws {
        let tap = TrackpadClickEventTap()
        tap.interceptsPresses = false
        var offeredSwallow: [Bool] = []
        tap.onPress = { canSwallow, _ in
            offeredSwallow.append(canSwallow)
            return .swallow
        }
        let down = try makeEvent(.leftMouseDown)
        let up = try makeEvent(.leftMouseUp)

        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: up))
        XCTAssertEqual(offeredSwallow, [false])
    }

    func testFreshDownClearsAnUpOwedFromALostPair() throws {
        let tap = TrackpadClickEventTap()
        tap.interceptsPresses = true
        var decisions: [TrackpadClickEventTap.PressDecision] = [
            .swallow,
            .passThrough,
        ]
        tap.onPress = { _, _ in decisions.removeFirst() }
        let swallowedDown = try makeEvent(.leftMouseDown)
        let freshDown = try makeEvent(.leftMouseDown)
        let up = try makeEvent(.leftMouseUp)

        XCTAssertNil(tap.handle(type: .leftMouseDown, event: swallowedDown))
        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: freshDown))
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: up))
    }

    func testReplayedEventsBypassPressHandling() throws {
        let tap = TrackpadClickEventTap()
        tap.interceptsPresses = true
        var pressCount = 0
        tap.onPress = { _, _ in
            pressCount += 1
            return .swallow
        }
        let down = try makeEvent(.leftMouseDown)
        down.setIntegerValueField(
            .eventSourceUserData,
            value: MouseEventTap.replayEventMarker
        )

        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: down))
        XCTAssertEqual(pressCount, 0)
    }

    func testRightDownReportsItsButtonAndOwesOnlyARightUp() throws {
        let tap = TrackpadClickEventTap()
        tap.interceptsPresses = true
        var buttons: [TrackpadPressButton] = []
        tap.onPress = { _, button in
            buttons.append(button)
            return button == .right ? .swallow : .passThrough
        }
        let rightDown = try makeEvent(.rightMouseDown)
        let leftDown = try makeEvent(.leftMouseDown)
        let leftUp = try makeEvent(.leftMouseUp)
        let rightUp = try makeEvent(.rightMouseUp)
        let nextRightUp = try makeEvent(.rightMouseUp)

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: rightDown))
        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: leftDown))
        // The left up is not owed; only the right up is.
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: leftUp))
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: rightUp))
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: nextRightUp))
        XCTAssertEqual(buttons, [.right, .left])
    }

    func testSwallowedLeftDownDoesNotSwallowARightUp() throws {
        let tap = TrackpadClickEventTap()
        tap.interceptsPresses = true
        tap.onPress = { _, button in button == .left ? .swallow : .passThrough }
        let leftDown = try makeEvent(.leftMouseDown)
        let rightUp = try makeEvent(.rightMouseUp)
        let leftUp = try makeEvent(.leftMouseUp)

        XCTAssertNil(tap.handle(type: .leftMouseDown, event: leftDown))
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: rightUp))
        XCTAssertNil(tap.handle(type: .leftMouseUp, event: leftUp))
    }

    func testListenOnlyTapReportsRightPressWithoutSwallowing() throws {
        let tap = TrackpadClickEventTap()
        tap.interceptsPresses = false
        var seen: [(Bool, TrackpadPressButton)] = []
        tap.onPress = { canSwallow, button in
            seen.append((canSwallow, button))
            return .swallow
        }
        let down = try makeEvent(.rightMouseDown)
        let up = try makeEvent(.rightMouseUp)

        XCTAssertNotNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.0, false)
        XCTAssertEqual(seen.first?.1, .right)
    }

    private func makeEvent(_ type: CGEventType) throws -> CGEvent {
        let isRight = type == .rightMouseDown || type == .rightMouseUp
        return try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: CGPoint(x: 120, y: 80),
            mouseButton: isRight ? .right : .left
        ))
    }

    private func maskContains(_ mask: CGEventMask, _ type: CGEventType) -> Bool {
        mask & (CGEventMask(1) << type.rawValue) != 0
    }
}
