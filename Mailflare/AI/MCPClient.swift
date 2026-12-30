import Foundation

/// One tool an MCP server offers.
struct MCPTool {
	var name: String
	var description: String
	var inputSchema: [String: Any]
	/// The server's own claim (`annotations.readOnlyHint`) that the tool changes nothing.
	var readOnly: Bool
}

struct MCPToolResult: Decodable {
	var text: String
	var isError: Bool
}

/// Refuses redirects: a secret sent in a header must only ever go to the address the user saved.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
		completionHandler(nil)
	}
}

/// A client for an MCP server over streamable HTTP (JSON-RPC 2.0 by POST; the server answers with
/// JSON or a short event stream). Connections use no cookies and no cache, never follow redirects,
/// and never log what they send.
actor MCPConnection {
	private static let maxBytes = 4_000_000

	private let url: URL
	private let headers: [String: String]
	private let session: URLSession
	private var sessionID: String?
	private var protocolVersion = "2025-03-26"
	private var ready = false
	private var counter = 0

	private struct SessionExpired: Error {}

	init(url: URL, headers: [String: String]) {
		self.url = url
		self.headers = headers
		session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
	}

	// MARK: Requests

	func listTools() async throws -> [MCPTool] {
		var tools: [MCPTool] = []
		var cursor: String?
		for _ in 0..<5 {
			var params: [String: Any] = [:]
			if let cursor { params["cursor"] = cursor }
			let result = try await request(.listTools, params)
			let page = try decodeMCPToolPage(result)
			for entry in page.tools {
				let schema = try JSONSerialization.jsonObject(with: Data(entry.schema.utf8)) as? [String: Any] ?? [:]
				tools.append(MCPTool(name: entry.name, description: entry.description, inputSchema: schema, readOnly: entry.readOnly))
			}
			cursor = page.nextCursor
			if cursor == nil { break }
		}
		return tools
	}

	func callTool(_ name: String, arguments: [String: Any]) async throws -> MCPToolResult {
		let result = try await request(.callTool, ["name": name, "arguments": arguments])
		return try decodeMCPToolResult(result)
	}

	/// One JSON-RPC call: starts the session first when needed, and once more if the server forgot it.
	private func request(_ method: MCPRequestMethod, _ params: [String: Any]) async throws -> [String: Any] {
		let payload = try JSONSerialization.data(withJSONObject: params)
		for attempt in 0..<2 {
			do {
				try await start()
				let id = nextID()
				let reply = try await post(method, id: id, payload: payload)
				if let error = reply?["error"] as? [String: Any] {
					throw AIError(message: (error["message"] as? String) ?? "The MCP server returned an error.")
				}
				return (reply?["result"] as? [String: Any]) ?? [:]
			} catch is SessionExpired {
				ready = false; sessionID = nil
				if attempt == 1 { throw AIError(message: "The MCP server keeps ending the session.") }
			}
		}
		throw AIError(message: "The MCP server did not answer.")
	}

	private func nextID() -> Int { counter += 1; return counter }

	private func start() async throws {
		guard !ready else { return }
		let id = nextID()
		let reply = try await post(.initialize, id: id, payload: Data(protocolVersion.utf8))
		if let error = reply?["error"] as? [String: Any] {
			throw AIError(message: (error["message"] as? String) ?? "The MCP server refused to start a session.")
		}
		if let version = (reply?["result"] as? [String: Any])?["protocolVersion"] as? String { protocolVersion = version }
		ready = true
		_ = try await post(.initialized, id: nil)
	}

	/// Posts one message. With an `id`, returns the matching JSON-RPC reply; without, just checks the
	/// server accepted it.
	private func post(_ method: MCPRequestMethod, id: Int?, payload: Data = Data()) async throws -> [String: Any]? {
		var request = URLRequest(url: url, timeoutInterval: 60)
		request.httpMethod = "POST"
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
		for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
		if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
		if ready { request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
		request.httpBody = try encodeMCPRequest(method, id: id, payload: payload)

		let (data, response) = try await session.data(for: request)
		guard let http = response as? HTTPURLResponse else { throw AIError(message: "The MCP server did not answer.") }
		if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty { sessionID = sid }
		switch mcpResponseAction(status: http.statusCode, hasSession: sessionID != nil, ready: ready) {
		case .accepted: break
		case .unauthorized: throw AIError(message: "The MCP server rejected the credentials (status \(http.statusCode)).")
		case .redirected: throw AIError(message: "The MCP server redirected the request. Use its final address; credentials are never sent to a redirect.")
		case .sessionExpired: throw SessionExpired()
		case .failed:
			let detail = String(decoding: data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
			throw AIError(message: "The MCP server answered with status \(http.statusCode)." + (detail.isEmpty ? "" : " \(detail)"))
		}
		guard let id else { return nil }
		guard data.count <= Self.maxBytes else { throw AIError(message: "The MCP server's answer is too large.") }
		let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
		guard let reply = try decodeMCPReply(data, id: id, eventStream: type.contains("text/event-stream")) else {
			throw AIError(message: "The MCP server sent no answer to the request.")
		}
		return reply
	}
}
