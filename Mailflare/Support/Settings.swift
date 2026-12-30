import Foundation
import ServiceManagement

/// The pages of the Settings view, listed in the sidebar in this order.
enum SettingsPage: String, CaseIterable, Identifiable {
	case general, accounts, ai, mcp, notifications, license, support, about

	var id: String { rawValue }

	private var item: PreferenceSpec.Page? { ReadingSettings.spec.pages.first { $0.id == rawValue } }
	var title: String { item?.title ?? rawValue }
	var icon: AppIcon { item.flatMap { AppIcon(rawValue: $0.icon) } ?? .settings }
}

/// How the sidebar groups the pages while Settings is open.
enum SettingsSection: String, CaseIterable, Identifiable {
	case general, about

	var id: Self { self }

	var title: String {
		switch self {
		case .general: "General"
		case .about: "About"
		}
	}

	var pages: [SettingsPage] {
		ReadingSettings.spec.pages.compactMap { $0.section == rawValue ? SettingsPage(rawValue: $0.id) : nil }
	}
}

/// Keys and defaults of the preferences that code outside the Settings view reads.
enum ReadingSettings {
	static let markReadDelayKey = "markReadDelay"
	static let loadRemoteContentKey = "loadRemoteContent"
	static let autoCheckUpdatesKey = "autoCheckUpdates"
	static let showAvatarsKey = "showListAvatars"
	static let offlineDepthKey = "offlineDepth"
	static let pollIntervalKey = "pollInterval"
	static let accountPollIntervalsKey = "accountPollIntervals"

	static let generalGroups = preferenceGroups(notifications: false, feed: AppUpdater.hasFeed)
	static let defaultPollInterval = initialPreference(pollIntervalKey, fallback: 60)
	static let spec: PreferenceSpec = {
		guard let data = bloodBytes(capacity: 4096, write: { mf_preferences($0.baseAddress, .init($0.count)) }),
			  let preferences = try? JSONDecoder().decode(PreferenceSpec.self, from: data) else {
			return PreferenceSpec(pages: [], themes: [], polling: [], read_delay: [], offline: [])
		}
		return preferences
	}()
	static let pollIntervalOptions = spec.polling.map { (label: $0.label, value: $0.value) }
	static let markReadOptions = spec.read_delay.map { (label: $0.label, value: $0.value) }
	static let offlineOptions = spec.offline.map { (label: $0.label, value: $0.value) }

	/// Seconds between checks for new mail, for accounts without a setting of their own.
	static var pollInterval: Int { UserDefaults.standard.object(forKey: pollIntervalKey) as? Int ?? defaultPollInterval }

	/// How many messages of each folder are kept on this Mac for offline reading and search.
	static var offlineDepth: Int { UserDefaults.standard.object(forKey: offlineDepthKey) as? Int ?? initialPreference(offlineDepthKey, fallback: 1000) }

	/// Whether the message list shows a sender avatar beside each row.
	static var showAvatars: Bool { UserDefaults.standard.object(forKey: showAvatarsKey) as? Bool ?? true }

	/// Seconds before an opened message is marked read: 0 at once, -1 never.
	static var markReadDelay: Int { UserDefaults.standard.object(forKey: markReadDelayKey) as? Int ?? initialPreference(markReadDelayKey, fallback: 0) }
	static var autoCheckUpdates: Bool { UserDefaults.standard.object(forKey: autoCheckUpdatesKey) as? Bool ?? true }
}

enum LaunchAtLogin {
	static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

	/// Registers or removes the login item; returns whether the system now agrees.
	@discardableResult
	static func set(_ enabled: Bool) -> Bool {
		do {
			if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
		} catch {}
		return isEnabled == enabled
	}
}
