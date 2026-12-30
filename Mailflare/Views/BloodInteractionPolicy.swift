import MailflareCore

extension BloodMessageAction {
	func isAvailable(
		in surface: BloodMessageSurface, role: String?, multiple: Bool = false, canSend: Bool = false,
		canReplyAll: Bool = false, ai: Bool = false, canAdapt: Bool = false
	) -> Bool {
		mf_message_action(rawValue, surface.rawValue, BloodMailboxRole.code(for: role),
						  multiple, canSend, canReplyAll, ai, canAdapt)
	}
}

@MainActor
extension MailStore {
	func performMessageAction(_ action: BloodMessageAction, on message: MessageSummary, ids: [String]? = nil) {
		switch action {
		case .reply: reply(to: message.id, all: false)
		case .replyAll: reply(to: message.id, all: true)
		case .forward: forward(message.id)
		case .archive:
			if let ids { archive(ids: ids) } else { archive(message.id) }
		case .trash:
			if let ids { trash(ids: ids) } else { trash(message.id) }
		case .junk:
			if let ids { junk(ids: ids) } else { junk(message.id) }
		case .summarize: summarizeSelected()
		case .colors: toggleAdaptColors()
		case .editDraft: editDraft(message.id)
		case .moveToFolder: break
		}
	}
}
