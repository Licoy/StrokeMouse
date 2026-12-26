import CoreGraphics
import XCTest
@testable import StrokeMouse

final class MouseEventTapTests: XCTestCase {
    private let replayEventMarker: Int64 = 0x5354524F4B454D4F

    func testTapIsConfiguredAsActiveFilter() {
        XCTAssertEqual(MouseEventTap.tapOptions, .defaultTap)
    }

    func testWheelCombinationsReserveInputBeforeSessionScrollUtilities() {
        XCTAssertEqual(
            MouseEventTap.tapLocations(includingScroll: true),
            [.cghidEventTap, .cgSessionEventTap]
        )
        XCTAssertEqual(MouseEventTap.tapLocations(includingScroll: false), [.cgSessionEventTap])
    }

    func testEventsOfInterestExcludesAllContinuousMouseMovement() {
        let mask = MouseEventTap.eventsOfInterestMask

        XCTAssertFalse(maskContains(mask, .mouseMoved),
                       "Filtering movement can freeze the system cursor on macOS 14")
        XCTAssertFalse(maskContains(mask, .leftMouseDown))
        XCTAssertFalse(maskContains(mask, .leftMouseUp))
        XCTAssertFalse(maskContains(mask, .leftMouseDragged))
        XCTAssertFalse(maskContains(mask, .rightMouseDragged))
        XCTAssertFalse(maskContains(mask, .otherMouseDragged))

        XCTAssertTrue(maskContains(mask, .rightMouseDown))
        XCTAssertTrue(maskContains(mask, .rightMouseUp))
        XCTAssertTrue(maskContains(mask, .otherMouseDown))
        XCTAssertTrue(maskContains(mask, .otherMouseUp))
    }

