import Foundation

enum DirectTrackpadMatch {
    case none
    case selected(TargetedGesture)
    case conflict([UUID])
}

struct DirectTrackpadGestureMatcher {
    func match(
        _ gesture: DirectTrackpadGesture,
        profiles: [GestureProfile],
        snapshot: GestureTargetSnapshot,
        rules: GestureAppRules = .empty
    ) -> DirectTrackpadMatch {
        match(
            .trackpad(gesture),
            profiles: profiles,
            snapshot: snapshot,
            rules: rules
        )
    }

    /// Matches a trackpad or Magic Mouse gesture with identical scope and
    /// conflict rules.
    func match(
        _ input: GestureInput,
        profiles: [GestureProfile],
        snapshot: GestureTargetSnapshot,
        rules: GestureAppRules = .empty
    ) -> DirectTrackpadMatch {
        let inputKind: GestureInputKind
        switch input {
        case .trackpad: inputKind = .touchGesture
        case .magicMouse: inputKind = .magicMouseGesture
        default: return .none
        }
        let exact = profiles.filter { profile in
            profile.isEnabled && profile.input == input
        }
        let targeted = GestureCandidateSelector.prepare(
            profiles: exact,
            snapshot: snapshot,
            inputKind: inputKind,
            rules: rules
        )
        // Only the most specific non-empty tier competes; several exact
        // matches inside that tier are a conflict.
        let preferredTier = targeted.map { GestureScopeTier($0.profile.scope) }.min()
        return resolve(targeted.filter {
            GestureScopeTier($0.profile.scope) == preferredTier
        })
    }

    private func resolve(
        _ matches: [TargetedGesture]
    ) -> DirectTrackpadMatch {
        switch matches.count {
        case 0:
            return .none
        case 1:
            return .selected(matches[0])
        default:
            return .conflict(matches.map(\.profile.id))
        }
    }
}
