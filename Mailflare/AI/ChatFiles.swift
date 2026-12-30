import AppKit
import Foundation
import PDFKit

/// A file the user attached to the chat. A copy is kept on this Mac, so the assistant can read it
/// with `read_file` in later turns and a saved chat still has it.
struct ChatAttachment: Codable, Identifiable, Equatable {
	enum Kind: String, Codable { case table, text, pdf, document, image }

	var id: String
	var name: String
	var kind: Kind
	/// What the model is told about it up front: the kind, its size, and for a table its columns.
	var summary: String
}

enum ChatFiles {
	struct Failure: LocalizedError {
		let message: String
		var errorDescription: String? { message }
	}

	private static var root: URL {
		let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
		return base.appendingPathComponent("Mailflare Blood/ChatFiles", isDirectory: true)
	}

	private static func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

	private static func stored(_ attachment: ChatAttachment) -> URL { folder(attachment.id).appendingPathComponent(attachment.name) }

	// MARK: Attaching

	/// Copies the file into the chat's storage and describes it.
	static func ingest(_ url: URL) throws -> ChatAttachment {
		let name = url.lastPathComponent
		let ext = url.pathExtension.lowercased()
		let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
		var suffix = ext
		let kind: ChatAttachment.Kind
		switch suffix.withUTF8({ mf_chat_file_kind($0.baseAddress, .init($0.count), UInt64(size)) }) {
		case 1: kind = .table
		case 2: kind = .pdf
		case 3: kind = .document
		case 4: kind = .image
		case 5: kind = .text
		case 6: throw Failure(message: "\(name): save the spreadsheet as CSV first, then attach that.")
		case 7: throw Failure(message: "\(name) is larger than 25 MB.")
		default: throw Failure(message: "\(name): this kind of file can't be read. Use CSV, text, PDF, Word or an image.")
		}

		let id = UUID().uuidString
		let target = folder(id)
		try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
		try FileManager.default.copyItem(at: url, to: target.appendingPathComponent(name))
		var attachment = ChatAttachment(id: id, name: name, kind: kind, summary: "")
		do { attachment.summary = try describe(attachment, bytes: size) } catch {
			remove(attachment)
			throw error
		}
		return attachment
	}

	static func remove(_ attachment: ChatAttachment) {
		try? FileManager.default.removeItem(at: folder(attachment.id))
	}

	private static func describe(_ attachment: ChatAttachment, bytes: Int) throws -> String {
		let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
		switch attachment.kind {
		case .table:
			let table = try loadTable(attachment)
			return "table, \(table.total) rows, columns: \(table.header.joined(separator: ", ")) (\(size))"
		case .text: return "text file (\(size))"
		case .pdf:
			let pages = PDFDocument(url: stored(attachment))?.pageCount ?? 0
			return "PDF, \(pages) page\(pages == 1 ? "" : "s") (\(size))"
		case .document: return "document (\(size))"
		case .image: return "image (\(size))"
		}
	}

	// MARK: Reading

	/// What `read_file` returns for one file: a page of rows for a table, a page of characters for
	/// anything else. `query` keeps only the table rows that contain it.
	static func read(_ attachment: ChatAttachment, query: String?, offset: Int, limit: Int?) throws -> [String: Any] {
		switch attachment.kind {
		case .table:
			let page = try loadTable(attachment, query: query ?? "", offset: max(0, offset), limit: max(1, limit ?? 50))
			let rows = page.rows.map { row in
				Dictionary(zip(page.header, row), uniquingKeysWith: { _, last in last })
			}
			return ["file": attachment.name, "columns": page.header, "totalRows": page.total, "matchedRows": page.matched,
					"offset": page.offset, "rows": rows, "hasMore": page.offset + rows.count < page.matched]
		case .image:
			return ["file": attachment.name, "note": "This is an image. If you can see it, it is in the user's message; you cannot read it with this tool."]
		case .text, .pdf, .document:
			let text = try plainText(attachment)
			let count = min(max(limit ?? 8_000, 500), 20_000)
			let start = min(max(offset, 0), text.count)
			let end = min(start + count, text.count)
			let slice = String(text[text.index(text.startIndex, offsetBy: start)..<text.index(text.startIndex, offsetBy: end)])
			return ["file": attachment.name, "totalCharacters": text.count, "offset": start, "text": slice, "hasMore": end < text.count]
		}
	}

	private static func plainText(_ attachment: ChatAttachment) throws -> String {
		let url = stored(attachment)
		switch attachment.kind {
		case .pdf:
			guard let text = PDFDocument(url: url)?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
				throw Failure(message: "No text in this PDF; it may be a scan.")
			}
			return text
		case .document:
			let attributed = try NSAttributedString(url: url, options: [:], documentAttributes: nil)
			return attributed.string
		default:
			guard let data = try? Data(contentsOf: url) else { throw Failure(message: "The file could not be read.") }
			return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
		}
	}

	// MARK: Tables

	private static func loadTable(_ attachment: ChatAttachment, query: String = "", offset: Int = 0, limit: Int = 0) throws -> TablePage {
		guard let data = try? Data(contentsOf: stored(attachment), options: .mappedIfSafe) else {
			throw Failure(message: "The file could not be read.")
		}
		var text = String(decoding: data, as: UTF8.self)
		if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
		var needle = query
		let result = text.withUTF8 { bytes in
			needle.withUTF8 { filter in
				bloodBytes(capacity: min(256 * 1024, bytes.count + 1024)) { output in
					mf_table_page(bytes.baseAddress, bytes.count, filter.baseAddress, filter.count, UInt64(offset), UInt64(limit),
								  output.baseAddress, output.count)
				}
			}
		}
		guard let result else { throw Failure(message: "The table could not be read.") }
		let page = try JSONDecoder().decode(TablePage.self, from: result)
		guard !page.header.isEmpty else { throw Failure(message: "The file is empty.") }
		return page
	}

	// MARK: Images

	/// An image as a data URL for a model that can see, scaled down so it stays small in the history.
	static func imageDataURL(_ attachment: ChatAttachment) -> String? {
		guard attachment.kind == .image, let image = NSImage(contentsOf: stored(attachment)),
			  let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
		let longest = CGFloat(max(cg.width, cg.height))
		let scale = min(1, 1_280 / longest)
		let width = Int(CGFloat(cg.width) * scale), height = Int(CGFloat(cg.height) * scale)
		guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
									  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
		context.setFillColor(NSColor.white.cgColor)
		context.fill(CGRect(x: 0, y: 0, width: width, height: height))
		context.interpolationQuality = .high
		context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
		guard let scaled = context.makeImage() else { return nil }
		let rep = NSBitmapImageRep(cgImage: scaled)
		guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else { return nil }
		return "data:image/jpeg;base64," + jpeg.base64EncodedString()
	}
}
