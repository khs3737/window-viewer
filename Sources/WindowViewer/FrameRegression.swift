import AppKit
import CoreVideo
import QuartzCore
import ScreenCaptureKit

@MainActor
func verifyMouseForwarding() {
    let source = CGRect(x: -1000, y: -800, width: 400, height: 300)
    let bounds = CGRect(x: 0, y: 0, width: 200, height: 150)
    let imageSize = CGSize(width: 800, height: 600)
    let target = MouseForwardTarget(pid: 42, windowID: 99, frame: source)
    let other = MouseForwardTarget(pid: 43, windowID: 100, frame: source)
    var received: [(CGEvent, pid_t)] = []
    let relay = MouseForwarder { received.append(($0, $1)) }
    let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                       mouseCursorPosition: CGPoint(x: 10, y: 20), mouseButton: .left)!
    down.flags = [.maskCommand, .maskShift]
    down.setIntegerValueField(.mouseEventClickState, value: 2)
    func send(_ event: CGEvent, _ type: NSEvent.EventType, _ point: CGPoint,
              to target: MouseForwardTarget = target) -> Bool {
        relay.forward(event, type: type, point: point, viewBounds: bounds,
                      imageSize: imageSize, target: target)
    }
    precondition(!send(down, .leftMouseDown, CGPoint(x: 50, y: 75)))
    precondition(received.isEmpty)
    relay.setEnabled(true)
    precondition(send(down, .leftMouseDown, CGPoint(x: 50, y: 75)))
    precondition(received[0].1 == 42 && received[0].0.location == CGPoint(x: -900, y: -650))
    precondition(received[0].0.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) == 99)
    precondition(received[0].0.getIntegerValueField(.mouseEventClickState) == 2)
    precondition(received[0].0.flags.contains([.maskCommand, .maskShift]))
    precondition(down.location == CGPoint(x: 10, y: 20), "Original event was mutated")
    let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged,
                       mouseCursorPosition: .zero, mouseButton: .left)!
    drag.flags = down.flags
    precondition(send(drag, .leftMouseDragged, CGPoint(x: -20, y: -20), to: other))
    precondition(received.last!.1 == 42 && received.last!.0.location == CGPoint(x: -1000, y: -500))
    relay.cancelGesture()
    precondition(received.last!.0.type == .leftMouseUp && received.last!.1 == 42)
    precondition(received.last!.0.location == CGPoint(x: source.minX - 1, y: source.minY - 1))
    precondition(received.last!.0.flags.contains([.maskCommand, .maskShift]))
    let right = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                        mouseCursorPosition: .zero, mouseButton: .right)!
    precondition(send(right, .rightMouseDown, CGPoint(x: 100, y: 75), to: other))
    relay.setEnabled(false)
    precondition(received.last!.0.type == .rightMouseUp && received.last!.1 == 43)
    let count = received.count
    precondition(!send(down, .leftMouseDown, CGPoint(x: 50, y: 75)))
    precondition(received.count == count)
    relay.setEnabled(true)
    let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                        wheel1: -10, wheel2: 3, wheel3: 0)!
    precondition(send(wheel, .scrollWheel, CGPoint(x: 100, y: 75)))
    precondition(received.last!.0.type == .scrollWheel)
    precondition(received.last!.0.getIntegerValueField(.scrollWheelEventDeltaAxis1) == wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1))
    let square = CGRect(x: 0, y: 0, width: 100, height: 100)
    precondition(MouseForwardCoordinates.sourcePoint(CGPoint(x: 100, y: 100),
        viewBounds: CGRect(x: 0, y: 0, width: 200, height: 200),
        imageSize: CGSize(width: 400, height: 200), sourceFrame: square) == CGPoint(x: 50, y: 50))
    precondition(MouseForwardCoordinates.sourcePoint(CGPoint(x: 20, y: 100),
        viewBounds: CGRect(x: 0, y: 0, width: 200, height: 200),
        imageSize: CGSize(width: 400, height: 200), sourceFrame: square) == nil)
    precondition(MouseForwardCoordinates.sourcePoint(.zero, viewBounds: .zero,
        imageSize: .zero, sourceFrame: .zero) == nil)
    relay.setEnabled(false)
    print("PASS: mouse forwarding off/on, source coordinates, Retina/letterbox mapping, modifiers, double-click, drag target lock, button release, right-click, scroll")
}

