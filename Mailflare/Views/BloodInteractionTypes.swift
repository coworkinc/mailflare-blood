enum BloodMessageAction: UInt8, CaseIterable {
	case reply = 1, replyAll, forward, archive, trash, junk, summarize, colors, editDraft, moveToFolder
}

enum BloodMessageSurface: UInt8 {
	case header = 1, list, reader
}
