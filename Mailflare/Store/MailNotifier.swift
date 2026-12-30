import AppKit
import Observation
import UserNotifications
import MailflareCore

/// Keys and defaults of the Notifications settings.
enum NotificationSettings {
	static let enabledKey = "notificationsEnabled"
	static let previewsKey = "notificationPreviews"
	static let soundKey = "notificationSound"
	static let badgeKey = "dockBadge"

	static func flag(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}

/// Local notifications for new inbox mail, and the Dock badge. The store polls every account and
/// hands each account's inbox here after a sync; mail that was not in the previous look, is unread
/// and arrived in the last day is announced. The first look at an account only records what is there.
@MainActor
@Observable
final class MailNotifier: NSObject, UNUserNotificationCenterDelegate {
	private(set) var authorization: UNAuthorizationStatus = .notDetermined

	/// Accounts whose new mail is not announced. Everything notifies unless listed here.
	private(set) var mutedAccounts = Set(UserDefaults.standard.stringArray(forKey: "notificationMutedAccounts") ?? [])

	func notifies(_ accountID: String) -> Bool { !mutedAccounts.contains(accountID) }

	func setNotifies(_ on: Bool, accountID: String) {
		if on { mutedAccounts.remove(accountID) } else { mutedAccounts.insert(accountID) }
		UserDefaults.standard.set(Array(mutedAccounts), forKey: "notificationMutedAccounts")
	}

	/// Called with the account and message ids when a notification is clicked.
	@ObservationIgnored var open: (String, String) -> Void = { _, _ in }
	@ObservationIgnored private var known: [String: Set<String>] = [:]
	@ObservationIgnored private let center = UNUserNotificationCenter.current()

	override init() {
		super.init()
		center.delegate = self
		// The permission is changed in System Settings, so look again whenever the app comes back.
		NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
			Task { @MainActor in await self?.refreshAuthorization() }
		}
	}

	private var canPost: Bool { isAllowed }

	/// Whether macOS lets Mailflare post notifications (System Settings → Notifications).
	var isAllowed: Bool { authorization == .authorized || authorization == .provisional }

	/// Mailflare's page in System Settings → Notifications. An app can ask for permission only once;
	/// after that, turning it on or off there is the user's to do.
	static func openSystemSettings() {
		let id = Bundle.main.bundleIdentifier ?? ""
		for string in ["x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)", "x-apple.systempreferences:com.apple.Notifications-Settings.extension"] {
			if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
		}
	}

	// MARK: Permission

	func refreshAuthorization() async {
		authorization = await center.notificationSettings().authorizationStatus
	}

	func requestAuthorization() async {
		_ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
		await refreshAuthorization()
	}

	/// At launch: learn the current permission, and ask once if notifications are on and it was never asked.
	func prepare() async {
		await refreshAuthorization()
		if authorization == .notDetermined, NotificationSettings.flag(NotificationSettings.enabledKey) {
			await requestAuthorization()
		}
	}

	// MARK: New mail

	func process(accountID: String, inbox: [MessageSummary], accountLabel: String?) {
		let ids = Set(inbox.map(\.id))
		let previous = known.updateValue(ids, forKey: accountID)
		guard mf_announce_mail(previous == nil ? 0 : 1, NotificationSettings.flag(NotificationSettings.enabledKey) ? 1 : 0,
							   canPost ? 1 : 0, notifies(accountID) ? 0 : 1) != 0, let previous else { return }
		let state = inbox.map { previous.contains($0.id) || $0.seen ? UInt8(1) : 0 }
		let timestamps = inbox.map(\.receivedAt)
		var plan = [UInt64](repeating: 0, count: 4)
		let style = plan.withUnsafeMutableBufferPointer { output in
			mf_notice_plan(state, state.count, timestamps, timestamps.count, Date.now.timeIntervalSince1970,
						   NotificationSettings.flag(NotificationSettings.previewsKey), output.baseAddress, output.count)
		}
		guard style != 0, plan[0] > 0, plan[0] <= UInt64(inbox.count) else { return }
		if style == 1 {
			guard plan[1] < UInt64(inbox.count) else { return }
			post(id: "summary-\(accountID)-\(Int(Date().timeIntervalSince1970))", accountID: accountID, messageID: inbox[Int(plan[1])].id,
				title: "\(plan[0]) new messages", body: accountLabel ?? "", accountLabel: nil)
		} else {
			for index in plan.dropFirst().prefix(Int(plan[0])) where index < UInt64(inbox.count) {
				let message = inbox[Int(index)]
				let previews = style == 3
				post(id: message.id, accountID: accountID, messageID: message.id,
					title: previews ? message.senderDisplay : "New message",
					body: previews ? (message.subject.isEmpty ? "(No Subject)" : message.subject) : "",
					accountLabel: accountLabel)
			}
		}
	}

	private func post(id: String, accountID: String, messageID: String, title: String, body: String, accountLabel: String?) {
		let content = UNMutableNotificationContent()
		content.title = title
		if let accountLabel { content.subtitle = accountLabel }
		content.body = body
		content.threadIdentifier = accountID
		content.userInfo = ["account": accountID, "message": messageID]
		if NotificationSettings.flag(NotificationSettings.soundKey) { content.sound = .default }
		center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
	}

	/// Takes a message's notification away once it has been read.
	func clear(messageID: String) {
		center.removeDeliveredNotifications(withIdentifiers: [messageID])
	}

	// MARK: Badge

	func setBadge(_ unread: Int) {
		let enabled = NotificationSettings.flag(NotificationSettings.badgeKey)
		let label = bloodBytes(capacity: 8) { mf_dock_badge(Int64(unread), enabled ? 1 : 0, $0.baseAddress, .init($0.count)) }
		NSApp.dockTile.badgeLabel = label.flatMap { $0.isEmpty ? nil : String(decoding: $0, as: UTF8.self) }
	}

	// MARK: Delegate

	/// New mail is announced with the app in front too: the window may be on another Space, behind
	/// other windows or showing a different mailbox. The sound follows the content's own setting.
	nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
		[.banner, .list, .sound]
	}

	nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
		let info = response.notification.request.content.userInfo
		guard let account = info["account"] as? String, let message = info["message"] as? String else { return }
		await MainActor.run { self.open(account, message) }
	}
}
