import MailflareCore

func inboxScenarios(_ fixture: InboxFixture) -> [InboxScenario] {
	let count = fixture.rows.count
	return [
		InboxScenario(name: "inbox-scope", units: count) {
			#if MAILFLARE_BLOOD_BENCH
			return .rows(bloodSidebarRows(.allInboxes, messages: fixture.rows, folder: inboxFolder, customTab: { _ in nil }))
			#else
			return .rows(fixture.rows.filter { row in
				let folder = inboxFolder(row)
				return folder.role == "inbox" && folder.scoped
			})
			#endif
		},
		InboxScenario(name: "unified-page", units: count) {
			#if MAILFLARE_BLOOD_BENCH
			return .rows(bloodMailboxRows(fixture.rows, order: .newest, limit: 50))
			#else
			return .rows(Array(fixture.rows.sorted { $0.receivedAt > $1.receivedAt }.prefix(50)))
			#endif
		},
		InboxScenario(name: "unified-unread", units: count) {
			#if MAILFLARE_BLOOD_BENCH
			return .rows(bloodMailboxRows(fixture.rows, unreadOnly: true, order: .newest))
			#else
			return .rows(fixture.rows.filter { !$0.seen }.sorted { $0.receivedAt > $1.receivedAt })
			#endif
		},
		InboxScenario(name: "search-merge", units: count + fixture.server.count) {
			#if MAILFLARE_BLOOD_BENCH
			let states = bloodSidebarStates(.allInboxes, messages: fixture.rows, appending: fixture.server,
											folder: inboxFolder, customTab: { _ in nil })
			return .rows(bloodMailboxRows(fixture.rows, appending: fixture.server, states: states,
										  order: .newest, duplicates: .omitLocalMatches(count)))
			#else
			func matches(_ row: MessageSummary) -> Bool {
				let folder = inboxFolder(row)
				return folder.role == "inbox" && folder.scoped
			}
			var results = fixture.rows.filter(matches)
			let local = Set(results.map(\.id))
			results += fixture.server.filter { !local.contains($0.id) && matches($0) }
			results.sort { $0.receivedAt > $1.receivedAt }
			return .rows(results)
			#endif
		},
		InboxScenario(name: "smart-tab-preview", units: count) {
			#if MAILFLARE_BLOOD_BENCH
			let result = BloodTabPlan(fixture.tab, now: fixture.now).evaluate(fixture.rows)
			let ids = zip(fixture.rows, result.states).compactMap { row, state in state != 0 ? row.id : nil }
			return .tab(total: result.total, unread: result.unread, ids: ids)
			#else
			let rows = fixture.rows.filter { fixture.tab.matches($0, now: fixture.now) }
			return .tab(total: rows.count, unread: rows.filter { !$0.seen }.count, ids: rows.map(\.id))
			#endif
		},
		InboxScenario(name: "today-tab", units: count) {
			#if MAILFLARE_BLOOD_BENCH
			let result = BloodTabPlan(.today, now: fixture.now).evaluate(fixture.rows)
			let ids = zip(fixture.rows, result.states).compactMap { row, state in state != 0 ? row.id : nil }
			return .tab(total: result.total, unread: result.unread, ids: ids)
			#else
			let rows = fixture.rows.filter { CustomTab.today.matches($0, now: fixture.now) }
			return .tab(total: rows.count, unread: rows.filter { !$0.seen }.count, ids: rows.map(\.id))
			#endif
		},
		InboxScenario(name: "bulk-group", units: fixture.actionOwners.count) {
			#if MAILFLARE_BLOOD_BENCH
			return .actions(bloodActionBatches(fixture.actionOwners))
			#else
			var grouped: [String: [String]] = [:]
			for owner in fixture.actionOwners { grouped[owner.account, default: []].append(owner.message) }
			return .actions(grouped.map { ($0.key, $0.value) })
			#endif
		},
		InboxScenario(name: "recipients", units: fixture.addresses.count) {
			.addresses(fixture.addresses.map(Addresses.parse))
		},
	]
}
