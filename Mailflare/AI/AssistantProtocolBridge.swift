import Foundation

func decodeAIStreamFrame(_ line: String) -> AIStreamFrame? {
	let source = Data(line.utf8)
	guard let result = bloodData(source, capacity: source.count + 128, transform: { input, output in
		mf_ai_stream_frame(input.baseAddress, .init(input.count), output.baseAddress, .init(output.count))
	}), !result.isEmpty else { return nil }
	return try? JSONDecoder().decode(AIStreamFrame.self, from: result)
}

func assembleAIStreamToolCalls(_ fragments: [AIStreamToolDelta]) throws -> [AIToolCall] {
	let source = try JSONEncoder().encode(fragments)
	guard let data = bloodData(source, capacity: source.count, transform: { input, output in
		mf_ai_stream_tool_calls(input.baseAddress, .init(input.count), output.baseAddress, .init(output.count))
	}), !data.isEmpty else { throw AIError(message: "The provider's tool calls could not be assembled.") }
	return try JSONDecoder().decode([AIStreamToolDelta].self, from: data).map { call in
		let id = call.id.isEmpty ? "call_" + UUID().uuidString.prefix(8).lowercased() : call.id
		return AIToolCall(id: id, name: call.name, arguments: call.arguments)
	}
}

func encodeMCPRequest(_ method: MCPRequestMethod, id: Int?, payload: Data) throws -> Data {
	guard let data = bloodData(payload, capacity: payload.count + 192, transform: { input, output in
		mf_mcp_request(method.rawValue, Int64(id ?? 0), input.baseAddress, .init(input.count), output.baseAddress, .init(output.count))
	}), !data.isEmpty else { throw AIError(message: "The MCP request could not be encoded.") }
	return data
}

func mcpResponseAction(status: Int, hasSession: Bool, ready: Bool) -> MCPResponseAction {
	MCPResponseAction(rawValue: mf_mcp_response_action(Int64(status), hasSession, ready)) ?? .failed
}

func decodeMCPReply(_ source: Data, id: Int, eventStream: Bool) throws -> [String: Any]? {
	guard let data = bloodData(source, capacity: 8192, transform: { input, output in
		mf_mcp_rpc_reply(input.baseAddress, .init(input.count), Int64(id), eventStream, output.baseAddress, .init(output.count))
	}) else { throw AIError(message: "The MCP server's answer could not be decoded.") }
	guard !data.isEmpty else { return nil }
	return try JSONSerialization.jsonObject(with: data) as? [String: Any]
}

func decodeMCPToolPage(_ result: [String: Any]) throws -> MCPToolPage {
	let source = try JSONSerialization.data(withJSONObject: result)
	guard let data = bloodData(source, capacity: source.count + 256, transform: { input, output in
		mf_mcp_tool_page(input.baseAddress, .init(input.count), output.baseAddress, .init(output.count))
	}) else { throw AIError(message: "The MCP tool list could not be decoded.") }
	let decoder = JSONDecoder()
	decoder.keyDecodingStrategy = .convertFromSnakeCase
	return try decoder.decode(MCPToolPage.self, from: data)
}

func decodeMCPToolResult(_ result: [String: Any]) throws -> MCPToolResult {
	let source = try JSONSerialization.data(withJSONObject: result)
	guard let data = bloodData(source, capacity: min(source.count + 128, 128_000), transform: { input, output in
		mf_mcp_tool_result(input.baseAddress, .init(input.count), output.baseAddress, .init(output.count))
	}) else { throw AIError(message: "The MCP tool result could not be decoded.") }
	let decoder = JSONDecoder()
	decoder.keyDecodingStrategy = .convertFromSnakeCase
	return try decoder.decode(MCPToolResult.self, from: data)
}
