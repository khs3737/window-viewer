import AppKit
import Carbon
import CoreImage
import QuartzCore
import ScreenCaptureKit
import ServiceManagement

// The overlay never activates. Mouse forwarding is explicitly enabled in the menu.
final class MirrorContentView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }
}

final class ScreenCoverPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: 23)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        animationBehavior = .none
        setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class MirrorPanel: NSPanel {
    var mouseInputHandler: ((NSEvent) -> Void)?
    private(set) var imageSize = CGSize.zero
    init() {
        super.init(contentRect: .zero,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: 25)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        // Fully covering the source marks it occluded. Electron apps such as Slack
        // may then stop rendering, leaving the mirror frozen until it is hidden.
        // Use a non-opaque window with enough transparency to survive compositor
        // alpha quantization (0.999 still behaves as opaque on macOS 15).
        isOpaque = false
        backgroundColor = .clear
        alphaValue = 0.99
        hasShadow = false
        animationBehavior = .none
        let view = MirrorContentView()
        // Host our own layer. AppKit owns and redraws a layer-backed view's contents.
        view.layer = CALayer()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspect
        contentView = view
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if !ignoresMouseEvents, MouseForwarder.eventTypes.contains(event.type),
           let mouseInputHandler {
            mouseInputHandler(event)
            return
        }
        super.sendEvent(event)
    }

    func present(_ image: CGImage?) {
        imageSize = image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView?.layer?.contents = image
        CATransaction.commit()
    }

    func follow(_ rect: CGRect) {
        // CG coordinates have their origin at the primary display's top left.
        guard let primary = NSScreen.screens.first else { return }
        let nextFrame = NSRect(x: rect.minX, y: primary.frame.maxY - rect.maxY,
                               width: rect.width, height: rect.height)
        if frame != nextFrame { setFrame(nextFrame, display: true) }
    }
}

final class FrameOutput: NSObject, SCStreamOutput {
    private let context = CIContext(options: [.cacheIntermediates: false])
    let receive: (CGImage) -> Void
    init(receive: @escaping (CGImage) -> Void) { self.receive = receive }

