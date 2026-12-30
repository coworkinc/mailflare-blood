struct ProviderRecord: Decodable {
	let id, name, imap, smtp: String
	let color: UInt32
	let port: Int
	let domains: [String]
	let microsoft: Bool
}

struct AssistantRecord: Decodable {
	let id, title, url, model: String
	let key_required: Bool
}

enum SignInRoute: UInt8 {
	case incomplete, challenge, jmap, oauth, imap
}
