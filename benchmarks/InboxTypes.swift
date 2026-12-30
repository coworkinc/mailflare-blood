import Foundation
import MailflareCore

struct InboxFixture {
	let rows: [MessageSummary]
	let server: [MessageSummary]
	let now: Date
	let tab: CustomTab
	let addresses: [String]
	let actionOwners: [(account: String, message: String)]
}

enum InboxOutput {
	case rows([MessageSummary])
	case tab(total: Int, unread: Int, ids: [String])
	case addresses([[EmailAddress]])
	case actions([(account: String, messages: [String])])
}

struct InboxScenario {
	let name: String
	let units: Int
	let run: () -> InboxOutput
}

struct InboxSampleBatch: Codable {
	let variant: String
	let workload: String
	let fixtureRows: Int
	let itemsPerCall: Int
	let nanoseconds: [UInt64]
}

struct InboxSampleKey: Hashable {
	let rows: Int
	let workload: String
}

enum InboxBenchmarkError: Error {
	case usage
	case incompleteResults
}
