import Foundation

struct ExportScope: Encodable {
	struct Box: Encodable {
		let id, parent, role: String
		let account: Bool
	}

	let target: String
	let boxes: [Box]
}

struct ExportItem {
	let id: String
	let fromEmail: String
	let receivedAt: Int64
}
