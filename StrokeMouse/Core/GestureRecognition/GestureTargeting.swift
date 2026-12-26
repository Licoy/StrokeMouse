import AppKit
import ApplicationServices
import Foundation

struct GestureTargetIdentity: Equatable, Sendable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    /// Application bundle path (or executable path for bundle-less apps),
    /// used by directory-based app group rules.
    let bundlePath: String?

    init(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        bundlePath: String? = nil
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
    }
}

final class GestureWindowTarget {
    let element: AXUIElement

    init(element: AXUIElement) {
        self.element = element
    }
}

struct GestureTargetContext {
    let policy: GestureTargetPolicy
    let identity: GestureTargetIdentity
    /// Production captures and retains this object so PID reuse cannot retarget an action.
    let application: NSRunningApplication?
    let window: GestureWindowTarget?

    var processIdentifier: pid_t { identity.processIdentifier }
    var bundleIdentifier: String? { identity.bundleIdentifier }
    var bundlePath: String? { identity.bundlePath }

    func requireWindow() throws -> GestureWindowTarget {
        guard let window else {
            throw GestureTargetError.targetHasNoOperableWindow
        }
        return window
    }
}

enum GestureTargetAXOperation: String, Equatable, Sendable {
    case hitTest
    case copyContainingWindow
    case copyParent
    case copyFocusedWindow
    case copyWindows
    case copyRole
    case getProcessIdentifier
    case validateWindow
    case copyWindowControl
    case pressWindowControl
    case checkMinimizedWritable
    case setMinimized
    case setMainWindow
    case raiseWindow
    case copyPosition
    case copySize
    case setPosition
    case setSize
    case checkPositionWritable
    case checkSizeWritable
    case copyFocusedWindowForVerification
}

enum GestureTargetError: LocalizedError {
    case noFrontmostApplication
    case noElementAtPointer
    case targetNotCaptured(GestureTargetPolicy)
    case applicationUnavailable(pid_t)
    case applicationTerminated(pid_t)
    case windowUnavailable
    case targetHasNoOperableWindow
    case axOperationFailed(operation: GestureTargetAXOperation, code: AXError)
    case unexpectedAXValue(operation: GestureTargetAXOperation)
    case processMismatch(expected: pid_t, actual: pid_t)
    case windowRoleMismatch
    case windowControlUnavailable(WindowCommand)
    case windowResizeUnavailable
    case windowMaximizeFailed
    case applicationHideFailed(pid_t)
    case activationFailed(pid_t)
    case activationTimedOut(pid_t)
    case focusedWindowMismatch(pid_t)
    case noScreens
    case unexpectedCaptureFailure(String)

    var errorDescription: String? {
        switch self {
        case .noFrontmostApplication, .noElementAtPointer, .targetNotCaptured,
             .applicationUnavailable, .applicationTerminated, .windowUnavailable:
            return L10n.string("action.targetUnavailable")
        case .targetHasNoOperableWindow:
            return L10n.string("action.targetHasNoOperableWindow")
        case .activationFailed:
            return L10n.string("action.targetActivationFailed")
        case .activationTimedOut:
            return L10n.string("action.targetActivationTimedOut")
        case .focusedWindowMismatch:
            return L10n.string("action.targetFocusChanged")
        case .windowResizeUnavailable:
            return L10n.string("action.targetWindowResizeUnavailable")
        case .windowMaximizeFailed:
            return L10n.string("action.targetWindowMaximizeFailed")
        case .windowControlUnavailable:
            return L10n.string("action.targetWindowControlUnavailable")
        case .axOperationFailed, .unexpectedAXValue, .processMismatch,
             .windowRoleMismatch, .applicationHideFailed, .noScreens,
             .unexpectedCaptureFailure:
            return L10n.string("action.targetOperationFailed")
        }
    }
}

enum GestureTargetResolution {
    case resolved(GestureTargetContext)
    case unavailable(GestureTargetError)

    var context: GestureTargetContext? {
        guard case .resolved(let context) = self else { return nil }
        return context
    }

    var bundleIdentifier: String? { context?.bundleIdentifier }
    var bundlePath: String? { context?.bundlePath }
    var processIdentifier: pid_t? { context?.processIdentifier }

