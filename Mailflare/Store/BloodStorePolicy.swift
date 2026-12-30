import Foundation
import MailflareCore

func bloodSidebarStates(
	_ item: SidebarItem, messages: [MessageSummary], appending additional: [MessageSummary] = [], compositeMailbox: Bool = false,
	folder: (MessageSummary) -> (role: String?, scoped: Bool),
	vip: (MessageSummary) -> Bool = { _ in false }, reminded: (MessageSummary) -> Bool = { _ in false },
	customTab: (String) -> CustomTab?
) -> [UInt8] {
	let count = messages.count + additional.count
	guard let judge = BloodSidebarJudge(item, messages: messages, appending: additional,
										compositeMailbox: compositeMailbox, customTab: customTab) else {
		return Array(repeating: 0, count: count)
	}
	var states: [UInt8] = []
	states.reserveCapacity(count)
	for message in messages {
		states.append(judge.verdict(message, states.count, folder(message), vip: vip, reminded: reminded))
	}
	for message in additional {
		states.append(judge.verdict(message, states.count, folder(message), vip: vip, reminded: reminded))
	}
	return states
}

/// The listed rows themselves, judged and collected in one pass in their own order.
func bloodSidebarRows(
	_ item: SidebarItem, messages: [MessageSummary], unreadOnly: Bool = false, compositeMailbox: Bool = false,
	folder: (MessageSummary) -> (role: String?, scoped: Bool),
	vip: (MessageSummary) -> Bool = { _ in false }, reminded: (MessageSummary) -> Bool = { _ in false },
	customTab: (String) -> CustomTab?
) -> [MessageSummary] {
	guard let judge = BloodSidebarJudge(item, messages: messages, compositeMailbox: compositeMailbox,
										customTab: customTab) else { return [] }
	var rows: [MessageSummary] = []
	var index = 0
	for message in messages {
		let verdict = judge.verdict(message, index, folder(message), vip: vip, reminded: reminded)
		if verdict != 0 && !(unreadOnly && verdict == 2) { rows.append(message) }
		index += 1
	}
	return rows
}

// Answers 0 for a hidden row, 1 for an unread one and 2 for a read one.
private struct BloodSidebarJudge {
	let mailboxID: String?
	let tabStates: [UInt8]?
	let requiredRole: String?
	let compositeMailbox: Bool
	let useVIP: Bool
	let useReminder: Bool
	let verdicts: [UInt8]
	/// True when no row outside the wanted folder is ever listed.
	let roleOnly: Bool

	init?(
		_ item: SidebarItem, messages: [MessageSummary], appending additional: [MessageSummary] = [], compositeMailbox: Bool,
		customTab: (String) -> CustomTab?
	) {
		let tab: CustomTab?
		switch item {
		case .mailbox(let id):
			mailboxID = compositeMailbox ? ViewMessageID.split(id).message : id
			tab = nil
		case .smartToday: mailboxID = nil; tab = .today
		case .customTab(let id): mailboxID = nil; tab = customTab(id)
		default: mailboxID = nil; tab = nil
		}
		tabStates = tab.map { BloodTabPlan($0, now: Date()).evaluate(additional.isEmpty ? messages : messages + additional).states }
		let kind = item.bloodKind
		requiredRole = kind == 11 ? "inbox" : item.bloodFolderRole
		let roleCode = UInt16(kind == 11 ? 1 : kind) << 7
		self.compositeMailbox = compositeMailbox
		useVIP = kind == 9
		useReminder = kind == 10
		// A row's state has only 256 possible codes, so Blood judges each code once
		// and rows look up their answer without crossing the bridge.
		let codes = (0..<256).map { code -> UInt16 in
			(code & 128 != 0 ? roleCode : 0) | UInt16(code & 127)
		}
		var verdicts = [UInt8](repeating: 0, count: codes.count)
		let success = codes.withUnsafeBufferPointer { codes in
			verdicts.withUnsafeMutableBufferPointer { verdicts in
				mf_sidebar_rows(kind, codes.baseAddress, codes.count, verdicts.baseAddress, verdicts.count)
			}
		}
		guard success, blood_last_trap_code() == 0 else { return nil }
		self.verdicts = verdicts
		roleOnly = requiredRole != nil && verdicts[0..<128].allSatisfy { $0 == 0 }
	}

