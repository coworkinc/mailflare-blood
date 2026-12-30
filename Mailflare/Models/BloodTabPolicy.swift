import Foundation
import MailflareCore

extension BloodTabPlan {
	init(_ tab: CustomTab, now: Date) {
		let active = tab.activeRules
		let groups = tab.groups.map { (matchAll: $0.matchAll, rules: $0.activeRules) }.filter { !$0.rules.isEmpty }
		self.groups = [tab.matchAll ? 1 : 0] + groups.map { $0.matchAll ? 1 : 0 }
		let needsDates = active.contains { $0.kind == .received } || groups.contains { $0.rules.contains { $0.kind == .received } }
		let calendar = Calendar.current
		let today = needsDates ? calendar.startOfDay(for: now) : now
		let tomorrow = needsDates ? calendar.date(byAdding: .day, value: 1, to: today) : nil
		let rules = active.map { BloodTabRule($0, group: 0, calendar: calendar, today: today, tomorrow: tomorrow) } +
			groups.enumerated().flatMap { offset, group in
				group.rules.map { BloodTabRule($0, group: offset + 1, calendar: calendar, today: today, tomorrow: tomorrow) }
			}
		var textRules: [BloodTabRule] = []
		words = rules.flatMap { rule -> [Int64] in
			guard rule.words[0] == 5 else { return rule.words }
			var words = rule.words
			words[2] = Int64(textRules.count)
			textRules.append(rule)
			return words
		}
		self.textRules = textRules
		self.needsDates = needsDates
		needsOtherFlags = rules.contains { $0.words[0] == 2 || $0.words[0] == 3 }
	}

	func evaluate(_ messages: [MessageSummary]) -> (states: [UInt8], total: Int, unread: Int) {
		guard !words.isEmpty, !messages.isEmpty else { return (Array(repeating: 0, count: messages.count), 0, 0) }
		let flags: [UInt8] = needsOtherFlags ? messages.map {
			($0.seen ? 1 : 0) | ($0.hasAttachment ? 2 : 0) | ($0.flagged ? 4 : 0)
		} : messages.map { $0.seen ? 1 : 0 }
		let dates = needsDates ? messages.map(\.receivedAt) : []
		let textHits = self.textHits(in: messages)
		var states = [UInt8](repeating: 0, count: messages.count)
		var counts = [UInt64](repeating: 0, count: 2)
		let success = dates.withUnsafeBufferPointer { dates in
			flags.withUnsafeBufferPointer { flags in
				words.withUnsafeBufferPointer { words in
					groups.withUnsafeBufferPointer { groups in
						textHits.withUnsafeBufferPointer { hits in
							states.withUnsafeMutableBufferPointer { output in
								counts.withUnsafeMutableBufferPointer { counts in
									mf_evaluate_tab(dates.baseAddress, dates.count, flags.baseAddress, flags.count,
													words.baseAddress, words.count, groups.baseAddress, groups.count,
													hits.baseAddress, hits.count, output.baseAddress, output.count,
													counts.baseAddress, counts.count)
								}
							}
						}
					}
				}
			}
		}
		guard success, blood_last_trap_code() == 0 else { return (Array(repeating: 0, count: messages.count), 0, 0) }
		return (states, Int(counts[0]), Int(counts[1]))
	}

	// One contiguous column per text rule lets repeated field values share a
	// Foundation search. Bound the cache so a mailbox full of unique text stays cheap.
	private func textHits(in messages: [MessageSummary]) -> [UInt8] {
		var hits = [UInt8](repeating: 0, count: messages.count * textRules.count)
		for (column, rule) in textRules.enumerated() {
			let offset = column * messages.count
			var cache: [String: Bool] = [:]
			for row in messages.indices {
				if rule.matchesText(messages[row], cache: &cache) { hits[offset + row] = 1 }
			}
		}
		return hits
	}
}

extension BloodTabRule {
	init(_ rule: CustomTab.Rule, group: Int, calendar: Calendar, today: Date, tomorrow: Date?) {
		kind = rule.kind
		terms = rule.kind.bloodKind == 5 ? rule.terms : []
		folded = terms.map(BloodTextFold.term)
		var start = Int64.min
		var end = Int64.max
		var predicate = Int64(rule.kind.bloodKind)
		if rule.kind == .received {
			let first = rule.days <= 1 ? today : calendar.date(byAdding: .day, value: -(rule.days - 1), to: today)
			if let first, let lower = Int64(exactly: first.timeIntervalSince1970.rounded(.up)) {
				start = lower
				if rule.days <= 1 {
					if let tomorrow, let upper = Int64(exactly: tomorrow.timeIntervalSince1970.rounded(.up)), upper > Int64.min {
						end = upper - 1
					} else {
						predicate = 0
					}
				}
			} else {
				predicate = 0
			}
		}
		words = [predicate, Int64(group), start, end]
	}