    func requireContext() throws -> GestureTargetContext {
        switch self {
        case .resolved(let context):
            return context
        case .unavailable(let error):
            throw error
        }
    }
}

/// Captured on the serialized input core, then consumed on the main actor.
/// `NSRunningApplication` is thread-safe and the retained AX references are
/// immutable identities until an action validates them again.
struct GestureTargetSnapshot: @unchecked Sendable {
    let frontmostWindow: GestureTargetResolution
    let windowUnderPointer: GestureTargetResolution
    /// Touch gestures also reserve by identity before copying AX windows.
    var pendingWindow: DeferredGestureTarget?

    func resolution(for policy: GestureTargetPolicy) -> GestureTargetResolution {
        switch policy {
        case .frontmostWindow:
            return frontmostWindow
        case .windowUnderPointer:
            return windowUnderPointer
        }
    }
}

struct TargetedGesture {
    let profile: GestureProfile
    let target: GestureTargetResolution
    /// Set when the press was reserved from the identity alone; the window
    /// capture lands here later and supersedes `target` for actions.
    var pendingWindow: DeferredGestureTarget?

    /// Avoid an executor hop that can reorder actions when no window capture is pending.
    @MainActor
    func actionTarget() async -> GestureTargetResolution {
        guard let pendingWindow else { return target }
        return await pendingWindow.snapshot(for: profile.targetPolicy).resolution(for: profile.targetPolicy)
    }
}

