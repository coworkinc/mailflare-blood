import Foundation
import Observation
import AppKit
import SwiftUI
import MailflareCore

/// Hands core events back to the main actor.
private final class CoreEvents: CoreListener {
	nonisolated(unsafe) weak var store: MailStore?
	func onEvent(event: CoreEvent) {
		Task { @MainActor [weak store] in store?.handle(event) }
	}
}

@MainActor
@Observable
final class MailStore {
	enum Phase { case signedOut, connecting, ready }

	/// Starts as `.connecting` until `restore()` knows whether an account exists, so neither the
	/// main window nor the sign-in window flashes up first.
	var phase: Phase = .connecting
	var accountList: [Account] = []
	/// Set while the sign-in popup is up over the main window (adding another account).
	var showAddAccount = false
	/// The Settings page in view; nil shows the mailbox. Settings replace the list and reader.
	var settingsPage: SettingsPage?
	@ObservationIgnored private var markReadTask: Task<Void, Never>?
	let notifier = MailNotifier()
	/// Accounts with a background (quick) sync in flight: they refresh the list without the loader.
	@ObservationIgnored private var quietSyncs: Set<String> = []
	var banner: String?
	/// A short confirmation shown at the top right (sent, saved); it clears itself.
	var toast: Toast?
	@ObservationIgnored private var toastTask: Task<Void, Never>?
	var isSyncing = false
	/// Shown quietly in the sidebar when the server can't be reached; saved mail stays usable.
	var connectionNote: String?

