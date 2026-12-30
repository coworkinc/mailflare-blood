import CoreGraphics

struct WindowInputs: Equatable {
	let width, inset, sidebar, list, assistant: Double
	let wantsSidebar, chat, fills: Bool
}

struct PaneLayout {
	let showSidebar: Bool
	let sidebarW: CGFloat
	let showList: Bool
	let listW: CGFloat
	let chatDocked: Bool
	let sidebarDocked: Bool
	let expanded: Bool
	let expandedSidebarFits: Bool
	let dockWidth, mailWidth, chatWidth, drawerWidth: CGFloat
	var single: Bool { !showList }
}

final class WindowLayoutCache {
	var last: (WindowInputs, PaneLayout)?
}

struct HeaderActions {
	var shown: Set<BloodMessageAction> = []
	var hidden: [BloodMessageAction] = []
}
