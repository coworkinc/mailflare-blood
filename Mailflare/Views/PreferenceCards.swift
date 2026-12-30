import SwiftUI
import UserNotifications

/// These views bind the Blood page description to macOS controls and services.
struct PreferenceCards: View {
	let notifications: Bool
	@Environment(MailStore.self) var store
	@AppStorage(NotificationSettings.enabledKey) var enabled = true
	@AppStorage(AppAppearance.key) var appearance = AppAppearance.system.rawValue
	@State var login = LaunchAtLogin.isEnabled

	var body: some View {
		ForEach(groups, id: \.title) { group in
			SettingsGroup(title: group.title, footer: group.footer.isEmpty ? nil : group.footer) {
				ForEach(group.rows, id: \.key) { row in
					if row.key != group.rows.first?.key { SettingsDivider() }
					control(row).disabled(!row.enabled)
				}
				if !group.note.isEmpty {
					Text(group.note).font(Typography.meta).foregroundStyle(.secondary)
						.padding(.horizontal, 14).padding(.bottom, 10)
				}
			}
		}
		.onChange(of: appearance) { _, value in (AppAppearance(rawValue: value) ?? .system).apply() }
		.task(id: notifications) { if notifications { await store.notifier.refreshAuthorization() } }
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			if notifications { Task { await store.notifier.refreshAuthorization() } }
		}
	}
}

struct PreferenceSwitch: View {
	let row: PreferenceSpec.Row
	@Environment(MailStore.self) var store
	@AppStorage var value: Bool

	init(setting: PreferenceSpec.Row) {
		row = setting
		_value = AppStorage(wrappedValue: setting.initial != 0, setting.key)
	}

	var body: some View {
		SettingsToggle(title: row.title, detail: row.detail.isEmpty ? nil : row.detail, isOn: $value)
			.onChange(of: value) { _, _ in
				if row.key == NotificationSettings.badgeKey { store.updateBadge() }
			}
	}
}

struct PreferencePicker: View {
	let row: PreferenceSpec.Row
	@Environment(MailStore.self) var store
	@AppStorage var value: Int

	init(setting: PreferenceSpec.Row) {
		row = setting
		_value = AppStorage(wrappedValue: setting.initial, setting.key)
	}

	var body: some View {
		SettingsPicker(title: row.title, options: options, selection: $value)
			.onChange(of: value) { _, newValue in
				switch row.kind {
				case "offline": store.setOfflineDepth(newValue)
				case "polling": store.pollIntervalsChanged()
				default: break
				}
			}
	}
}
