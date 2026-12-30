import Foundation

func measure<T>(_ operation: () throws -> T) rethrows -> (Double, T) {
	let start = DispatchTime.now().uptimeNanoseconds
	let output = try operation()
	return (Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6, output)
}

func contentFixture(_ root: URL) throws -> [URL] {
	let folder = root.appendingPathComponent("fixture")
	try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
	var table = "id,name,tags,notes\n"
	for i in 0..<10000 {
		let tag = i % 4 == 0 ? "Demo" : "normal"
		table += "\(i),Zoë \(i),\"team, \(tag)\",\"Line one\nLine \"\"two\"\"\"\n"
	}
	try Data(table.utf8).write(to: folder.appendingPathComponent("table.csv"))
	let body = String(repeating: "From a test\r\n>From the archive\r\n" + String(repeating: "x", count: 220) + "\r\n", count: 60)
	return try (0..<64).map { i in
		let url = folder.appendingPathComponent("\(i).eml")
		let text = "Message-ID: <\(i % 56)@example.invalid>\r\nSubject: Archive\r\n\r\n" + body
		try Data(text.utf8).write(to: url)
		return url
	}
}

func measureContent(_ root: URL, files: [URL], batch: Int) async throws -> [String: Double] {
	let html = (0..<1000).map { index in
		"<head><style>b{color:red}</style></head><p>Order \(batch)-\(index) — café &amp; tea</p><b>Ready&nbsp;today &#33;</b><!--end-->"
	}
	let (miss, previews) = measure { html.map(PreviewText.plain) }
	let (hit, cached) = measure { html.map(PreviewText.plain) }
	let attachment = ChatAttachment(id: "fixture", name: "table.csv", kind: .table, summary: "")
	let (csv, page) = try measure { try ChatFiles.read(attachment, query: "demo", offset: 100, limit: 50) }
	let output = root.appendingPathComponent("export-\(batch).mbox")
	let date = Date(timeIntervalSince1970: 1700000000)
	let start = DispatchTime.now().uptimeNanoseconds
	let writer = try MboxWriter(url: output)
	var count = 0
	for file in files {
		if try await writer.append(file: file, sender: "sender@example.invalid", date: date) { count += 1 }
	}
	try await writer.close()
	let exportMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
	guard count == 56, previews == cached, page["matchedRows"] as? Int == 2500,
		  (page["rows"] as? [[String: String]])?.count == 50 else { throw CocoaError(.fileReadCorruptFile) }
	let payload = try JSONSerialization.data(withJSONObject: [previews, page], options: .sortedKeys)
	try payload.write(to: root.appendingPathComponent("output-\(batch).json"))
	return ["preview": miss, "preview-repeat": hit, "csv": csv, "mbox": exportMS]
}