/// Window-level snapshot captured off the event-tap thread. The first
/// `resolve` wins, so a timeout and a late capture cannot both deliver.
final class DeferredGestureTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved: GestureTargetSnapshot?
    private var policyCaptures: [GestureTargetPolicy: DeferredGestureTarget] = [:]
    private var policyResults: [GestureTargetPolicy: GestureTargetSnapshot] = [:]

    func preparePolicies(_ policies: Set<GestureTargetPolicy>) {
        lock.withLock { policyCaptures = Dictionary(uniqueKeysWithValues: policies.map { ($0, DeferredGestureTarget()) }) }
    }

    func snapshot(for policy: GestureTargetPolicy) async -> GestureTargetSnapshot {
        let capture = lock.withLock { policyCaptures[policy] }
        return await (capture ?? self).snapshot()
    }

    func resolve(_ snapshot: GestureTargetSnapshot, for policy: GestureTargetPolicy) {
        let result = lock.withLock { () -> (DeferredGestureTarget?, GestureTargetSnapshot?) in
            guard resolved == nil else { return (nil, nil) }
            policyResults[policy] = snapshot
            let capture = policyCaptures[policy]
            guard policyResults.count == policyCaptures.count else { return (capture, nil) }
            let combined = GestureTargetSnapshot(
                frontmostWindow: policyResults[.frontmostWindow]?.frontmostWindow
                    ?? .unavailable(.targetNotCaptured(.frontmostWindow)),
                windowUnderPointer: policyResults[.windowUnderPointer]?.windowUnderPointer
                    ?? .unavailable(.targetNotCaptured(.windowUnderPointer)))
            return (capture, combined)
        }
        result.0?.resolve(snapshot)
        if let combined = result.1 { resolve(combined) }
    }
    private var waiters: [CheckedContinuation<GestureTargetSnapshot, Never>] = []

    var resolvedSnapshot: GestureTargetSnapshot? {
        lock.withLock { resolved }
    }

    @discardableResult
    func resolve(_ snapshot: GestureTargetSnapshot) -> Bool {
        let pending: [CheckedContinuation<GestureTargetSnapshot, Never>]? = lock.withLock {
            guard resolved == nil else { return nil }
            resolved = snapshot
            defer { waiters = [] }
            return waiters
        }
        guard let pending else { return false }
        let captures = lock.withLock { Array(policyCaptures.values) }
        captures.forEach { $0.resolve(snapshot) }
        pending.forEach { $0.resume(returning: snapshot) }
        return true
    }

    func snapshot() async -> GestureTargetSnapshot {
        await withCheckedContinuation { continuation in
            let ready: GestureTargetSnapshot? = lock.withLock {
                if let resolved { return resolved }
                waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// Candidate precedence: exact application > app group > global.
enum GestureScopeTier: Int, CaseIterable, Comparable, Sendable {
    case application
    case group
    case global

    init(_ scope: AppScope) {
        switch scope {
        case .apps: self = .application
        case .group: self = .group
        case .global: self = .global
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension GestureInputSource {
    var inputKind: GestureInputKind {
        switch self {
        case .mouse: return .mouseDrawing
        case .modifier: return .trackpadDrawing
        case .multitouch: return .touchGesture
        case .magicMouse: return .magicMouseGesture
        }
    }
}

enum GestureCandidateSelector {
    /// Resolves each profile against its own frozen target. Global profiles are
    /// dropped when the target application suppresses `inputKind` (or, for a
    /// button mapping, `.mouseButton`); group profiles survive only when the
    /// target matches the group.
    static func prepare(
        profiles: [GestureProfile],
        snapshot: GestureTargetSnapshot,
        inputKind: GestureInputKind? = nil,
        rules: GestureAppRules = .empty
    ) -> [TargetedGesture] {
        var suppressedByPolicy: [GestureTargetPolicy: Set<GestureInputKind>] = [:]
        func suppressesGlobal(_ profile: GestureProfile) -> Bool {
            guard let inputKind, !rules.isEmpty else { return false }
            let policy = profile.targetPolicy
            let suppressed: Set<GestureInputKind>
            if let cached = suppressedByPolicy[policy] {
                suppressed = cached
            } else {
                let target = snapshot.resolution(for: policy)
                suppressed = target.context == nil
                    ? []
                    : rules.suppressedGlobalInputs(
                        bundleIdentifier: target.bundleIdentifier,
                        path: target.bundlePath
                    )
                suppressedByPolicy[policy] = suppressed
            }
            if case .mouseCombination = profile.input {
                return suppressed.contains(.mouseCombination)
            }
            if case .mouseButton = profile.input {
                return suppressed.contains(.mouseButton)
            }
            return suppressed.contains(inputKind)
        }
        return profiles.compactMap { profile in
            let target = snapshot.resolution(for: profile.targetPolicy)
            switch profile.scope {
            case .global:
                guard !suppressesGlobal(profile) else { return nil }
                return TargetedGesture(profile: profile, target: target)
            case .apps(let bundleIdentifiers):
                guard let bundleIdentifier = target.bundleIdentifier,
                      bundleIdentifiers.contains(bundleIdentifier)
                else { return nil }
                return TargetedGesture(profile: profile, target: target)
            case .group(let groupID):
                guard target.context != nil,
                      rules.groupContains(
                          groupID,
                          bundleIdentifier: target.bundleIdentifier,
                          path: target.bundlePath
                      )
                else { return nil }
                return TargetedGesture(profile: profile, target: target)
            }
        }
    }
}

/// Implementations must be stateless: GestureRuntime calls them from its input
/// core and, for window captures, from a separate capture queue.
protocol GestureTargetCapturing: AnyObject, Sendable {
    func capture(
        policies: Set<GestureTargetPolicy>,
        at quartzLocation: CGPoint
    ) -> GestureTargetSnapshot
}

/// Identity without copying AX windows. Runtime decides a press from this on
/// the event-tap thread; only an accepted session calls `capture` for the
/// operable window, asynchronously, so a slow target cannot stall the tap.
protocol GestureTargetIdentifying: GestureTargetCapturing {
    func captureIdentity(
        policies: Set<GestureTargetPolicy>,
        at quartzLocation: CGPoint
    ) -> GestureTargetSnapshot
}

@MainActor
final class GestureStrokeTargetSession {
    private let capturer: any GestureTargetCapturing
    private var snapshot: GestureTargetSnapshot?

    init(capturer: any GestureTargetCapturing) {
        self.capturer = capturer
    }

    func handleButtonDown(profiles: [GestureProfile], at quartzLocation: CGPoint) {
        let policies = Set(profiles.map(\.targetPolicy))
        snapshot = capturer.capture(policies: policies, at: quartzLocation)
    }

    func takeAtButtonUp() -> GestureTargetSnapshot? {
        defer { snapshot = nil }
        return snapshot
    }

    func cancel() {
        snapshot = nil
    }
}
