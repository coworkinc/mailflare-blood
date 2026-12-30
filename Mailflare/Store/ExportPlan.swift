import Foundation
import MailflareCore

func exportFolders(_ boxes: [Mailbox], target: String?) throws -> [Mailbox] {
	let scope = ExportScope(target: target ?? "", boxes: boxes.map {
		.init(id: $0.id, parent: $0.parentId ?? "", role: $0.role ?? "", account: $0.isAccount)
	})
	let request = try JSONEncoder().encode(scope)
	guard let data = bloodData(request, capacity: boxes.count * 6 + 2, transform: { input, output in
		mf_export_folders(input.baseAddress, input.count, output.baseAddress, output.count)
	}) else { throw CocoaError(.fileReadCorruptFile) }
	let selected = try JSONDecoder().decode([Int].self, from: data)
	guard selected.allSatisfy({ boxes.indices.contains($0) }) else { throw CocoaError(.fileReadCorruptFile) }
	return selected.map { boxes[$0] }
}

func exportItems(_ items: [ExportItem], from: Date?, to: Date?) throws -> [ExportItem] {
	guard !items.isEmpty else { return [] }
	var bytes: [UInt8] = []
	var offsets: [UInt64] = [0]
	var timestamps: [Int64] = []
	offsets.reserveCapacity(items.count + 1)
	timestamps.reserveCapacity(items.count)
	for item in items {
		bytes.append(contentsOf: item.id.utf8)
		offsets.append(UInt64(bytes.count))
		timestamps.append(item.receivedAt)
	}
	let earliest = from?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude
	let latest = to?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude
	var indices = [UInt64](repeating: 0, count: items.count)
	let count = indices.withUnsafeMutableBufferPointer { result in
		mf_export_order(bytes, bytes.count, offsets, offsets.count, timestamps, timestamps.count,
						earliest, latest, result.baseAddress, result.count)
	}
	guard blood_last_trap_code() == 0, count >= 0, count <= items.count else { throw CocoaError(.fileReadCorruptFile) }
	return try indices.prefix(Int(count)).map { index in
		guard index < UInt64(items.count) else { throw CocoaError(.fileReadCorruptFile) }
		return items[Int(index)]
	}
}