    func makeImage(from pixels: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixels)
        // Finish reading the capture surface before returning it to ScreenCaptureKit.
        // The displayed image must not retain a deferred read of a pooled surface.
        return context.createCGImage(image, from: image.extent, format: .RGBA8,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     deferred: false)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        consume(buffer, of: type)
    }

    func consume(_ buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        autoreleasepool {
            if let cgImage = makeImage(from: pixels) {
                receive(cgImage)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, SCStreamDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let panel = MirrorPanel()
    private var screenCovers: [ScreenCoverPanel] = []
    private let mouseForwarder = MouseForwarder()
    private var windows: [SCWindow] = []
    private var selected: SCWindow?
    private var capture: SCStream?
    private var output: FrameOutput?
    private var geometryTimer: Timer?
    private var generation = UUID()
    private var busy = false
    private var state = "창을 선택하세요"
    private var hotKey: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var shortcutAvailable = false
    private var activeApp: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?
    private var activeWindowTimer: Timer?
    private var followsActiveApp = false
    private var followPaused = false
    private var followRevision = UUID()
    private var followPending = false
    private var followTask: Task<Void, Never>?
    private var lastResolvedFrontWindow: AppWorkflow.FrontWindow?
    private var lastWindowRefresh = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "WindowViewer")
        state = "창을 선택하세요"
        panel.mouseInputHandler = { [weak self] event in self?.forwardMouse(event) }
        activeApp = NSWorkspace.shared.frontmostApplication
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.activated(app)
            }
        }
        installHotKey()
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        rebuildMenu()
        if CommandLine.arguments.contains("--occlusion-test") {
            Task {
                do {
                    try await verifyOcclusionUpdates()
                    NSApp.terminate(nil)
                } catch {
                    print("FAIL: occlusion capture test: \(error)")
                    exit(1)
                }
            }
        }
        // Capture permission is requested only after the user asks for the window list.
        if CommandLine.arguments.contains("--smoke-test") {
            precondition(panel.level.rawValue == 25)
            precondition(!panel.canBecomeKey && !panel.canBecomeMain)
            precondition(panel.ignoresMouseEvents && !panel.isVisible)
            precondition(!panel.isOpaque && panel.alphaValue == 0.99)
            precondition(statusItem.menu?.items.count ?? 0 > 5)
            panel.follow(CGRect(x: -100, y: 150, width: 640, height: 480))
            precondition(panel.frame.width == 640 && panel.frame.height == 480)
            precondition(panel.frame.minX == -100)
            if let primary = NSScreen.screens.first {
                precondition(panel.frame.minY == primary.frame.maxY - 630)
            }
            verifyFrameUpdates(panel: panel)
            verifyAppWorkflow()
            verifyMouseForwarding()
            print("PASS: menu, level 25, nonactivating panel, input passthrough, display coordinates; capture not started")
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private func item(_ title: String, action: Selector?, enabled: Bool = true) -> NSMenuItem {
        let result = NSMenuItem(title: title, action: action, keyEquivalent: "")
        result.target = self
        result.isEnabled = enabled
        return result
    }

    private func rebuildMenu() {
        let menu = statusItem.menu ?? NSMenu()
        menu.removeAllItems()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(item("WindowViewer · \(state)", action: nil, enabled: false))
        menu.addItem(item("창 목록 새로고침…", action: #selector(refreshWindows), enabled: !busy))
        let chooser = item("표시할 창", action: nil, enabled: !busy)
        let choices = NSMenu()
        choices.autoenablesItems = false
        let automatic = item("현재 활성 앱 자동 복제 (⌘Tab 따라가기)", action: #selector(toggleActiveAppMode))
        automatic.state = followsActiveApp ? .on : .off
        choices.addItem(automatic)
        choices.addItem(.separator())
        for window in windows {
            let name = window.owningApplication?.applicationName ?? "앱"
            let title = window.title?.isEmpty == false ? window.title! : "제목 없음"
            let entry = item(String("\(name) — \(title)".prefix(110)), action: #selector(selectWindow(_:)))
            entry.representedObject = window
            entry.state = !followsActiveApp && selected?.windowID == window.windowID ? .on : .off
            choices.addItem(entry)
        }
        chooser.submenu = choices
        menu.addItem(chooser)
        menu.addItem(.separator())
        let showing = followsActiveApp ? !followPaused : capture != nil
        menu.addItem(item(showing ? "숨김" : "표시", action: #selector(toggle), enabled: !busy && (followsActiveApp || selected != nil)))
        menu.addItem(item("선택 해제", action: #selector(clearSelection), enabled: !busy && (followsActiveApp || selected != nil)))
        let target = activeApp
        let supported = target?.bundleURL.map(AppWorkflow.supportsRenderingOptions(at:)) ?? false
        let name = target?.localizedName ?? "없음"
        let restart = item("현재 앱 옵션으로 재실행: \(name)\(supported ? "" : " (지원 안 함)")",
                           action: #selector(relaunchActiveApp(_:)), enabled: !busy && supported && target?.isTerminated == false)
        restart.representedObject = target
        menu.addItem(restart)
        let mouse = item("마우스 입력을 원본 앱으로 전달", action: #selector(toggleMouseForwarding))
        mouse.state = mouseForwarder.isEnabled ? .on : .off
        menu.addItem(mouse)
        let cover = item("테스트: 전체 화면 가리기 (레벨 23)", action: #selector(toggleScreenCover))
        cover.state = screenCovers.isEmpty ? .off : .on
        menu.addItem(cover)
        let loginStatus = SMAppService.mainApp.status
        let login = item(loginStatus == .requiresApproval ? "로그인 시 실행 (설정에서 허용 필요)" : "로그인 시 실행",
                         action: #selector(toggleLaunchAtLogin))
        login.state = loginStatus == .enabled ? .on : loginStatus == .requiresApproval ? .mixed : .off
        menu.addItem(login)
        menu.addItem(item(shortcutAvailable ? "표시/숨김: ⌃⌥⌘P" : "단축키 등록 실패 · 메뉴 사용", action: nil, enabled: false))
        menu.addItem(item("창 레벨 25 · \(mouseForwarder.isEnabled ? "마우스 전달" : "마우스 통과") · 15 fps", action: nil, enabled: false))
        menu.addItem(.separator())
        menu.addItem(item("화면 기록 권한 설정…", action: #selector(openPermissions)))
        menu.addItem(item("손쉬운 사용 권한 설정…", action: #selector(openMousePermissions)))
        menu.addItem(item("종료", action: #selector(quit)))
        if statusItem.menu == nil { statusItem.menu = menu }
        statusItem.button?.toolTip = "WindowViewer · \(state)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if let app = NSWorkspace.shared.frontmostApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           app.activationPolicy == .regular {
            activeApp = app
        }
        rebuildMenu()
        // Once the user has requested a window list, refresh it on later menu
        // opens so restarted apps don't leave dead window IDs in the chooser.
        if !windows.isEmpty, !busy, Date().timeIntervalSince(lastWindowRefresh) > 1 {
            refreshWindows()
        }
    }

    private func activated(_ app: NSRunningApplication) {
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular else { return }
        activeApp = app
        if followsActiveApp && !followPaused { requestActiveCapture() }
    }

    @objc private func toggleActiveAppMode() {
        guard !busy else { return }
        followsActiveApp.toggle()
        followPaused = false
        followRevision = UUID()
        followPending = false
        lastResolvedFrontWindow = nil
        activeWindowTimer?.invalidate()
        activeWindowTimer = nil
        if followsActiveApp {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pollActiveWindow() }
            }
            RunLoop.main.add(timer, forMode: .common)
            activeWindowTimer = timer
            requestActiveCapture()
        }
        rebuildMenu()
    }

    private func disableActiveAppMode() {
        followsActiveApp = false
        followPaused = false
        followPending = false
        followRevision = UUID()
        lastResolvedFrontWindow = nil
        activeWindowTimer?.invalidate()
        activeWindowTimer = nil
    }

    private func pollActiveWindow() {
        guard followsActiveApp, !followPaused, !busy else { return }
        if let app = NSWorkspace.shared.frontmostApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           app.activationPolicy == .regular,
           app.processIdentifier != activeApp?.processIdentifier {
            activated(app)
            return
        }
        guard let app = activeApp else { return }
        let id = AppWorkflow.frontWindowID(for: app.processIdentifier)
        let front = AppWorkflow.FrontWindow(pid: app.processIdentifier, windowID: id)
        // A CG-only popup can sit above the selected capturable window. Resolve
        // that ordering once instead of restarting the same capture every tick.
        if front != lastResolvedFrontWindow || (id != nil && capture == nil) { requestActiveCapture() }
    }

    private func requestActiveCapture() {
        guard followsActiveApp, !followPaused else { return }
        followRevision = UUID()
        // Keep the live image while validating a same-app window change. The
        // frame callback below also rejects frames belonging to a previous app.
        if selected?.owningApplication?.processID != activeApp?.processIdentifier {
            mouseForwarder.cancelGesture()
            panel.orderOut(nil)
        }
        followPending = true
        guard followTask == nil else { return }
        followTask = Task { [weak self] in
            guard let self else { return }
            while self.followPending && self.followsActiveApp && !self.followPaused {
                if self.busy {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    continue
                }
                self.followPending = false
                let revision = self.followRevision
                self.busy = true
                await self.captureActiveWindow(revision: revision)
                self.busy = false
                self.rebuildMenu()
            }
            self.followTask = nil
        }
    }

    private func captureActiveWindow(revision: UUID) async {
        guard followsActiveApp, !followPaused, followRevision == revision,
              let app = activeApp else { return }
        do {
            let window = try await activeWindow(for: app)
            guard followRevision == revision, followsActiveApp, !followPaused else { return }
            guard let window else {
                if let selected, capture != nil,
                   selected.owningApplication?.processID == app.processIdentifier,
                   AppWorkflow.onScreenWindowInfo().contains(where: {
                       ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == selected.windowID
                   }) {
                    // A transient empty SC snapshot must not blank a live source
                    // that CG still reports on screen. Polling will resolve again.
                    return
                }
                await stopCapture()
                selected = nil
                state = "자동 복제 · \(app.localizedName ?? "앱") 창 대기 중"
                return
            }
            if selected?.windowID == window.windowID, capture != nil {
                selected = window
                panel.follow(window.frame)
                if !panel.isVisible, panel.contentView?.layer?.contents != nil {
                    panel.orderFrontRegardless()
                }
                return
            }
            await stopCapture()
            guard followRevision == revision, followsActiveApp, !followPaused else { return }
            selected = window
            await startCapture(following: revision)
        } catch {
            guard followRevision == revision else { return }
            followPaused = true
            showError("활성 앱의 창을 가져오지 못했습니다.", error)
        }
    }

    private func activeWindow(for app: NSRunningApplication) async throws -> SCWindow? {
        // Our own overlay can make the on-screen-only SC list omit the source.
        // Fetch all capture objects, then apply current visibility/order using CG.
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == app.processIdentifier &&
            $0.windowLayer == 0 && AppWorkflow.isAutomaticWindowSize($0.frame.size)
        }
        // Read current ordering after the async snapshot. Ignore transient CG-only
        // windows and choose a window that ScreenCaptureKit can actually capture.
        let info = AppWorkflow.onScreenWindowInfo()
        guard let id = AppWorkflow.frontWindowID(for: app.processIdentifier, in: info,
                eligibleIDs: Set(candidates.map(\.windowID))) else {
            lastResolvedFrontWindow = nil
            return nil
        }
        lastResolvedFrontWindow = AppWorkflow.FrontWindow(pid: app.processIdentifier,
            windowID: AppWorkflow.frontWindowID(for: app.processIdentifier, in: info))
        return candidates.first { $0.windowID == id }
    }

    @objc private func relaunchActiveApp(_ sender: NSMenuItem) {
        guard !busy, let app = sender.representedObject as? NSRunningApplication else { return }
        busy = true
        let restoreManual = !followsActiveApp && selected?.owningApplication?.processID == app.processIdentifier
        let resumeManualCapture = restoreManual && capture != nil
        state = "\(app.localizedName ?? "앱") 재실행 중…"
        rebuildMenu()
        Task {
            defer { busy = false; rebuildMenu() }
            do {
                if selected?.owningApplication?.processID == app.processIdentifier {
                    await stopCapture()
                    selected = nil
                }
                let relaunched = try await AppWorkflow.relaunch(app)
                activeApp = relaunched
                state = "\(relaunched.localizedName ?? "앱") 옵션 재실행 완료"
                if followsActiveApp && !followPaused {
                    requestActiveCapture()
                } else if restoreManual {
                    // New processes create new window IDs; wait for the first window.
                    for _ in 0..<25 {
                        if let window = try await activeWindow(for: relaunched) {
                            selected = window
                            if resumeManualCapture { await startCapture() }
                            else { state = "숨김" }
                            break
                        }
                        try await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
            } catch { showError("앱을 옵션으로 다시 실행하지 못했습니다.", error) }
        }
    }

    @objc private func refreshWindows() {
        guard !busy else { return }
        lastWindowRefresh = Date()
        busy = true
        rebuildMenu()
        Task {
            defer { busy = false; rebuildMenu() }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                let visibleIDs = Set(AppWorkflow.onScreenWindowInfo().compactMap {
                    ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value
                })
                windows = content.windows.filter {
                    $0.windowLayer == 0 && $0.frame.width > 1 && $0.frame.height > 1 &&
                    $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier &&
                    visibleIDs.contains($0.windowID) && !AppWorkflow.isCaptureControlSize($0.frame.size)
                }.sorted {
                    let lhs = ($0.owningApplication?.applicationName ?? "") + ($0.title ?? "")
                    let rhs = ($1.owningApplication?.applicationName ?? "") + ($1.title ?? "")
                    return lhs.localizedStandardCompare(rhs) == .orderedAscending
                }
                if selected == nil { state = "목록 \(windows.count)개 · 메뉴에서 선택" }
            } catch { showError("창 목록을 가져오지 못했습니다. 화면 기록 권한을 확인하세요.", error) }
        }
    }

    @objc private func selectWindow(_ sender: NSMenuItem) {
        guard !busy, let window = sender.representedObject as? SCWindow else { return }
        disableActiveAppMode()
        busy = true
        rebuildMenu()
        Task {
            await stopCapture()
            selected = window
            await startCapture()
            busy = false
            rebuildMenu()
        }
    }

    @objc private func toggle() {
        guard !busy else { return }
        if followsActiveApp {
            followPaused.toggle()
            if !followPaused { requestActiveCapture(); rebuildMenu(); return }
            followPending = false
            followRevision = UUID()
            busy = true
            Task {
                await stopCapture()
                state = "자동 복제 숨김"
                busy = false
                rebuildMenu()
            }
            return
        }
        guard selected != nil else { return }
        busy = true
        rebuildMenu()
        Task {
            if capture != nil { await stopCapture() } else { await startCapture() }
            busy = false
            rebuildMenu()
        }
    }

    @objc private func clearSelection() {
        guard !busy else { return }
        disableActiveAppMode()
        busy = true
        Task {
            await stopCapture()
            selected = nil
            state = "창을 선택하세요"
            busy = false
            rebuildMenu()
        }
    }

    private func startCapture(following revision: UUID? = nil) async {
        guard let window = selected else { return }
        let token = UUID()
        generation = token
        do {
            let current: SCWindow
            if revision != nil {
                // Automatic selection just fetched this object. A second snapshot
                // can lose the window while the menu closes or apps are switching.
                current = window
            } else {
                // A manually pinned window may be resumed long after selection.
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                guard generation == token else { return }
                let isOnScreen = AppWorkflow.onScreenWindowInfo().contains {
                    ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window.windowID
                }
                guard isOnScreen,
                      let refreshed = content.windows.first(where: {
                          $0.windowID == window.windowID &&
                          $0.owningApplication?.processID == window.owningApplication?.processID &&
                          !AppWorkflow.isCaptureControlSize($0.frame.size)
                      }) else {
                    throw NSError(domain: "WindowViewer", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "선택한 창이 닫혔거나 최소화되었습니다. 창을 복원하거나 다시 선택하세요."])
                }
                current = refreshed
            }
            guard generation == token, revision == nil || followRevision == revision else { return }
            selected = current
            let filter = SCContentFilter(desktopIndependentWindow: current)
            let config = configuration(for: current.frame)
            let sink = FrameOutput { [weak self] image in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.capture != nil else { return }
                    if self.followsActiveApp &&
                        (self.followPaused || self.activeApp?.processIdentifier != current.owningApplication?.processID) { return }
                    self.panel.present(image)
                    // Reveal only after the first valid frame; never show a black covering panel.
                    if !self.panel.isVisible { self.panel.orderFrontRegardless() }
                }
            }
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(sink, type: .screen,
                                       sampleHandlerQueue: DispatchQueue(label: "local.windowviewer.frames"))
            output = sink
            capture = stream
            panel.follow(current.frame)
            try await stream.startCapture()
            guard generation == token, revision == nil || followRevision == revision else { return }
            state = "\(followsActiveApp ? "자동 복제" : "표시 중"): \(current.owningApplication?.applicationName ?? "앱")"
            startGeometryTimer()
        } catch {
            guard generation == token, revision == nil || followRevision == revision else { return }
            if revision != nil && sourceDisappeared(error, window: window) {
                await waitForActiveWindow()
                return
            }
            if followsActiveApp { followPaused = true }
            await stopCapture()
            showError("화면을 표시하지 못했습니다.", error)
        }
    }

    private func sourceDisappeared(_ error: Error, window: SCWindow) -> Bool {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.Code.noCaptureSource.rawValue {
            return true
        }
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.windowID) as? [[String: Any]]
        guard let entry = info?.first else { return true }
        return (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == false
    }

    private func waitForActiveWindow() async {
        await stopCapture()
        selected = nil
        lastResolvedFrontWindow = nil
        state = "자동 복제 · \(activeApp?.localizedName ?? "앱") 창 대기 중"
    }

    private func configuration(for rect: CGRect) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        config.width = max(2, Int(rect.width * scale))
        config.height = max(2, Int(rect.height * scale))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        config.preservesAspectRatio = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        return config
    }

    private func stopCapture() async {
        mouseForwarder.cancelGesture()
        generation = UUID()
        geometryTimer?.invalidate()
        geometryTimer = nil
        panel.orderOut(nil)
        panel.present(nil)
        let old = capture
        capture = nil
        if let old { try? await old.stopCapture() }
        output = nil
        state = selected == nil ? "창을 선택하세요" : "숨김"
    }

    private func startGeometryTimer() {
        geometryTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.busy, let window = self.selected, let stream = self.capture else { return }
                let token = self.generation
                let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.windowID) as? [[String: Any]]
                guard let first = info?.first else {
                    self.busy = true
                    await self.stopCapture()
                    self.selected = nil
                    self.state = "대상 창이 닫혔습니다"
                    self.busy = false
                    self.rebuildMenu()
                    return
                }
                guard let bounds = first[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 0, rect.height > 0 else { return }
                let oldSize = self.panel.frame.size
                self.panel.follow(rect)
                if oldSize != rect.size {
                    // Serialize configuration changes with menu operations.
                    self.busy = true
                    do { try await stream.updateConfiguration(self.configuration(for: rect)) }
                    catch {
                        if self.generation == token {
                            await self.stopCapture()
                            self.showError("창 크기 변경을 반영하지 못했습니다.", error)
                        }
                    }
                    self.busy = false
                    self.rebuildMenu()
                }
            }
        }
        // Continue following the source while AppKit tracks menus or a window drag.
        RunLoop.main.add(timer, forMode: .common)
        geometryTimer = timer
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.capture === stream else { return }
            if self.followsActiveApp, let window = self.selected,
               self.sourceDisappeared(error, window: window) {
                await self.waitForActiveWindow()
                self.rebuildMenu()
                return
            }
            if self.followsActiveApp { self.followPaused = true }
            await self.stopCapture()
            self.showError("화면 캡처가 중단됐습니다.", error)
            self.rebuildMenu()
        }
    }

    private func showError(_ message: String, _ error: Error) {
        let nsError = error as NSError
        if nsError.domain == "WindowViewer", nsError.code == 1 {
            state = "선택 창 없음 · 목록 새로고침"
        } else if nsError.domain == SCStreamErrorDomain,
                  [SCStreamError.Code.userDeclined.rawValue, SCStreamError.Code.missingEntitlements.rawValue].contains(nsError.code) {
            state = "오류 · 화면 기록 권한 확인"
        } else {
            state = "오류 · \(message)"
        }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "확인")
        // An error is an explicit UI action; ordinary capture never activates this app.
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func openPermissions() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleMouseForwarding() {
        if mouseForwarder.isEnabled {
            mouseForwarder.setEnabled(false)
            panel.ignoresMouseEvents = true
            panel.acceptsMouseMovedEvents = false
        } else if !MouseForwarder.isSupported {
            state = "현재 macOS에서 마우스 전달을 지원하지 않습니다"
        } else if CGPreflightPostEventAccess() {
            mouseForwarder.setEnabled(true)
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
        } else {
            // Only this explicit menu action requests input-control permission.
            _ = CGRequestPostEventAccess()
            state = "마우스 전달 · 손쉬운 사용 권한 필요"
            openMousePermissions()
        }
        rebuildMenu()
    }

    @objc private func openMousePermissions() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleScreenCover() {
        if screenCovers.isEmpty {
            showScreenCovers()
        } else {
            hideScreenCovers()
        }
        rebuildMenu()
    }

    private func showScreenCovers() {
        hideScreenCovers()
        screenCovers = NSScreen.screens.map { ScreenCoverPanel(screen: $0) }
        for cover in screenCovers { cover.orderFrontRegardless() }
    }

    private func hideScreenCovers() {
        for cover in screenCovers { cover.orderOut(nil) }
        screenCovers.removeAll()
    }

    @objc private func screenParametersChanged() {
        guard !screenCovers.isEmpty else { return }
        showScreenCovers()
        rebuildMenu()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled, .requiresApproval:
                try service.unregister()
            case .notRegistered, .notFound:
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            @unknown default:
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else {
                showError("로그인 시 실행 설정을 변경하지 못했습니다.", error)
            }
        }
        rebuildMenu()
    }

    private func forwardMouse(_ event: NSEvent) {
        guard mouseForwarder.isEnabled, capture != nil, let window = selected,
              let pid = window.owningApplication?.processID,
              let view = panel.contentView,
              let cgEvent = event.cgEvent else { return }
        guard CGPreflightPostEventAccess() else {
            mouseForwarder.setEnabled(false)
            panel.ignoresMouseEvents = true
            panel.acceptsMouseMovedEvents = false
            state = "마우스 전달 중지 · 손쉬운 사용 권한 확인"
            rebuildMenu()
            return
        }
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.windowID) as? [[String: Any]]
        guard let entry = info?.first,
              (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else {
            mouseForwarder.cancelGesture()
            return
        }
        let point = view.convert(event.locationInWindow, from: nil)
        mouseForwarder.forward(cgEvent, type: event.type, point: point, viewBounds: view.bounds,
            imageSize: panel.imageSize,
            target: MouseForwardTarget(pid: pid, windowID: window.windowID, frame: rect))
    }

    private func installHotKey() {
        let callback: EventHandlerUPP = { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { delegate.toggle() }
            return noErr
        }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), callback, 1, &event,
                                           Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        guard installed == noErr else { return }
        let id = EventHotKeyID(signature: 0x57565752, id: 1)
        shortcutAvailable = RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(controlKey | optionKey | cmdKey),
                                              id, GetApplicationEventTarget(), 0, &hotKey) == noErr
    }

    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Do not await a MainActor Task inside AppKit's nested termination loop.
        // The process exit also releases ScreenCaptureKit's capture session.
        generation = UUID()
        mouseForwarder.setEnabled(false)
        followPending = false
        followsActiveApp = false
        followTask?.cancel()
        activeWindowTimer?.invalidate()
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        geometryTimer?.invalidate()
        hideScreenCovers()
        panel.orderOut(nil)
        capture?.stopCapture(completionHandler: { _ in })
        capture = nil
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
        return .terminateNow
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
