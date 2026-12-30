struct PreferenceSpec: Decodable {
	struct Page: Decodable {
		let section, id, title, icon: String
	}

	struct Choice: Decodable {
		let label: String
		let value: Int
	}

	struct Theme: Decodable {
		let id, title: String
	}

	struct Row: Decodable {
		let key, kind, title, detail: String
		let initial: Int
		let enabled: Bool
	}

	struct Group: Decodable {
		let title, footer, note: String
		let rows: [Row]
	}

	let pages: [Page]
	let themes: [Theme]
	let polling, read_delay, offline: [Choice]
}
