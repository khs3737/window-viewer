import AppKit
import Darwin

struct MouseForwardTarget: Equatable {
    let pid: pid_t
    let windowID: CGWindowID
    let frame: CGRect
}

enum MouseForwardCoordinates {
    static func aspectFit(_ size: CGSize, in bounds: CGRect) -> CGRect? {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                      width: width, height: height)
    }

    // Both the capture and the preview can letterbox while the source resizes.
    // NSView coordinates are points, with y up; CG window coordinates use y down.
    static func sourcePoint(_ point: CGPoint, viewBounds: CGRect, imageSize: CGSize,
                            sourceFrame: CGRect, clampToContent: Bool = false) -> CGPoint? {
        guard let imageRect = aspectFit(imageSize, in: viewBounds),
              let content = aspectFit(sourceFrame.size, in: imageRect) else { return nil }
        var x = (point.x - content.minX) / content.width
        var y = (point.y - content.minY) / content.height
        guard clampToContent || (x >= 0 && x <= 1 && y >= 0 && y <= 1) else { return nil }
        x = min(1, max(0, x)); y = min(1, max(0, y))
        return CGPoint(x: sourceFrame.minX + x * sourceFrame.width,
                       y: sourceFrame.minY + (1 - y) * sourceFrame.height)
    }
}

@MainActor
final class MouseForwarder {
    // Process-directed mouse events need a separate window-local location. The
    // public location setter only sets screen coordinates. Resolve this optional
    // system entry point at runtime; do not enable forwarding if it is absent.
    private typealias WindowLocationSetter = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setWindowLocation: WindowLocationSetter? = {
        let libraries: [String?] = [nil,
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"]
        for library in libraries {
            guard let handle = dlopen(library, RTLD_LAZY | RTLD_LOCAL) else { continue }
            for symbol in ["CGEventSetWindowLocation", "SLEventSetWindowLocation"] {
                if let address = dlsym(handle, symbol) {
                    return unsafeBitCast(address, to: WindowLocationSetter.self)
                }
            }
            dlclose(handle)
        }
        return nil
    }()
    static var isSupported: Bool { setWindowLocation != nil }
    static let eventTypes: Set<NSEvent.EventType> = [
        .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        .mouseMoved, .scrollWheel
    ]
    private(set) var isEnabled = false
    private var gestureTarget: MouseForwardTarget?
    private var pressedButtons: Set<Int64> = []
    private var lastFlags: CGEventFlags = []
    private let post: (CGEvent, pid_t) -> Void

    init(post: @escaping (CGEvent, pid_t) -> Void = { $0.postToPid($1) }) {
        self.post = post
    }

    func setEnabled(_ enabled: Bool) {
        if !enabled { cancelGesture() }
        isEnabled = enabled
    }

    @discardableResult
    func forward(_ original: CGEvent, type: NSEvent.EventType, point: CGPoint,
                 viewBounds: CGRect, imageSize: CGSize, target: MouseForwardTarget?) -> Bool {
        guard isEnabled, Self.eventTypes.contains(type),
              let target = gestureTarget ?? target,
              target.pid > 0, target.pid != ProcessInfo.processInfo.processIdentifier else { return false }
        let isDown = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type)
        let isUp = [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(type)
        guard let location = MouseForwardCoordinates.sourcePoint(point, viewBounds: viewBounds,
                imageSize: imageSize, sourceFrame: target.frame,
                clampToContent: !pressedButtons.isEmpty),
              let event = original.copy() else { return false }
        let button = original.getIntegerValueField(.mouseEventButtonNumber)
        if isDown {
            gestureTarget = target
            pressedButtons.insert(button)
        }
        lastFlags = original.flags
        deliver(event, to: target, at: location)
        if isUp {
            pressedButtons.remove(button)
            if pressedButtons.isEmpty { gestureTarget = nil }
        }
        return true
    }

    // A target switch, hide, or mode change must never leave a button held down
    // in the previous process. This only releases buttons we forwarded there.
    func cancelGesture() {
        if let target = gestureTarget {
            // Release outside the old window so a tracked button is cancelled
            // instead of being accidentally activated by a mode/target change.
            let releasePoint = CGPoint(x: target.frame.minX - 1, y: target.frame.minY - 1)
            for number in pressedButtons {
                let button = CGMouseButton(rawValue: UInt32(number)) ?? .left
                let type: CGEventType = number == 0 ? .leftMouseUp : number == 1 ? .rightMouseUp : .otherMouseUp
                if let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                       mouseCursorPosition: releasePoint, mouseButton: button) {
                    event.flags = lastFlags
                    event.setIntegerValueField(.mouseEventButtonNumber, value: number)
                    deliver(event, to: target, at: releasePoint)
                }
            }
        }
        pressedButtons.removeAll()
        gestureTarget = nil
    }

    private func deliver(_ event: CGEvent, to target: MouseForwardTarget, at point: CGPoint) {
        // Retarget the NSEvent window number as well as CG's process annotation.
        // Merely changing the CG pointer-window fields leaves the mirror's window
        // number attached, which AppKit in the receiving process cannot resolve.
        let original = NSEvent(cgEvent: event)
        let type: NSEvent.EventType = event.type == .scrollWheel ? .mouseMoved : original?.type ?? .mouseMoved
        let localPoint = CGPoint(x: point.x - target.frame.minX, y: target.frame.maxY - point.y)
        guard let template = NSEvent.mouseEvent(with: type, location: localPoint,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue)),
                timestamp: Double(event.timestamp) / 1_000_000_000,
                windowNumber: Int(target.windowID), context: nil,
                eventNumber: Int(event.getIntegerValueField(.mouseEventNumber)),
                clickCount: Int(event.getIntegerValueField(.mouseEventClickState)),
                pressure: Float(event.getDoubleValueField(.mouseEventPressure))),
              let routed = template.cgEvent?.copy() else { return }
        routed.type = event.type
        routed.timestamp = event.timestamp
        routed.flags = event.flags
        routed.location = point
        for field: CGEventField in [.mouseEventButtonNumber, .mouseEventClickState,
                                    .mouseEventNumber, .eventSourceUserData] {
            routed.setIntegerValueField(field, value: event.getIntegerValueField(field))
        }
        if event.type == .scrollWheel {
            for field: CGEventField in [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                .scrollWheelEventDeltaAxis3, .scrollWheelEventIsContinuous,
                .scrollWheelEventScrollPhase, .scrollWheelEventMomentumPhase] {
                routed.setIntegerValueField(field, value: event.getIntegerValueField(field))
            }
            for field: CGEventField in [.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2,
                .scrollWheelEventFixedPtDeltaAxis3, .scrollWheelEventPointDeltaAxis1,
                .scrollWheelEventPointDeltaAxis2, .scrollWheelEventPointDeltaAxis3] {
                routed.setDoubleValueField(field, value: event.getDoubleValueField(field))
            }
        }
        routed.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(target.pid))
        routed.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(target.windowID))
        routed.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(target.windowID))
        Self.setWindowLocation?(routed, CGPoint(x: point.x - target.frame.minX,
                                               y: point.y - target.frame.minY))
        post(routed, target.pid)
    }
}