	@inline(__always) func verdict(
		_ message: MessageSummary, _ index: Int, _ context: (role: String?, scoped: Bool),
		vip: (MessageSummary) -> Bool, reminded: (MessageSummary) -> Bool
	) -> UInt8 {
		var code = 0
		if let requiredRole, context.role == requiredRole { code = 128 }
		else if roleOnly { return 0 }
		if context.scoped || (mailboxID != nil && !compositeMailbox) { code |= 1 }
		if let mailboxID, mailboxID == message.mailboxId { code |= 2 }
		if message.flagged { code |= 4 }
		if useVIP && vip(message) { code |= 8 }
		if useReminder && reminded(message) { code |= 16 }
		if let tabStates, tabStates[index] != 0 { code |= 32 }
		if message.seen { code |= 64 }
		return verdicts[code]
	}
}

func bloodToggleBatch(_ states: [Bool]) -> Bool {
	states.map { $0 ? UInt8(1) : 0 }.withUnsafeBufferPointer {
		mf_toggle_batch($0.baseAddress, $0.count)
	}
}

func bloodPruneCache(_ cache: inout [BloodMailCacheKey: BloodMailCacheEntry], retaining inserted: BloodMailCacheKey) {
	let rows = Array(cache)
	guard let newest = rows.firstIndex(where: { $0.key == inserted }) else { return }
	let uses = rows.map { $0.value.lastUse }
	let costs = rows.map { UInt64(max($0.value.list.count, 1)) }
	var evicted = [UInt8](repeating: 0, count: rows.count)
	let success = uses.withUnsafeBufferPointer { uses in
		costs.withUnsafeBufferPointer { costs in
			evicted.withUnsafeMutableBufferPointer { evicted in
				mf_prune_mail_cache(uses.baseAddress, uses.count, costs.baseAddress, costs.count, UInt64(newest),
									evicted.baseAddress, evicted.count)
			}
		}
	}
	guard success, blood_last_trap_code() == 0 else { return }
	for (index, eviction) in evicted.enumerated() where eviction != 0 {
		cache.removeValue(forKey: rows[index].key)
	}
}

func bloodAccountIndex(_ flags: [UInt8]) -> Int? {
	let index = flags.withUnsafeBufferPointer { mf_choose_account($0.baseAddress, $0.count) }
	return index >= 0 && index < Int64(flags.count) && blood_last_trap_code() == 0 ? Int(index) : nil
}

func bloodPollPlan(
	_ candidates: [BloodPollCandidate], pushed: Int64, standard: Int, fallback: Int, activationGap: Double,
	activated: Bool
) -> (tick: Int, due: [UInt8]) {
	let flags: [UInt8] = candidates.map { ($0.pushed ? 1 : 0) | ($0.interval != nil ? 2 : 0) | ($0.current ? 4 : 0) }
	let overrides = candidates.map { Int64($0.interval ?? 0) }
	var due = [UInt8](repeating: 0, count: candidates.count)
	let tick = flags.withUnsafeBufferPointer { flags in
		overrides.withUnsafeBufferPointer { overrides in
			candidates.map(\.elapsed).withUnsafeBufferPointer { elapsed in
				due.withUnsafeMutableBufferPointer { due in
					mf_plan_polls(flags.baseAddress, flags.count, overrides.baseAddress, overrides.count,
								  elapsed.baseAddress, elapsed.count, pushed, Int64(standard), Int64(fallback), activationGap,
								  activated, due.baseAddress, due.count)
				}
			}
		}
	}
	guard blood_last_trap_code() == 0 else { return (fallback, Array(repeating: 0, count: candidates.count)) }
	return (Int(tick), due)
}

func fetchLocalSearch(
	core: MailCore, key: BloodLocalSearchKey, limit: UInt32
) throws -> [String: [MessageSummary]] {
	var result: [String: [MessageSummary]] = [:]
	for account in key.accounts {
		try Task.checkCancellation()
		result[account] = try core.search(accountId: account, query: key.query, limit: limit)
	}
	return result
}

func bloodDraftHTML(body: String, quoted: String) -> String? {
	var body = body
	var quoted = quoted
	return body.withUTF8 { body in
		quoted.withUTF8 { quoted in
			bloodBytes(capacity: body.count + quoted.count + 20) { output in
				mf_build_draft_html(body.baseAddress, body.count, quoted.baseAddress, quoted.count,
									output.baseAddress, output.count)
			}.map { String(decoding: $0, as: UTF8.self) }
		}
	}
}