func verifyAppWorkflow() {
    func entry(_ id: UInt32, pid: Int32, layer: Int, width: CGFloat = 300) -> [String: Any] {
        [kCGWindowNumber as String: NSNumber(value: id),
         kCGWindowOwnerPID as String: NSNumber(value: pid),
         kCGWindowLayer as String: NSNumber(value: layer),
         kCGWindowBounds as String: CGRect(x: 0, y: 0, width: width, height: 200).dictionaryRepresentation]
    }
    let info = [entry(1, pid: 2, layer: 25), entry(2, pid: 3, layer: 0),
                entry(3, pid: 2, layer: 0, width: 1), entry(4, pid: 2, layer: 0),
                entry(5, pid: 2, layer: 0)]
    precondition(AppWorkflow.frontWindowID(for: 2, in: info) == 4)
    precondition(AppWorkflow.frontWindowID(for: 2, in: info, eligibleIDs: [5]) == 5)
    precondition(AppWorkflow.frontWindowID(for: 2, in: info, eligibleIDs: []) == nil)
    precondition(!AppWorkflow.isAutomaticWindowSize(CGSize(width: 52, height: 20)))
    precondition(AppWorkflow.isCaptureControlSize(CGSize(width: 52, height: 20)))
    precondition(!AppWorkflow.isCaptureControlSize(CGSize(width: 70, height: 40)))
    precondition(AppWorkflow.isAutomaticWindowSize(CGSize(width: 80, height: 60)))
    var captureControl = entry(99, pid: 2, layer: 0)
    captureControl[kCGWindowBounds as String] = CGRect(x: 0, y: 0, width: 52, height: 20).dictionaryRepresentation
    precondition(AppWorkflow.frontWindowID(for: 2, in: [captureControl] + info) == 4)
    precondition(AppWorkflow.frontWindowID(for: 99, in: info) == nil)
    precondition(AppWorkflow.renderingArguments.count == 3)
    precondition(!AppWorkflow.supportsRenderingOptions(at: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")))
    print("PASS: frontmost source window ordering, overlay/tiny-window exclusion, restart arguments, Finder unsupported")
}

// Exercises the production sample-buffer callback without Screen Recording permission.
@MainActor
func verifyFrameUpdates(panel: MirrorPanel) {
    var pixels: CVPixelBuffer?
    precondition(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16,
                                    kCVPixelFormatType_32BGRA,
                                    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                                    &pixels) == kCVReturnSuccess)
    let buffer = pixels!
    var format: CMVideoFormatDescription?
    precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                    imageBuffer: buffer, formatDescriptionOut: &format) == noErr)
    var received = 0
    let sink = FrameOutput { image in
        received += 1
        panel.present(image)
    }
    var retainedImage: CGImage?
    for index in 0..<90 {
        let red = index.isMultiple(of: 2)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<16 {
            for x in 0..<16 {
                base.storeBytes(of: red ? UInt32(0xffff0000) : UInt32(0xff0000ff),
                                toByteOffset: y * stride + x * 4, as: UInt32.self)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 15),
                                       presentationTimeStamp: CMTime(value: Int64(index), timescale: 15),
                                       decodeTimeStamp: .invalid)
        precondition(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                        imageBuffer: buffer, formatDescription: format!, sampleTiming: &timing,
                        sampleBufferOut: &sample) == noErr)
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample!, createIfNecessary: true)! as NSArray
        let attachment = attachments[0] as! NSMutableDictionary
        attachment[SCStreamFrameInfo.status] = SCFrameStatus.complete.rawValue
        sink.consume(sample!, of: .screen)
        precondition(received == index + 1, "Frame callback stopped updating")
        let image = panel.contentView!.layer!.contents as! CGImage
        if index == 0 { retainedImage = image }
        func isRed(_ image: CGImage) -> Bool {
            let bitmap = NSBitmapImageRep(cgImage: image)
            let color = bitmap.colorAt(x: 8, y: 8)!.usingColorSpace(.deviceRGB)!
            return color.redComponent > color.blueComponent
        }
        precondition(isRed(image) == red, "Displayed frame is stale")
        precondition(isRed(retainedImage!), "Reused capture buffer changed an older frame")
        precondition(panel.contentView!.layer!.animationKeys()?.isEmpty ?? true)
    }
    panel.present(nil)
    print("PASS: 90 changing frames, reused capture buffer, stable image copies, no transition animations")
}

