import CoreGraphics

extension WindowLayoutCache {
	func resolve(_ input: WindowInputs) -> PaneLayout {
		if let (prior, result) = last, input == prior { return result }
		var widths = [Double](repeating: 0, count: 6)
		let flags = widths.withUnsafeMutableBufferPointer {
			mf_window_layout(input.width, input.inset, input.sidebar, input.list, input.assistant,
							 input.wantsSidebar, input.chat, input.fills, $0.baseAddress, $0.count)
		}
		let layout = PaneLayout(
			showSidebar: flags & 1 != 0, sidebarW: CGFloat(widths[0]),
			showList: flags & 2 != 0, listW: CGFloat(widths[1]),
			chatDocked: flags & 4 != 0, sidebarDocked: flags & 8 != 0,
			expanded: flags & 16 != 0, expandedSidebarFits: flags & 32 != 0,
			dockWidth: CGFloat(widths[2]), mailWidth: CGFloat(widths[3]),
			chatWidth: CGFloat(widths[4]), drawerWidth: CGFloat(widths[5]))
		last = (input, layout)
		return layout
	}
}

func headerActions(role: String?, canSend: Bool, replyAll: Bool, ai: Bool, adapt: Bool,
				   space: CGFloat, size: CGFloat) -> HeaderActions {
	var states = [UInt8](repeating: 0, count: 9)
	states.withUnsafeMutableBufferPointer {
		mf_header_actions(BloodMailboxRole.code(for: role), canSend, replyAll, ai, adapt,
						  Double(space), Double(size), $0.baseAddress, $0.count)
	}
	var result = HeaderActions()
	for action in BloodMessageAction.allCases where Int(action.rawValue) < states.count {
		switch states[Int(action.rawValue)] {
		case 1: result.shown.insert(action)
		case 2: result.hidden.append(action)
		default: break
		}
	}
	return result
}