	func matchesText(_ message: MessageSummary, cache: inout [String: Bool]) -> Bool {
		func match(_ field: String) -> Bool {
			// Folded matching is cheaper than hashing the field, so it skips the cache.
			let quick = BloodTextFold.match(field, folded)
			if let quick { return quick }
			if let hit = cache[field] { return hit }
			let hit = terms.contains {
				field.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
			}
			if cache.count < 512 { cache[field] = hit }
			return hit
		}

		switch kind {
		case .from: return match(message.fromName) || match(message.fromEmail)
		case .subject: return match(message.subject)
		case .text: return match(message.subject) || match(message.fromName) || match(message.fromEmail) || match(message.preview)
		default: return false
		}
	}
}

/// Byte matching for text that provably behaves like Foundation's case and diacritic
/// insensitive search. Anything else answers nil and stays with Foundation.
enum BloodTextFold {
	/// Base letter for each accented letter in U+00C0...U+024F, 0 when unsure.
	private static let letters: [UInt8] = (0xC0...0x24F).map { (value: Int) -> UInt8 in
		guard let scalar = UnicodeScalar(value), value != 0x130 else { return 0 }
		let parts = Array(String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars)
		guard parts.count > 1, parts[0].isASCII, parts[0].properties.isAlphabetic,
			  parts.dropFirst().allSatisfy({ (0x300...0x328).contains($0.value) }) else { return 0 }
		return lower(UInt8(parts[0].value))
	}

	@inline(__always) private static func lower(_ byte: UInt8) -> UInt8 {
		byte &- 65 < 26 ? byte | 32 : byte
	}

	/// Writes the folded bytes and returns their count, or nil when unsure.
	/// `output` must hold at least `input.count` bytes.
	private static func fold(
		_ input: UnsafeBufferPointer<UInt8>, into output: UnsafeMutableBufferPointer<UInt8>, controls: Bool
	) -> Int? {
		var index = 0
		var count = 0
		var afterLetter = false
		while index < input.count {
			let byte = input[index]
			if byte &- 0x20 < 0x5F || (controls && (byte == 9 || byte == 10)) {
				output[count] = lower(byte)
				afterLetter = (byte | 32) &- 97 < 26
				index += 1
			} else if byte >= 0xC3 && byte <= 0xC9 && index + 1 < input.count {
				let value = Int(byte & 0x1F) << 6 | Int(input[index + 1] & 0x3F)
				let letter = value - 0xC0 < letters.count ? letters[value - 0xC0] : 0
				if letter == 0 { return nil }
				output[count] = letter
				afterLetter = true
				index += 2
			} else if byte == 0xCC && afterLetter && index + 1 < input.count && input[index + 1] <= 0xA8 {
				index += 2
				continue
			} else if controls && byte == 0xE2 && index + 2 < input.count && input[index + 1] == 0x80
						&& [0x93, 0x94, 0x98, 0x99, 0x9C, 0x9D].contains(input[index + 2]) {
				// Dashes and curly quotes never match a foldable term.
				output[count] = 1
				afterLetter = false
				index += 3
			} else {
				return nil
			}
			count += 1
		}
		return count
	}

	static func term(_ term: String) -> [UInt8]? {
		var source = term
		return source.withUTF8 { input in
			guard !input.isEmpty else { return nil }
			var output = [UInt8](repeating: 0, count: input.count)
			guard let count = output.withUnsafeMutableBufferPointer({ fold(input, into: $0, controls: false) }),
				  count > 0 else { return nil }
			output.removeSubrange(count...)
			return output
		}
	}

	static func match(_ field: String, _ terms: [[UInt8]?]) -> Bool? {
		field.utf8.withContiguousStorageIfAvailable { input -> Bool? in
			withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(input.count, 1)) { buffer -> Bool? in
				guard let count = fold(input, into: buffer, controls: true) else { return nil }
				var unsure = false
				for term in terms {
					guard let term else { unsure = true; continue }
					if contains(UnsafeBufferPointer(rebasing: buffer[0..<count]), term) { return true }
				}
				return unsure ? nil : false
			}
		} ?? nil
	}

	private static func contains(_ text: UnsafeBufferPointer<UInt8>, _ term: [UInt8]) -> Bool {
		let length = term.count
		guard length <= text.count else { return false }
		return term.withUnsafeBufferPointer { term in
			let first = term[0]
			for start in 0...(text.count - length) where text[start] == first {
				var offset = 1
				while offset < length && text[start + offset] == term[offset] { offset += 1 }
				if offset == length { return true }
			}
			return false
		}
	}
}
