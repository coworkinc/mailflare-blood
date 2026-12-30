// Launches one app, times its first on-screen window, reads its memory use and quits it.
// Only process ids, window sizes and system prompt owners are looked at, never titles or content.
import AppKit
import Darwin

let promptOwners: Set<String> = ["SecurityAgent", "UserNotificationCenter", "CoreServicesUIAgent", "universalAccessAuthWarn"]

func windows() -> [[String: Any]] {
	CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
}

func promptWindows() -> Set<Int> {
	Set(windows().compactMap { window in
		guard let owner = window[kCGWindowOwnerName as String] as? String, promptOwners.contains(owner) else { return nil }
		return window[kCGWindowNumber as String] as? Int
	})
}

func hasMainWindow(_ pid: pid_t) -> Bool {
	windows().contains { window in
		guard window[kCGWindowOwnerPID as String] as? pid_t == pid, window[kCGWindowLayer as String] as? Int == 0,
			  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
		return (bounds["Width"] ?? 0) >= 300 && (bounds["Height"] ?? 0) >= 300
	}
}

func footprint(_ pid: pid_t) -> UInt64? {
	var info = rusage_info_v4()
	let status = withUnsafeMutablePointer(to: &info) { pointer in
		pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
	}
	return status == 0 ? info.ri_phys_footprint : nil
}

func pause(_ seconds: Double) {
	RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}

func report(_ result: [String: Any]) {
	print(String(decoding: try! JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
}

@main struct AppLaunchProbe {
	static func main() {
		let arguments = CommandLine.arguments
		guard arguments.count == 3, let settle = Double(arguments[2]), let bundle = Bundle(path: arguments[1]),
			  let identifier = bundle.bundleIdentifier else { exit(2) }
		guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty else {
			return report(["status": "already running"])
		}
		let prompts = promptWindows()
		let configuration = NSWorkspace.OpenConfiguration()
		configuration.addsToRecentItems = false
		var launched: NSRunningApplication?
		var failed = false
		let start = DispatchTime.now().uptimeNanoseconds
		func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }
		NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: arguments[1]), configuration: configuration) { app, error in
			DispatchQueue.main.async { launched = app; failed = error != nil }
		}
		var window: Double?
		var prompted = false
		var pid: pid_t?
		while elapsed() < 30_000 && !failed && window == nil && !prompted {
			pause(0.005)
			pid = launched?.processIdentifier
				?? NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first?.processIdentifier
			if let pid, hasMainWindow(pid) { window = elapsed() }
			prompted = !promptWindows().subtracting(prompts).isEmpty
		}
		guard let pid, let app = launched ?? NSRunningApplication(processIdentifier: pid) else {
			return report(["status": "did not launch"])
		}
		var result: [String: Any] = ["status": "ok"]
		if let window {
			result["window_ms"] = window
			let until = Date(timeIntervalSinceNow: settle)
			while Date() < until && !prompted {
				pause(0.25)
				prompted = !promptWindows().subtracting(prompts).isEmpty
			}
			if let bytes = footprint(pid) { result["footprint_bytes"] = bytes }
		} else {
			result["status"] = "no window within 30 s"
		}
		if prompted { result = ["status": "system prompt appeared and was left unanswered"] }
		// A normal quit request only. An app that stays open is reported, never forced.
		app.terminate()
		let deadline = Date(timeIntervalSinceNow: 20)
		while !app.isTerminated && Date() < deadline { pause(0.1) }
		if !app.isTerminated {
			result["status"] = "did not quit when asked; left running"
		}
		report(result)
	}
}
