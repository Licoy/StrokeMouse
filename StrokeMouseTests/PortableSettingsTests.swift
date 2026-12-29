import XCTest
@testable import StrokeMouse

final class PortableSettingsTests: XCTestCase {
    func testCaptureReadsOnlyThePortableWhitelist() throws {
        let defaults = makeDefaults()
        defer { clear(defaults) }
        seedPortableValues(in: defaults)
        defaults.set(false, forKey: PreferenceKey.gesturesEnabled)
        defaults.set(false, forKey: PreferenceKey.automaticallyChecksForUpdates)
        defaults.set(true, forKey: PreferenceKey.hideDockIcon)

        let settings = PortableSettingsV1.capture(from: defaults)
        let encoded = try JSONEncoder().encode(settings)
        let keys = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        ).keys

        XCTAssertEqual(settings.minStrokeDistance, 75)
        XCTAssertEqual(settings.trackpadDrawDwellEnabled, true)
        XCTAssertEqual(settings.trackpadDrawDwellMs, 450)
        XCTAssertEqual(settings.matchThreshold, 0.77)
        XCTAssertEqual(
            settings.ambiguityResolution,
            GestureAmbiguityResolution.chooseBest.rawValue
        )
        XCTAssertEqual(settings.appearance, AppearanceMode.dark.rawValue)
        XCTAssertEqual(settings.language, LanguageOverride.english.rawValue)
        XCTAssertEqual(
            Set(keys),
            Set([
                "minStrokeDistance", "matchThreshold", "ambiguityResolution",
                "trackpadDrawDwellEnabled", "trackpadDrawDwellMs",
                "returnPointer", "pointerReturnTiming", "appearance",
                "menuBarIconStyle", "language", "pinnedGestureAppBundleIds",
                "showGestureHUD", "includeGestureHUDInCaptures",
                "directTrackpadEnabled", "hudLineColor", "hudLineWidth",
                "hudShowStartPoint", "hudStartPointRadius", "showMatchToast",
                "showMissToast", "showLiveMismatchFeedback", "hudColorMode",
                "hudMismatchLineColor", "showLiveMatchHint",
            ])
        )
        XCTAssertFalse(keys.contains("gesturesEnabled"))
        XCTAssertFalse(keys.contains("automaticallyChecksForUpdates"))
        XCTAssertFalse(keys.contains("hideDockIcon"))
    }

    func testApplyWritesPortableValuesAndPreservesDeviceLocalSettings() throws {
        let source = makeDefaults()
        let destination = makeDefaults()
        defer {
            clear(source)
            clear(destination)
        }
        seedPortableValues(in: source)
        destination.set(true, forKey: PreferenceKey.gesturesEnabled)
        destination.set(false, forKey: PreferenceKey.automaticallyChecksForUpdates)
        destination.set(true, forKey: PreferenceKey.hideMenuBarIcon)
        destination.set(true, forKey: PreferenceKey.acceptedExperimentalTrackpadRisk)

        try PortableSettingsV1.capture(from: source).apply(to: destination)
        let applied = PortableSettingsV1.capture(from: destination)

        XCTAssertEqual(applied, PortableSettingsV1.capture(from: source))
        XCTAssertEqual(
            destination.string(forKey: PreferenceKey.ambiguityResolution),
            GestureAmbiguityResolution.chooseBest.rawValue
        )
        XCTAssertTrue(destination.bool(forKey: PreferenceKey.returnPointer))
        XCTAssertEqual(PointerReturnTiming.load(from: destination), .afterAction)
        XCTAssertTrue(destination.bool(forKey: PreferenceKey.gesturesEnabled))
        XCTAssertFalse(destination.bool(
            forKey: PreferenceKey.automaticallyChecksForUpdates
        ))
        XCTAssertTrue(destination.bool(forKey: PreferenceKey.hideMenuBarIcon))
        XCTAssertTrue(destination.bool(
            forKey: PreferenceKey.acceptedExperimentalTrackpadRisk
        ))
    }

    func testValidationRunsBeforeAnyDefaultsMutation() throws {
        let source = makeDefaults()
        let destination = makeDefaults()
        defer {
            clear(source)
            clear(destination)
        }
        seedPortableValues(in: source)
        var invalid = PortableSettingsV1.capture(from: source)
        invalid.hudLineWidth = 0
        destination.set("sentinel", forKey: PreferenceKey.appearance)

        XCTAssertThrowsError(try invalid.apply(to: destination)) { error in
            XCTAssertEqual(
                error as? PortableSettingsValidationError,
                .invalidHUDLineWidth(0)
            )
        }
        XCTAssertEqual(
            destination.string(forKey: PreferenceKey.appearance),
            "sentinel"
        )
        XCTAssertNil(destination.object(forKey: PreferenceKey.minStrokeDistance))
    }

    func testValidationRejectsDuplicatePinnedAppsAndInvalidEnums() {
        let defaults = makeDefaults()
        defer { clear(defaults) }
        var settings = PortableSettingsV1.capture(from: defaults)
        settings.pinnedGestureAppBundleIds = ["com.apple.Safari", "com.apple.Safari"]

        XCTAssertThrowsError(try settings.validate()) { error in
            XCTAssertEqual(
                error as? PortableSettingsValidationError,
                .duplicatePinnedBundleIdentifier("com.apple.Safari")
            )
        }

        settings.pinnedGestureAppBundleIds = []
        settings.language = "not-a-language"
        XCTAssertThrowsError(try settings.validate()) { error in
            XCTAssertEqual(
                error as? PortableSettingsValidationError,
                .invalidLanguage("not-a-language")
            )
        }

        settings.language = LanguageOverride.system.rawValue
        settings.ambiguityResolution = "not-a-resolution"
        XCTAssertThrowsError(try settings.validate()) { error in
            XCTAssertEqual(
                error as? PortableSettingsValidationError,
                .invalidAmbiguityResolution("not-a-resolution")
            )
        }

        settings.ambiguityResolution = GestureAmbiguityResolution.reject.rawValue
        for language in LanguageOverride.allCases {
            settings.language = language.rawValue
            XCTAssertNoThrow(
                try settings.validate(),
                "rejected shipped language \(language.rawValue)"
            )
        }
    }

    func testLegacySettingsWithoutAmbiguityResolutionDecodeAndApplyReject()
        throws
    {
        let source = makeDefaults()
        let destination = makeDefaults()
        defer {
            clear(source)
            clear(destination)
        }
        seedPortableValues(in: source)
        let encoded = try JSONEncoder().encode(
            PortableSettingsV1.capture(from: source)
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object.removeValue(forKey: "ambiguityResolution")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let legacy = try JSONDecoder().decode(
            PortableSettingsV1.self,
            from: legacyData
        )
        XCTAssertNil(legacy.ambiguityResolution)

        destination.set(
            GestureAmbiguityResolution.chooseBest.rawValue,
            forKey: PreferenceKey.ambiguityResolution
        )
        try legacy.apply(to: destination)
        XCTAssertEqual(
            destination.string(forKey: PreferenceKey.ambiguityResolution),
            GestureAmbiguityResolution.reject.rawValue
        )

    }

    func testLegacySettingsWithoutLiveMatchHintDecodeAndApplyDefaultOn()
        throws
    {
        let source = makeDefaults()
        let destination = makeDefaults()
        defer {
            clear(source)
            clear(destination)
        }
        seedPortableValues(in: source)
        let encoded = try JSONEncoder().encode(
            PortableSettingsV1.capture(from: source)
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object.removeValue(forKey: "showLiveMatchHint")
        let legacy = try JSONDecoder().decode(
            PortableSettingsV1.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(legacy.showLiveMatchHint)
        XCTAssertFalse(legacy.mergeValues.keys.contains("showLiveMatchHint"))

        destination.set(false, forKey: PreferenceKey.showLiveMatchHint)
        try legacy.apply(to: destination)
        XCTAssertTrue(destination.bool(forKey: PreferenceKey.showLiveMatchHint))
    }

    func testCaptureDefaultsMissingLiveMatchHintToOn() {
        let defaults = makeDefaults()
        defer { clear(defaults) }

        XCTAssertEqual(
            PortableSettingsV1.capture(from: defaults).showLiveMatchHint,
            true
        )
    }

    func testTrackpadDrawDwellLegacyMergeKeepsLocalAndRestoreUsesDefaults() throws {
        let defaults = makeDefaults()
        defer { clear(defaults) }
        var legacy = PortableSettingsV1.capture(from: defaults)
        XCTAssertEqual(legacy.trackpadDrawDwellEnabled, false)
        XCTAssertEqual(legacy.trackpadDrawDwellMs, 300)
        legacy.trackpadDrawDwellEnabled = nil
        legacy.trackpadDrawDwellMs = nil
        let decoded = try JSONDecoder().decode(PortableSettingsV1.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(decoded.mergeValues["trackpadDrawDwellEnabled"])
        XCTAssertNil(decoded.mergeValues["trackpadDrawDwellMs"])

        seedPortableValues(in: defaults)
        let local = PortableSettingsV1.capture(from: defaults)
        let merged = try local.replacingMergeValues(decoded.mergeValues)
        XCTAssertEqual(merged.trackpadDrawDwellEnabled, true)
        XCTAssertEqual(merged.trackpadDrawDwellMs, 450)
        try decoded.apply(to: defaults)
        XCTAssertFalse(defaults.bool(forKey: PreferenceKey.trackpadDrawDwellEnabled))
        XCTAssertEqual(defaults.double(forKey: PreferenceKey.trackpadDrawDwellMs), 300)
    }

    func testTrackpadDrawDwellMergeValidatesBeforeApplying() throws {
        let defaults = makeDefaults()
        defer { clear(defaults) }
        let original = PortableSettingsV1.capture(from: defaults)
        var values = original.mergeValues
        values["trackpadDrawDwellEnabled"] = .bool(true)
        for delay in [150.0, 800] {
            values["trackpadDrawDwellMs"] = .number(delay)
            let merged = try original.replacingMergeValues(values)
            XCTAssertEqual(merged.trackpadDrawDwellEnabled, true)
            XCTAssertEqual(merged.trackpadDrawDwellMs, delay)
            try merged.apply(to: defaults)
            XCTAssertEqual(PortableSettingsV1.capture(from: defaults), merged)
        }
        for delay in [149.0, 801, .infinity, .nan] {
            values["trackpadDrawDwellMs"] = .number(delay)
            XCTAssertThrowsError(try original.replacingMergeValues(values))
            var invalid = original
            invalid.trackpadDrawDwellMs = delay
            XCTAssertThrowsError(try invalid.apply(to: defaults))
            XCTAssertTrue(defaults.bool(forKey: PreferenceKey.trackpadDrawDwellEnabled))
            XCTAssertEqual(defaults.double(forKey: PreferenceKey.trackpadDrawDwellMs), 800)
        }
    }

    func testPointerReturnDefaultsAndLegacyRestore() throws {
        let defaults = makeDefaults()
        defer { clear(defaults) }
        let original = PortableSettingsV1.capture(from: defaults)
        XCTAssertEqual(original.returnPointer, false)
        XCTAssertEqual(original.pointerReturnTiming, .beforeAction)

        var legacy = original
        legacy.returnPointer = nil
        legacy.pointerReturnTiming = nil
        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(PortableSettingsV1.self, from: data)
        XCTAssertNil(decoded.mergeValues["returnPointer"])
        XCTAssertNil(decoded.mergeValues["pointerReturnTiming"])
        seedPortableValues(in: defaults)
        let local = PortableSettingsV1.capture(from: defaults)
        let merged = try local.replacingMergeValues(decoded.mergeValues)
        XCTAssertEqual(merged.returnPointer, true)
        XCTAssertEqual(merged.pointerReturnTiming, .afterAction)
        try decoded.apply(to: defaults)
        XCTAssertFalse(defaults.bool(forKey: PreferenceKey.returnPointer))
        XCTAssertEqual(PointerReturnTiming.load(from: defaults), .beforeAction)
    }

    func testPointerReturnMergesAndRejectsUnknownTiming() throws {
        let defaults = makeDefaults()
        defer { clear(defaults) }
        let local = PortableSettingsV1.capture(from: defaults)
        var values = local.mergeValues
        values["returnPointer"] = .bool(true)
        values["pointerReturnTiming"] = .string("afterAction")
        let merged = try local.replacingMergeValues(values)
        try merged.apply(to: defaults)
        XCTAssertEqual(PortableSettingsV1.capture(from: defaults), merged)

        values["pointerReturnTiming"] = .string("unknown")
        XCTAssertThrowsError(try local.replacingMergeValues(values))
        let data = try JSONEncoder().encode(merged)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["pointerReturnTiming"] = "unknown"
        XCTAssertThrowsError(try JSONDecoder().decode(
            PortableSettingsV1.self, from: JSONSerialization.data(withJSONObject: object)
        ))
    }

    func testLegacyColorModeOverwritesAndMergesAsOneChoice() throws {
        let defaults = makeDefaults()
        defer { clear(defaults) }
        HUDColorMode.liveMatch.save(to: defaults)
        let local = PortableSettingsV1.capture(from: defaults)
        let encoded = try JSONEncoder().encode(local)
        XCTAssertEqual(try JSONDecoder().decode(PortableSettingsV1.self, from: encoded), local)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "hudColorMode")
        let empty = GestureConfigFile(version: Constants.configVersion, gestures: [])

        for enabled in [false, true] {
            object["showLiveMismatchFeedback"] = enabled
            let legacy = try JSONDecoder().decode(
                PortableSettingsV1.self,
                from: JSONSerialization.data(withJSONObject: object)
            )
            let expected: HUDColorMode = enabled ? .viability : .fixed
            XCTAssertNil(legacy.hudColorMode)
            try legacy.apply(to: defaults)
            XCTAssertEqual(HUDColorMode.load(from: defaults), expected)

            let plan = try BackupMergePlanner.plan(
                local: empty, backup: empty,
                localSettings: local.mergeValues, backupSettings: legacy.mergeValues
            )
            XCTAssertEqual(plan.settingConflicts.map(\.key), ["hudColorMode"])
            for choice: BackupSettingConflictDecision in [.keepLocal, .useBackup] {
                let merged = try plan.resolve(decisions: .init(settings: ["hudColorMode": choice]))
                try local.replacingMergeValues(merged.settings).apply(to: defaults)
                let result = choice == .keepLocal ? HUDColorMode.liveMatch : expected
                XCTAssertEqual(HUDColorMode.load(from: defaults), result)
                XCTAssertEqual(defaults.bool(forKey: PreferenceKey.showLiveMismatchFeedback), result != .fixed)
            }
        }
    }

    func testRejectsUnknownColorModeOnDecodeAndMerge() throws {
        let defaults = makeDefaults()
        defer { clear(defaults) }
        let settings = PortableSettingsV1.capture(from: defaults)
        let encoded = try JSONEncoder().encode(settings)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["hudColorMode"] = "unknown"
        let data = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try JSONDecoder().decode(PortableSettingsV1.self, from: data))

        var values = settings.mergeValues
        values["hudColorMode"] = .string("unknown")
        XCTAssertThrowsError(try settings.replacingMergeValues(values))
    }

    func testCaptureDefaultsMissingAmbiguityResolutionToReject() {
        let defaults = makeDefaults()
        defer { clear(defaults) }

        XCTAssertEqual(
            PortableSettingsV1.capture(from: defaults).ambiguityResolution,
            GestureAmbiguityResolution.reject.rawValue
        )
    }

    func testCapturePreservesInvalidAmbiguityResolutionForValidation() {
        let defaults = makeDefaults()
        let destination = makeDefaults()
        defer { clear(defaults) }
        defer { clear(destination) }
        defaults.set(
            "invalid-resolution",
            forKey: PreferenceKey.ambiguityResolution
        )
        destination.set("sentinel", forKey: PreferenceKey.appearance)

        let captured = PortableSettingsV1.capture(from: defaults)
        XCTAssertEqual(captured.ambiguityResolution, "invalid-resolution")
        XCTAssertThrowsError(try captured.apply(to: destination)) { error in
            XCTAssertEqual(
                error as? PortableSettingsValidationError,
                .invalidAmbiguityResolution("invalid-resolution")
            )
        }
        XCTAssertEqual(
            destination.string(forKey: PreferenceKey.appearance),
            "sentinel"
        )
        XCTAssertNil(destination.object(
            forKey: PreferenceKey.ambiguityResolution
        ))
    }

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "PortableSettingsTests-\(UUID().uuidString)")!
    }

    private func clear(_ defaults: UserDefaults) {
        if let name = defaults.volatileDomainNames.first(where: {
            $0.hasPrefix("PortableSettingsTests-")
        }) {
            defaults.removePersistentDomain(forName: name)
        }
        for key in defaults.dictionaryRepresentation().keys {
            defaults.removeObject(forKey: key)
        }
    }

    private func seedPortableValues(in defaults: UserDefaults) {
        defaults.set(75.0, forKey: PreferenceKey.minStrokeDistance)
        defaults.set(true, forKey: PreferenceKey.trackpadDrawDwellEnabled)
        defaults.set(450.0, forKey: PreferenceKey.trackpadDrawDwellMs)
        defaults.set(0.77, forKey: PreferenceKey.matchThreshold)
        defaults.set(
            GestureAmbiguityResolution.chooseBest.rawValue,
            forKey: PreferenceKey.ambiguityResolution
        )
        defaults.set(AppearanceMode.dark.rawValue, forKey: PreferenceKey.appearance)
        defaults.set(
            MenuBarIconStyle.color.rawValue,
            forKey: PreferenceKey.menuBarIconStyle
        )
        defaults.set(
            LanguageOverride.english.rawValue,
            forKey: PreferenceKey.language
        )
        defaults.set(
            ["com.apple.Safari", "com.apple.Terminal"],
            forKey: PreferenceKey.pinnedGestureAppBundleIds
        )
        defaults.set(false, forKey: PreferenceKey.showGestureHUD)
        defaults.set(true, forKey: PreferenceKey.includeGestureHUDInCaptures)
        defaults.set(false, forKey: PreferenceKey.directTrackpadEnabled)
        defaults.set("#112233FF", forKey: PreferenceKey.hudLineColor)
        defaults.set(6.0, forKey: PreferenceKey.hudLineWidth)
        defaults.set(false, forKey: PreferenceKey.hudShowStartPoint)
        defaults.set(9.0, forKey: PreferenceKey.hudStartPointRadius)
        defaults.set(false, forKey: PreferenceKey.showMatchToast)
        defaults.set(false, forKey: PreferenceKey.showMissToast)
        defaults.set(true, forKey: PreferenceKey.returnPointer)
        defaults.set(PointerReturnTiming.afterAction.rawValue, forKey: PreferenceKey.pointerReturnTiming)
        HUDColorMode.liveMatch.save(to: defaults)
        defaults.set("#AABBCCDD", forKey: PreferenceKey.hudMismatchLineColor)
        defaults.set(false, forKey: PreferenceKey.showLiveMatchHint)
    }
}
