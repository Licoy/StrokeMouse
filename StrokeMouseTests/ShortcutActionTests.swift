import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import StrokeMouse

final class ShortcutActionTests: XCTestCase {
    func testLegacyControlArrowBuildsCompleteModifierSequence() {
        let plan = ShortcutAction.makeEventPlan(
            keyCode: UInt16(kVK_UpArrow),
            modifiers: UInt(NSEvent.ModifierFlags.control.rawValue)
        )

        XCTAssertEqual(plan, [
            event(kVK_Control, isKeyDown: true, flags: [.maskControl]),
            event(kVK_UpArrow, isKeyDown: true, flags: [.maskControl, .maskSecondaryFn]),
            event(kVK_UpArrow, isKeyDown: false, flags: [.maskControl, .maskSecondaryFn]),
            event(kVK_Control, isKeyDown: false, flags: []),
        ])
    }

    func testLegacyMultipleModifiersPressInFixedOrderAndReleaseInReverse() {
        let modifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
        let plan = ShortcutAction.makeEventPlan(
            keyCode: UInt16(kVK_ANSI_A),
            modifiers: UInt(modifiers.rawValue)
        )

        XCTAssertEqual(plan, [
            event(kVK_Control, isKeyDown: true, flags: [.maskControl]),
            event(kVK_Option, isKeyDown: true, flags: [.maskControl, .maskAlternate]),
            event(kVK_Shift, isKeyDown: true, flags: [.maskControl, .maskAlternate, .maskShift]),
            event(kVK_Command, isKeyDown: true, flags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]),
            event(kVK_ANSI_A, isKeyDown: true, flags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]),
            event(kVK_ANSI_A, isKeyDown: false, flags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]),
            event(kVK_Command, isKeyDown: false, flags: [.maskControl, .maskAlternate, .maskShift]),
            event(kVK_Shift, isKeyDown: false, flags: [.maskControl, .maskAlternate]),
            event(kVK_Option, isKeyDown: false, flags: [.maskControl]),
            event(kVK_Control, isKeyDown: false, flags: []),
        ])
    }

    func testOrderedChordPressesCommandThenOptionAndReleasesInReverse() {
        let chord = ShortcutChord(
            modifiers: [.command, .option],
            keyCode: UInt16(kVK_ANSI_Q)
        )

        let plan = ShortcutAction.makeEventPlan(
            keyCode: UInt16(kVK_ANSI_Q),
            modifiers: UInt(
                NSEvent.ModifierFlags.command.rawValue
                    | NSEvent.ModifierFlags.option.rawValue
            ),
            orderedChord: chord
        )

        XCTAssertEqual(plan, [
            event(kVK_Command, isKeyDown: true, flags: [.maskCommand]),
            event(kVK_Option, isKeyDown: true, flags: [.maskCommand, .maskAlternate]),
            event(kVK_ANSI_Q, isKeyDown: true, flags: [.maskCommand, .maskAlternate]),
            event(kVK_ANSI_Q, isKeyDown: false, flags: [.maskCommand, .maskAlternate]),
            event(kVK_Option, isKeyDown: false, flags: [.maskCommand]),
            event(kVK_Command, isKeyDown: false, flags: []),
        ])
    }

    func testOrderedChordDistinguishesOptionThenCommandOrder() {
        let chord = ShortcutChord(
            modifiers: [.option, .command],
            keyCode: UInt16(kVK_ANSI_Q)
        )

        let plan = ShortcutAction.makeEventPlan(
            keyCode: UInt16(kVK_ANSI_Q),
            modifiers: 0,
            orderedChord: chord
        )

        XCTAssertEqual(plan, [
            event(kVK_Option, isKeyDown: true, flags: [.maskAlternate]),
            event(kVK_Command, isKeyDown: true, flags: [.maskAlternate, .maskCommand]),
            event(kVK_ANSI_Q, isKeyDown: true, flags: [.maskAlternate, .maskCommand]),
            event(kVK_ANSI_Q, isKeyDown: false, flags: [.maskAlternate, .maskCommand]),
            event(kVK_Command, isKeyDown: false, flags: [.maskAlternate]),
            event(kVK_Option, isKeyDown: false, flags: []),
        ])
    }

    func testOrderedModifierOnlyChordOmitsPrimaryKeyEvents() {
        let chord = ShortcutChord(modifiers: [.control, .option], keyCode: nil)

        let plan = ShortcutAction.makeEventPlan(
            keyCode: UInt16(kVK_Option),
            modifiers: UInt(NSEvent.ModifierFlags.control.rawValue),
            orderedChord: chord
        )

        XCTAssertEqual(plan, [
            event(kVK_Control, isKeyDown: true, flags: [.maskControl]),
            event(kVK_Option, isKeyDown: true, flags: [.maskControl, .maskAlternate]),
            event(kVK_Option, isKeyDown: false, flags: [.maskControl]),
            event(kVK_Control, isKeyDown: false, flags: []),
        ])
    }

    func testLegacyProjectionKeepsAllModifiersWhenPrimaryKeyExists() {
        let chord = ShortcutChord(
            modifiers: [.command, .option],
            keyCode: UInt16(kVK_ANSI_Q)
        )

        XCTAssertEqual(chord.legacyKeyCode, UInt16(kVK_ANSI_Q))
        XCTAssertEqual(
            chord.legacyModifiers,
            UInt(
                NSEvent.ModifierFlags.command.rawValue
                    | NSEvent.ModifierFlags.option.rawValue
            )
        )
    }

    func testLegacyProjectionUsesFinalModifierAsPrimaryForModifierOnlyChord() {
        let chord = ShortcutChord(modifiers: [.command, .option], keyCode: nil)

        XCTAssertEqual(chord.legacyKeyCode, UInt16(kVK_Option))
        XCTAssertEqual(
            chord.legacyModifiers,
            UInt(NSEvent.ModifierFlags.command.rawValue)
        )
    }

    func testRecordedShortcutFactoryDerivesCompatibilityFields() {
        let chord = ShortcutChord(
            modifiers: [.command, .option],
            keyCode: UInt16(kVK_ANSI_Q)
        )

        XCTAssertEqual(
            GestureAction.shortcut(chord: chord),
            .shortcut(
                keyCode: UInt16(kVK_ANSI_Q),
                modifiers: UInt(
                    NSEvent.ModifierFlags.command.rawValue
                        | NSEvent.ModifierFlags.option.rawValue
                ),
                display: "⌘⌥Q",
                orderedChord: chord
            )
        )
    }

    func testFunctionAndNavigationKeysReceiveOnlySecondaryFunctionSemantics() {
        let keyCodes = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5,
            kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
            kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
            kVK_Help, kVK_ForwardDelete, kVK_Home, kVK_End,
            kVK_PageUp, kVK_PageDown,
            kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow,
        ]

        for keyCode in keyCodes {
            let plan = ShortcutAction.makeEventPlan(keyCode: UInt16(keyCode), modifiers: 0)

            XCTAssertEqual(
                plan,
                [
                    event(keyCode, isKeyDown: true, flags: [.maskSecondaryFn]),
                    event(keyCode, isKeyDown: false, flags: [.maskSecondaryFn]),
                ],
                "Unexpected semantics for key code \(keyCode)"
            )
        }
    }

    func testKeypadKeysReceiveOnlyNumericPadSemantics() {
        let keyCodes = [
            kVK_ANSI_KeypadClear, kVK_ANSI_KeypadEquals,
            kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadMultiply,
            kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadPlus,
            kVK_ANSI_KeypadEnter, kVK_ANSI_KeypadDecimal,
            kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2,
            kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5,
            kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8,
            kVK_ANSI_Keypad9, kVK_JIS_KeypadComma,
        ]

        for keyCode in keyCodes {
            let plan = ShortcutAction.makeEventPlan(keyCode: UInt16(keyCode), modifiers: 0)

            XCTAssertEqual(
                plan,
                [
                    event(keyCode, isKeyDown: true, flags: [.maskNumericPad]),
                    event(keyCode, isKeyDown: false, flags: [.maskNumericPad]),
                ],
                "Unexpected semantics for key code \(keyCode)"
            )
        }
    }

    func testOrdinaryKeyDoesNotReceiveIntrinsicFlags() {
        XCTAssertEqual(
            ShortcutAction.makeEventPlan(keyCode: UInt16(kVK_ANSI_A), modifiers: 0),
            [
                event(kVK_ANSI_A, isKeyDown: true, flags: []),
                event(kVK_ANSI_A, isKeyDown: false, flags: []),
            ]
        )
    }

    func testAllLegacyControlArrowConfigurationsAreNormalizedAtExecution() {
        for keyCode in [kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow] {
            let plan = ShortcutAction.makeEventPlan(
                keyCode: UInt16(keyCode),
                modifiers: UInt(NSEvent.ModifierFlags.control.rawValue)
            )

            XCTAssertEqual(plan.count, 4)
            XCTAssertEqual(plan[1].flags, [.maskControl, .maskSecondaryFn])
            XCTAssertFalse(plan[1].flags.contains(.maskNumericPad))
        }
    }

    func testCommandTabApplicationSwitchBuildsCompleteModifierSequence() {
        let chord = ApplicationSwitchCommand.commandTab.shortcutChord
        let plan = ShortcutAction.makeEventPlan(
            keyCode: chord.legacyKeyCode,
            modifiers: chord.legacyModifiers,
            orderedChord: chord
        )

        XCTAssertEqual(plan, [
            event(kVK_Command, isKeyDown: true, flags: [.maskCommand]),
            event(kVK_Tab, isKeyDown: true, flags: [.maskCommand]),
            event(kVK_Tab, isKeyDown: false, flags: [.maskCommand]),
            event(kVK_Command, isKeyDown: false, flags: []),
        ])
    }

    func testShiftCommandTabApplicationSwitchReleasesModifiersInReverseOrder() {
        let chord = ApplicationSwitchCommand.shiftCommandTab.shortcutChord
        let plan = ShortcutAction.makeEventPlan(
            keyCode: chord.legacyKeyCode,
            modifiers: chord.legacyModifiers,
            orderedChord: chord
        )

        XCTAssertEqual(plan, [
            event(kVK_Shift, isKeyDown: true, flags: [.maskShift]),
            event(kVK_Command, isKeyDown: true, flags: [.maskShift, .maskCommand]),
            event(kVK_Tab, isKeyDown: true, flags: [.maskShift, .maskCommand]),
            event(kVK_Tab, isKeyDown: false, flags: [.maskShift, .maskCommand]),
            event(kVK_Command, isKeyDown: false, flags: [.maskShift]),
            event(kVK_Shift, isKeyDown: false, flags: []),
        ])
    }

    func testFunctionControlShiftArrowPressesAndReleasesEveryModifier() {
        for arrow in [kVK_LeftArrow, kVK_RightArrow] {
            let chord = ShortcutChord(modifiers: [.function, .control, .shift], keyCode: UInt16(arrow))
            let plan = ShortcutAction.makeEventPlan(keyCode: chord.legacyKeyCode,
                                                    modifiers: chord.legacyModifiers, orderedChord: chord)
            XCTAssertEqual(plan, [
                event(kVK_Function, isKeyDown: true, flags: [.maskSecondaryFn]),
                event(kVK_Control, isKeyDown: true, flags: [.maskSecondaryFn, .maskControl]),
                event(kVK_Shift, isKeyDown: true, flags: [.maskSecondaryFn, .maskControl, .maskShift]),
                event(arrow, isKeyDown: true, flags: [.maskSecondaryFn, .maskControl, .maskShift]),
                event(arrow, isKeyDown: false, flags: [.maskSecondaryFn, .maskControl, .maskShift]),
                event(kVK_Shift, isKeyDown: false, flags: [.maskSecondaryFn, .maskControl]),
                event(kVK_Control, isKeyDown: false, flags: [.maskSecondaryFn]),
                event(kVK_Function, isKeyDown: false, flags: []),
            ])
        }
    }

    func testFunctionLayerHomeReplaysTheTranslatedKey() {
        // Fn+⌃⇧← reaches apps as Home; replaying ← would collide with ⌃← (previous Space).
        let chord = ShortcutChord(modifiers: [.control, .shift, .function], keyCode: UInt16(kVK_Home))
        let plan = ShortcutAction.makeEventPlan(keyCode: chord.legacyKeyCode,
                                                modifiers: chord.legacyModifiers, orderedChord: chord)
        XCTAssertEqual(plan, [
            event(kVK_Control, isKeyDown: true, flags: [.maskControl]),
            event(kVK_Shift, isKeyDown: true, flags: [.maskControl, .maskShift]),
            event(kVK_Function, isKeyDown: true, flags: [.maskControl, .maskShift, .maskSecondaryFn]),
            event(kVK_Home, isKeyDown: true, flags: [.maskControl, .maskShift, .maskSecondaryFn]),
            event(kVK_Home, isKeyDown: false, flags: [.maskControl, .maskShift, .maskSecondaryFn]),
            event(kVK_Function, isKeyDown: false, flags: [.maskControl, .maskShift]),
            event(kVK_Shift, isKeyDown: false, flags: [.maskControl]),
            event(kVK_Control, isKeyDown: false, flags: []),
        ])
    }

    func testLegacyFunctionPrimaryPressesAndReleasesWithoutLeavingFunctionHeld() {
        XCTAssertEqual(ShortcutAction.makeEventPlan(keyCode: UInt16(kVK_Function), modifiers: 0), [
            event(kVK_Function, isKeyDown: true, flags: [.maskSecondaryFn]),
            event(kVK_Function, isKeyDown: false, flags: []),
        ])
        for flags: NSEvent.ModifierFlags in [[.control], [.control, .function]] {
            XCTAssertEqual(ShortcutAction.makeEventPlan(keyCode: UInt16(kVK_Function),
                                                        modifiers: UInt(flags.rawValue)), [
                event(kVK_Control, isKeyDown: true, flags: [.maskControl]),
                event(kVK_Function, isKeyDown: true, flags: [.maskControl, .maskSecondaryFn]),
                event(kVK_Function, isKeyDown: false, flags: [.maskControl]),
                event(kVK_Control, isKeyDown: false, flags: []),
            ])
        }
    }

    func testLegacyRawFunctionModifierIsPressedAndReleased() {
        let plan = ShortcutAction.makeEventPlan(keyCode: UInt16(kVK_ANSI_A),
                                                modifiers: UInt(NSEvent.ModifierFlags.function.rawValue))
        XCTAssertEqual(plan, [
            event(kVK_Function, isKeyDown: true, flags: [.maskSecondaryFn]),
            event(kVK_ANSI_A, isKeyDown: true, flags: [.maskSecondaryFn]),
            event(kVK_ANSI_A, isKeyDown: false, flags: [.maskSecondaryFn]),
            event(kVK_Function, isKeyDown: false, flags: []),
        ])
    }

    func testFunctionOnlyUsesPairedFlagsChangedEvents() throws {
        let chord = ShortcutChord(modifiers: [.function], keyCode: nil)
        let plan = ShortcutAction.makeEventPlan(keyCode: chord.legacyKeyCode,
                                                modifiers: chord.legacyModifiers, orderedChord: chord)
        XCTAssertEqual(plan, [event(kVK_Function, isKeyDown: true, flags: [.maskSecondaryFn]),
                              event(kVK_Function, isKeyDown: false, flags: [])])
        for descriptor in plan {
            let event = try ShortcutAction.makeEvent(descriptor, source: nil)
            XCTAssertEqual(event.type, .flagsChanged)
            XCTAssertEqual(event.flags, descriptor.flags)
            XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), ShortcutAction.injectedEventMarker)
        }
    }

    func testFunctionSequenceReleasesFunctionBeforeFollowingKey() {
        let chords = [ShortcutChord(modifiers: [.function, .control, .shift], keyCode: UInt16(kVK_LeftArrow)),
                      ShortcutChord(modifiers: [], keyCode: UInt16(kVK_Return))]
        XCTAssertEqual(GestureAction.shortcut(chords: chords), .shortcutSequence(chords))
        let plans = chords.map { ShortcutAction.makeEventPlan(keyCode: $0.legacyKeyCode,
                                                              modifiers: $0.legacyModifiers, orderedChord: $0) }
        XCTAssertEqual(plans[0].last, event(kVK_Function, isKeyDown: false, flags: []))
        XCTAssertEqual(plans[1], [event(kVK_Return, isKeyDown: true, flags: []),
                                  event(kVK_Return, isKeyDown: false, flags: [])])
    }

    func testWheelTabShortcutCarriesFlagsWithoutPhysicalModifierPresses() throws {
        let chord = ShortcutChord(modifiers: [.command, .shift], keyCode: UInt16(kVK_ANSI_LeftBracket))
        let plan = ShortcutAction.makePostingPlan(keyCode: chord.legacyKeyCode,
            modifiers: chord.legacyModifiers, orderedChord: chord, delivery: .flagsOnly)
        XCTAssertEqual(plan, [
            event(kVK_ANSI_LeftBracket, isKeyDown: true, flags: [.maskCommand, .maskShift]),
            event(kVK_ANSI_LeftBracket, isKeyDown: false, flags: [.maskCommand, .maskShift])])
        let source = try XCTUnwrap(ShortcutAction.makeSource(delivery: .flagsOnly))
        XCTAssertNotEqual(source.sourceStateID, .hidSystemState)
        XCTAssertEqual(source.localEventsSuppressionInterval, 0)
        for descriptor in plan {
            let event = try ShortcutAction.makeEvent(descriptor, source: source)
            XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), ShortcutAction.injectedEventMarker)
            XCTAssertEqual(event.flags, [.maskCommand, .maskShift])
        }
    }

    func testTrackpadDwellIsolatesModifiersAndKeepsModifierOnlyChords() throws {
        let source = try XCTUnwrap(ShortcutAction.makeSource(delivery: .modifierDwell))
        XCTAssertNotEqual(source.sourceStateID, .hidSystemState)
        XCTAssertEqual(source.localEventsSuppressionInterval, 0)
        let chord = ShortcutChord(modifiers: [.command], keyCode: UInt16(kVK_ANSI_C))
        let plan = ShortcutAction.makePostingPlan(keyCode: chord.legacyKeyCode,
            modifiers: chord.legacyModifiers, orderedChord: chord, delivery: .modifierDwell)
        XCTAssertEqual(plan, [
            event(kVK_ANSI_C, isKeyDown: true, flags: .maskCommand),
            event(kVK_ANSI_C, isKeyDown: false, flags: .maskCommand),
        ])
        for descriptor in plan {
            let event = try ShortcutAction.makeEvent(descriptor, source: source)
            XCTAssertEqual(event.flags, .maskCommand)
            XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), ShortcutAction.injectedEventMarker)
        }

        let modifiers = ShortcutChord(modifiers: [.function, .option], keyCode: nil)
        XCTAssertEqual(ShortcutAction.makePostingPlan(keyCode: modifiers.legacyKeyCode,
            modifiers: modifiers.legacyModifiers, orderedChord: modifiers, delivery: .modifierDwell),
            ShortcutAction.makeEventPlan(keyCode: modifiers.legacyKeyCode,
                modifiers: modifiers.legacyModifiers, orderedChord: modifiers))
    }

    func testFlagsOnlyDeliveryIsLimitedToWheelShortcutsWithoutFunction() {
        let wheel = GestureInput.mouseCombination(MouseCombinationGesture(action: .wheelUp))
        let shortcut = GestureAction.shortcut(chord: ShortcutChord(modifiers: [.command, .shift], keyCode: 33))
        XCTAssertEqual(ShortcutAction.delivery(for: wheel, action: shortcut), .flagsOnly)
        let edge = GestureInput.mouseCombination(MouseCombinationGesture(edge: .top, action: .wheelDown))
        XCTAssertEqual(ShortcutAction.delivery(for: edge, action: shortcut), .flagsOnly)
        let leftClick = GestureInput.mouseCombination(MouseCombinationGesture(action: .leftClick))
        XCTAssertEqual(ShortcutAction.delivery(for: leftClick, action: shortcut), .modifierKeys)
        let drawing = GestureInput.drawn(DrawnGesture(activation: .mouse(.default),
            points: [CodablePoint(x: 0, y: 0), CodablePoint(x: 0, y: 100)]))
        XCTAssertEqual(ShortcutAction.delivery(for: drawing, action: shortcut), .modifierKeys)
        let function = GestureAction.shortcut(chord: ShortcutChord(modifiers: [.function], keyCode: 123))
        XCTAssertEqual(ShortcutAction.delivery(for: wheel, action: function), .modifierKeys)
        let modifierOnly = GestureAction.shortcut(chord: ShortcutChord(modifiers: [.command], keyCode: nil))
        XCTAssertEqual(ShortcutAction.delivery(for: wheel, action: modifierOnly), .modifierKeys)
        XCTAssertEqual(ShortcutAction.delivery(for: wheel, action: .none), .modifierKeys)
    }

    func testModifierKeyPostingKeepsExistingModifierSequence() {
        let chord = ShortcutChord(modifiers: [.command, .shift], keyCode: 33)
        XCTAssertEqual(ShortcutAction.makePostingPlan(keyCode: 33, modifiers: chord.legacyModifiers,
            orderedChord: chord, delivery: .modifierKeys),
            ShortcutAction.makeEventPlan(keyCode: 33, modifiers: chord.legacyModifiers, orderedChord: chord))
    }

    func testPostingPolicySurvivesSuspensionAndRestoresCaller() async throws {
        XCTAssertEqual(ShortcutAction.postingDelivery, .modifierKeys)
        let inside = try await ShortcutAction.$postingDelivery.withValue(.flagsOnly) {
            try await Task.sleep(nanoseconds: 1_000_000)
            return ShortcutAction.postingDelivery
        }
        XCTAssertEqual(inside, .flagsOnly)
        XCTAssertEqual(ShortcutAction.postingDelivery, .modifierKeys)
    }

    private func event(
        _ keyCode: Int,
        isKeyDown: Bool,
        flags: CGEventFlags
    ) -> ShortcutEventDescriptor {
        ShortcutEventDescriptor(
            keyCode: UInt16(keyCode),
            isKeyDown: isKeyDown,
            flags: flags
        )
    }
}