    func testWatchedRightButtonFiltersOnlyDownAndUp() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.right]
        var observedKinds: [String] = []
        var observedEventCount = 0
        tap.onEvent = { event, _ in
            observedEventCount += 1
            if case .buttonDown = event {
                observedKinds.append("down")
            } else if case .buttonUp = event {
                observedKinds.append("up")
            }
        }

        let down = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let drag = try makeMouseEvent(type: .rightMouseDragged, button: .right)
        let up = try makeMouseEvent(type: .rightMouseUp, button: .right)

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        let returnedDrag = try XCTUnwrap(tap.handle(type: .rightMouseDragged, event: drag))
        XCTAssertTrue(returnedDrag.takeUnretainedValue() === drag)
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertEqual(observedKinds, ["down", "up"])
        XCTAssertEqual(observedEventCount, 2)
    }

    func testWatchedOtherButtonDragPassesThroughUnchangedWithoutNotification() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.middle]
        var observedEventCount = 0
        tap.onEvent = { _, _ in observedEventCount += 1 }

        let down = try makeMouseEvent(type: .otherMouseDown, button: .center)
        let drag = try makeMouseEvent(type: .otherMouseDragged, button: .center)
        let up = try makeMouseEvent(type: .otherMouseUp, button: .center)

        XCTAssertNil(tap.handle(type: .otherMouseDown, event: down))
        let returnedDrag = try XCTUnwrap(tap.handle(type: .otherMouseDragged, event: drag))
        XCTAssertTrue(returnedDrag.takeUnretainedValue() === drag)
        XCTAssertNil(tap.handle(type: .otherMouseUp, event: up))
        XCTAssertEqual(observedEventCount, 2)
    }

    func testLeftButtonEventsPassThroughIfHandled() throws {
        // Left is outside the live mask; handle must still never swallow it.
        let tap = MouseEventTap()
        let down = try makeMouseEvent(type: .leftMouseDown, button: .left)
        let drag = try makeMouseEvent(type: .leftMouseDragged, button: .left)
        let up = try makeMouseEvent(type: .leftMouseUp, button: .left)

        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .leftMouseDragged, event: drag))
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: up))
    }

    func testUnwatchedRightButtonEventsPassThrough() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.middle]
        var observedEventCount = 0
        tap.onEvent = { _, _ in observedEventCount += 1 }

        let down = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let drag = try makeMouseEvent(type: .rightMouseDragged, button: .right)
        let up = try makeMouseEvent(type: .rightMouseUp, button: .right)

        XCTAssertNotNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .rightMouseDragged, event: drag))
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertEqual(observedEventCount, 0)
    }

    func testUnpairedWatchedButtonUpPassesThrough() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.right]
        let up = try makeMouseEvent(type: .rightMouseUp, button: .right)

        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
    }

    func testMagicMouseRightClickPrecedesDrawingAndOnlyConsumesItsOwnUp() throws {
        let tap = MouseEventTap(senderIDProvider: { $0.timestamp })
        tap.shouldCapture = { _, _, _ in
            XCTFail("A claimed press cannot also start a drawing")
            return .passThrough
        }
        tap.onEvent = { _, _ in XCTFail("No drawing or chord events") }
        var senders: [UInt64] = []
        tap.magicMousePress.onPress = { sender, canSwallow in
            XCTAssertTrue(canSwallow)
            senders.append(sender)
            return .swallow
        }
        let down = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let up = try makeMouseEvent(type: .rightMouseUp, button: .right)
        down.timestamp = 42
        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertTrue(tap.magicMousePress.hasPendingRelease)
        XCTAssertNotNil(tap.handle(type: .tapDisabledByTimeout, event: down))
        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: up))
        up.timestamp = 43
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        up.timestamp = 42
        for marker in [replayEventMarker, MouseEventTap.combinationReplayMarker] {
            let replayDown = try makeMouseEvent(type: .rightMouseDown, button: .right)
            let replayUp = try makeMouseEvent(type: .rightMouseUp, button: .right)
            replayDown.timestamp = 42
            replayUp.timestamp = 42
            replayDown.setIntegerValueField(.eventSourceUserData, value: marker)
            replayUp.setIntegerValueField(.eventSourceUserData, value: marker)
            XCTAssertEqual(replayDown.getIntegerValueField(.eventSourceUserData), marker)
            XCTAssertEqual(replayUp.getIntegerValueField(.eventSourceUserData), marker)
            XCTAssertNotNil(tap.handle(type: .rightMouseDown, event: replayDown))
            XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: replayUp))
        }
        XCTAssertEqual(up.getIntegerValueField(.eventSourceUserData), 0)
        XCTAssertEqual(up.timestamp, 42)
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertFalse(tap.magicMousePress.hasPendingRelease)
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertEqual(senders, [42])
    }

    func testUnclaimedRightPressStillDrawsAndInterruptedDrawingCannotBeReclaimed() throws {
        let tap = MouseEventTap(senderIDProvider: { _ in 42 }, buttonStateProvider: { _ in true })
        var decisions: [Bool] = []
        tap.magicMousePress.onPress = { _, canSwallow in
            decisions.append(canSwallow)
            return canSwallow ? .passThrough : .swallow
        }
        var observed: [String] = []
        tap.onEvent = { event, _ in observed.append(Self.describe(event)) }
        let down = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let up = try makeMouseEvent(type: .rightMouseUp, button: .right)

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .tapDisabledByTimeout, event: down))
        XCTAssertNotNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertEqual(decisions, [true, true, false])
        XCTAssertEqual(observed, ["down", "up", "down", "interrupted", "drained"])
        XCTAssertFalse(tap.magicMousePress.hasPendingRelease)
    }

    func testInterleavedRightClicksPairOnlyBySender() throws {
        let tap = MouseEventTap(senderIDProvider: { $0.timestamp })
        tap.watchedButtons = []
        var releases = 0
        tap.magicMousePress.onRelease = { releases += 1 }
        tap.magicMousePress.onPress = { sender, _ in
            XCTAssertNotEqual(sender, 0)
            return sender == 42 || sender == 44 ? .swallow : .passThrough
        }
        let down = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let up = try makeMouseEvent(type: .rightMouseUp, button: .right)
        down.timestamp = 42
        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        for sender in [0, 43] as [UInt64] {
            down.timestamp = sender
            XCTAssertNotNil(tap.handle(type: .rightMouseDown, event: down))
            up.timestamp = sender
            XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        }
        down.timestamp = 44
        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        up.timestamp = 42
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertTrue(tap.magicMousePress.hasPendingRelease)
        XCTAssertEqual(releases, 0)
        up.timestamp = 44
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertFalse(tap.magicMousePress.hasPendingRelease)
        XCTAssertEqual(releases, 1)
    }

    func testMagicMouseFreshDownDrainsLostReleaseAndStopClearsPair() throws {
        let tap = MouseEventTap(senderIDProvider: { _ in 42 })
        tap.watchedButtons = []
        var releases = 0
        tap.magicMousePress.onRelease = { releases += 1 }
        tap.magicMousePress.onPress = { _, _ in .swallow }
        let down = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let up = try makeMouseEvent(type: .rightMouseUp, button: .right)
        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        tap.magicMousePress.onPress = nil
        XCTAssertNotNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertEqual(releases, 1)
        tap.magicMousePress.onPress = { _, _ in .swallow }
        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        tap.stop()
        XCTAssertFalse(tap.magicMousePress.hasPendingRelease)
        XCTAssertEqual(releases, 1)
    }

    func testRejectedSessionClaimPassesDownAndUpThroughUnchanged() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.right]
        var offeredLocation: CGPoint?
        tap.shouldCapture = { _, location, _ in
            offeredLocation = location
            return .passThrough
        }
        var observedEventCount = 0
        tap.onEvent = { _, _ in observedEventCount += 1 }
        let down = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let up = try makeMouseEvent(type: .rightMouseUp, button: .right)

        XCTAssertNotNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertEqual(observedEventCount, 0)
        // The owner decides from the down edge's own location (target app).
        XCTAssertEqual(offeredLocation, down.location)
    }

    func testTaggedReplayEventsPassThroughWithoutBeingObserved() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.right]
        var observedEventCount = 0
        tap.onEvent = { _, _ in observedEventCount += 1 }

        let events = try XCTUnwrap(MouseEventTap.makeReplayEvents(
            button: .right,
            location: CGPoint(x: 120, y: 80)
        ))

        XCTAssertEqual(
            events.down.getIntegerValueField(.eventSourceUserData),
            replayEventMarker
        )
        XCTAssertEqual(
            events.up.getIntegerValueField(.eventSourceUserData),
            replayEventMarker
        )
        XCTAssertNotNil(tap.handle(type: .rightMouseDown, event: events.down))
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: events.up))
        XCTAssertEqual(observedEventCount, 0)
    }

    func testTapDisableInterruptsCaptureAndWaitsForPhysicalButtonUp()
        throws
    {
        let tap = MouseEventTap(buttonStateProvider: { _ in true })
        tap.watchedButtons = [.right]
        var observed: [(kind: String, generation: UInt64)] = []
        tap.onEvent = { event, generation in
            let kind: String
            switch event {
            case .buttonDown: kind = "down"
            case .buttonUp: kind = "up"
            case .chordClick: kind = "chord"
            case .scroll: kind = "scroll"
            case .interrupted: kind = "interrupted"
            case .drained: kind = "drained"
            }
            observed.append((kind, generation))
        }

        let down = try makeMouseEvent(
            type: .rightMouseDown,
            button: .right
        )
        let up = try makeMouseEvent(
            type: .rightMouseUp,
            button: .right
        )

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNotNil(tap.handle(
            type: .tapDisabledByTimeout,
            event: down
        ))
        XCTAssertFalse(tap.isCurrentEventGeneration(0))
        XCTAssertTrue(tap.isCurrentEventGeneration(1))

        // The matching up must pass through and only drain the interrupted
        // physical press. A fresh press can then begin a new sequence.
        XCTAssertNotNil(tap.handle(type: .rightMouseUp, event: up))
        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: up))

        XCTAssertEqual(observed.map(\.kind), [
            "down",
            "interrupted",
            "drained",
            "down",
            "up",
        ])
        XCTAssertEqual(observed.map(\.generation), [0, 1, 1, 1, 1])
    }

    func testTapDisableImmediatelyDrainsButtonAlreadyReleased()
        throws
    {
        let tap = MouseEventTap(buttonStateProvider: { _ in false })
        tap.watchedButtons = [.right]
        var observed: [String] = []
        tap.onEvent = { event, _ in
            switch event {
            case .buttonDown: observed.append("down")
            case .buttonUp: observed.append("up")
            case .chordClick: observed.append("chord")
            case .scroll: observed.append("scroll")
            case .interrupted: observed.append("interrupted")
            case .drained: observed.append("drained")
            }
        }
        let down = try makeMouseEvent(
            type: .rightMouseDown,
            button: .right
        )

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: down))
        XCTAssertNotNil(tap.handle(
            type: .tapDisabledByTimeout,
            event: down
        ))

        XCTAssertEqual(observed, ["down", "interrupted", "drained"])
    }

    func testChordClickMaskAddsOnlyLeftEdges() {
        let mask = MouseEventTap.chordClickMask

        XCTAssertTrue(maskContains(mask, .leftMouseDown))
        XCTAssertTrue(maskContains(mask, .leftMouseUp))
        XCTAssertFalse(maskContains(mask, .leftMouseDragged),
                       "Filtering movement can freeze the system cursor on macOS 14")
        XCTAssertFalse(maskContains(mask, .mouseMoved))
        XCTAssertFalse(maskContains(mask, .rightMouseDown))
    }

    func testChordCapableCaptureSwallowsPairedLeftClick() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.right]
        tap.shouldCapture = { _, _, _ in .capture(acceptsChordClick: true) }
        var observed: [String] = []
        tap.onEvent = { event, _ in observed.append(Self.describe(event)) }

        let rightDown = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let rightUp = try makeMouseEvent(type: .rightMouseUp, button: .right)
        let leftDown = try makeMouseEvent(type: .leftMouseDown, button: .left)
        let leftUp = try makeMouseEvent(type: .leftMouseUp, button: .left)

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: rightDown))
        XCTAssertNil(tap.handle(type: .leftMouseDown, event: leftDown))
        XCTAssertNil(tap.handle(type: .leftMouseUp, event: leftUp))
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: rightUp))

        XCTAssertEqual(observed, ["down", "chord:right", "up"])
    }

    func testChordLeftUpAfterTriggerReleaseIsStillSwallowed() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.right]
        tap.shouldCapture = { _, _, _ in .capture(acceptsChordClick: true) }
        let rightDown = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let rightUp = try makeMouseEvent(type: .rightMouseUp, button: .right)
        let leftDown = try makeMouseEvent(type: .leftMouseDown, button: .left)
        let leftUp = try makeMouseEvent(type: .leftMouseUp, button: .left)

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: rightDown))
        XCTAssertNil(tap.handle(type: .leftMouseDown, event: leftDown))
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: rightUp))
        // The app never saw this down, so it must not see the up either.
        XCTAssertNil(tap.handle(type: .leftMouseUp, event: leftUp))

        // The next ordinary click belongs to the app again.
        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: leftDown))
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: leftUp))
    }

    func testLeftClickPassesThroughWhenSessionDeclinesChords() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.right]
        tap.shouldCapture = { _, _, _ in .capture(acceptsChordClick: false) }
        var observed: [String] = []
        tap.onEvent = { event, _ in observed.append(Self.describe(event)) }
        let rightDown = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let rightUp = try makeMouseEvent(type: .rightMouseUp, button: .right)
        let leftDown = try makeMouseEvent(type: .leftMouseDown, button: .left)
        let leftUp = try makeMouseEvent(type: .leftMouseUp, button: .left)

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: rightDown))
        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: leftDown))
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: leftUp))
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: rightUp))

        XCTAssertEqual(observed, ["down", "up"])
    }

    func testLeftPressHeldBeforeTriggerKeepsItsUp() throws {
        let tap = MouseEventTap()
        tap.watchedButtons = [.right]
        tap.shouldCapture = { _, _, _ in .capture(acceptsChordClick: true) }
        var observed: [String] = []
        tap.onEvent = { event, _ in observed.append(Self.describe(event)) }
        let rightDown = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let rightUp = try makeMouseEvent(type: .rightMouseUp, button: .right)
        let leftDown = try makeMouseEvent(type: .leftMouseDown, button: .left)
        let leftUp = try makeMouseEvent(type: .leftMouseUp, button: .left)

        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: leftDown))
        XCTAssertNil(tap.handle(type: .rightMouseDown, event: rightDown))
        // The app received this press's down, so its up is not a chord.
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: leftUp))
        XCTAssertNil(tap.handle(type: .rightMouseUp, event: rightUp))

        XCTAssertEqual(observed, ["down", "up"])
    }

    func testInterruptedChordStillOwesItsLeftUp() throws {
        let tap = MouseEventTap(buttonStateProvider: { _ in false })
        tap.watchedButtons = [.right]
        tap.shouldCapture = { _, _, _ in .capture(acceptsChordClick: true) }
        let rightDown = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let leftDown = try makeMouseEvent(type: .leftMouseDown, button: .left)
        let leftUp = try makeMouseEvent(type: .leftMouseUp, button: .left)

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: rightDown))
        XCTAssertNil(tap.handle(type: .leftMouseDown, event: leftDown))
        XCTAssertNotNil(tap.handle(type: .tapDisabledByTimeout, event: leftDown))

        XCTAssertNil(tap.handle(type: .leftMouseUp, event: leftUp))
    }

    func testFreshLeftPressClearsChordUpLostWhileDisabled() throws {
        let tap = MouseEventTap(buttonStateProvider: { _ in false })
        tap.watchedButtons = [.right]
        tap.shouldCapture = { _, _, _ in .capture(acceptsChordClick: true) }
        let rightDown = try makeMouseEvent(type: .rightMouseDown, button: .right)
        let leftDown = try makeMouseEvent(type: .leftMouseDown, button: .left)
        let leftUp = try makeMouseEvent(type: .leftMouseUp, button: .left)

        XCTAssertNil(tap.handle(type: .rightMouseDown, event: rightDown))
        XCTAssertNil(tap.handle(type: .leftMouseDown, event: leftDown))
        // The owed up reaches the app while the system has the tap disabled.
        XCTAssertNotNil(tap.handle(type: .tapDisabledByTimeout, event: leftDown))

        XCTAssertNotNil(tap.handle(type: .leftMouseDown, event: leftDown))
        XCTAssertNotNil(tap.handle(type: .leftMouseUp, event: leftUp))
    }

    func testQuartzLocationConvertsToAppKitCoordinates() {
        let converted = GestureRuntime.appKitLocation(
            fromQuartz: CGPoint(x: 10, y: 30),
            zeroScreenMaxY: 1080
        )
        XCTAssertEqual(converted, CGPoint(x: 10, y: 1050))

        let origin = GestureRuntime.appKitLocation(
            fromQuartz: .zero,
            zeroScreenMaxY: 900
        )
        XCTAssertEqual(origin, CGPoint(x: 0, y: 900))
    }

    private static func describe(_ event: MouseEventTap.EventKind) -> String {
        switch event {
        case .buttonDown: return "down"
        case .buttonUp: return "up"
        case .chordClick(let button): return "chord:\(button.rawValue)"
        case .scroll: return "scroll"
        case .interrupted: return "interrupted"
        case .drained: return "drained"
        }
    }

    private func maskContains(_ mask: CGEventMask, _ type: CGEventType) -> Bool {
        mask & CGEventMask(1 << type.rawValue) != 0
    }

    private func makeMouseEvent(
        type: CGEventType,
        button: CGMouseButton
    ) throws -> CGEvent {
        try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: CGPoint(x: 120, y: 80),
            mouseButton: button
        ))
    }
}