	@ObservationIgnored private var core: MailCore?
	@ObservationIgnored private let events = CoreEvents()
	var account: Account?
	var mailboxes: [Mailbox] = []
	var identities: [Identity] = []
	var flaggedCount = 0
	var inboxUnread = 0
	/// The address mailbox the sidebar is scoped to; nil means all inboxes.
	var scopeID: String? = UserDefaults.standard.string(forKey: "scopeInbox")
	var brandName = "Mailflare"
	/// A licensed server's branding follows the app across accounts; otherwise the account's own.
	var displayBrandName: String { license.brandName ?? brandName }
	let license = LicenseManager()
	let exporter = MailExporter()
	/// The inbox whose export popup is open.
	var exportRequest: ExportTarget?
	let ai = AISettings()
	/// Remote MCP servers the assistant can use, with their secrets in the Keychain.
	let mcp = MCPStore()
	let chat = AIChatModel()
	/// Whether the panel is showing: open, and a provider is set up to answer.
	var chatVisible: Bool { chatOpen && ai.isConfigured }
	/// Whether the assistant panel is open.
	var chatOpen = UserDefaults.standard.bool(forKey: "chatOpen") {
		didSet { UserDefaults.standard.set(chatOpen, forKey: "chatOpen") }
	}
	/// Whether the assistant fills the window, pushing the mail columns aside. Not remembered: the app
	/// always starts with the assistant at its usual size.
	var chatExpanded = false
	/// The assistant is showing and expanded.
	var chatFillsWindow: Bool { chatVisible && chatExpanded }
	var mailCore: MailCore? { core }
	var currentAccountID: String { accountID }
	/// The raw id of the email in the reader, for the assistant's context.
	var openEmailIDForAI: String? { selectedID.map { owner(of: $0).message } }
	/// After the assistant changed mail: refresh what is on screen.
	func aiDidChangeMail() { invalidateCaches(); reload(); refreshMailboxes() }
	let profiles = AccountProfiles()
	/// Names and descriptions given to senders and recipients, kept on this Mac.
	let contacts = ContactProfiles()
	/// The rewrite prompts offered in the reply box: built in, and the user's own.
	let aiPrompts = AIPromptLibrary()
	@ObservationIgnored private(set) var avatars = AvatarCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent("mailflare-avatars", isDirectory: true))

	var sidebar: SidebarItem = .allInboxes
	var messages: [MessageSummary] = []
	var total = 0
	var selectedID: String?
	/// Several messages picked at once with Shift or Command; empty when one message (or none) is.
	/// `selectedID` stays the anchor a Shift click extends from.
	var multiSelection: Set<String> = []
	var detail: MessageDetail?
	var searchText = ""
	/// Whether the open message's colors are re-made for the dark window (see `MessageAppearance`);
	/// the toolbar's colors button flips it for that sender.
	var adaptColors = true
	var unreadOnly = false
	var compose: ComposeDraft?
	/// The image open in the full-window editor.
	var imageEditor: ImageEditSession?

	/// Inbox views: named sets of inboxes, across accounts, listed together. Saved on this Mac.
	var inboxViews: [InboxView] = MailStore.loadInboxViews()
	/// Custom tabs, listed under Today. Saved on this Mac. Today itself is `CustomTab.today`, not stored.
	var customTabs: [CustomTab] = MailStore.loadCustomTabs()
	/// The tab open in the create/edit popup.
	var customTabEditor: CustomTab?
	@ObservationIgnored private var tabCounts: [BloodTabCountKey: Int] = [:]
	/// Goes up each time the local mail changes. The sidebar's counts read it, so every one of them is
	/// worked out again then, whatever else they happen to read: a count with the default scope reads
	/// nothing else that changes when a message is read.
	private(set) var mailRevision = 0
	/// The view whose inboxes are listed; nil lists the account in view as usual. Kept across
	/// launches, so the app reopens on the Unified Inbox (or the view) it was closed on.
	var activeViewID: String? {
		didSet { if activeViewID != oldValue { UserDefaults.standard.set(activeViewID, forKey: Self.activeViewKey) } }
	}
	private static let activeViewKey = "activeViewID"
	private static let lastAccountKey = "lastAccountID"
	/// The view that was open when the app last quit, until the first account is opened.
	@ObservationIgnored private var launchViewID: String? = UserDefaults.standard.string(forKey: MailStore.activeViewKey)
	/// The view open in the create/edit popup.
	var inboxViewEditor: InboxView?
	/// The folder popup in view: a new folder, or a rename or delete of one.
	var folderRequest: FolderRequest?
	@ObservationIgnored private var folderSupportCache: [String: FolderSupport] = [:]
	@ObservationIgnored private var mailSupportCache: [String: MailSupport] = [:]
	var activeView: InboxView? {
		guard let id = activeViewID else { return nil }
		return id == Self.allAccountsID ? allAccountsView : inboxViews.first { $0.id == id }
	}

	/// A sidebar group's inbox kept apart from the dropdown's scope: the list narrows to it while the
	/// dropdown keeps showing what it chose.
	struct SidebarFocus: Equatable {
		var accountID: String
		var inboxID: String?
	}
	var focus: SidebarFocus?

	/// One entry of the sidebar's Accounts section: an account, or one inbox of an account with several.
	struct SidebarGroup: Identifiable {
		var id: String
		var title: String
		var help: String
		var avatarKey: String
		var account: Account
		var inbox: Mailbox?
		var focus: SidebarFocus { SidebarFocus(accountID: account.id, inboxID: inbox?.id) }
	}

	/// The groups of the inboxes in view, one level deep: "Account" or "Account / Inbox".
	var sidebarGroups: [SidebarGroup] {
		func groups(of account: Account, wanted: Set<String>?) -> [SidebarGroup] {
			let addresses = inboxAddresses(of: account.id)
			guard addresses.count > 1 else {
				return [SidebarGroup(id: account.id, title: accountName(account), help: account.email,
									 avatarKey: AvatarCache.key(account: account.id), account: account, inbox: nil)]
			}
			return addresses.filter { wanted?.contains($0.id) ?? true }.map { inbox in
				SidebarGroup(id: account.id + ":" + inbox.id, title: activeView == nil ? label(inbox) : "\(switcherName(account)) / \(label(inbox))", help: inbox.inboxEmail,
							 avatarKey: AvatarCache.key(account: account.id, mailbox: inbox.id), account: account, inbox: inbox)
			}
		}
		if let view = activeView {
			// An account that only sends has no folders to list.
			return view.accountIDs.filter { canReceive(accountID: $0) }.compactMap { id in accountList.first { $0.id == id } }.flatMap { account -> [SidebarGroup] in
				let members = view.members.filter { $0.accountID == account.id }
				return groups(of: account, wanted: members.contains { $0.inboxID == nil } ? nil : Set(members.compactMap(\.inboxID)))
			}
		}
		return account.map { groups(of: $0, wanted: nil) } ?? []
	}

	/// The inbox a sidebar group narrows to inside the current account (no view in play).
	var focusInbox: Mailbox? {
		guard activeViewID == nil, let focus, focus.accountID == account?.id, let id = focus.inboxID else { return nil }
		return inboxAddresses.first { $0.id == id }
	}
	/// The chosen inbox, else the one a group narrowed to.
	var scopeInbox: Mailbox? { currentInbox ?? focusInbox }

	/// The view as it is loaded: narrowed to the focused group when there is one.
	var loadView: InboxView? {
		guard var view = activeView else { return nil }
		if let focus { view.members = [.init(accountID: focus.accountID, inboxID: focus.inboxID)] }
		return view
	}

	/// Opens `item` over everything in the dropdown's scope.
	func openTopItem(_ item: SidebarItem) {
		navigate(to: item, destination: .top)
	}

	/// Opens `item` in one sidebar group, leaving the dropdown as it is.
	func openGroupItem(_ item: SidebarItem, in group: SidebarGroup) {
		navigate(to: item, destination: .group, group: group)
	}

	private func navigate(to item: SidebarItem, destination: BloodInboxDestination, group: SidebarGroup? = nil,
						  viewID: String? = nil, accountID: String? = nil, inbox: Mailbox? = nil) {
		let target = accountID.flatMap { id in accountList.first { $0.id == id } }
		let available = viewID.map { id in inboxViews.contains { $0.id == id } } ?? (target != nil)
		guard let route = BloodInboxRoute(rawValue: mf_inbox_navigation(destination.rawValue, available, accountID == account?.id)) else { return }
		switch route {
		case .top: focus = nil
		case .group: focus = group?.focus
		case .savedView: activeViewID = viewID; focus = nil
		case .unified: activeViewID = Self.allAccountsID; focus = nil
		case .currentAccount, .switchAccount: break
		}
		settingsPage = nil
		if route == .currentAccount || route == .switchAccount {
			if route == .switchAccount, let target { switchAccount(target) }
			setScope(inbox?.id)
		}
		sidebar = item
		searchText = ""
		selectedID = nil; detail = nil
		pageLimit = pageSize
		// At once, so the old list never shows under the new title; `sidebarChanged` then reads the cache.
		reload()
	}

	/// Whether the single-inbox sidebar is in play: one inbox, not several combined.
	var isSingleScope: Bool { !showsAllInboxes }

	/// The folders and labels of the one inbox in view.
	var scopeFolders: [Mailbox] {
		if let inbox = currentInbox { return children(of: inbox).filter { $0.role == nil } }
		if inboxAddresses.isEmpty { return plainFolders }
		if inboxAddresses.count == 1 { return children(of: inboxAddresses[0]).filter { $0.role == nil } }
		return []
	}

	/// The unified scope: every inbox of every account, as a view that is never saved.
	static let allAccountsID = "all-accounts"
	var allAccountsView: InboxView {
		InboxView(id: Self.allAccountsID, name: "Unified Inbox", members: accountList.filter { unifiedIncludes($0.id) }.map { .init(accountID: $0.id, inboxID: nil) })
	}

	// MARK: Unified settings

	var unifiedExcluded: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "unifiedExcludedAccounts") ?? [])

	var unifiedHidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "unifiedHiddenViews") ?? [])
	func unifiedShows(_ kind: UnifiedViewKind) -> Bool { !unifiedHidden.contains(kind.rawValue) }
	func setUnified(_ kind: UnifiedViewKind, shown: Bool) {
		if shown { unifiedHidden.remove(kind.rawValue) } else { unifiedHidden.insert(kind.rawValue) }
		UserDefaults.standard.set(Array(unifiedHidden), forKey: "unifiedHiddenViews")
	}

	/// The Organize setting a sidebar key belongs to; custom folders have none.
	static func viewKind(forKey key: String) -> UnifiedViewKind? {
		switch key {
		case "inbox": .inbox
		case "flagged": .starred
		case "drafts": .drafts
		case "sent": .sent
		case "junk": .spam
		case "trash": .trash
		case "archive": .archive
		default: nil
		}
	}

	/// Whether Organize lists the sidebar key at the top level; the rest live in the account's More.
	func isListed(_ key: String) -> Bool { Self.viewKind(forKey: key).map(unifiedShows) ?? true }

	func unifiedIncludes(_ accountID: String) -> Bool { !unifiedExcluded.contains(accountID) }
	var unifiedIncludedCount: Int { accountList.filter { unifiedIncludes($0.id) }.count }


	func setUnified(_ accountID: String, included: Bool) {
		if included { unifiedExcluded.remove(accountID) } else { unifiedExcluded.insert(accountID) }
		UserDefaults.standard.set(Array(unifiedExcluded), forKey: "unifiedExcludedAccounts")
		if isAllAccounts { pageLimit = pageSize; reload() }
	}
	var isAllAccounts: Bool { activeViewID == Self.allAccountsID }

	/// Seconds between checks for new mail, for the accounts that override the app's setting.
	private(set) var accountPollIntervals = UserDefaults.standard.dictionary(forKey: ReadingSettings.accountPollIntervalsKey) as? [String: Int] ?? [:]

	var vips: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "vips") ?? [])
	var reminders: [String: Date] = {
		(UserDefaults.standard.dictionary(forKey: "reminders") as? [String: Double])?.mapValues { Date(timeIntervalSince1970: $0) } ?? [:]
	}()

	@ObservationIgnored private var detailTask: Task<Void, Never>?
	@ObservationIgnored private var pollTask: Task<Void, Never>?
	/// Held while polling so App Nap does not stretch the poll interval of a hidden window.
	@ObservationIgnored private var pollActivity: NSObjectProtocol?
	/// Polls when the app comes to the front, so switching to it shows new mail at once.
	@ObservationIgnored private var activationObserver: NSObjectProtocol?
	@ObservationIgnored private var olderTask: Task<Void, Never>?
	@ObservationIgnored private var pageLimit = Int(mf_initial_page_size())
	private let pageSize = Int(mf_initial_page_size())
	/// Smart mailboxes and filters read a wider local window and filter it in memory.
	private let scanLimit: UInt32 = mf_scan_limit()

	init() {
		events.store = self
		notifier.open = { [weak self] account, message in self?.openMessage(accountID: account, messageID: message) }
		do {
			var base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
				.appendingPathComponent("Mailflare Blood", isDirectory: true)
			#if DEBUG
			// Debug builds can point at a scratch directory so tests never touch a real account's cache.
			if let scratch = ProcessInfo.processInfo.environment["MAILFLARE_DATA_DIR"] { base = URL(fileURLWithPath: scratch, isDirectory: true) }
			#endif
			avatars = AvatarCache(directory: base.appendingPathComponent("avatars", isDirectory: true))
			quickReplies = QuickReplies(file: base.appendingPathComponent("quick-replies.json"))
			let core = try MailCore(dataDir: base.path, credentials: KeychainCredentialStore())
			core.setListener(listener: events)
			core.setOfflineDepth(depth: UInt32(clamping: ReadingSettings.offlineDepth))
			self.core = core
		} catch {
			banner = "Could not open the mail database (\(Self.dataDirectoryDescription)): \(describe(error))"
		}
	}

	private var accountID: String { account?.id ?? "" }

	static var dataDirectoryDescription: String {
		(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Mailflare Blood").path ?? "Application Support/Mailflare Blood")
			.replacingOccurrences(of: NSHomeDirectory(), with: "~")
	}

	// MARK: Sign-in

	func restore() async {
		guard phase == .connecting else { return }
		guard let core else {
			applyRestoreDecision(mf_restore_account(true, false, false, false), account: nil)
			return
		}
		#if DEBUG
		// Debug builds only: sign in from launch variables so screenshots need no typing.
		let env = ProcessInfo.processInfo.environment
		if let key = env["MAILFLARE_DEV_KEY"], let email = env["MAILFLARE_DEV_EMAIL"] {
			phase = .connecting
			do { activate(try await core.signIn(email: email, appPassword: key, serverUrl: env["MAILFLARE_DEV_SERVER"])) }
			catch { phase = .signedOut; banner = describe(error) }
			return
		}
		#endif
		let saved = (try? core.accounts()) ?? []
		let preferred = UserDefaults.standard.string(forKey: Self.lastAccountKey)
		let first = bloodAccountIndex(saved.map { $0.id == preferred ? 3 : 1 }).map { saved[$0] }
		let hasCredentials = first.map { KeychainCredentialStore().load(accountId: $0.id) != nil } ?? false
		applyRestoreDecision(mf_restore_account(true, true, first != nil, hasCredentials), account: first)
	}

	private func applyRestoreDecision(_ decision: UInt8, account: Account?) {
		switch decision {
		case 1: phase = .signedOut
		case 2:
			// Cached mail stays on disk; signing in again replaces the key for the same account.
			endSession("Your saved sign-in could not be read from the Keychain. Sign in again.")
		case 3:
			if let account { activate(account) }
		default: break
		}
	}

	/// Tries the account password first (device key + MFA), then falls back to an app password.
	func signIn(server: String, email: String, password: String, deviceName: String) async throws -> SignInOutcome {
		guard let core else { throw CoreError.Storage(message: "The mail database is not available.") }
		let url = server.trimmingCharacters(in: .whitespaces).isEmpty ? nil : Self.normalize(server)
		do {
			switch try await core.signInWithPassword(email: email, password: password, serverUrl: url, deviceName: deviceName) {
			case .signedIn(let account):
				activate(account)
				return .signedIn
			case .mfaRequired(let challenge, let serverURL):
				return .needsCode(challenge: challenge, serverURL: serverURL)
			}
		} catch let error as CoreError {
			switch error {
			case .Network:
				// Say which address was tried: with no server given, the core guesses from the email's domain.
				if url == nil {
					let domain = email.split(separator: "@").last.map(String.init) ?? "your email's domain"
					throw CoreError.Network(message: "Could not reach a Mailflare server at \(domain). Enter your server address (for example mail.\(domain)).")
				}
				throw CoreError.Network(message: "Could not connect to \(server.trimmingCharacters(in: .whitespaces)). Check the address and your connection.")
			case .Auth, .Discovery:
				do {
					activate(try await core.signIn(email: email, appPassword: password, serverUrl: url))
					return .signedIn
				} catch let second as CoreError {
					if case .Auth = second { throw CoreError.Auth(message: "Invalid credentials. Use your account password or an app password.") }
					throw second
				}
			default: throw error
			}
		}
	}

	/// IMAP accounts: the core checks the login on the servers the account uses (incoming, outgoing or
	/// both), then stores it.
	func signInIMAP(email: String, password: String, config: MailServerConfig) async throws {
		guard let core else { throw CoreError.Storage(message: "The mail database is not available.") }
		activate(try await core.signInImap(email: email.trimmingCharacters(in: .whitespaces), password: password, config: config))
	}

	/// Browser sign-in (OAuth2 + PKCE). Returns false when the person closed the sign-in window.
	@discardableResult
	func signInOAuth(email: String, client: OAuthClient, config: MailServerConfig) async throws -> Bool {
		guard let core else { throw CoreError.Storage(message: "The mail database is not available.") }
		let email = email.trimmingCharacters(in: .whitespaces)
		let authorization = try oauthAuthorization(client: client, email: email)
		guard let url = URL(string: authorization.url) else { return false }
		let callback: URL
		do {
			callback = try await WebAuthenticator().authenticate(url: url, redirectURI: client.redirectUri)
		} catch is WebAuthenticator.Cancelled {
			return false
		}
		activate(try await core.signInOauth(
			email: email, client: client, authorization: authorization, redirectUrl: callback.absoluteString, config: config))
		return true
	}

	func completeMFA(email: String, challenge: String, code: String, serverURL: String, deviceName: String) async throws {
		guard let core else { return }
		activate(try await core.completeMfa(email: email, challengeToken: challenge, code: code, serverUrl: serverURL, deviceName: deviceName))
	}

	// MARK: Folders and labels

	struct FolderRequest: Identifiable {
		enum Kind {
			case create(parentID: String?)
			case rename(Mailbox)
			case delete(Mailbox)
		}
		let id = UUID()
		var accountID: String
		var kind: Kind
	}

	/// What the account allows for folders (and whether to call them labels), nil when the core can't say.
	func folderSupport(accountID: String) -> FolderSupport? {
		if let cached = folderSupportCache[accountID] { return cached }
		guard let found = try? core?.folderSupport(accountId: accountID) else { return nil }
		folderSupportCache[accountID] = found
		return found
	}

	func canCreateFolders(accountID: String) -> Bool { folderSupport(accountID: accountID)?.canCreate ?? false }

	// MARK: Receive-only and send-only accounts

	/// Which directions an account's mail goes; both when the core can't say.
	private func mailSupport(_ accountID: String) -> MailSupport {
		if let cached = mailSupportCache[accountID] { return cached }
		guard let found = try? core?.mailSupport(accountId: accountID) else { return MailSupport(receives: true, sends: true) }
		mailSupportCache[accountID] = found
		return found
	}

	func canReceive(accountID: String) -> Bool { mailSupport(accountID).receives }
	func canSend(accountID: String) -> Bool { mailSupport(accountID).sends }
	/// Whether a listed message can be answered or forwarded from the account it is in.
	func canSend(from message: MessageSummary) -> Bool { canSend(accountID: owner(of: message.id).account) }
	func canSend(_ draft: ComposeDraft) -> Bool { canSend(accountID: draft.accountID ?? accountID) }
	/// Drafts are kept on the incoming server, so an account that only sends has nowhere to save them.
	func canSaveDraft(_ draft: ComposeDraft) -> Bool { canReceive(accountID: draft.accountID ?? accountID) }

	/// The account a new message is written from: the one in view, or in a view of several the first
	/// that can send when that one only receives. Nil when none can.
	private var composeAccountID: String? {
		let current = accountID
		let currentCanSend = canSend(accountID: current)
		let others = currentCanSend ? [] : (activeView?.accountIDs ?? []).filter { $0 != current }
		let ids = [current] + others
		let available: [UInt8] = [currentCanSend ? 3 : 0] + others.map { id in
			accountList.contains { $0.id == id } && canSend(accountID: id) ? 1 : 0
		}
		return bloodAccountIndex(available).map { ids[$0] }
	}

	private var composeMode: UInt8 {
		mf_compose_mode(minimizedDraft != nil, minimizedDraft == nil && composeAccountID != nil)
	}

	var canCompose: Bool { composeMode != 0 }

	/// Whether everything in view is an account that only sends, so its lists stay empty.
	var showsSendOnly: Bool {
		let ids = loadView?.accountIDs ?? [accountID]
		return !ids.isEmpty && !ids.contains { canReceive(accountID: $0) }
	}

	// Folder changes show in the sidebar at once and go to the server in the background (the core
	// waits for the server and a sync before it returns). Until then they are laid over the stored
	// mailboxes; a failure takes them back out and says why.

	/// Folders being created, by placeholder id, with the account they are in.
	@ObservationIgnored private var pendingFolders: [String: (account: String, box: Mailbox)] = [:]
	/// New names of folders being renamed, by `folderKey`.
	@ObservationIgnored private var pendingRenames: [String: String] = [:]
	/// Folders being deleted, by `folderKey`.
	@ObservationIgnored private var pendingDeletes: Set<String> = []

	private static let pendingPrefix = "pending:"
	private static func folderKey(_ accountID: String, _ id: String) -> String { accountID + "\n" + id }
	/// A folder shown before the server has it; it can't be renamed or deleted yet.
	static func isPending(_ box: Mailbox) -> Bool { box.id.hasPrefix(pendingPrefix) }

	/// The stored mailboxes of an account with the folder changes still on their way laid over them.
	private func overlayingFolderChanges(_ list: [Mailbox], accountID: String) -> [Mailbox] {
		guard !pendingFolders.isEmpty || !pendingRenames.isEmpty || !pendingDeletes.isEmpty else { return list }
		var result = list.compactMap { box -> Mailbox? in
			let key = Self.folderKey(accountID, box.id)
			if pendingDeletes.contains(key) { return nil }
			guard let name = pendingRenames[key] else { return box }
			var renamed = box
			// Nested folders can be named by their path; only the last part is renamed.
			var parts = box.name.components(separatedBy: " / ")
			parts[parts.count - 1] = name
			renamed.name = parts.joined(separator: " / ")
			return renamed
		}
		for (account, box) in pendingFolders.values where account == accountID {
			// The sync that ends the create can store the real folder a moment before the call returns.
			let arrived = result.contains { $0.parentId == box.parentId && $0.name.localizedCaseInsensitiveCompare(box.name) == .orderedSame }
			if !arrived { result.append(box) }
		}
		return result
	}

	private func folderFailed(_ verb: String, _ name: String, accountID: String, error: Error) {
		let noun = folderSupport(accountID: accountID)?.noun ?? "folder"
		banner = "Couldn’t \(verb) the \(noun) “\(name)”: \(describe(error))"
	}

	func createFolder(accountID: String, parentID: String?, name: String) {
		guard let core else { return }
		let name = name.trimmingCharacters(in: .whitespaces)
		let placeholder = Mailbox(id: Self.pendingPrefix + UUID().uuidString, accountId: accountID, name: name, parentId: parentID,
								  role: nil, sortOrder: .max, totalEmails: 0, unreadEmails: 0)
		pendingFolders[placeholder.id] = (accountID, placeholder)
		folderChanged(accountID: accountID)
		Task {
			do {
				try await core.createFolder(accountId: accountID, parentId: parentID, name: name)
			} catch {
				folderFailed("create", name, accountID: accountID, error: error)
			}
			pendingFolders[placeholder.id] = nil
			folderChanged(accountID: accountID)
			// Opened while it was on its way: open the folder the server made.
			if isOpen(placeholder) {
				if let real = mailboxes(of: accountID).first(where: { $0.parentId == parentID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
					sidebar = .mailbox(activeViewID == nil ? real.id : ViewMessageID.make(account: accountID, message: real.id))
				} else {
					focus = nil; sidebar = .allInboxes
				}
			}
		}
	}

	func renameFolder(accountID: String, mailbox: Mailbox, name: String) {
		guard let core, !Self.isPending(mailbox) else { return }
		let name = name.trimmingCharacters(in: .whitespaces)
		let key = Self.folderKey(accountID, mailbox.id)
		let before = Set(mailboxes(of: accountID).map(\.id))
		pendingRenames[key] = name
		folderChanged(accountID: accountID)
		Task {
			var failure: Error?
			do { try await core.renameFolder(accountId: accountID, mailboxId: mailbox.id, name: name) } catch { failure = error }
			pendingRenames[key] = nil
			folderChanged(accountID: accountID)
			if let failure { folderFailed("rename", mailbox.name, accountID: accountID, error: failure); return }
			// Over IMAP a folder's id is its path, so a renamed folder is a new id: keep it open.
			if isOpen(mailbox), let moved = mailboxes(of: accountID).filter({ !before.contains($0.id) && $0.parentId == mailbox.parentId }).first {
				sidebar = .mailbox(moved.id)
			}
		}
	}

	func deleteFolder(accountID: String, mailbox: Mailbox) {
		guard let core, !Self.isPending(mailbox) else { return }
		let key = Self.folderKey(accountID, mailbox.id)
		pendingDeletes.insert(key)
		if isOpen(mailbox) { focus = nil; sidebar = .allInboxes; reload() }
		folderChanged(accountID: accountID)
		Task {
			do {
				try await core.deleteFolder(accountId: accountID, mailboxId: mailbox.id)
			} catch {
				folderFailed("delete", mailbox.name, accountID: accountID, error: error)
			}
			pendingDeletes.remove(key)
			folderChanged(accountID: accountID)
		}
	}

	private func isOpen(_ mailbox: Mailbox) -> Bool {
		guard case let .mailbox(id) = sidebar else { return false }
		return id == mailbox.id || id.hasSuffix(mailbox.id)
	}

	private func folderChanged(accountID: String) {
		invalidateCaches(accounts: [accountID])
		if accountID == account?.id { refreshMailboxes() }
	}

	private static func normalize(_ server: String) -> String {
		var s = server.trimmingCharacters(in: .whitespacesAndNewlines)
		if !s.contains("://") {
			let local = s.hasPrefix("localhost") || s.hasPrefix("127.0.0.1")
			s = (local ? "http://" : "https://") + s
		}
		return s
	}

	private func activate(_ account: Account) {
		self.account = account
		// Signing in again may have switched a server on or off.
		mailSupportCache = [:]
		folderSupportCache = [:]
		accountList = (try? core?.accounts()) ?? [account]
		showAddAccount = false
		activeViewID = nil
		focus = nil
		UserDefaults.standard.set(account.id, forKey: Self.lastAccountKey)
		// Opening the app again returns to the view it was closed on, if that view still exists.
		if let saved = launchViewID {
			launchViewID = nil
			let exists = saved == Self.allAccountsID ? !allAccountsView.members.isEmpty : inboxViews.contains { $0.id == saved }
			if exists { activeViewID = saved }
		}
		banner = nil
		connectionNote = nil
		phase = .ready
		sidebar = .allInboxes
		selectedID = nil; detail = nil
		refreshMailboxes()
		reload()
		// Record what each inbox holds now, so only mail arriving after this is announced.
		for a in accountList { checkNewMail(accountID: a.id) }
		sync()
		startPush()
		startPolling()
		// Nothing below is needed to show the inbox, so it waits for the first frame.
		Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(200))
			guard let self, self.phase == .ready else { return }
			WebViewWarmup.run()
			self.loadBrand()
			self.refreshLicenses()
			for a in self.accountList { self.loadAvatars(for: a); self.loadNames(for: a) }
			await self.notifier.prepare()
		}
	}

	func switchAccount(_ target: Account) {
		guard target.id != account?.id else { return }
		stopPolling()
		reloadScratch()
		activate(target)
	}

	private func reloadScratch() {
		messages = []; mailboxes = []; identities = []; detail = nil; selectedID = nil
		compose = nil; minimizedDraft = nil; searchText = ""; scopeID = nil
		chat.reset()
		UserDefaults.standard.removeObject(forKey: "scopeInbox")
	}

	/// Signs out one saved account: the one in view the usual way, any other quietly in the background.
	func signOut(_ target: Account) {
		if mf_signout_destination(target.id == account?.id, false) != 0 { signOut(); return }
		pushed.remove(target.id)
		setPollInterval(nil, accountID: target.id)
		try? core?.signOut(accountId: target.id)
		profiles.forget(target.id)
		quickReplies.forget(account: target.id)
		accountList = (try? core?.accounts()) ?? accountList.filter { $0.id != target.id }
		license.retain(accountIDs: accountList.map(\.id))
	}

	func signOut(notice: String? = nil) {
		stopPolling()
		if let id = account?.id { pushed.remove(id); setPollInterval(nil, accountID: id); try? core?.signOut(accountId: id); profiles.forget(id); quickReplies.forget(account: id) }
		account = nil; mailboxes = []; identities = []; messages = []; detail = nil; selectedID = nil
		compose = nil; minimizedDraft = nil; searchText = ""; settingsPage = nil
		chat.reset()
		// VIPs and reminders belong to the account that was signed in.
		vips = []; reminders = [:]
		scopeID = nil; brandName = "Mailflare"
		license.retain(accountIDs: (try? core?.accounts().map(\.id)) ?? [])
		UserDefaults.standard.removeObject(forKey: "scopeInbox")
		UserDefaults.standard.removeObject(forKey: "vips")
		UserDefaults.standard.removeObject(forKey: "reminders")
		// Another saved account takes over; otherwise the sign-in window comes back.
		accountList = (try? core?.accounts()) ?? []
		let next = accountList.first { KeychainCredentialStore().load(accountId: $0.id) != nil }
		if mf_signout_destination(true, next != nil) == 1, let next {
			activate(next)
			return
		}
		phase = .signedOut
		banner = notice
		notifier.setBadge(0)
	}

	// MARK: Inbox views

	/// The account that holds a message, and the account's own id for it. Outside a view the id is plain.
	private func owner(of id: String) -> (account: String, message: String) {
		let parts = ViewMessageID.split(id)
		return (parts.account ?? accountID, parts.message)
	}

	/// The account a listed message belongs to; nil for the account in view outside a view.
	func accountID(of message: MessageSummary) -> String? { ViewMessageID.split(message.id).account }

	private static func tagged(_ detail: MessageDetail, id: String) -> MessageDetail {
		var copy = detail
		copy.summary.id = id
		return copy
	}

	@ObservationIgnored private var identityCache: [String: [Identity]] = [:]

	func identities(forAccount id: String) -> [Identity] {
		if id == account?.id { return identities }
		if let cached = identityCache[id] { return cached }
		let loaded = (try? core?.identities(accountId: id)) ?? []
		identityCache[id] = loaded
		return loaded
	}

	/// The addresses a draft can be sent from: those of the account it is written in.
	func identities(for draft: ComposeDraft) -> [Identity] { draft.accountID.map(identities(forAccount:)) ?? identities }

	private static func loadInboxViews() -> [InboxView] {
		guard let data = UserDefaults.standard.data(forKey: "inboxViews") else { return [] }
		return (try? JSONDecoder().decode([InboxView].self, from: data)) ?? []
	}

	private func persistInboxViews() {
		UserDefaults.standard.set(try? JSONEncoder().encode(inboxViews), forKey: "inboxViews")
	}

	func saveInboxView(_ view: InboxView) {
		if let index = inboxViews.firstIndex(where: { $0.id == view.id }) { inboxViews[index] = view } else { inboxViews.append(view) }
		persistInboxViews()
		if activeViewID == view.id { pageLimit = pageSize; reload() }
	}

	func deleteInboxView(_ id: String) {
		inboxViews.removeAll { $0.id == id }
		persistInboxViews()
		if activeViewID == id { activeViewID = nil; focus = nil; selectedID = nil; detail = nil; pageLimit = pageSize; reload() }
	}

	// MARK: Custom tabs

	private static func loadCustomTabs() -> [CustomTab] {
		guard let data = UserDefaults.standard.data(forKey: "customTabs") else { return [] }
		return (try? JSONDecoder().decode([CustomTab].self, from: data)) ?? []
	}

	private func persistCustomTabs() {
		UserDefaults.standard.set(try? JSONEncoder().encode(customTabs), forKey: "customTabs")
		tabCounts.removeAll()
	}

	/// Today, or the custom tab with this id.
	func customTab(_ id: String) -> CustomTab? {
		id == CustomTab.today.id ? CustomTab.today : customTabs.first { $0.id == id }
	}

	func saveCustomTab(_ tab: CustomTab) {
		var tab = tab
		tab.name = tab.name.trimmingCharacters(in: .whitespaces)
		if let index = customTabs.firstIndex(where: { $0.id == tab.id }) { customTabs[index] = tab } else { customTabs.append(tab) }
		persistCustomTabs()
		if sidebar == .customTab(tab.id) { pageLimit = pageSize; reload() }
	}

	func deleteCustomTab(_ id: String) {
		customTabs.removeAll { $0.id == id }
		persistCustomTabs()
		if sidebar == .customTab(id) { sidebar = .allInboxes; selectedID = nil; detail = nil }
	}

	/// The Inbox mail of the scope the dropdown chose (the account in view, one of its inboxes, or an
	/// inbox view), as far back as the local store is read for derived lists.
	private func scopeInboxMessages() -> [MessageSummary] {
		if let view = activeView {
			var list: [MessageSummary] = []
			for account in view.accountIDs where accountList.contains(where: { $0.id == account }) {
				for box in mailboxes(of: account) where box.role == "inbox" && Self.isMember(box, of: account, in: view) {
					list += (try? fetch(account, .mailbox(id: box.id), limit: scanLimit).list) ?? []
				}
			}
			return list
		}
		let folder: Folder = currentInbox
			.flatMap { inbox in mailboxes.first { $0.parentId == inbox.id && $0.role == "inbox" } }
			.map { .mailbox(id: $0.id) } ?? .role(role: "inbox")
		return (try? fetch(accountID, folder, limit: scanLimit).list) ?? []
	}

	/// Unread mail a tab lists, over the scope the dropdown chose: the number on its sidebar row.
	func unreadCount(of tab: CustomTab) -> Int {
		_ = mailRevision
		let day = Calendar.current.startOfDay(for: .now)
		let key = BloodTabCountKey(accounts: Set(activeView?.accountIDs ?? [accountID]), view: activeViewID,
								   inbox: scopeID, currentAccount: accountID, tab: tab, day: day)
		if let hit = tabCounts[key] { return hit }
		let now = Date.now
		let count = BloodTabPlan(tab, now: now).evaluate(scopeInboxMessages()).unread
		tabCounts[key] = count
		return count
	}

	/// How much of the current Inbox a tab being edited would list right now.
	func preview(of tab: CustomTab) -> (total: Int, unread: Int) {
		let now = Date.now
		let result = BloodTabPlan(tab, now: now).evaluate(scopeInboxMessages())
		return (result.total, result.unread)
	}

	/// Whether `box` of `account` is inside one of the view's inboxes.
	private static func isMember(_ box: Mailbox, of account: String, in view: InboxView) -> Bool {
		view.members.contains { $0.accountID == account && ($0.inboxID == nil || box.parentId == $0.inboxID) }
	}

	func selectView(_ id: String) {
		navigate(to: .allInboxes, destination: .savedView, viewID: id)
	}

	/// Opens `item` across every account (the sidebar's Unified section and the switcher's Unified Inbox).
	func selectAllAccounts(_ item: SidebarItem = .allInboxes) {
		navigate(to: item, destination: .unified)
	}

	/// Opens `item` in one account (all of its inboxes), switching to the account first when needed.
	func openAccountItem(_ item: SidebarItem, accountID: String, inbox: Mailbox? = nil) {
		navigate(to: item, destination: .account, accountID: accountID, inbox: inbox)
	}

	/// Custom folders and labels of an account, for the sidebar's Accounts section.
	func customFolders(of accountID: String, inbox: Mailbox? = nil) -> [Mailbox] {
		let boxes = mailboxes(of: accountID)
		if let inbox {
			return boxes.filter { $0.parentId == inbox.id && $0.role == nil && !$0.name.hasPrefix("[") }
				.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
		}
		let addresses = Set(Self.addressMailboxes(in: boxes).map(\.id))
		return boxes.filter { $0.role == nil && !addresses.contains($0.id) && !$0.name.hasPrefix("[") }
			.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
	}

	/// The system mailbox with `role` in an account, when it has one.
	func hasRole(_ role: String, accountID: String, inbox: Mailbox? = nil) -> Bool {
		mailboxes(of: accountID).contains { $0.role == role && (inbox == nil || $0.parentId == inbox?.id) }
	}

	/// Unread inbox mail in every account.
	var unreadAllAccounts: Int { accountList.filter { unifiedIncludes($0.id) }.reduce(0) { $0 + unreadCount(accountID: $1.id, inbox: nil) } }

	/// Unread inbox mail across the view's inboxes.
	func unreadCount(of view: InboxView) -> Int {
		view.members.reduce(0) { total, member in
			guard let inboxID = member.inboxID else { return total + unreadCount(accountID: member.accountID, inbox: nil) }
			guard let inbox = inboxAddresses(of: member.accountID).first(where: { $0.id == inboxID }) else { return total }
			return total + unreadCount(accountID: member.accountID, inbox: inbox)
		}
	}

	// MARK: Sync

	func sync(quick: Bool = false) {
		guard let core, account != nil else { return }
		let id = accountID
		if quick { quietSyncs.insert(id) }
		Task {
			// A failed IMAP quick sync sends no `syncFinished` to clear it.
			defer { if quick { quietSyncs.remove(id) } }
			do {
				if quick { try await core.syncQuick(accountId: id) } else { try await core.sync(accountId: id) }
				if quick { quickSyncEnded(id) }
				connectionNote = nil
			} catch let error as CoreError {
				let kind: UInt8
				switch error {
				case .Auth: kind = 1
				case .Network: kind = 2
				default: kind = 3
				}
				switch mf_sync_error_action(kind, account?.id == id, quick) {
				case 1:
					// The server no longer accepts this device's key (revoked, or the password changed).
					endSession("Your session has ended. Sign in again.")
				case 2:
					connectionNote = "Can’t reach the server. Showing saved mail."
				case 3:
					banner = describe(error)
				default: break
				}
			} catch { if mf_sync_error_action(0, account?.id == id, quick) == 3 { banner = describe(error) } }
		}
	}

	/// Back to the sign-in screen without discarding anything cached: signing in again to the
	/// same account replaces its key and the saved mail is still there.
	private func endSession(_ notice: String) {
		stopPolling()
		account = nil; mailboxes = []; identities = []; messages = []; detail = nil; selectedID = nil
		connectionNote = nil; isSyncing = false
		phase = .signedOut
		banner = notice
	}

	/// Accounts the core keeps current by itself (IMAP IDLE), so they are polled only now and then.
	@ObservationIgnored private var pushed: Set<String> = []
	@ObservationIgnored private var lastPolled: [String: Date] = [:]
	/// How long a pushed account goes between safety polls.
	private let pushedPollInterval: TimeInterval = 600
	/// The least time between two checks of an account that coming to the front can cause.
	private let activationPollGap: TimeInterval = 10

	/// Asks the core to hold a push connection for every account that can have one.
	private func startPush() {
		guard let core else { return }
		for a in accountList where KeychainCredentialStore().load(accountId: a.id) != nil {
			if core.startPush(accountId: a.id) { pushed.insert(a.id) }
		}
	}

	private func startPolling() {
		pollTask?.cancel()
		updatePollActivity()
		pollTask = Task { [weak self] in
			while !Task.isCancelled {
				// Wake as often as the most frequently checked account needs; `shouldPoll` skips the rest.
				let interval = self?.tickInterval ?? ReadingSettings.defaultPollInterval
				try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(interval / 6))
				// A cancelled sleep returns at once, and must not poll.
				guard !Task.isCancelled else { break }
				self?.pollAll()
			}
		}
		// Switching to the app checks at once instead of waiting for the next poll. `shouldPoll` skips
		// an account checked moments ago, so switching back and forth does not start a sync each time.
		if activationObserver == nil {
			activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
				Task { @MainActor in
					self?.pollAll(activated: true)
				}
			}
		}
	}

	private var tickInterval: Int { pollPlan(accountList.map(\.id)).tick }

	/// Whether an account's mail is pushed to it, so how often it is checked is not a choice.
	func isPushed(_ accountID: String) -> Bool { pushed.contains(accountID) }

	/// Sets how often one account is checked; nil follows the app's setting.
	func setPollInterval(_ seconds: Int?, accountID: String) {
		guard accountPollIntervals[accountID] != seconds else { return }
		accountPollIntervals[accountID] = seconds
		UserDefaults.standard.set(accountPollIntervals, forKey: ReadingSettings.accountPollIntervalsKey)
		pollIntervalsChanged()
	}

	/// Restarts the wait, so a new interval counts from now and not after the old one ends.
	func pollIntervalsChanged() {
		if pollTask != nil { startPolling() }
	}

	/// Without this a hidden or occluded window is napped and the time between polls can stretch
	/// far longer, so new mail would be announced late. It is held only while an account needs polling:
	/// a pushed account is woken by its connection, so the app can nap like any idle one. Idle
	/// system sleep is still allowed.
	private func updatePollActivity() {
		let needed = accountList.contains { !pushed.contains($0.id) && canReceive(accountID: $0.id) }
		if needed, pollActivity == nil {
			pollActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Checking for new mail")
		} else if !needed, let activity = pollActivity {
			ProcessInfo.processInfo.endActivity(activity)
			pollActivity = nil
		}
	}

	private func stopPolling() {
		pollTask?.cancel()
		pollTask = nil
		if let pollActivity { ProcessInfo.processInfo.endActivity(pollActivity) }
		pollActivity = nil
		if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
		activationObserver = nil
	}

	/// Push accounts receive a slower safety poll, while window activation shortens the wait
	/// for other accounts. The plan returns the schedule without touching the credentials.
	private func pollPlan(_ ids: [String], activated: Bool = false, now: Date = .now) -> (tick: Int, due: [UInt8]) {
		let candidates = ids.map {
			BloodPollCandidate(pushed: pushed.contains($0), current: $0 == account?.id,
							   interval: accountPollIntervals[$0], elapsed: now.timeIntervalSince(lastPolled[$0] ?? .distantPast))
		}
		return bloodPollPlan(candidates, pushed: Int64(pushedPollInterval), standard: ReadingSettings.pollInterval,
							fallback: ReadingSettings.defaultPollInterval, activationGap: activationPollGap, activated: activated)
	}

	/// A quick sync of the account in view and of every other saved account, so mail for any of
	/// them is noticed. Errors on the others are ignored; they show when that account is opened.
	private func pollAll(activated: Bool = false) {
		updatePollActivity()
		let current = account?.id
		let ids = (current.map { [$0] } ?? []) + (core == nil ? [] : accountList.map(\.id).filter { $0 != current })
		let now = Date()
		let plan = pollPlan(ids, activated: activated, now: now)
		for (id, action) in zip(ids, plan.due) where action != 0 {
			lastPolled[id] = now
			if action == 1 { sync(quick: true); continue }
			guard let core, KeychainCredentialStore().load(accountId: id) != nil else { continue }
			quietSyncs.insert(id)
			Task {
				try? await core.syncQuick(accountId: id)
				quickSyncEnded(id)
			}
		}
	}

	/// An IMAP quick sync reads only the inboxes and sends no `syncFinished`, so its new mail and
	/// unread counts are picked up here. After a JMAP sync this repeats `syncFinished`'s check, which
	/// announces nothing twice.
	private func quickSyncEnded(_ id: String) {
		quietSyncs.remove(id)
		scheduleRefresh(mailboxes: id == account?.id, list: id == account?.id, newMailOf: id, changedAccount: id)
	}

	/// Hands an account's inbox, across all of its addresses, to the notifier and refreshes the Dock badge.
	private func checkNewMail(accountID id: String) {
		guard let core, let account = accountList.first(where: { $0.id == id }) else { return }
		// Never synced yet: its first look must come after the first sync, or that sync's mail is announced.
		guard mailboxes(of: id).contains(where: { $0.role == "inbox" }) else { updateBadge(); return }
		let inbox = (try? core.messages(accountId: id, folder: .role(role: "inbox"), offset: 0, limit: 50)) ?? []
		notifier.process(accountID: id, inbox: inbox, accountLabel: accountList.count > 1 ? accountName(account) : nil)
		updateBadge()
	}

	/// The Dock badge counts unread inbox mail across every account.
	func updateBadge() {
		notifier.setBadge(accountList.reduce(0) { $0 + unreadCount(accountID: $1.id, inbox: nil) })
	}

	/// Opens a message from a notification: its account, the combined inbox, then the message.
	func openMessage(accountID: String, messageID: String) {
		NSApp.activate(ignoringOtherApps: true)
		NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
		let target = accountList.first { $0.id == accountID }
		let route = mf_notification_navigation(phase == .ready, accountID == account?.id, target != nil)
		guard route != 0 else { return }
		settingsPage = nil
		if route == 2, let target { switchAccount(target) }
		searchText = ""; unreadOnly = false
		sidebar = .allInboxes
		setScope(nil)
		select(messageID)
	}

	func handle(_ event: CoreEvent) {
		switch event {
		case .syncStarted(let id):
			if mf_visible_sync(id == account?.id, quietSyncs.contains(id)) { isSyncing = true }
		case .syncFinished(let id, let error):
			quietSyncs.remove(id)
			let refresh = mf_sync_refresh(id == account?.id, activeView?.accountIDs.contains(id) == true, error == nil)
			// Sent mail may have just arrived, which is where names come from.
			scheduleRefresh(mailboxes: refresh >= 2, list: refresh >= 1, names: refresh >= 2, newMailOf: id, changedAccount: id)
			if refresh >= 2 {
				isSyncing = false
				// Failures are classified where `sync()` throws; a clean finish means we're connected.
				if refresh == 3 { connectionNote = nil }
			}
		case .mailboxesChanged(let id): scheduleRefresh(mailboxes: true, changedAccount: id)
		case .messagesChanged(let id), .newMail(let id, _, _, _): scheduleRefresh(list: true, changedAccount: id)
		case .outboxChanged: checkOutbox()
		case .messageSent(let account, let subject):
			showToast("Message sent", detail: subject, icon: .check)
			finishPendingReply(account: account, subject: subject, sent: true)
		}
	}

	private func checkOutbox() {
		guard let core, account != nil else { return }
		if let bad = (try? core.outbox(accountId: accountID))?.first(where: { $0.error != nil }) {
			finishPendingReply(account: accountID, subject: bad.subject, sent: false)
			toast = nil
			banner = "“\(bad.subject.isEmpty ? "A message" : bad.subject)” could not be sent: \(bad.error ?? "unknown error")"
		}
	}

	// MARK: Mailboxes

	func refreshMailboxes() {
		guard let core, account != nil else { return }
		if let loaded = (try? core.mailboxes(accountId: accountID)).map({ overlayingFolderChanges($0, accountID: accountID) }), loaded != mailboxes {
			mailboxes = loaded
		}
		if let loaded = try? core.identities(accountId: accountID), loaded != identities { identities = loaded }
		if let a = account { loadAvatars(for: a) }
		updateBadge()
		if let id = scopeID, !mailboxes.contains(where: { $0.id == id && $0.isAccount }) { setScope(nil) }
		if let scope = currentInbox {
			let starred = (try? core.messages(accountId: accountID, folder: .starred, offset: 0, limit: scanLimit)) ?? []
			flaggedCount = starred.filter(inScope).count
			inboxUnread = Int(mailboxes.first { $0.parentId == scope.id && $0.role == "inbox" }?.unreadEmails ?? 0)
		} else {
			flaggedCount = Int((try? core.messageCount(accountId: accountID, folder: .starred)) ?? 0)
			inboxUnread = Int((try? core.unreadCount(accountId: accountID, folder: .role(role: "inbox"))) ?? 0)
		}
	}

	// MARK: Favorites and sections

	/// Everything the sidebar can list below Today, by stable key. Favorites is a chosen subset; the
	/// rest are listed in the section below it, so nothing appears twice.
	static let defaultFavorites = ["inbox", "vips", "flagged", "remind", "drafts", "sent"]
	private static let systemKeys = ["inbox", "vips", "flagged", "remind", "drafts", "sent", "junk", "trash", "archive"]

	/// VIPs and reminders exist only on this Mac: neither the Mailflare server nor the core has them
	/// (no VIP list, no snooze). They stay hidden until a mail service supports them.
	static let supportsVIPs = false
	static let supportsReminders = false
	var supportsVIPs: Bool { Self.supportsVIPs }
	var supportsReminders: Bool { Self.supportsReminders }

	var favorites: [String] = UserDefaults.standard.stringArray(forKey: "favoriteItems") ?? MailStore.defaultFavorites
	var collapsedSections: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "collapsedSections") ?? [])

	func item(for key: String) -> SidebarItem? {
		switch key {
		case "inbox": return .allInboxes
		case "vips": return supportsVIPs ? .vips : nil
		case "flagged": return .flagged
		case "remind": return supportsReminders ? .remindMe : nil
		case "drafts": return .allDrafts
		case "sent": return .allSent
		case "junk": return .allJunk
		case "trash": return .allTrash
		case "archive": return .allArchive
		default:
			guard key.hasPrefix("folder:") else { return nil }
			let id = String(key.dropFirst("folder:".count))
			return mailbox(id) != nil ? .mailbox(id) : nil
		}
	}

	/// Gmail keeps its folders as labels, so its account gets a Labels section instead of folders in
	/// the main list. Recognised by its IMAP server (which also covers Google Workspace domains).
	var isGmail: Bool {
		guard let account, activeViewID == nil else { return false }
		let host = account.serverUrl.lowercased()
		let domain = account.email.split(separator: "@").last.map { $0.lowercased() } ?? ""
		return host.contains("gmail.com") || host.contains("googlemail.com") || domain == "gmail.com" || domain == "googlemail.com"
	}

	func isGmailAccount(_ account: Account) -> Bool {
		let host = account.serverUrl.lowercased()
		let domain = account.email.split(separator: "@").last.map { $0.lowercased() } ?? ""
		return host.contains("gmail.com") || host.contains("googlemail.com") || domain == "gmail.com" || domain == "googlemail.com"
	}

	/// The Gmail labels not already in Favorites.
	var labelKeys: [String] {
		guard isGmail else { return [] }
		let chosen = Set(favorites)
		return folderKeys.filter { !chosen.contains($0) }
	}

	/// Custom folders are listed when one inbox is in view, or when the account has only one.
	private var folderKeys: [String] {
		if let view = activeView { return viewFolderKeys(view) }
		guard currentInbox != nil || inboxAddresses.count <= 1 else { return [] }
		if inboxAddresses.isEmpty { return plainFolders.map { "folder:\($0.id)" } }
		return accounts.flatMap { children(of: $0) }.filter { $0.role == nil }.map { "folder:\($0.id)" }
	}

	/// The folders and labels of every account in a view, keyed by account and mailbox.
	private func viewFolderKeys(_ view: InboxView) -> [String] {
		view.accountIDs.flatMap { account -> [String] in
			let boxes = mailboxes(of: account)
			let members = view.members.filter { $0.accountID == account }
			let folders: [Mailbox]
			if Self.addressMailboxes(in: boxes).isEmpty {
				folders = boxes.filter { $0.role == nil && !$0.name.hasPrefix("[") }
			} else {
				let wanted = Set(members.compactMap(\.inboxID)), everything = members.contains { $0.inboxID == nil }
				folders = boxes.filter { box in
					guard box.role == nil, let parent = box.parentId else { return false }
					return everything || wanted.contains(parent)
				}
			}
			return folders.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
				.map { "folder:" + ViewMessageID.make(account: account, message: $0.id) }
		}
	}

	/// Folders and labels of a single-inbox account (IMAP): top-level mailboxes without a role, minus
	/// the provider's non-selectable containers such as Gmail's "[Gmail]".
	private var plainFolders: [Mailbox] {
		mailboxes.filter { $0.role == nil && !$0.name.hasPrefix("[") }
			.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
	}

	/// Where a message can be moved: grouped by inbox when there are several, one flat list otherwise.
	var moveTargets: [(title: String?, boxes: [Mailbox])] {
		if inboxAddresses.isEmpty {
			let system = mailboxes.filter { $0.role != nil }.sorted {
				(Self.roleOrder.firstIndex(of: $0.role ?? "") ?? 99) < (Self.roleOrder.firstIndex(of: $1.role ?? "") ?? 99)
			}
			return [(nil, system + plainFolders)]
		}
		return accounts.map { (inboxAddresses.count > 1 ? label($0) : nil, children(of: $0)) }
	}

	/// The favorites that still exist, in the user's order.
	var favoriteKeys: [String] { favorites.filter { item(for: $0) != nil } }

	/// Everything not in Favorites, in the usual order.
	var otherKeys: [String] {
		let chosen = Set(favorites)
		// Gmail's labels have their own section.
		return (Self.systemKeys + (isGmail ? [] : folderKeys)).filter { !chosen.contains($0) && item(for: $0) != nil }
	}

	/// Moves `key` into Favorites (before `before`, or at the end) or back out of it.
	func moveItem(_ key: String, toFavorites: Bool, before: String? = nil) {
		guard item(for: key) != nil else { return }
		var list = favorites.filter { $0 != key }
		if toFavorites {
			if let before, let index = list.firstIndex(of: before) { list.insert(key, at: index) } else { list.append(key) }
		}
		favorites = list
		UserDefaults.standard.set(list, forKey: "favoriteItems")
	}

	func toggleSection(_ id: String) {
		if collapsedSections.contains(id) { collapsedSections.remove(id) } else { collapsedSections.insert(id) }
		UserDefaults.standard.set(Array(collapsedSections), forKey: "collapsedSections")
	}

	// MARK: Inbox scope (one address, or all of them)

	/// Address mailboxes: top-level mailboxes holding an inbox of their own. Mailflare has one per
	/// address; Gmail and other single-inbox providers have none, so nothing says "All" for them.
	static func addressMailboxes(in list: [Mailbox]) -> [Mailbox] {
		let owners = Set(list.filter { $0.role == "inbox" }.compactMap(\.parentId))
		return list.filter { $0.isAccount && owners.contains($0.id) }.sorted { $0.sortOrder < $1.sortOrder }
	}

	var inboxAddresses: [Mailbox] { Self.addressMailboxes(in: mailboxes) }

	/// True only when several inboxes are combined in the view, the one case that is "All …".
	var showsAllInboxes: Bool { activeViewID != nil || (currentInbox == nil && inboxAddresses.count > 1) }
	var currentInbox: Mailbox? { scopeID.flatMap { id in inboxAddresses.first { $0.id == id } } }

	/// What the sidebar header shows: the chosen inbox, "All Inboxes", or the only inbox there is.
	var scopeTitle: String {
		if let view = activeView { return view.name }
		if let inbox = currentInbox { return label(inbox) }
		if inboxAddresses.count == 1 { return label(inboxAddresses[0]) }
		if inboxAddresses.isEmpty, let account { return accountName(account) }
		return account.map(switcherName) ?? "Inboxes"
	}

	func setScope(_ id: String?) {
		scopeID = id
		activeViewID = nil
		focus = nil
		if let id { UserDefaults.standard.set(id, forKey: "scopeInbox") } else { UserDefaults.standard.removeObject(forKey: "scopeInbox") }
		if case .mailbox = sidebar { sidebar = .allInboxes }
		pageLimit = pageSize
		refreshMailboxes()
		reload()
	}

	/// Whether a message belongs to the chosen inbox (always true when scoped to all).
	private func inScope(_ m: MessageSummary) -> Bool {
		guard let scope = scopeInbox?.id else { return true }
		return mailbox(m.mailboxId)?.parentId == scope
	}

	/// A system folder within the chosen inbox, or across all inboxes.
	private func scopedFolder(_ role: String) -> Folder {
		if let inbox = scopeInbox, let leaf = mailboxes.first(where: { $0.parentId == inbox.id && $0.role == role }) {
			return .mailbox(id: leaf.id)
		}
		return .role(role: role)
	}

	// MARK: Accounts and their inboxes (the switcher)

	/// Address mailboxes of any saved account, read from the local store.
	func inboxAddresses(of accountID: String) -> [Mailbox] {
		if accountID == account?.id { return inboxAddresses }
		return Self.addressMailboxes(in: mailboxes(of: accountID))
	}

	/// Unread in an address's inbox, or across all of an account's inboxes when `inbox` is nil.
	func unreadCount(accountID: String, inbox: Mailbox?) -> Int {
		_ = mailRevision
		guard let core else { return 0 }
		return mailboxes(of: accountID).filter { $0.role == "inbox" && (inbox == nil || $0.parentId == inbox?.id) }.reduce(0) { $0 + Int($1.unreadEmails) }
	}

	/// Switches to `inbox` (or all of the account's inboxes), changing account first when needed.
	func selectInbox(_ inbox: Mailbox?, accountID: String) {
		if accountID != account?.id, let target = accountList.first(where: { $0.id == accountID }) { switchAccount(target) }
		setScope(inbox?.id)
	}

	// MARK: Names

	/// Display names learned from the user's own sent mail, by lower-cased address. Providers like
	/// Gmail and iCloud name an account after its address, so the name the user's mail goes out under
	/// is what they actually call themselves.
	var knownNames: [String: String] = [:]

	private static func nameKey(_ email: String) -> String { "name.\(email.lowercased())" }

	/// An inbox's label: a name the mailbox carries, else the sent-mail name, else the part before the @.
	/// Inboxes of one account that would share a label (`info@` on several domains) show their address.
	func label(_ address: Mailbox) -> String {
		let name = ownLabel(address)
		let shared = inboxAddresses(of: address.accountId).contains { $0.id != address.id && ownLabel($0) == name }
		return shared ? address.inboxEmail : name
	}

	private func ownLabel(_ address: Mailbox) -> String {
		let own = address.inboxLabel
		let email = address.inboxEmail
		let bare = email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
		guard own == bare else { return own }
		return knownNames[email.lowercased()] ?? own
	}

	/// An account's name: the server's when it has one (IMAP accounts are named after their address),
	/// else the sent-mail name, else the part before the @.
	func accountName(_ account: Account) -> String {
		if let own = profiles.localName(account.id) { return own }
		guard account.displayName.contains("@") else { return account.displayName }
		return knownNames[account.email.lowercased()] ?? account.shownName
	}

	/// An account's name in the switcher. An account with several inboxes keeps a name set here or by
	/// the server; otherwise it takes its primary inbox's (the first), which carries the name the
	/// mailbox was given ("Full Name <me@x.com>"). That comes before a name learned from sent mail,
	/// which can be just the part of the address before the @.
	func switcherName(_ account: Account) -> String {
		let inboxes = inboxAddresses(of: account.id)
		guard let primary = inboxes.first, inboxes.count > 1 else { return accountName(account) }
		if profiles.localName(account.id) != nil || !account.displayName.contains("@") { return accountName(account) }
		return label(primary)
	}

	/// Learns names from the Sent folder: each of the user's own addresses is paired with the display
	/// name its sent mail carries, and cached for the next launch. Safe to repeat; it reads local mail.
	func loadNames(for account: Account) {
		guard let core else { return }
		let defaults = UserDefaults.standard
		let addresses = [account.email] + inboxAddresses(of: account.id).map(\.inboxEmail)
		for email in addresses {
			if let cached = defaults.string(forKey: Self.nameKey(email)), knownNames[email.lowercased()] == nil {
				knownNames[email.lowercased()] = cached
			}
		}
		let own = Set(addresses.map { $0.lowercased() })
		let sent = (try? core.messages(accountId: account.id, folder: .role(role: "sent"), offset: 0, limit: 60)) ?? []
		for message in sent {
			let email = message.fromEmail.lowercased()
			let name = message.fromName.trimmingCharacters(in: .whitespaces)
			guard own.contains(email), !name.isEmpty, name.lowercased() != email, knownNames[email] != name else { continue }
			knownNames[email] = name
			defaults.set(name, forKey: Self.nameKey(email))
		}
	}

	/// Starts loading profile pictures for an account and its inboxes (once per launch).
	func loadAvatars(for account: Account) {
		avatars.load(key: AvatarCache.key(account: account.id), account: account, mailboxID: nil, email: account.email)
		for inbox in inboxAddresses(of: account.id) {
			avatars.load(key: AvatarCache.key(account: account.id, mailbox: inbox.id), account: account, mailboxID: inbox.id, email: inbox.inboxEmail)
		}
	}

	// MARK: Brand

	func loadBrand() {
		guard let account else { return }
		let key = "brand.\(account.id)"
		brandName = UserDefaults.standard.string(forKey: key) ?? "Mailflare"
		let id = account.id
		Task {
			guard let json = await Self.fetchBranding(of: account), self.account?.id == id else { return }
			guard let name = json["appName"] as? String else { return }
			brandName = name.isEmpty ? "Mailflare" : name
			UserDefaults.standard.set(brandName, forKey: key)
		}
	}

	/// A server with an active Pro or Team license activates the app for as long as the account is
	/// signed in, so every saved account is asked, not only the one in view.
	func refreshLicenses() {
		license.retain(accountIDs: accountList.map(\.id))
		for account in accountList {
			Task {
				guard let json = await Self.fetchBranding(of: account),
					  let licensed = json["canCustomizeBranding"] as? Bool else { return }
				license.setServerLicensed(licensed, accountID: account.id, brandName: json["appName"] as? String)
			}
		}
	}

	private nonisolated static func fetchBranding(of account: Account) async -> [String: Any]? {
		var parts = URLComponents(string: account.serverUrl.contains("://") ? account.serverUrl : "https://\(account.serverUrl)")
		guard parts?.host != nil, ["http", "https"].contains(parts?.scheme ?? "") else { return nil }
		parts?.path = "/api/branding"; parts?.query = nil; parts?.fragment = nil
		guard let url = parts?.url,
			  let (data, response) = try? await URLSession.shared.data(from: url),
			  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
		return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
	}

	static var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0" }

	/// The address sections the sidebar lists: the chosen inbox only, or all of them.
	var accounts: [Mailbox] { currentInbox.map { [$0] } ?? inboxAddresses }

	private static let roleOrder = ["inbox", "drafts", "sent", "junk", "trash", "archive"]

	/// Folders first, then system mailboxes in Mail's order.
	func children(of account: Mailbox) -> [Mailbox] {
		let kids = mailboxes.filter { $0.parentId == account.id }
		let folders = kids.filter { $0.role == nil }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
		let system = kids.filter { $0.role != nil }.sorted {
			(Self.roleOrder.firstIndex(of: $0.role ?? "") ?? 99) < (Self.roleOrder.firstIndex(of: $1.role ?? "") ?? 99)
		}
		return folders + system
	}

	/// A mailbox of the account in view, or (as `ViewMessageID`) of another account in an inbox view.
	func mailbox(_ id: String) -> Mailbox? {
		let parts = ViewMessageID.split(id)
		guard let account = parts.account else { return mailboxes.first { $0.id == id } }
		return mailboxes(of: account).first { $0.id == parts.message }
	}
	/// Everything in an inbox view is inbox mail, from accounts whose mailboxes are not loaded here.
	func role(of message: MessageSummary) -> String? {
		guard activeViewID != nil, let account = ViewMessageID.split(message.id).account else { return mailbox(message.mailboxId)?.role }
		return mailboxes(of: account).first { $0.id == message.mailboxId }?.role
	}

	func unreadCount(for item: SidebarItem) -> Int {
		switch item {
		case .allInboxes: activeView.map(unreadCount(of:)) ?? inboxUnread
		case .flagged: activeViewID == nil ? flaggedCount : 0
		case .mailbox(let id): mailbox(id).map { $0.role == "drafts" ? 0 : Int($0.unreadEmails) } ?? 0
		case .smartToday: unreadCount(of: .today)
		case .customTab(let id): customTab(id).map(unreadCount(of:)) ?? 0
		default: 0
		}
	}

	/// What a sidebar group narrowed the list to: its inbox, or inside a view, its account and inbox.
	private var focusLabel: String? {
		guard let focus, let owner = accountList.first(where: { $0.id == focus.accountID }) else { return nil }
		if let id = focus.inboxID, let inbox = inboxAddresses(of: owner.id).first(where: { $0.id == id }) {
			return activeView == nil ? label(inbox) : "\(switcherName(owner)) / \(label(inbox))"
		}
		return activeView == nil ? nil : accountName(owner)
	}

	private func scopedTitle(_ base: String, all: String) -> String {
		if let focusLabel { return "\(base) — \(focusLabel)" }
		if showsAllInboxes { return all }
		return currentInbox.map { "\(base) — \(label($0))" } ?? base
	}

	var title: String {
		if let view = activeView {
			let base: String? = switch sidebar {
			case .allDrafts: "Drafts"
			case .allSent: "Sent"
			case .allJunk: "Spam"
			case .allTrash: "Trash"
			case .allArchive: "Archive"
			case .flagged: "Starred"
			case .smartToday: "Today"
			case .mailbox(let id): mailbox(id)?.name
			case .allInboxes: focus == nil ? nil : "Inbox"
			case .customTab(let id): customTab(id)?.name
			case .vips, .remindMe: nil
			}
			let scope = focusLabel ?? view.name
			return base.map { "\($0) — \(scope)" } ?? scope
		}
		switch sidebar {
		case .mailbox(let id):
			guard let box = mailbox(id) else { return "Mailflare" }
			let parent = box.parentId.flatMap(mailbox)?.name ?? ""
			return parent.isEmpty ? box.name : "\(box.name) — \(parent)"
		case .allInboxes: return scopedTitle("Inbox", all: "Inboxes")
		case .vips: return "VIPs"
		case .flagged: return focusLabel.map { "Starred — \($0)" } ?? "Starred"
		case .remindMe: return "Remind Me"
		case .allDrafts: return scopedTitle("Drafts", all: "Drafts")
		case .allSent: return scopedTitle("Sent", all: "Sent")
		case .allJunk: return scopedTitle("Spam", all: "Spam")
		case .allTrash: return scopedTitle("Trash", all: "Trash")
		case .allArchive: return scopedTitle("Archive", all: "Archive")
		case .smartToday: return "Today"
		case .customTab(let id): return customTab(id)?.name ?? "Mailflare"
		}
	}

	/// Whether the list holds only unread mail when it is listed: the unread filter, Today, or a tab
	/// that requires unread mail.
	private var listsUnreadMail: Bool {
		if unreadOnly { return true }
		switch sidebar {
		case .smartToday: return true
		case .customTab(let id):
			guard let tab = customTab(id), tab.matchAll else { return false }
			return tab.activeRules.contains { $0.kind == .unread }
		default: return false
		}
	}

	/// What the list column says under its title. A list of unread mail keeps a message in it after it
	/// is opened (so it does not vanish under the reader), but that message is no longer unread, so the
	/// count is of the unread rows: it goes down with the Inbox's own number as mail is read.
	var subtitle: String {
		if listsUnreadMail { return "\(messages.lazy.filter { !$0.seen }.count) unread" }
		return "\(total) message\(total == 1 ? "" : "s")"
	}

	// MARK: Listing (local store reads; the core keeps it current)

	/// The core folder that backs the sidebar item, or nil for items derived in memory.
	private var folder: Folder? {
		switch sidebar.bloodSource(unified: false, scoped: scopeInbox != nil) {
		case .role: return sidebar.bloodFolderRole.map(scopedFolder)
		case .mailbox:
			guard case .mailbox(let id) = sidebar else { return nil }
			return .mailbox(id: id)
		case .starred: return .starred
		case .inboxScan, .derived: return nil
		}
	}

	private func sidebarStates(_ candidates: [MessageSummary], appending additional: [MessageSummary]) -> [UInt8] {
		bloodSidebarStates(sidebar, messages: candidates, appending: additional, folder: folderContext(),
						   vip: isFromVIP, reminded: hasReminder, customTab: customTab)
	}

	private func sidebarRows(_ candidates: [MessageSummary], unreadOnly: Bool) -> [MessageSummary] {
		bloodSidebarRows(sidebar, messages: candidates, unreadOnly: unreadOnly, folder: folderContext(),
						 vip: isFromVIP, reminded: hasReminder, customTab: customTab)
	}

	private func folderContext() -> (MessageSummary) -> (role: String?, scoped: Bool) {
		let scope = scopeInbox?.id
		var folders: [String: (role: String?, scoped: Bool)] = [:]
		return { [self] message in
			if activeViewID != nil { return (role(of: message), inScope(message)) }
			if let context = folders[message.mailboxId] { return context }
			let box = mailbox(message.mailboxId)
			let context = (role: box?.role, scoped: scope == nil || box?.parentId == scope)
			folders[message.mailboxId] = context
			return context
		}
	}

	private func isFromVIP(_ message: MessageSummary) -> Bool { vips.contains(message.fromEmail.lowercased()) }

	private func hasReminder(_ message: MessageSummary) -> Bool { reminders[message.id] != nil }

	// MARK: Unread mail beyond what is stored

	/// When each folder's unread mail was last read from the server.
	@ObservationIgnored private var unreadFetchedAt: [String: Date] = [:]
	@ObservationIgnored private var unreadTask: Task<Void, Never>?
	/// Unread mail is being read in from the server for the list in view.
	private(set) var isFetchingUnread = false

	/// The store holds the newest mail of each folder, so unread mail further back would be missing
	/// from the unread filter while the sidebar, which counts on the server, includes it. Asks the
	/// server for the unread mail of the folders in view (at most once a minute each), then lists again.
	private func fetchUnreadIfNeeded(_ sources: [(account: String, folder: Folder)]) {
		guard unreadOnly, let core else { return }
		let now = Date()
		let due = sources.filter { now.timeIntervalSince(unreadFetchedAt["\($0.account)|\($0.folder)"] ?? .distantPast) > 60 }
		guard !due.isEmpty else { return }
		for source in due { unreadFetchedAt["\(source.account)|\(source.folder)"] = now }
		let context = listContext
		unreadTask?.cancel()
		isFetchingUnread = true
		unreadTask = Task { [weak self] in
			var fetched: UInt32 = 0
			for source in due where !Task.isCancelled {
				fetched += (try? await core.fetchUnread(accountId: source.account, folder: source.folder)) ?? 0
			}
			guard let self, !Task.isCancelled else { return }
			self.isFetchingUnread = false
			if fetched > 0 {
				self.invalidateCaches(accounts: Set(due.map { $0.account }))
				if self.listContext == context { self.reload() }
			}
		}
	}

	// MARK: Search

	/// What the server found for a search, kept beside the stored mail it was found beyond.
	@ObservationIgnored private var serverHits: (account: String, query: String, list: [MessageSummary])?
	@ObservationIgnored private var searchRequest: UInt64 = 0
	@ObservationIgnored private var searchTask: Task<Void, Never>?
	@ObservationIgnored private var serverSearchTask: Task<Void, Never>?
	@ObservationIgnored private var pendingServerQuery = false
	@ObservationIgnored private var localSearchGeneration: UInt64 = 0
	@ObservationIgnored private var localSearchToken: UInt64 = 0
	@ObservationIgnored private var localSearchKey: BloodLocalSearchKey?
	@ObservationIgnored private var localSearchResults: [String: [MessageSummary]]?
	@ObservationIgnored private var localSearchWorker: Task<[String: [MessageSummary]], Error>?
	/// The server is being asked about the search in the box.
	private(set) var isSearchingServer = false

	/// The search box changed. Stored mail is searched at once, as the keystroke lands (several in
	/// one turn of the run loop make one search); the server is asked when typing pauses, and only
	/// when what is stored here does not already fill a screen.
	func searchChanged() {
		searchTask?.cancel()
		serverSearchTask?.cancel()
		searchRequest &+= 1
		let q = searchText.trimmingCharacters(in: .whitespaces)
		if serverHits?.query != q || serverHits?.account != accountID { serverHits = nil }
		isSearchingServer = false
		pendingServerQuery = !q.isEmpty
		searchTask = Task { [weak self] in
			await Task.yield()
			guard !Task.isCancelled else { return }
			self?.reload()
		}
	}

	private func localSearchSnapshot(_ query: String, core: MailCore) -> [String: [MessageSummary]]? {
		let key = makeLocalSearchKey(query)
		if key == localSearchKey { return localSearchResults }
		localSearchWorker?.cancel()
		localSearchToken &+= 1
		let token = localSearchToken
		localSearchKey = key
		localSearchResults = nil
		let limit = mf_local_search_limit()
		let worker = Task.detached(priority: .userInitiated) { try fetchLocalSearch(core: core, key: key, limit: limit) }
		localSearchWorker = worker
		Task { [weak self] in
			let result = await worker.result
			guard let self, self.localSearchToken == token, self.localSearchKey == key,
				  self.makeLocalSearchKey(self.searchText.trimmingCharacters(in: .whitespaces)) == key else { return }
			self.localSearchWorker = nil
			switch result {
			case .success(let rows):
				self.localSearchResults = rows
				self.reload()
			case .failure(let error):
				self.localSearchKey = nil
				self.banner = describe(error)
			}
		}
		return nil
	}

	private func makeLocalSearchKey(_ query: String) -> BloodLocalSearchKey {
		let available = Set(accountList.map(\.id))
		let ids = loadView?.accountIDs.filter(available.contains) ?? [accountID]
		return BloodLocalSearchKey(query: query, accounts: ids, generation: localSearchGeneration)
	}

	private func scheduleServerSearch(_ query: String, core: MailCore) {
		guard pendingServerQuery else { return }
		pendingServerQuery = false
		let limit = mf_server_search_limit(UInt64(query.count), activeView != nil, UInt64(messages.count))
		guard limit > 0 else { return }
		let request = searchRequest
		let id = accountID
		serverSearchTask = Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(450))
			guard let self, !Task.isCancelled, self.accountID == id, self.activeView == nil else { return }
			self.isSearchingServer = true
			let found = try? await core.searchServer(accountId: id, query: query, limit: limit)
			guard !Task.isCancelled else { return }
			self.isSearchingServer = false
			let disposition = mf_search_result(request, self.searchRequest, self.accountID == id && self.activeView == nil,
											   self.searchText.trimmingCharacters(in: .whitespaces) == query,
											   UInt64(found?.count ?? 0))
			if disposition == 2, let found {
				self.serverHits = (id, query, found)
				self.invalidateCaches(accounts: [id])
				self.reload()
			}
		}
	}

	func reload() {
		guard let core, account != nil else { return }
		resetOlderIfListChanged()
		let id = accountID
		let q = searchText.trimmingCharacters(in: .whitespaces)
		var local: [String: [MessageSummary]] = [:]
		if q.isEmpty {
			serverHits = nil
			localSearchToken &+= 1
			localSearchWorker?.cancel()
			localSearchWorker = nil
			localSearchKey = nil
			localSearchResults = nil
		} else {
			guard let snapshot = localSearchSnapshot(q, core: core) else { return }
			local = snapshot
		}
		if activeView != nil {
			reloadView(query: q, localSearch: local)
			scheduleServerSearch(q, core: core)
			return
		}
		var list: [MessageSummary]
		var count: Int?
		let folder = self.folder
		do {
			switch mf_listing_mode(!q.isEmpty, sidebar == .remindMe, unreadOnly, folder != nil) {
			case 1:
				let localRows = local[id] ?? []
				// What the server found beyond what is stored here follows, newest first with the rest.
				if let hits = serverHits, hits.account == id, hits.query == q {
					list = bloodMailboxRows(localRows, appending: hits.list, states: sidebarStates(localRows, appending: hits.list),
											unreadOnly: unreadOnly, order: .newest, duplicates: .omitLocalMatches(localRows.count))
				} else {
					list = sidebarRows(localRows, unreadOnly: unreadOnly)
				}
			case 2:
				let reminded = reminders.keys.compactMap { try? core.messageSummary(accountId: id, messageId: $0) }
				list = bloodMailboxRows(reminded, states: bloodCandidateStates(reminded, matching: inScope),
										unreadOnly: unreadOnly, order: .newest)
			case 3:
				guard let folder else { return }
				// Unread mail is asked of the store (and, once, of the server), not found by scanning the
				// newest rows: the unread count counts mail older than anything stored here.
				let unread = try core.unreadMessages(accountId: id, folder: folder, limit: 1000)
				list = sidebarRows(unread, unreadOnly: true)
				fetchUnreadIfNeeded([(id, folder)])
			case 4:
				guard let folder else { return }
				let page = try fetch(id, folder, limit: UInt32(pageLimit))
				list = page.list
				count = page.count
			default:
				// Derived or filtered views scan a wide local window of the right folder.
				let source = folder ?? (sidebar == .flagged ? .starred : scopedFolder("inbox"))
				let candidates = try fetch(id, source, limit: scanLimit).list
				list = sidebarRows(candidates, unreadOnly: unreadOnly)
			}
		} catch {
			banner = describe(error)
			return
		}
		list = keepingOpened(list)
		if messages != list { messages = list }
		let newTotal = count ?? list.count
		if total != newTotal { total = newTotal }
		// Only a plain folder pages; search, filters and lists worked out in memory do not.
		let pages = mf_list_can_page(!q.isEmpty, unreadOnly, sidebar == .remindMe)
		setOlderSources(pages ? folder.map { [OlderSource(account: id, folder: $0)] } ?? [] : [])
		applyDeferredSelection()
		scheduleServerSearch(q, core: core)
	}

	// MARK: Opened mail stays listed

	/// Unread mail opened from the list, as it was listed (unread), by the id it is listed under.
	@ObservationIgnored private var opened: [String: MessageSummary] = [:]
	@ObservationIgnored private var openedContext = ""
	@ObservationIgnored private var deferredSelection: (removed: String, replacement: String?, context: String)?

	/// What the list is of: the same context keeps the opened mail, any other forgets it.
	private var listContext: String {
		"\(sidebar)|\(activeViewID ?? "")|\(scopeID ?? "")|\(String(describing: focus))|\(account?.id ?? "")|\(searchText)|\(unreadOnly)"
	}

	/// A list of unread mail (Today, a tab with an unread rule, the unread filter) would lose a message
	/// the moment it is read, and the reader with it. So mail opened from the list stays in it, as it
	/// was, until the list is of something else or is opened again. Mail that left for another reason
	/// (moved, archived, deleted) stays gone.
	private func keepingOpened(_ list: [MessageSummary]) -> [MessageSummary] {
		let context = listContext
		if context != openedContext { opened.removeAll(); openedContext = context }
		guard !opened.isEmpty, let core else { return list }
		var list = list
		let listed = Set(list.map(\.id))
		for (id, old) in opened {
			let (account, raw) = owner(of: id)
			guard !listed.contains(id), let now = try? core.messageSummary(accountId: account, messageId: raw),
				  now.seen, now.mailboxId == old.mailboxId else { opened[id] = nil; continue }
			// Shown as it is now (read), so the row loses its unread mark but stays where it was.
			var kept = now
			kept.id = id
			list.insert(kept, at: list.firstIndex { $0.receivedAt < old.receivedAt } ?? list.count)
		}
		return list
	}

	/// The view lists what "All Inboxes" does, across its inboxes: the same sidebar item, read from
	/// each account's local store through the shared list cache, merged newest first. Each message id
	/// carries its account (`ViewMessageID`).
	private func reloadView(query q: String, localSearch: [String: [MessageSummary]]) {
		guard let view = loadView else { return }
		let item = sidebar

		/// Whether `box` of `account` is inside one of the view's inboxes.
		func inView(_ account: String, _ box: Mailbox) -> Bool { Self.isMember(box, of: account, in: view) }
		func matching(_ account: String, _ candidates: [MessageSummary]) -> [MessageSummary] {
			let boxes = Dictionary(mailboxes(of: account).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
			return bloodSidebarRows(item, messages: candidates, compositeMailbox: true, folder: { message in
				guard let box = boxes[message.mailboxId], inView(account, box) else { return (nil, false) }
				return (box.role, true)
			}, customTab: customTab)
		}

		let role = item.bloodFolderRole
		let source = item.bloodSource(unified: true, scoped: false)
		// Role folders and single folders are paged from the store; the rest scan a wide window.
		var paged: [(account: String, folder: Folder)] = []
		var scanned: [(account: String, folder: Folder)] = []
		for account in view.accountIDs where accountList.contains(where: { $0.id == account }) {
			switch source {
			case .starred: scanned.append((account, .starred))
			case .inboxScan:
				for box in mailboxes(of: account) where box.role == "inbox" && inView(account, box) { scanned.append((account, .mailbox(id: box.id))) }
			case .mailbox:
				guard case .mailbox(let id) = item else { continue }
				let parts = ViewMessageID.split(id)
				if parts.account == account { paged.append((account, .mailbox(id: parts.message))) }
			case .role:
				for box in mailboxes(of: account) where box.role == role && inView(account, box) { paged.append((account, .mailbox(id: box.id))) }
			case .derived: break
			}
		}

		let filtered = !mf_list_can_page(!q.isEmpty, unreadOnly, !scanned.isEmpty)
		var list: [MessageSummary] = []
		var count = 0
		do {
			if !q.isEmpty {
				for account in view.accountIDs where accountList.contains(where: { $0.id == account }) {
					list += matching(account, localSearch[account] ?? []).map { tag($0, account) }
				}
			} else {
				for source in paged {
					if unreadOnly, let core {
						list += try core.unreadMessages(accountId: source.account, folder: source.folder, limit: 1000).map { tag($0, source.account) }
						continue
					}
					let page = try fetch(source.account, source.folder, limit: filtered ? scanLimit : UInt32(pageLimit))
					list += page.list.map { tag($0, source.account) }
					count += page.count
				}
				if unreadOnly { fetchUnreadIfNeeded(paged) }
				for source in scanned {
					let candidates = try fetch(source.account, source.folder, limit: scanLimit).list
					list += matching(source.account, candidates).map { tag($0, source.account) }
				}
			}
		} catch {
			banner = describe(error)
			return
		}
		list = bloodMailboxRows(list, unreadOnly: unreadOnly, order: .newest, limit: filtered ? nil : pageLimit)
		list = keepingOpened(list)
		if messages != list { messages = list }
		let newTotal = filtered ? list.count : count
		if total != newTotal { total = newTotal }
		setOlderSources(filtered || !q.isEmpty ? [] : paged.map { OlderSource(account: $0.account, folder: $0.folder) })
		applyDeferredSelection()
	}

	private func tag(_ message: MessageSummary, _ account: String) -> MessageSummary {
		var tagged = message
		tagged.id = ViewMessageID.make(account: account, message: message.id)
		return tagged
	}

	// MARK: Local reads, shared

	/// What the local store returned for a folder, kept until mail changes. Every list (an inbox on its
	/// own, an inbox view, the sidebar counts) reads through these, so a folder already read for one is
	/// not read again for another. Nothing here touches the network: syncing fills the store.
	@ObservationIgnored private var listCache: [BloodMailCacheKey: BloodMailCacheEntry] = [:]
	@ObservationIgnored private var listCacheAccess: Int64 = 0
	@ObservationIgnored private var mailboxCache: [String: [Mailbox]] = [:]

	private func invalidateCaches(accounts: Set<String>? = nil) {
		mailRevision += 1
		dropCaches(accounts: accounts)
	}

	private func dropCaches(accounts: Set<String>? = nil) {
		if let accounts {
			tabCounts = tabCounts.filter { $0.key.accounts.isDisjoint(with: accounts) }
			listCache = listCache.filter { !accounts.contains($0.key.account) }
			for account in accounts { mailboxCache.removeValue(forKey: account) }
			if let localSearchKey, !accounts.isDisjoint(with: localSearchKey.accounts) { localSearchGeneration &+= 1 }
		} else {
			localSearchGeneration &+= 1
			tabCounts.removeAll()
			listCache.removeAll()
			listCacheAccess = 0
			mailboxCache.removeAll()
		}
	}

	private struct PendingRefresh {
		var mailboxes = false
		var list = false
		var names = false
		/// Accounts whose inbox goes to the notifier, after the mailboxes are read again.
		var newMail: Set<String> = []
	}
	/// What the next coalesced refresh re-reads; nil when none is scheduled.
	@ObservationIgnored private var pendingRefresh: PendingRefresh?

	/// Core events come in bursts (a sync reports mailboxes, then messages, then its end, for each
	/// account), and each one used to re-read the store on the main thread and redraw the list and
	/// sidebar. Caches are dropped at once, so direct reads stay current; the re-reads and the
	/// sidebar's recount (`mailRevision`) run once for the whole burst.
	private func scheduleRefresh(mailboxes: Bool = false, list: Bool = false, names: Bool = false,
								 newMailOf account: String? = nil, changedAccount: String? = nil) {
		dropCaches(accounts: changedAccount.map { Set([$0]) })
		let scheduled = pendingRefresh != nil
		var pending = pendingRefresh ?? PendingRefresh()
		let incoming: UInt8 = (mailboxes ? 1 : 0) | (list ? 2 : 0) | (names ? 4 : 0)
		let existing: UInt8 = (pending.mailboxes ? 1 : 0) | (pending.list ? 2 : 0) | (pending.names ? 4 : 0)
		let effects = mf_refresh_effects(scheduled, existing, incoming)
		pending.mailboxes = effects & 1 != 0
		pending.list = effects & 2 != 0
		pending.names = effects & 4 != 0
		if let account { pending.newMail.insert(account) }
		pendingRefresh = pending
		guard effects & 8 != 0 else { return }
		Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(50))
			guard let self, let pending = self.pendingRefresh else { return }
			self.pendingRefresh = nil
			self.mailRevision += 1
			if pending.mailboxes { self.refreshMailboxes() }
			if pending.names, let current = self.account { self.loadNames(for: current) }
			for id in pending.newMail { self.checkNewMail(accountID: id) }
			if pending.list { self.reload() }
		}
	}

	private func fetch(_ accountID: String, _ folder: Folder, limit: UInt32) throws -> (list: [MessageSummary], count: Int) {
		guard let core else { return ([], 0) }
		let key = BloodMailCacheKey(account: accountID, folder: folder)
		listCacheAccess &+= 1
		if var hit = listCache[key], hit.limit >= limit {
			hit.lastUse = listCacheAccess
			listCache[key] = hit
			return (Array(hit.list.prefix(Int(limit))), hit.count)
		}
		let list = try core.messages(accountId: accountID, folder: folder, offset: 0, limit: limit)
		let count = Int(try core.messageCount(accountId: accountID, folder: folder))
		listCache[key] = BloodMailCacheEntry(limit: limit, list: list, count: count, lastUse: listCacheAccess)
		bloodPruneCache(&listCache, retaining: key)
		return (list, count)
	}

	/// Any saved account's mailboxes: the account in view from memory, the others from the store once.
	func mailboxes(of accountID: String) -> [Mailbox] {
		if accountID == account?.id { return mailboxes }
		if let cached = mailboxCache[accountID] { return cached }
		let loaded = overlayingFolderChanges((try? core?.mailboxes(accountId: accountID)) ?? [], accountID: accountID)
		mailboxCache[accountID] = loaded
		return loaded
	}

	// MARK: Loading older mail

	/// A folder the list pages through, in one account.
	struct OlderSource {
		var account: String
		var folder: Folder
	}

	/// Where older mail for the list in view can come from once the local store runs out. Empty for
	/// lists worked out in memory (search, filters, smart lists), which have nothing to page.
	private(set) var olderSources: [OlderSource] = []
	/// Older mail is being read in from the server.
	private(set) var isLoadingMore = false
	/// The server had nothing older for this list.
	private(set) var reachedEnd = false
	/// The last attempt to read older mail failed; it is tried again only when asked (Retry).
	private(set) var loadMoreFailed = false
	/// The list the state above belongs to (`listContext`); another list starts it over.
	@ObservationIgnored private var olderContext = ""

	/// Whether there is more of the list to show: further down the local store, or on the server.
	var canLoadMore: Bool { messages.count < total || (!reachedEnd && !olderSources.isEmpty) }

	/// The list is empty for now but mail is on its way, so it shows placeholder rows, not "No Messages".
	var isAwaitingMail: Bool { messages.isEmpty && (isSyncing || isLoadingMore || isFetchingUnread || (canLoadMore && !loadMoreFailed)) }

	/// Starts the older-mail state over when the list is of something else.
	private func resetOlderIfListChanged() {
		let context = listContext
		guard context != olderContext else { return }
		olderContext = context
		olderTask?.cancel(); olderTask = nil
		isLoadingMore = false; reachedEnd = false; loadMoreFailed = false
	}

	/// How many messages the server says a folder holds, when the mailboxes say.
	private func serverTotal(_ source: OlderSource) -> Int? {
		let boxes = mailboxes(of: source.account)
		switch source.folder {
		case .mailbox(let id): return boxes.first { $0.id == id }.map { Int($0.totalEmails) }
		case .role(let role): return boxes.filter { $0.role == role }.reduce(0) { $0 + Int($1.totalEmails) }
		case .starred: return nil
		}
	}

	/// Sets where older mail comes from after a reload, leaving out folders the store already holds
	/// in full, and fetches at once when the list came up empty.
	private func setOlderSources(_ sources: [OlderSource]) {
		olderSources = sources.filter { source in
			guard let server = serverTotal(source) else { return true }
			let local = (try? fetch(source.account, source.folder, limit: 1).count) ?? 0
			return local < server
		}
		if messages.isEmpty { Task { [weak self] in self?.fetchOlder() } }
	}

	/// Keeps the list ahead of the reader, given how many listed rows are below the viewport and how
	/// many rows a screen holds. The next local page is added while a couple of screens are left, which
	/// is instant. Older mail is asked of the server sooner, while several screens of local mail are
	/// still unread, because some servers take seconds to answer.
	func loadMore(rowsBelow: Int, screenRows: Int) {
		let listed = Int64(messages.count)
		let total = Int64(self.total)
		let rowsBelow = Int64(rowsBelow)
		let screenRows = Int64(screenRows)
		let growth = mf_page_growth(rowsBelow, screenRows, listed, total, Int64(pageLimit))
		if growth > 0 {
			// Geometric, so a store holding thousands of messages is not re-read in many small steps.
			pageLimit += Int(growth)
			reload()
		}
		if mf_should_fetch_older(rowsBelow, screenRows, listed, total) { fetchOlder() }
	}

	/// Reads older mail of every source from the server in the background. The list grows from the
	/// store as it is scrolled; the spinner below the last row shows only if the reader gets there first.
	private func fetchOlder() {
		guard let core, !isLoadingMore, !reachedEnd, !loadMoreFailed, !olderSources.isEmpty else { return }
		let sources = olderSources, context = listContext, before = total
		isLoadingMore = true
		olderTask = Task { [weak self] in
			// Sources in different accounts don't wait on each other.
			let results = await withTaskGroup(of: UInt32?.self) { group in
				for source in sources {
					group.addTask { try? await core.fetchOlder(accountId: source.account, folder: source.folder) }
				}
				return await group.reduce(into: [UInt32?]()) { $0.append($1) }
			}
			guard let self, !Task.isCancelled, self.olderContext == context else { return }
			let fetched = results.reduce(0) { $0 + ($1 ?? 0) }
			self.olderTask = nil
			self.isLoadingMore = false
			switch mf_older_outcome(UInt64(fetched), results.contains(where: { $0 == nil })) {
			case 1:
				self.invalidateCaches(accounts: Set(sources.map(\.account)))
				self.reload()
				// Rows the store already held: nothing older came, so don't ask again.
				if self.total <= before { self.reachedEnd = true }
			case 2:
				self.loadMoreFailed = true
			default:
				self.reachedEnd = true
			}
		}
	}

	/// Tries again after reading older mail failed.
	func retryLoadMore() {
		loadMoreFailed = false
		fetchOlder()
	}

	func sidebarChanged() {
		pageLimit = pageSize
		reload()
	}

	/// Re-derives `adaptColors` for the selected sender: their own choice, else the Settings default.
	func refreshAdaptColors() {
		adaptColors = MessageAppearance.adapts(sender: selectedMessage?.fromEmail ?? "")
	}

	func toggleAdaptColors() {
		adaptColors.toggle()
		if let sender = selectedMessage?.fromEmail { MessageAppearance.setAdapts(adaptColors, sender: sender) }
	}

	var selectedMessage: MessageSummary? { selectedID.flatMap { id in messages.first { $0.id == id } } }

	/// Whether Reply All would reach anyone beyond Reply: the reply target (Reply-To, else the
	/// sender) and every To/Cc recipient, less this account's own addresses, come to more than one.
	/// False until the body has loaded.
	var canReplyAll: Bool {
		guard let detail, detail.summary.id == selectedID else { return false }
		let mine = Set(identities(forAccount: owner(of: detail.summary.id).account).map { $0.email.lowercased() })
		let target = detail.replyTo.isEmpty ? [detail.summary.fromEmail] : detail.replyTo.map(\.email)
		let everyone = target + (detail.to + detail.cc).map(\.email)
		return Set(everyone.map { $0.lowercased() }).subtracting(mine).count > 1
	}

	// MARK: Selection and body

	func select(_ id: String?) {
		multiSelection = []
		guard id != selectedID else { return }
		selectedID = id
		detail = nil
		refreshAdaptColors()
		detailTask?.cancel()
		markReadTask?.cancel()
		guard let id, let core else { return }
		prefetchNeighbors(of: id)
		if let m = messages.first(where: { $0.id == id }), !m.seen {
			if openedContext != listContext { opened.removeAll(); openedContext = listContext }
			opened[id] = m
			scheduleMarkRead(id)
		}
		let (acct, raw) = owner(of: id)
		if let cached = try? core.cachedMessage(accountId: acct, messageId: raw) { detail = Self.tagged(cached, id: id); return }
		detailTask = Task { [weak self] in
			do {
				let d = try await core.loadMessage(accountId: acct, messageId: raw)
				if !Task.isCancelled, self?.selectedID == id { self?.detail = Self.tagged(d, id: id) }
			} catch { if !Task.isCancelled { self?.banner = describe(error) } }
		}
	}

	/// Reads the bodies of the messages around the one opened, once the reader pauses, so moving to
	/// the next or previous one finds them already on this Mac.
	@ObservationIgnored private var prefetchTask: Task<Void, Never>?

	private func prefetchNeighbors(of id: String) {
		prefetchTask?.cancel()
		prefetchTask = Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(150))
			guard let self, !Task.isCancelled, let core = self.core,
				  let index = self.messages.firstIndex(where: { $0.id == id }) else { return }
			var byAccount: [String: [String]] = [:]
			for message in self.messages[max(0, index - 1)...min(self.messages.count - 1, index + 4)] where message.id != id {
				let (account, raw) = self.owner(of: message.id)
				byAccount[account, default: []].append(raw)
			}
			for (account, ids) in byAccount { try? await core.prefetchBodies(accountId: account, messageIds: ids) }
		}
	}

	/// Changes how much mail of each folder the core keeps (and fills toward) on this Mac.
	func setOfflineDepth(_ depth: Int) {
		core?.setOfflineDepth(depth: UInt32(clamping: depth))
	}

	// MARK: Multiple selection

	/// Shift click: everything between the anchor and `id`.
	func extendSelection(to id: String) {
		let anchor = selectedID.flatMap { anchor in messages.firstIndex { $0.id == anchor } } ?? -1
		let target = messages.firstIndex { $0.id == id } ?? -1
		let start = Int(mf_selection_range_start(Int64(anchor), Int64(target)))
		guard start >= 0 else { select(id); return }
		let end = Int(mf_selection_range_end(Int64(anchor), Int64(target)))
		multiSelection = Set(messages[start...end].map(\.id))
	}

	/// Command click: adds `id` to the picked messages, or takes it out.
	func toggleSelection(of id: String) {
		var picked = multiSelection.isEmpty ? Set(selectedID.map { [$0] } ?? []) : multiSelection
		if picked.contains(id) { picked.remove(id) } else { picked.insert(id) }
		switch picked.count {
		case 0: select(nil)
		case 1: select(picked.first)
		default: multiSelection = picked
		}
	}

	/// The messages an action from the list applies to: the picked ones when `id` is among them.
	func actionIDs(for id: String) -> [String] {
		multiSelection.contains(id) ? messages.map(\.id).filter(multiSelection.contains) : [id]
	}

	/// Runs `work` once per account for these messages, then refreshes and keeps a sensible selection.
	private func bulk(_ ids: [String], _ work: (_ account: String, _ raw: [String]) throws -> Void) {
		guard !ids.isEmpty else { return }
		let byAccount = bloodActionBatches(ids.map(owner(of:)))
		let next = ids.count == 1 ? nextSelection(after: ids[0]) : nil
		attempt(accounts: Set(byAccount.map { $0.account })) {
			for (account, raw) in byAccount { try work(account, raw) }
		}
		reload()
		refreshMailboxes()
		multiSelection = []
		if let current = selectedID { retainSelection(afterRemoving: current, replacement: next) }
	}

	func move(ids: [String], to box: Mailbox) {
		bulk(ids) { account, raw in _ = try core?.moveMessages(accountId: account, messageIds: raw, target: .mailbox(id: box.id)) }
	}

	/// The custom folders these messages can be moved to: those of the address that holds them, since
	/// a server refuses a move into another address's folder. Empty when the messages are not all of
	/// one address. A folder that already holds them all is left out.
	func moveTargets(for ids: [String]) -> [Mailbox] {
		var owners = Set<[String]>()
		var current = Set<String>()
		for message in messages where ids.contains(message.id) {
			let account = owner(of: message.id).account
			guard let parent = mailboxes(of: account).first(where: { $0.id == message.mailboxId })?.parentId else { return [] }
			owners.insert([account, parent])
			current.insert(message.mailboxId)
		}
		guard owners.count == 1, let found = owners.first else { return [] }
		return customFolders(of: found[0])
			.filter { $0.parentId == found[1] && !$0.id.hasPrefix(Self.pendingPrefix) && !(current.count == 1 && current.contains($0.id)) }
	}

	// MARK: Conversation

	/// The other messages of a message's thread stored on this Mac, oldest first, from the inbox,
	/// Sent, Archive and custom folders. Drafts, Spam and Trash are left out. Ids are the account's own.
	func conversation(for message: MessageSummary) -> [MessageSummary] {
		_ = mailRevision
		let (account, raw) = owner(of: message.id)
		guard !message.threadId.isEmpty else { return [] }
		let custom = mailboxes(of: account).filter { $0.role == nil && $0.parentId != nil && !$0.id.hasPrefix(Self.pendingPrefix) }
		let folders: [Folder] = ["inbox", "sent", "archive"].map { .role(role: $0) } + custom.map { .mailbox(id: $0.id) }
		let candidates = folders.flatMap { (try? fetch(account, $0, limit: scanLimit).list) ?? [] }
		let states = bloodCandidateStates(candidates) { $0.threadId == message.threadId && $0.id != raw }
		return bloodMailboxRows(candidates, states: states, order: .oldest, duplicates: .firstOnly)
	}

	/// Whether a message of `conversation(for:)` is one the account sent.
	func isSent(_ message: MessageSummary, inConversationOf listed: MessageSummary) -> Bool {
		mailboxes(of: owner(of: listed.id).account).first { $0.id == message.mailboxId }?.role == "sent"
	}

	/// The body of a message of `conversation(for:)`, from this Mac or else the server.
	func conversationBody(_ message: MessageSummary, of listed: MessageSummary) async throws -> MessageDetail? {
		guard let core else { return nil }
		let account = owner(of: listed.id).account
		if let cached = try? core.cachedMessage(accountId: account, messageId: message.id) { return cached }
		return try await core.loadMessage(accountId: account, messageId: message.id)
	}

	func archive(ids: [String]) { moveToRole(ids, "archive") }
	func junk(ids: [String]) { moveToRole(ids, "junk") }
	private func moveToRole(_ ids: [String], _ role: String) {
		bulk(ids) { account, raw in _ = try core?.moveMessages(accountId: account, messageIds: raw, target: .role(role: role)) }
	}
	func trash(ids: [String]) {
		bulk(ids) { account, raw in _ = try core?.deleteMessages(accountId: account, messageIds: raw) }
	}
	/// Flags them all, or unflags them all when each is already flagged.
	func toggleFlag(ids: [String]) {
		let flagged = bloodToggleBatch(ids.map { id in messages.first { $0.id == id }?.flagged ?? false })
		bulk(ids) { account, raw in try core?.setFlagged(accountId: account, messageIds: raw, flagged: flagged) }
	}
	/// Marks them all read, or all unread when each is already read.
	func toggleRead(ids: [String]) {
		let read = bloodToggleBatch(ids.map { id in messages.first { $0.id == id }?.seen ?? true })
		bulk(ids) { account, raw in try core?.setSeen(accountId: account, messageIds: raw, seen: read) }
		if read { for id in ids { notifier.clear(messageID: owner(of: id).message) } }
	}

	/// AI summaries by listed-message id, loaded from the core's database or just made.
	var summaries: [String: String] = [:]
	/// The message being summarized, and why the last attempt failed.
	var summarizingID: String?
	var summaryError: String?

	func loadSavedSummary(for id: String) {
		summaryError = nil
		let (acct, raw) = owner(of: id)
		if let saved = (try? core?.aiSummary(accountId: acct, messageId: raw)) ?? nil { summaries[id] = saved }
	}

	/// Summarizes the open message with the AI provider and saves the result with the message.
	func summarizeSelected() {
		guard summarizingID == nil, let detail, let id = selectedID, detail.summary.id == id, let client = ai.client else { return }
		summarizingID = id
		summaryError = nil
		let subject = detail.summary.subject, from = detail.summary.sender.formatted
		let text = PreviewText.plain(detail.html)
		let (acct, raw) = owner(of: id)
		Task { [weak self] in
			do {
				let result = try await AISummarizer.summarize(client: client, subject: subject, from: from, text: text)
				try? self?.core?.saveAiSummary(accountId: acct, messageId: raw, text: result)
				self?.summaries[id] = result
			} catch { self?.summaryError = error.localizedDescription }
			self?.summarizingID = nil
		}
	}

	/// Marks an opened message read as the Reading setting says: at once, after a delay, or never.
	private func scheduleMarkRead(_ id: String) {
		let delay = ReadingSettings.markReadDelay
		if delay == 0 { setRead(id, true); return }
		guard delay > 0 else { return }
		markReadTask = Task { [weak self] in
			try? await Task.sleep(for: .seconds(delay))
			if !Task.isCancelled, self?.selectedID == id { self?.setRead(id, true) }
		}
	}

	// MARK: Actions (the core applies locally at once and replays them to the server)

	private func attempt(accounts: Set<String>, _ work: () throws -> Void) {
		invalidateCaches(accounts: accounts)
		do { try work() } catch { banner = describe(error) }
	}

	private func nextSelection(after id: String) -> String? {
		let current = messages.firstIndex { $0.id == id } ?? -1
		let next = Int(mf_selection_neighbor(Int64(current), Int64(messages.count)))
		return next >= 0 ? messages[next].id : nil
	}

	/// Runs a change that may remove the message from the current list, keeping a sensible selection.
	private func leaving(_ id: String, _ work: () throws -> Void) {
		let next = nextSelection(after: id)
		attempt(accounts: [owner(of: id).account], work)
		reload()
		refreshMailboxes()
		retainSelection(afterRemoving: id, replacement: next)
	}

	private func retainSelection(afterRemoving id: String, replacement: String?) {
		guard selectedID == id else { return }
		if localSearchWorker != nil {
			deferredSelection = (id, replacement, listContext)
		} else if !messages.contains(where: { $0.id == id }) {
			selectedID = nil; detail = nil
			select(replacement)
		}
	}

	private func applyDeferredSelection() {
		guard let deferred = deferredSelection else { return }
		deferredSelection = nil
		guard deferred.context == listContext else { return }
		retainSelection(afterRemoving: deferred.removed, replacement: deferred.replacement)
	}

	func setRead(_ id: String, _ read: Bool) {
		let (acct, raw) = owner(of: id)
		attempt(accounts: [acct]) { try core?.setSeen(accountId: acct, messageIds: [raw], seen: read) }
		if read { notifier.clear(messageID: raw) }
		reload(); refreshMailboxes()
	}

	func toggleFlag(_ id: String) {
		guard let m = messages.first(where: { $0.id == id }) else { return }
		let (acct, raw) = owner(of: id)
		leaving(id) { try core?.setFlagged(accountId: acct, messageIds: [raw], flagged: !m.flagged) }
	}

	func move(_ id: String, to box: Mailbox) {
		let (acct, raw) = owner(of: id)
		leaving(id) { _ = try core?.moveMessages(accountId: acct, messageIds: [raw], target: .mailbox(id: box.id)) }
	}

	func archive(_ id: String) { moveToRole(id, "archive") }
	func junk(_ id: String) { moveToRole(id, "junk") }
	private func moveToRole(_ id: String, _ role: String) {
		let (acct, raw) = owner(of: id)
		leaving(id) { _ = try core?.moveMessages(accountId: acct, messageIds: [raw], target: .role(role: role)) }
	}
	/// Moves to Trash, or deletes permanently from Trash and Drafts.
	func trash(_ id: String) {
		let (acct, raw) = owner(of: id)
		leaving(id) { _ = try core?.deleteMessages(accountId: acct, messageIds: [raw]) }
	}

	// VIPs and reminders live on this Mac only; the server has no such concept.

	func toggleVIP(_ address: EmailAddress) {
		let e = address.email.lowercased()
		if vips.contains(e) { vips.remove(e) } else { vips.insert(e) }
		UserDefaults.standard.set(Array(vips), forKey: "vips")
		if sidebar == .vips { reload() }
	}

	func isVIP(_ address: EmailAddress?) -> Bool { address.map { vips.contains($0.email.lowercased()) } ?? false }

	/// Senders blocked on this Mac: their mail is moved to Spam when blocked.
	private(set) var blockedSenders: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "blockedSenders") ?? [])

	/// Blocks `address` and moves its messages in the list to Spam.
	func block(_ address: EmailAddress, messageID: String) {
		let email = address.email.lowercased()
		blockedSenders.insert(email)
		UserDefaults.standard.set(Array(blockedSenders), forKey: "blockedSenders")
		let ids = messages.filter { $0.fromEmail.lowercased() == email && role(of: $0) != "junk" }.map(\.id)
		for id in ids where id != messageID { junk(id) }
		junk(messageID)
		banner = "Blocked \(address.display)"
	}

	func remind(_ id: String, at date: Date?) {
		reminders[id] = date
		if date == nil { reminders.removeValue(forKey: id) }
		UserDefaults.standard.set(reminders.mapValues(\.timeIntervalSince1970), forKey: "reminders")
		if sidebar == .remindMe { reload() }
	}

	// MARK: Compose

	/// The message whose raw source is open in the Original Message popup.
	var original: MessageSummary?

	/// The raw message (headers and MIME body) and the cached file it came from. The core's
	/// attachment download takes `<message id>#raw` for this: the server's own blob on JMAP, a full
	/// fetch over IMAP.
	func loadOriginal(_ id: String) async throws -> (source: String, path: String) {
		guard let core else { throw CoreError.InvalidInput(message: "No account is open.") }
		let (acct, raw) = owner(of: id)
		let blob = Attachment(blobId: "\(raw)#raw", name: "original-\(raw).eml", mimeType: "message/rfc822", size: 0)
		let path = try await core.downloadAttachment(accountId: acct, attachment: blob)
		let data = try Data(contentsOf: URL(fileURLWithPath: path))
		return (String(decoding: data, as: UTF8.self), path)
	}

	/// A message put away with the composer's minimize button; the Compose button reopens it.
	var minimizedDraft: ComposeDraft?

	func minimize(_ draft: ComposeDraft) {
		minimizedDraft = draft
		compose = nil
	}

	func newMessage() {
		let from = minimizedDraft == nil ? composeAccountID : nil
		let mode = mf_compose_mode(minimizedDraft != nil, from != nil)
		if mode == 1, let draft = minimizedDraft {
			minimizedDraft = nil
			compose = draft
			return
		}
		guard mode == 2, let from else { return }
		var d = ComposeDraft()
		if from == accountID {
			let prefix = scopeID.map { $0 + "~" }
			let candidates: [UInt8] = identities.map { identity in
				prefix.map { identity.id.hasPrefix($0) } == true ? 3 : 1
			}
			d.identityID = bloodAccountIndex(candidates).map { identities[$0].id }
		} else {
			d.accountID = from
			d.identityID = identities(forAccount: from).first?.id
		}
		d.body = profiles.signatureHTML(from)
		compose = d
	}

	private func draft(from t: ComposeTemplate, title: String, accountID acct: String) -> ComposeDraft {
		var d = ComposeDraft()
		d.title = title
		d.accountID = acct
		d.identityID = t.identityId ?? identities(forAccount: acct).first?.id
		d.to = Addresses.format(t.to); d.cc = Addresses.format(t.cc); d.bcc = Addresses.format(t.bcc)
		d.subject = t.subject
		d.inReplyTo = t.inReplyTo
		d.references = t.references
		d.attachments = t.attachments
		d.replacesDraftID = t.replacesDraftId
		// A saved draft already carries the signature it was written with.
		d.body = title == "Draft" || !t.bodyHtml.isEmpty ? t.bodyHtml : profiles.signatureHTML(acct)
		d.quotedHTML = t.quotedHtml
		return d
	}

	func reply(to id: String, all: Bool) {
		guard canSend(accountID: owner(of: id).account) else { return }
		template(id, title: all ? "Reply All" : "Reply") { try await $0.composeTemplate(accountId: $1, messageId: $2, kind: all ? .replyAll : .reply) }
	}

	func forward(_ id: String) {
		guard canSend(accountID: owner(of: id).account) else { return }
		template(id, title: "Forward") { try await $0.composeTemplate(accountId: $1, messageId: $2, kind: .forward) }
	}

	/// Opens a draft the assistant wrote as it was then, not as the saved draft is now.
	func openChatDraft(_ saved: ChatDraft) {
		var d = ComposeDraft()
		d.title = saved.isReply ? "Reply" : "New Message"
		d.accountID = saved.accountID
		d.identityID = saved.identityID
		d.to = saved.to; d.cc = saved.cc; d.bcc = saved.bcc
		d.subject = saved.subject
		d.body = saved.bodyHTML
		d.quotedHTML = saved.quotedHTML
		d.inReplyTo = saved.inReplyTo
		d.references = saved.references
		// Sending removes the saved copy; one already replaced or deleted is ignored.
		d.replacesDraftID = saved.draftID
		compose = d
	}

	func editDraft(_ id: String, title: String = "Draft") { template(id, title: title) { try await $0.draftTemplate(accountId: $1, messageId: $2) } }

	private func template(_ id: String, title: String, _ make: @escaping (MailCore, String, String) async throws -> ComposeTemplate) {
		guard let core else { return }
		let (acct, raw) = owner(of: id)
		Task {
			do { compose = draft(from: try await make(core, acct, raw), title: title, accountID: acct) } catch { banner = describe(error) }
		}
	}

	private func outgoing(_ d: ComposeDraft) throws -> OutgoingMessage {
		let available = identities(for: d)
		let candidates: [UInt8] = available.map { $0.id == d.identityID ? 3 : 1 }
		guard let index = bloodAccountIndex(candidates) else {
			throw CoreError.InvalidInput(message: "This account has no address to send from.")
		}
		guard let html = bloodDraftHTML(body: d.body, quoted: d.quotedHTML) else {
			throw CoreError.InvalidInput(message: "Could not prepare the message body.")
		}
		return OutgoingMessage(
			identityId: available[index].id, to: Addresses.parse(d.to), cc: Addresses.parse(d.cc), bcc: Addresses.parse(d.bcc),
			subject: d.subject, html: html, inReplyTo: d.inReplyTo, references: d.references,
			attachments: d.attachments, replacesDraftId: d.replacesDraftID)
	}

	let templates = ComposeTemplates()

	/// Closes the composer at once and queues the message. Only what can be checked here throws; a
	/// failure to queue reopens the composer.
	func commit(_ draft: ComposeDraft, send: Bool) throws {
		guard core != nil else { return }
		let message = try outgoing(draft)
		guard mf_can_commit_draft(send, UInt64(message.to.count)) else {
			throw CoreError.InvalidInput(message: "Add at least one valid recipient.")
		}
		compose = nil
		enqueue(message, accountID: draft.accountID ?? accountID, send: send) { [weak self] in
			guard let self else { return }
			// Back where it was, unless another message took the composer meanwhile.
			if compose == nil { compose = draft } else if minimizedDraft == nil { minimizedDraft = draft }
		}
	}

	/// Queues a message in the core's outbox off the main thread (queuing copies attachments). A
	/// failure to queue is reported and handed to `onFailure`; a failure to deliver surfaces through
	/// the outbox event.
	private func enqueue(_ message: OutgoingMessage, accountID acct: String, send: Bool, showsProgress: Bool = true, onSuccess: (() -> Void)? = nil, onFailure: @escaping () -> Void) {
		guard let core else { return }
		if send && showsProgress {
			// Stays up until the core reports the message sent, or that it could not be.
			showToast("Sending…", detail: message.subject, icon: .send, isProgress: true, duration: 60)
		}
		Task {
			do {
				try await Task.detached(priority: .userInitiated) {
					_ = send ? try core.send(accountId: acct, message: message) : try core.saveDraft(accountId: acct, message: message)
				}.value
				invalidateCaches(accounts: [acct])
				if !send { showToast("Draft saved", detail: message.subject, icon: .check) }
				onSuccess?()
			} catch {
				toast = nil
				banner = "“\(message.subject.isEmpty ? "Your message" : message.subject)” could not be \(send ? "sent" : "saved"): \(describe(error))"
				onFailure()
			}
		}
	}

	// MARK: Quick reply

	/// Replies typed in the reader's reply box, kept per message until sent.
	@ObservationIgnored private(set) var quickReplies = QuickReplies(file: nil)

	/// The key a listed message's reply is kept under.
	func quickReplyKey(_ id: String) -> String {
		let (acct, raw) = owner(of: id)
		return QuickReplies.key(account: acct, message: raw)
	}

	/// A reply sent from the reply box, shown at the end of the message it answers.
	struct SentReply: Identifiable {
		let id = UUID()
		let html: String
		let to: String
		let accountID: String
		let date: Date
	}

	/// A dropdown drawn by the window's root view, above every pane (including web views), with its
	/// bottom edge on top of `anchor`, a frame in the "mailflareRoot" coordinate space.
	struct OverlayMenu {
		var anchor: CGRect
		var content: AnyView
		var dismiss: () -> Void
	}

	var overlayMenu: OverlayMenu?

	/// A reply from the reply box that is queued and waiting for the core to say it reached the server.
	private struct PendingReply {
		let id = UUID()
		let accountID: String
		let subject: String
		let finish: () -> Void
		let fail: () -> Void
	}

	@ObservationIgnored private var pendingReplies: [PendingReply] = []

	/// Ends the wait of the first pending reply with this account and subject: sent, or failed in the outbox.
	private func finishPendingReply(account: String, subject: String, sent: Bool) {
		guard let index = pendingReplies.firstIndex(where: { $0.accountID == account && $0.subject == subject }) else { return }
		let pending = pendingReplies.remove(at: index)
		if sent { pending.finish() } else { pending.fail() }
	}

	/// Replies sent from the reply box this session, by the listed message they answer.
	private(set) var sentReplies: [String: [SentReply]] = [:]

	/// Sends `html` as a reply to a listed message, as the composer's Reply would: to the sender, with
	/// the subject, threading, signature and quoted original. The reply box keeps its text (and shows a
	/// spinner) until the core reports the reply sent: then `onSent` runs and the reply joins the
	/// message as a sent reply. If it can't be sent, `onFailure` runs and the text is still there.
	func sendQuickReply(to id: String, html: String, attachments: [OutgoingAttachment] = [], onSent: @escaping () -> Void, onFailure: @escaping () -> Void) {
		guard let core else { onFailure(); return }
		let (acct, raw) = owner(of: id)
		let key = quickReplyKey(id)
		Task {
			do {
				var reply = draft(from: try await core.composeTemplate(accountId: acct, messageId: raw, kind: .reply), title: "Reply", accountID: acct)
				// The template's body is the signature, which goes below what was written.
				reply.body = reply.body.isEmpty ? html : html + reply.body
				reply.attachments += attachments
				let message = try outgoing(reply)
				guard !message.to.isEmpty else { throw CoreError.InvalidInput(message: "This message has no address to reply to.") }
				let sent = SentReply(html: html, to: message.to.map(\.formatted).joined(separator: ", "), accountID: acct, date: .now)
				// No progress toast: the core's "Message sent" appears once it is out.
				enqueue(message, accountID: acct, send: true, showsProgress: false, onSuccess: { [weak self] in
					guard let self else { return }
					// Queued, not sent yet: the box keeps its spinner until the core reports the reply out.
					let finish: () -> Void = { [weak self] in
						guard let self else { return }
						quickReplies.set("", for: key)
						withAnimation(.snappy(duration: 0.35)) {
							self.sentReplies[id, default: []].append(sent)
							onSent()
						}
					}
					let pending = PendingReply(accountID: acct, subject: message.subject, finish: finish, fail: onFailure)
					pendingReplies.append(pending)
					// Offline or slow: it stays queued and goes out later, so don't hold the box forever.
					Task { [weak self] in
						try? await Task.sleep(for: .seconds(120))
						guard let self, let index = pendingReplies.firstIndex(where: { $0.id == pending.id }) else { return }
						pendingReplies.remove(at: index)
						finish()
					}
				}, onFailure: onFailure)
			} catch {
				toast = nil
				banner = "Your reply could not be sent: \(describe(error))"
				onFailure()
			}
		}
	}

	// MARK: Export

	/// Every address of every signed-in account that receives mail.
	var exportTargets: [ExportTarget] {
		accountList.filter { canReceive(accountID: $0.id) }.flatMap { account -> [ExportTarget] in
			let inboxes = inboxAddresses(of: account.id)
			if inboxes.isEmpty { return [ExportTarget(accountID: account.id, email: account.email)] }
			return inboxes.map { inbox in
				// A sole inbox is the whole account.
				ExportTarget(accountID: account.id, inboxID: inboxes.count > 1 ? inbox.id : nil,
							 email: inbox.inboxEmail.contains("@") ? inbox.inboxEmail : account.email)
			}
		}
	}

	func export(_ target: ExportTarget, range: ExportRange, start: Date, end: Date, folder: URL) {
		guard let core = mailCore else { return }
		let bounds = range.bounds(start: start, end: end)
		exporter.start(target, from: bounds.from, to: bounds.to, folder: folder, core: core) { [weak self] file, exported, skipped in
			let count = "\(exported) email\(exported == 1 ? "" : "s")"
			let note = skipped > 0 ? ", \(skipped) skipped" : ""
			self?.showToast("Exported \(count)\(note)", detail: file.lastPathComponent, icon: .check, duration: 6)
		}
	}

	func showToast(_ title: String, detail: String = "", icon: AppIcon, isProgress: Bool = false, duration: Double = 3) {
		let item = Toast(title: title, detail: detail, icon: icon, isProgress: isProgress)
		toast = item
		toastTask?.cancel()
		toastTask = Task { [weak self] in
			try? await Task.sleep(for: .seconds(duration))
			if !Task.isCancelled, self?.toast?.id == item.id { self?.toast = nil }
		}
	}

	func suggestions(_ prefix: String) -> [EmailAddress] {
		guard let core, prefix.count >= 2 else { return [] }
		return (try? core.suggestContacts(accountId: accountID, prefix: prefix, limit: 5)) ?? []
	}

	// MARK: Attachments

	func save(_ attachment: Attachment) {
		guard let core else { return }
		let acct = selectedID.map { owner(of: $0).account } ?? accountID
		Task {
			do {
				let path = try await core.downloadAttachment(accountId: acct, attachment: attachment)
				let panel = NSSavePanel()
				panel.nameFieldStringValue = attachment.displayName
				if panel.runModal() == .OK, let url = panel.url {
					try? FileManager.default.removeItem(at: url)
					try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: url)
				}
			} catch { banner = describe(error) }
		}
	}
}

extension String {
	var htmlEscaped: String {
		replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
	}
}
