import Foundation
import MailflareCore

func makeInboxFixture(_ count: Int) -> InboxFixture {
	let epoch: Int64 = 1_798_624_800
	// Exercise the same rules on distinct fields so repeated-value caches cannot hide scan costs.
	let unique = ProcessInfo.processInfo.environment["BENCH_UNIQUE_FIELDS"] == "1"
	let names = ["Maya Chen", "João Dávila", "Claire Ng", "Léa Roberts", "Automated Reports"]
	let topics = ["Invoice amended", "Delivery receipt", "Résumé for review", "Project weekly notes", "Follow up"]
	func makeRow(_ ordinal: Int) -> MessageSummary {
		let from = (ordinal / 7) % names.count
		let topic = (ordinal / 3) % topics.count
		let suffix = unique ? " #\(ordinal)" : ""
		return MessageSummary(
			id: "message-\(ordinal)", threadId: "thread-\(ordinal/3)", mailboxId: "folder-\(ordinal % 12)",
			fromName: names[from] + suffix, fromEmail: "sender\(unique ? ordinal : from)@\(ordinal % 3 == 0 ? "studio.example" : "example.test")",
			toDisplay: "contact@example.test", subject: topics[topic] + suffix, preview: "Synthetic preview for \(topics[topic])\(suffix).",
			receivedAt: epoch - Int64((ordinal * 39_971 + 241) % 3_024_000),
			seen: ordinal % 4 != 0, flagged: ordinal % 5 == 0, hasAttachment: ordinal % 7 == 0)
	}
	let rows = (0..<count).map(makeRow)
	let overlap = (0..<max(1, count / 10)).map { rows[$0 * 5 % count] }
	let extra = (count..<(count + max(1, count / 10))).map(makeRow)
	let tab = CustomTab(id: "fixture-tab", name: "Invoices and people", matchAll: false,
						rules: [.init(kind: .subject, text: "résumé, Invoice"), .init(kind: .unread)],
						groups: [
							.init(matchAll: true, rules: [.init(kind: .from, text: "joao, studio.example"), .received(days: 7)]),
							.init(matchAll: true, rules: [.init(kind: .starred), .init(kind: .attachment)])
						])
	let forms = [
		"maya@example.test, \"João Dávila\" <joao@example.test>; Léa <lea@example.test>",
		" bad entry ; \" Claire \" < claire@example.test >\nreports@example.test ",
		"<name@example.test>, Invalid <missing-domain>, résumé@studio.example",
		"alice@example.test; bob@example.test; \"Zoë One\" <zoe@example.test>",
		"\t  Team <team@example.test> ; A <> ; no-at",
		"delimiter-only ; ; \"Ada\" <ada@example.test>",
	]
	let addressInputs = (0..<max(16, count / 10)).map { forms[$0 % forms.count] }
	let owners = rows.prefix(max(16, count / 5)).enumerated().map { index, row in
		(account: "account-\(index % 8)", message: row.id)
	}
	return InboxFixture(rows: rows, server: overlap + extra, now: Date(timeIntervalSince1970: TimeInterval(epoch)),
						tab: tab, addresses: addressInputs, actionOwners: owners)
}

func inboxFolder(_ message: MessageSummary) -> (role: String?, scoped: Bool) {
	switch message.mailboxId {
	case "folder-0", "folder-3", "folder-6": return ("inbox", true)
	case "folder-9": return ("inbox", false)
	case "folder-1", "folder-4": return ("drafts", true)
	case "folder-2", "folder-5": return ("sent", true)
	default: return (nil, false)
	}
}
