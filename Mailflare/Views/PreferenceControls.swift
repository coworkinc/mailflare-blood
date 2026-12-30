import SwiftUI
import UserNotifications

extension PreferencePicker {
	var options: [(label: String, value: Int)] {
		switch row.kind {
		case "polling": ReadingSettings.pollIntervalOptions
		case "offline": ReadingSettings.offlineOptions
		default: ReadingSettings.markReadOptions
		}
	}
}

extension PreferenceCards {
	private var permission: UInt8 {
		switch store.notifier.authorization {
		case .notDetermined: 0
		case .denied: 1
		case .authorized, .provisional: 2
		default: 3
		}
	}

	var groups: [PreferenceSpec.Group] {
		guard notifications else { return ReadingSettings.generalGroups }
		return preferenceGroups(notifications: true, feed: false, permission: permission, enabled: enabled)
	}

	@ViewBuilder
	func control(_ row: PreferenceSpec.Row) -> some View {
		switch row.kind {
		case "login":
			SettingsToggle(title: row.title, isOn: Binding(
				get: { login },
				set: { requested in
					login = LaunchAtLogin.set(requested) ? requested : LaunchAtLogin.isEnabled
				}))
		case "theme":
			SettingsPicker(title: row.title, options: ReadingSettings.spec.themes.map { ($0.title, $0.id) }, selection: $appearance)
		case "toggle":
			PreferenceSwitch(setting: row)
		case "polling", "offline", "delay":
			PreferencePicker(setting: row)
		case "permission":
			SettingsToggle(title: row.title, detail: row.detail, isOn: Binding(
				get: { enabled && store.notifier.isAllowed },
				set: { requested in
					enabled = requested
					switch mf_permission_action(permission, requested) {
					case 1: Task { await store.notifier.requestAuthorization() }
					case 2: MailNotifier.openSystemSettings()
					default: break
					}
				}))
		case "system":
			SettingsRow {
				Text(row.detail).font(Typography.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
				Spacer(minLength: 8)
				Button(row.title) { MailNotifier.openSystemSettings() }.buttonStyle(.pill)
			}
		default: EmptyView()
		}
	}
}