private final class OcclusionTestView: NSView {
    var red = false
    override func draw(_ dirtyRect: NSRect) {
        (red ? NSColor.red : NSColor.blue).setFill()
        bounds.fill()
    }
}

// Unlike the smoke test, this requires Screen Recording access and shows test windows.
// Model an app that stops painting while its window is fully occluded, as Electron can.
@MainActor
func verifyOcclusionUpdates() async throws {
    let source = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 240),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    let view = OcclusionTestView()
    let panel = MirrorPanel()
    // Keep the small test above an existing mirror without affecting that capture.
    source.level = NSWindow.Level(rawValue: 26)
    panel.level = NSWindow.Level(rawValue: 27)
    source.isReleasedWhenClosed = false
    source.contentView = view
    source.title = "WindowViewer occlusion regression"
    source.orderFrontRegardless()
    var delivered = 0
    let sink = FrameOutput { image in
        DispatchQueue.main.async {
            delivered += 1
            panel.present(image)
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }
    let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard source.occlusionState.contains(.visible) else { return }
            view.red.toggle()
            view.needsDisplay = true
            view.displayIfNeeded()
        }
    }
    RunLoop.main.add(timer, forMode: .common)
    defer { timer.invalidate(); panel.orderOut(nil); source.orderOut(nil) }
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    guard let window = content.windows.first(where: { $0.windowID == CGWindowID(source.windowNumber) }) else {
        throw NSError(domain: "WindowViewerTest", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Test source window not found"])
    }
    let config = SCStreamConfiguration()
    config.width = 640; config.height = 480
    config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.ignoreShadowsSingleWindow = true
    let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window),
                          configuration: config, delegate: nil)
    try stream.addStreamOutput(sink, type: .screen,
                              sampleHandlerQueue: DispatchQueue(label: "local.windowviewer.occlusion-test"))
    panel.follow(window.frame)
    let opacity = panel.alphaValue
    // Reproduce the old implementation before verifying the production setting.
    panel.isOpaque = true
    panel.backgroundColor = .black
    panel.alphaValue = 1
    try await stream.startCapture()
    try await Task.sleep(nanoseconds: 1_000_000_000)
    let wasOccluded = !source.occlusionState.contains(.visible)
    delivered = 0
    try await Task.sleep(nanoseconds: 1_000_000_000)
    let frozenFrames = delivered
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.alphaValue = opacity
    try await Task.sleep(nanoseconds: 300_000_000)
    let nowVisible = source.occlusionState.contains(.visible)
    delivered = 0
    try await Task.sleep(nanoseconds: 1_500_000_000)
    let liveFrames = delivered
    try await stream.stopCapture()
    guard wasOccluded, frozenFrames <= 1, nowVisible, liveFrames >= 5 else {
        throw NSError(domain: "WindowViewerTest", code: 2, userInfo: [NSLocalizedDescriptionKey:
            "oldOccluded=\(wasOccluded), frozenFrames=\(frozenFrames), fixedVisible=\(nowVisible), liveFrames=\(liveFrames)"])
    }
    print("PASS: opaque overlay freezes source (\(frozenFrames) frames); production overlay keeps source visible (\(liveFrames) frames)")
}
