import Foundation

func preferenceGroups(notifications: Bool, feed: Bool, permission: UInt8 = 0, enabled: Bool = true) -> [PreferenceSpec.Group] {
	guard let data = bloodBytes(capacity: 4096, write: { buffer in
		mf_settings_groups(notifications, feed, permission, enabled, buffer.baseAddress, buffer.count)
	}) else { return [] }
	return (try? JSONDecoder().decode([PreferenceSpec.Group].self, from: data)) ?? []
}

func initialPreference(_ key: String, fallback: Int) -> Int {
	for group in ReadingSettings.generalGroups {
		if let row = group.rows.first(where: { $0.key == key }) { return row.initial }
	}
	return fallback
}
