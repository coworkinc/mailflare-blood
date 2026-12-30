import Foundation
import MailflareCore

enum BloodInboxDestination: UInt8 {
	case top = 1, group, savedView, unified, account
}

enum BloodInboxRoute: UInt8 {
	case top = 1, group, savedView, unified, currentAccount, switchAccount
}

enum BloodRowOrder: UInt8 {
	case source, newest, oldest
}

enum BloodRowDuplicates {
	case keep
	case omitLocalMatches(Int)
	case firstOnly

	var kind: UInt8 {
		switch self {
		case .keep: 0
		case .omitLocalMatches: 1
		case .firstOnly: 2
		}
	}

	var localCount: UInt64 {
		guard case .omitLocalMatches(let count) = self else { return 0 }
		return UInt64(count)
	}
}

struct BloodMailCacheKey: Hashable {
	let account: String
	let folder: Folder
}

struct BloodMailCacheEntry {
	let limit: UInt32
	let list: [MessageSummary]
	let count: Int
	var lastUse: Int64
}

struct BloodPollCandidate {
	let pushed: Bool
	let current: Bool
	let interval: Int?
	let elapsed: Double
}

struct BloodLocalSearchKey: Equatable, Sendable {
	let query: String
	let accounts: [String]
	let generation: UInt64
}

struct BloodTabCountKey: Hashable {
	let accounts: Set<String>
	let view: String?
	let inbox: String?
	let currentAccount: String
	let tab: CustomTab
	let day: Date
}

