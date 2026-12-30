enum BloodMailboxRole: UInt8, CaseIterable {
	case inbox = 1, drafts, sent, junk, trash, archive
}

enum BloodListingSource: UInt8 {
	case role = 1, mailbox, starred, inboxScan, derived
}
