import AppKit
import MailflareCore

/// One address offered under File → Export: an inbox of a Mailflare account, or a whole account.
struct ExportTarget: Identifiable, Hashable {
	var accountID: String
	/// The address mailbox to export; nil is everything in the account.
	var inboxID: String?
	var email: String
	var id: String { accountID + ":" + (inboxID ?? "") }
}

enum ExportRange: String, CaseIterable, Identifiable {
	case all, month, quarter, year, custom
	var id: String { rawValue }
	var title: String {
		switch self {
		case .all: "All time"
		case .month: "Last month"
		case .quarter: "Last 3 months"
		case .year: "Last year"
		case .custom: "Custom"
		}
	}

	/// The first and last moment to export; nil is open-ended. `start` and `end` are the custom days.
	func bounds(start: Date, end: Date, now: Date = .now) -> (from: Date?, to: Date?) {
		let calendar = Calendar.current
		func ago(_ months: Int) -> Date? { calendar.date(byAdding: .month, value: -months, to: now) }
		switch self {
		case .all: return (nil, nil)
		case .month: return (ago(1), nil)
		case .quarter: return (ago(3), nil)
		case .year: return (ago(12), nil)
		case .custom:
			// Both days are included, so the range runs to the end of the last one.
			let after = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end))
			return (calendar.startOfDay(for: start), after?.addingTimeInterval(-1))
		}
	}
}

/// An export running in the background, as the banner shows it.
struct ExportProgress: Identifiable, Equatable {
	var id = UUID().uuidString
	var email: String
	var done = 0
	/// Zero while the messages are still being listed.
	var total = 0
	/// Which try this is after a failure; zero while all is well.
	var retry = 0
	/// Why the export stopped; it can be resumed.
	var error: String?
	var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
}

/// Writes messages to an mbox file (the "mboxrd" flavour), off the main thread.
private actor MboxWriter {
	private let handle: FileHandle
	/// Message-IDs already written: Gmail lists one message in several folders.
	private var seen: Set<String> = []
	private let dates: DateFormatter

	init(url: URL) throws {
		guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
			throw CocoaError(.fileWriteNoPermission)
		}
		handle = try FileHandle(forWritingTo: url)
		dates = DateFormatter()
		dates.locale = Locale(identifier: "en_US_POSIX")
		dates.timeZone = TimeZone(identifier: "UTC")
		dates.dateFormat = "EEE MMM dd HH:mm:ss yyyy"
	}

	/// Appends the raw message in `file`; returns false when it was already written.
	func append(file: URL, sender: String, date: Date) throws -> Bool {
		let raw = try Data(contentsOf: file)
		let id = Self.messageID(of: raw)
		if let id, seen.contains(id) { return false }
		let address = sender.isEmpty || sender.contains(" ") ? "MAILER-DAEMON" : sender
		let separator = Data("From \(address) \(dates.string(from: date))\n".utf8)
		guard let body = bloodData(raw, capacity: raw.count + 128, transform: { input, output in
			mf_mbox_body(input.baseAddress, .init(input.count), output.baseAddress, .init(output.count))
		}), !body.isEmpty else { throw CocoaError(.fileWriteUnknown) }
		let offset = try handle.offset()
		do {
			try handle.write(contentsOf: separator)
			try handle.write(contentsOf: body)
			if let id { seen.insert(id) }
		} catch {
			// Take back half a message, so a resumed export can write it again.
			try? handle.truncate(atOffset: offset)
			throw error
		}
		return true
	}

	/// Safe to call again.
	func close() throws { try handle.close() }

	private static func messageID(of raw: Data) -> String? {
		guard let bytes = bloodData(raw, capacity: 256, transform: { input, output in
			mf_message_id(input.baseAddress, .init(input.count), output.baseAddress, .init(output.count))
		}), !bytes.isEmpty else { return nil }
		return String(decoding: bytes, as: UTF8.self)
	}
}

