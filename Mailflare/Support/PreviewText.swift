import Foundation

/// Keep the native row cache. Both previews and AI tool results use the same text extractor.
enum PreviewText {
	private static let cache = NSCache<NSString, NSString>()

	static func plain(_ text: String) -> String {
		guard text.contains("<") || text.contains("&") else { return text }
		let key = text as NSString
		if let hit = cache.object(forKey: key) { return hit as String }
		let result = extract(text, paragraphs: false)
		cache.setObject(result as NSString, forKey: key)
		return result
	}

	static func extract(_ text: String, paragraphs: Bool) -> String {
		bloodText(text) { input, output in
			mf_plain_text(input.baseAddress, .init(input.count), paragraphs ? 1 : 0, output.baseAddress, .init(output.count))
		} ?? ""
	}
}
