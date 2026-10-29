import AppKit

enum AppWorkflow {
    struct FrontWindow: Equatable {
        let pid: pid_t
        let windowID: CGWindowID?
    }

    static func isAutomaticWindowSize(_ size: CGSize) -> Bool {
        // macOS creates a 52x20 "Window" capture control owned by the source app.
        // Selecting it stops the real stream and creates an endless switch loop.
        size.width >= 80 && size.height >= 60
    }

    static func isCaptureControlSize(_ size: CGSize) -> Bool {
        abs(size.width - 52) < 1 && abs(size.height - 20) < 1
    }
    static let renderingArguments = [
        "--disable-backgrounding-occluded-windows",
        "--disable-renderer-backgrounding",
        "--disable-background-timer-throttling"
    ]

    static func supportsRenderingOptions(at bundleURL: URL) -> Bool {
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks")
        return ["Electron Framework.framework", "Google Chrome Framework.framework",
                "Chromium Framework.framework"].contains {
            FileManager.default.fileExists(atPath: frameworks.appendingPathComponent($0).path)
        }
    }

    // CG's list is ordered front to back, unlike SCShareableContent.windows.
    static func frontWindowID(for pid: pid_t, in info: [[String: Any]],
                              eligibleIDs: Set<CGWindowID>? = nil) -> CGWindowID? {
        for entry in info {
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  isAutomaticWindowSize(rect.size),
                  let id = entry[kCGWindowNumber as String] as? NSNumber,
                  eligibleIDs == nil || eligibleIDs!.contains(id.uint32Value) else { continue }
            return id.uint32Value
        }
        return nil
    }

    static func frontWindowID(for pid: pid_t, eligibleIDs: Set<CGWindowID>? = nil) -> CGWindowID? {
        frontWindowID(for: pid, in: onScreenWindowInfo(), eligibleIDs: eligibleIDs)
    }

    static func onScreenWindowInfo() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                   kCGNullWindowID) as? [[String: Any]] ?? []
    }

    @MainActor
    static func relaunch(_ app: NSRunningApplication) async throws -> NSRunningApplication {
        guard let url = app.bundleURL, supportsRenderingOptions(at: url) else {
            throw failure("이 앱은 Electron·Chromium 실행 옵션을 지원하지 않습니다.")
        }
        guard !app.isTerminated, app.terminate() else {
            throw failure("앱이 종료 요청을 받지 못했습니다. 앱을 확인한 뒤 다시 시도하세요.")
        }
        let deadline = Date().addingTimeInterval(30)
        while !app.isTerminated {
            guard Date() < deadline else {
                throw failure("앱 종료가 취소되었거나 저장 확인을 기다리고 있습니다. 앱을 확인한 뒤 다시 시도하세요.")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = renderingArguments
        configuration.activates = true
        configuration.allowsRunningApplicationSubstitution = false
        return try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "WindowViewer", code: 2,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