/// What an export needs to carry on from where it stopped.
private final class ExportState {
	let target: ExportTarget
	let from: Date?
	let to: Date?
	let folder: URL
	let core: MailCore
	/// The half-written file, kept until the export finishes, is dropped, or the app quits.
	let partial: URL
	let finished: (URL, Int, Int) -> Void
	/// Nil until every email has been listed.
	var messages: [ExportItem]?
	var writer: MboxWriter?
	/// How many of `messages` have been dealt with.
	var done = 0
	var exported = 0
	var skipped = 0

	init(target: ExportTarget, from: Date?, to: Date?, folder: URL, core: MailCore, finished: @escaping (URL, Int, Int) -> Void) {
		self.target = target
		self.from = from
		self.to = to
		self.folder = folder
		self.core = core
		self.finished = finished
		partial = folder.appendingPathComponent(".mailflare-export-\(UUID().uuidString).partial")
	}
}

/// Exports inboxes side by side: reads its older mail from the server, then downloads every message
/// as received and adds it to the file.
@Observable
final class MailExporter {
	/// The running and stopped exports, oldest first.
	private(set) var jobs: [ExportProgress] = []
	@ObservationIgnored private var states: [String: ExportState] = [:]
	@ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

	static let folderKey = "exportFolder"

	/// The folder used last time, or the Desktop.
	static var defaultFolder: URL {
		if let path = UserDefaults.standard.string(forKey: folderKey), FileManager.default.fileExists(atPath: path) {
			return URL(fileURLWithPath: path, isDirectory: true)
		}
		return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
	}

