import Foundation
import MailflareCore

extension SidebarItem {
	var bloodKind: UInt8 {
		switch self {
		case .allInboxes: 1
		case .allDrafts: 2
		case .allSent: 3
		case .allJunk: 4
		case .allTrash: 5
		case .allArchive: 6
		case .flagged: 7
		case .mailbox: 8
		case .vips: 9
		case .remindMe: 10
		case .smartToday, .customTab: 11
		}
	}

	var bloodFolderRole: String? {
		BloodMailboxRole(rawValue: mf_folder_role(bloodKind))?.name
	}

	func bloodSource(unified: Bool, scoped: Bool) -> BloodListingSource {
		BloodListingSource(rawValue: mf_listing_source(bloodKind, unified, scoped)) ?? .derived
	}
}

extension BloodMailboxRole {
	var name: String {
		switch self {
		case .inbox: "inbox"
		case .drafts: "drafts"
		case .sent: "sent"
		case .junk: "junk"
		case .trash: "trash"
		case .archive: "archive"
		}
	}

	static func code(for name: String?) -> UInt8 {
		allCases.first { $0.name == name }?.rawValue ?? 0
	}
}

extension CustomTab.Rule.Kind {
	var bloodKind: UInt8 {
		switch self {
		case .unread: 1
		case .attachment: 2
		case .starred: 3
		case .received: 4
		case .from, .subject, .text: 5
		}
	}
}

extension Addresses {
	/// Marker offsets align with UTF-8 bytes. Delimiters must be whole grapheme clusters.
	private static func addressMarkers(_ field: String, byteCount: Int) -> [UInt8] {
		var markers: [UInt8] = []
		markers.reserveCapacity(byteCount)
		let whitespace = CharacterSet.whitespaces
		for character in field {
			switch character {
			case ",": markers.append(44)
			case ";": markers.append(59)
			case "\n": markers.append(10)
			case "<": markers.append(60)
			case ">": markers.append(62)
			case "\"": markers.append(34)
			case "@": markers.append(64)
			default:
				for scalar in character.unicodeScalars {
					let value = scalar.value
					let width = value <= 0x7f ? 1 : (value <= 0x7ff ? 2 : (value <= 0xffff ? 3 : 4))
					let marker: UInt8 = whitespace.contains(scalar) ? 32 : 0
					for _ in 0..<width { markers.append(marker) }
				}
			}
		}
		return markers
	}

	/// Markers for text whose only non-ASCII characters are letters in U+00C0...U+027F.
	/// Those never join a neighbour into one character, so bytes can be read alone.
	/// Answers false for anything else, including CR, which pairs with LF.
	private static func fillLetterMarkers(
		_ bytes: UnsafeBufferPointer<UInt8>, into markers: UnsafeMutableBufferPointer<UInt8>
	) -> Bool {
		var index = 0
		while index < bytes.count {
			let byte = bytes[index]
			switch byte {
			case 13: return false
			case 44, 59, 10, 60, 62, 34, 64: markers[index] = byte
			case 9, 32: markers[index] = 32
			case 0..<128: markers[index] = 0
			case 0xC3...0xC9:
				markers[index] = 0
				index += 1
				markers[index] = 0
			default: return false
			}
			index += 1
		}
		return true
	}

	static func parseWithBlood(_ field: String) -> [EmailAddress] {
		var source = field
		return source.withUTF8 { bytes in
			guard !bytes.isEmpty else { return [] }
			var ascii = true
			var capacity = 1
			for byte in bytes {
				if byte >= 128 { ascii = false }
				if byte == 44 || byte == 59 || byte == 10 { capacity += 1 }
			}
			if ascii { return parseAddressRanges(bytes, display: bytes, ascii: true, capacity: capacity) }
			let quick: [EmailAddress]? = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: bytes.count) { markers in
				guard fillLetterMarkers(bytes, into: markers) else { return nil }
				return parseAddressRanges(UnsafeBufferPointer(markers), display: bytes, ascii: false, capacity: capacity)
			}
			if let quick { return quick }
			return addressMarkers(field, byteCount: bytes.count).withUnsafeBufferPointer {
				parseAddressRanges($0, display: bytes, ascii: false, capacity: capacity)
			}
		}
	}

	private static func parseAddressRanges(
		_ markers: UnsafeBufferPointer<UInt8>, display: UnsafeBufferPointer<UInt8>, ascii: Bool, capacity: Int
	) -> [EmailAddress] {
		withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 4 * capacity) { ranges in
			let count = mf_parse_recipients(markers.baseAddress, markers.count, ascii, ranges.baseAddress, ranges.count)
			guard blood_last_trap_code() == 0, count <= UInt64(capacity) else { return [] }
			return (0..<Int(count)).map { row in
				let start = row * 4
				let nameStart = Int(ranges[start])
				let nameEnd = Int(ranges[start + 1])
				let name = nameStart == nameEnd ? nil : String(decoding: display[nameStart..<nameEnd], as: UTF8.self)
				let email = String(decoding: display[Int(ranges[start + 2])..<Int(ranges[start + 3])], as: UTF8.self)
				return EmailAddress(name: name, email: email)
			}
		}
	}
}
