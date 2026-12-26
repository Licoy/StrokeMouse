import CoreGraphics
import Foundation
import OSLog

enum PointerReturnTiming: String, CaseIterable, Codable, Sendable {
    case beforeAction, afterAction

    static func load(from defaults: UserDefaults) -> Self {
        guard let raw = defaults.string(forKey: PreferenceKey.pointerReturnTiming) else {
            return .beforeAction
        }
        guard let timing = Self(rawValue: raw) else {
            NSLog("Invalid pointer return timing: %@", raw)
            return .beforeAction
        }
        return timing
    }
}

/// Locations stay in global Quartz coordinates, including across displays.
struct PointerReturn {
    struct Start {
        let admissionID: UInt64
        let timing: PointerReturnTiming
        let location: CGPoint
        let display: CGDirectDisplayID
    }

    let start: Start
    let end: CGPoint
    let activityCount: UInt64
}

struct GesturePointer {
    let display: (CGPoint) -> CGDirectDisplayID?
    let location: () -> CGPoint?
    let activityCount: () -> UInt64
    let warp: (CGPoint) -> CGError

    private static let logger = Logger(subsystem: Constants.bundleID, category: "GesturePointer")

    static let system = GesturePointer(
        display: { point in
            var display = CGDirectDisplayID()
            var count: UInt32 = 0
            let error = CGGetDisplaysWithPoint(point, 1, &display, &count)
            guard error == .success else {
                logger.error("Pointer display lookup failed: \(error.rawValue)")
                return nil
            }
            return count == 1 && CGDisplayIsActive(display) != 0 ? display : nil
        },
        location: {
            guard let event = CGEvent(source: nil) else {
                logger.error("Cannot read the pointer location before returning it")
                return nil
            }
            return event.location
        },
        activityCount: {
            // Catch movement away and back during an async action without
            // intercepting any movement events or counting modifier changes.
            let events: [CGEventType] = [
                .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                .leftMouseDown, .rightMouseDown, .otherMouseDown,
            ]
            return events.reduce(0) {
                $0 + UInt64(CGEventSource.counterForEventType(.combinedSessionState, eventType: $1))
            }
        },
        warp: CGWarpMouseCursorPosition
    )

    func start(for admission: GestureInputAdmission, at location: CGPoint) -> PointerReturn.Start? {
        guard let timing = admission.context.configuration.pointerReturnTiming,
              let display = display(location) else { return nil }
        return PointerReturn.Start(admissionID: admission.id, timing: timing, location: location, display: display)
    }

    func restore(_ request: PointerReturn, gate: GestureSessionGate) {
        let start = request.start
        guard !Task.isCancelled, display(start.location) == start.display,
              activityCount() == request.activityCount, location() == request.end,
              gate.canReturnPointer(for: start.admissionID) else { return }
        let error = warp(start.location)
        if error != .success {
            Self.logger.error("Failed to return the pointer to the gesture start: \(error.rawValue)")
        }
    }
}
