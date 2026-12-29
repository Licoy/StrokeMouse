import Foundation

extension PortableSettingsV1 {
    var mergeValues: [String: PortableSettingValue] {
        var values: [String: PortableSettingValue] = [
            "minStrokeDistance": .number(minStrokeDistance),
            "matchThreshold": .number(matchThreshold),
            "appearance": .string(appearance),
            "menuBarIconStyle": .string(menuBarIconStyle),
            "language": .string(language),
            "pinnedGestureAppBundleIds": .strings(pinnedGestureAppBundleIds),
            "showGestureHUD": .bool(showGestureHUD),
            "includeGestureHUDInCaptures": .bool(includeGestureHUDInCaptures),
            "directTrackpadEnabled": .bool(directTrackpadEnabled),
            "hudLineColor": .string(hudLineColor),
            "hudLineWidth": .number(hudLineWidth),
            "hudShowStartPoint": .bool(hudShowStartPoint),
            "hudStartPointRadius": .number(hudStartPointRadius),
            "showMatchToast": .bool(showMatchToast),
            "showMissToast": .bool(showMissToast),
            // Resolve old and new backups as one choice, never two conflicting settings.
            "hudColorMode": .string(resolvedHUDColorMode.rawValue),
            "hudMismatchLineColor": .string(hudMismatchLineColor),
        ]
        if let ambiguityResolution {
            values["ambiguityResolution"] = .string(ambiguityResolution)
        }
        if let returnPointer {
            values["returnPointer"] = .bool(returnPointer)
        }
        if let trackpadDrawDwellEnabled {
            values["trackpadDrawDwellEnabled"] = .bool(trackpadDrawDwellEnabled)
        }
        if let trackpadDrawDwellMs {
            values["trackpadDrawDwellMs"] = .number(trackpadDrawDwellMs)
        }
        if let pointerReturnTiming {
            values["pointerReturnTiming"] = .string(pointerReturnTiming.rawValue)
        }
        if let showLiveMatchHint {
            values["showLiveMatchHint"] = .bool(showLiveMatchHint)
        }
        return values
    }

    func replacingMergeValues(
        _ values: [String: PortableSettingValue]
    ) throws -> PortableSettingsV1 {
        var result = self
        result.minStrokeDistance = try values.number("minStrokeDistance")
        result.matchThreshold = try values.number("matchThreshold")
        if let value = values["ambiguityResolution"] {
            guard case .string(let rawValue) = value else {
                throw ConfigurationSyncError.invalidStoredConfiguration
            }
            result.ambiguityResolution = rawValue
        }
        if values["returnPointer"] != nil {
            result.returnPointer = try values.bool("returnPointer")
        }
        if values["trackpadDrawDwellEnabled"] != nil {
            result.trackpadDrawDwellEnabled = try values.bool("trackpadDrawDwellEnabled")
        }
        if values["trackpadDrawDwellMs"] != nil {
            result.trackpadDrawDwellMs = try values.number("trackpadDrawDwellMs")
        }
        if values["pointerReturnTiming"] != nil {
            guard let timing = PointerReturnTiming(rawValue: try values.string("pointerReturnTiming")) else {
                throw ConfigurationSyncError.invalidStoredConfiguration
            }
            result.pointerReturnTiming = timing
        }
        result.appearance = try values.string("appearance")
        result.menuBarIconStyle = try values.string("menuBarIconStyle")
        result.language = try values.string("language")
        result.pinnedGestureAppBundleIds = try values.strings(
            "pinnedGestureAppBundleIds"
        )
        result.showGestureHUD = try values.bool("showGestureHUD")
        result.includeGestureHUDInCaptures = try values.bool(
            "includeGestureHUDInCaptures"
        )
        result.directTrackpadEnabled = try values.bool("directTrackpadEnabled")
        result.hudLineColor = try values.string("hudLineColor")
        result.hudLineWidth = try values.number("hudLineWidth")
        result.hudShowStartPoint = try values.bool("hudShowStartPoint")
        result.hudStartPointRadius = try values.number("hudStartPointRadius")
        result.showMatchToast = try values.bool("showMatchToast")
        result.showMissToast = try values.bool("showMissToast")
        guard let mode = HUDColorMode(rawValue: try values.string("hudColorMode")) else {
            throw ConfigurationSyncError.invalidStoredConfiguration
        }
        result.hudColorMode = mode
        result.showLiveMismatchFeedback = mode != .fixed
        result.hudMismatchLineColor = try values.string(
            "hudMismatchLineColor"
        )
        if let value = values["showLiveMatchHint"] {
            guard case .bool(let enabled) = value else {
                throw ConfigurationSyncError.invalidStoredConfiguration
            }
            result.showLiveMatchHint = enabled
        }
        try result.validate()
        return result
    }
}

private extension Dictionary where Key == String, Value == PortableSettingValue {
    func bool(_ key: String) throws -> Bool {
        guard case .bool(let value) = self[key] else {
            throw ConfigurationSyncError.invalidStoredConfiguration
        }
        return value
    }

    func number(_ key: String) throws -> Double {
        guard case .number(let value) = self[key] else {
            throw ConfigurationSyncError.invalidStoredConfiguration
        }
        return value
    }

    func string(_ key: String) throws -> String {
        guard case .string(let value) = self[key] else {
            throw ConfigurationSyncError.invalidStoredConfiguration
        }
        return value
    }

    func strings(_ key: String) throws -> [String] {
        guard case .strings(let value) = self[key] else {
            throw ConfigurationSyncError.invalidStoredConfiguration
        }
        return value
    }
}
