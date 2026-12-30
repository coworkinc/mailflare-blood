struct AIStreamFrame: Decodable {
	let done: Bool
	let error: String
	let text: String
	let calls: [AIStreamToolDelta]
}

struct AIStreamToolDelta: Codable {
	let index: Int
	let id: String
	let name: String
	let arguments: String
}

struct MCPToolPage: Decodable {
	let tools: [MCPToolEntry]
	let nextCursor: String?
}

struct MCPToolEntry: Decodable {
	let name: String
	let description: String
	let schema: String
	let readOnly: Bool
}

enum MCPRequestMethod: UInt8 {
	case initialize = 0
	case initialized = 1
	case listTools = 2
	case callTool = 3
}

enum MCPResponseAction: UInt8 {
	case accepted = 0
	case unauthorized = 1
	case redirected = 2
	case sessionExpired = 3
	case failed = 4
}