	init() {
		// Nothing can be resumed after quitting, so no half-written file is left behind.
		NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated {
				for state in self?.states.values.map({ $0 }) ?? [] { try? FileManager.default.removeItem(at: state.partial) }
			}
		}
	}

	/// Stops a running export, or drops a stopped one; either way its file goes.
	func cancel(_ id: String) {
		if let task = tasks[id] { task.cancel() } else { discard(id) }
	}

	func resume(_ id: String) {
		guard tasks[id] == nil, states[id] != nil else { return }
		update(id) { $0.error = nil; $0.retry = 0 }
		run(id)
	}

	/// `finished` gets the file and the counts of exported and skipped emails.
	func start(_ target: ExportTarget, from: Date?, to: Date?, folder: URL, core: MailCore,
			   finished: @escaping (URL, Int, Int) -> Void) {
		UserDefaults.standard.set(folder.path, forKey: Self.folderKey)
		let job = ExportProgress(email: target.email)
		jobs.append(job)
		states[job.id] = ExportState(target: target, from: from, to: to, folder: folder, core: core, finished: finished)
		run(job.id)
	}

	private func run(_ id: String) {
		guard let state = states[id] else { return }
		tasks[id] = Task {
			defer { tasks[id] = nil }
			do {
				try await export(state, job: id)
				try Task.checkCancellation()
				let file = Self.freeName(for: state.target.email, in: state.folder)
				try FileManager.default.moveItem(at: state.partial, to: file)
				discard(id)
				state.finished(file, state.exported, state.skipped)
			} catch {
				if Task.isCancelled { discard(id) } else { update(id) { $0.error = describe(error); $0.retry = 0 } }
			}
		}
	}

	private func discard(_ id: String) {
		if let state = states.removeValue(forKey: id) { try? FileManager.default.removeItem(at: state.partial) }
		jobs.removeAll { $0.id == id }
	}

	private func update(_ id: String, _ change: (inout ExportProgress) -> Void) {
		if let index = jobs.firstIndex(where: { $0.id == id }) { change(&jobs[index]) }
	}

	/// Runs a server request, trying again after 2, 4, 8, 16 and 32 seconds when it fails.
	private func retrying<T>(_ job: String, _ request: () async throws -> T) async throws -> T {
		var attempt = 0
		while true {
			try Task.checkCancellation()
			do {
				let result = try await request()
				update(job) { $0.retry = 0 }
				return result
			} catch let error as CoreError {
				// Trying again cannot fix a rejected sign-in.
				let rejected: Bool
				if case .Auth = error { rejected = true } else { rejected = false }
				let delay = mf_export_retry_seconds(UInt64(attempt), rejected)
				guard delay > 0 else { throw error }
				attempt += 1
				update(job) { $0.retry = attempt }
				try await Task.sleep(for: .seconds(Int(delay)))
			}
		}
	}

	private func list(_ state: ExportState, job: String) async throws -> [ExportItem] {
		let account = state.target.accountID, core = state.core
		let from = state.from, to = state.to
		var messages: [ExportItem] = []
		for box in try exportFolders(core.mailboxes(accountId: account), target: state.target.inboxID) {
			let folder = Folder.mailbox(id: box.id)
			try await loadOlder(folder, job: job, account: account, since: from, core: core)
			var offset: UInt32 = 0
			while true {
				try Task.checkCancellation()
				let page = try core.messages(accountId: account, folder: folder, offset: offset, limit: 500)
				messages.append(contentsOf: page.lazy.map {
					ExportItem(id: $0.id, fromEmail: $0.fromEmail, receivedAt: $0.receivedAt)
				})
				if page.count < 500 { break }
				offset += 500
				await Task.yield()
			}
		}
		return try exportItems(messages, from: from, to: to)
	}

	/// Writes what is left of the export into its file.
	private func export(_ state: ExportState, job: String) async throws {
		let messages: [ExportItem]
		if let listed = state.messages {
			messages = listed
		} else {
			messages = try await list(state, job: job)
			state.messages = messages
		}
		update(job) { $0.total = messages.count }

		let writer = try state.writer ?? MboxWriter(url: state.partial)
		state.writer = writer
		let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("mailflare-export-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: downloads) }
		while true {
			let count = mf_export_batch(Int64(state.done), Int64(messages.count), Int64(state.exported), Int64(state.skipped))
			guard blood_last_trap_code() == 0 else { throw CocoaError(.fileWriteUnknown) }
			if count == 0 { break }
			if count < 0 {
				// Resuming asks for all of them again.
				state.done = 0
				state.skipped = 0
				update(job) { $0.done = 0 }
				throw CoreError.Network(message: "No email could be downloaded.")
			}
			let batch = messages[state.done ..< state.done + Int(count)]
			let ids = batch.map(\.id)
			let paths = try await retrying(job) {
				try await state.core.downloadRawMessages(accountId: state.target.accountID, messageIds: ids, directory: downloads.path)
			}
			try Task.checkCancellation()
			guard paths.count == batch.count else { throw CoreError.Network(message: "Incomplete download response.") }
			for (message, path) in zip(batch, paths) {
				// A message deleted on the server since it was listed is skipped.
				if let path {
					let file = URL(fileURLWithPath: path)
					if try await writer.append(file: file, sender: message.fromEmail, date: Date(timeIntervalSince1970: TimeInterval(message.receivedAt))) { state.exported += 1 }
					try? FileManager.default.removeItem(at: file)
				} else {
					state.skipped += 1
				}
				state.done += 1
				update(job) { $0.done = state.done }
			}
		}
		try await writer.close()
	}

	/// The store only holds the newest mail of each folder, so page back until the range is covered.
	private func loadOlder(_ folder: Folder, job: String, account: String, since: Date?, core: MailCore) async throws {
		while true {
			try Task.checkCancellation()
			let count = try core.messageCount(accountId: account, folder: folder)
			if let since, count > 0,
			   let oldest = try core.messages(accountId: account, folder: folder, offset: count - 1, limit: 1).first,
			   oldest.date < since { return }
			let fetched = try await retrying(job) { try await core.fetchOlder(accountId: account, folder: folder) }
			// Stop at the end, or when a page only repeats what is stored.
			let after = try core.messageCount(accountId: account, folder: folder)
			if fetched == 0 || after <= count { return }
		}
	}

	private static func freeName(for email: String, in folder: URL) -> URL {
		let day = Date.now.formatted(.iso8601.year().month().day())
		let base = "\(email.replacingOccurrences(of: "/", with: "_")) \(day)"
		var url = folder.appendingPathComponent(base + ".mbox")
		var number = 2
		while FileManager.default.fileExists(atPath: url.path) {
			url = folder.appendingPathComponent("\(base) \(number).mbox")
			number += 1
		}
		return url
	}
}
