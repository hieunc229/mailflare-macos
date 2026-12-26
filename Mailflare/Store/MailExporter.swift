import Foundation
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
		if let id = Self.messageID(of: raw), !seen.insert(id).inserted { return false }
		let address = sender.isEmpty || sender.contains(" ") ? "MAILER-DAEMON" : sender
		var out = Data("From \(address) \(dates.string(from: date))\n".utf8)
		out.reserveCapacity(raw.count + 128)
		for var line in raw.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
			if line.last == UInt8(ascii: "\r") { line = line.dropLast() }
			// A body line that looks like the separator gets a ">", which readers take off again.
			if line.drop(while: { $0 == UInt8(ascii: ">") }).starts(with: "From ".utf8) { out.append(UInt8(ascii: ">")) }
			out.append(contentsOf: line)
			out.append(UInt8(ascii: "\n"))
		}
		out.append(UInt8(ascii: "\n"))
		try handle.write(contentsOf: out)
		return true
	}

	func close() throws { try handle.close() }

	private static func messageID(of raw: Data) -> String? {
		let headers = String(decoding: raw.prefix(64 * 1024), as: UTF8.self)
			.replacingOccurrences(of: "\r\n", with: "\n")
			.components(separatedBy: "\n\n").first ?? ""
		guard let range = headers.range(of: #"(?im)^message-id:\s*<[^>]+>"#, options: .regularExpression) else { return nil }
		return headers[range].split(separator: "<").last.map(String.init)
	}
}

/// Exports inboxes side by side: reads its older mail from the server, then downloads every message
/// as received and adds it to the file.
@Observable
final class MailExporter {
	/// The running exports, oldest first.
	private(set) var jobs: [ExportProgress] = []
	@ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

	static let folderKey = "exportFolder"

	/// The folder used last time, or the Desktop.
	static var defaultFolder: URL {
		if let path = UserDefaults.standard.string(forKey: folderKey), FileManager.default.fileExists(atPath: path) {
			return URL(fileURLWithPath: path, isDirectory: true)
		}
		return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
	}

	/// Emails asked for in one request.
	private static let batchSize = 20

	func cancel(_ id: String) { tasks[id]?.cancel() }

	private func update(_ id: String, _ change: (inout ExportProgress) -> Void) {
		if let index = jobs.firstIndex(where: { $0.id == id }) { change(&jobs[index]) }
	}

	/// `finished` gets the file and counts, or the error; it is not called when the user cancels.
	func start(_ target: ExportTarget, from: Date?, to: Date?, folder: URL, core: MailCore,
			   finished: @escaping (Result<(file: URL, exported: Int, skipped: Int), Error>) -> Void) {
		UserDefaults.standard.set(folder.path, forKey: Self.folderKey)
		let job = ExportProgress(email: target.email)
		jobs.append(job)
		tasks[job.id] = Task {
			let partial = folder.appendingPathComponent(".mailflare-export-\(UUID().uuidString).partial")
			defer {
				try? FileManager.default.removeItem(at: partial)
				jobs.removeAll { $0.id == job.id }
				tasks[job.id] = nil
			}
			do {
				let counts = try await export(target, job: job.id, from: from, to: to, into: partial, core: core)
				try Task.checkCancellation()
				let file = Self.freeName(for: target.email, in: folder)
				try FileManager.default.moveItem(at: partial, to: file)
				finished(.success((file, counts.exported, counts.skipped)))
			} catch {
				if !Task.isCancelled { finished(.failure(error)) }
			}
		}
	}

	private func export(_ target: ExportTarget, job: String, from: Date?, to: Date?, into url: URL,
						core: MailCore) async throws -> (exported: Int, skipped: Int) {
		let account = target.accountID
		var messages: [MessageSummary] = []
		for box in try Self.folders(of: target, core: core) {
			let folder = Folder.mailbox(id: box.id)
			try await loadOlder(folder, account: account, since: from, core: core)
			var offset: UInt32 = 0
			while true {
				try Task.checkCancellation()
				let page = try core.messages(accountId: account, folder: folder, offset: offset, limit: 500)
				messages += page.filter { (from == nil || $0.date >= from!) && (to == nil || $0.date <= to!) }
				if page.count < 500 { break }
				offset += 500
				await Task.yield()
			}
		}
		var listed: Set<String> = []
		messages = messages.filter { listed.insert($0.id).inserted }.sorted { $0.receivedAt < $1.receivedAt }
		update(job) { $0.total = messages.count }

		let writer = try MboxWriter(url: url)
		var exported = 0, skipped = 0
		let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("mailflare-export-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: downloads) }
		for first in stride(from: 0, to: messages.count, by: Self.batchSize) {
			try Task.checkCancellation()
			let batch = messages[first ..< min(first + Self.batchSize, messages.count)]
			let ids = batch.map(\.id)
			let paths: [String?]
			do {
				paths = try await core.downloadRawMessages(accountId: account, messageIds: ids, directory: downloads.path)
			} catch {
				// Once more, for a connection that dropped; a second failure ends the export.
				try await Task.sleep(for: .seconds(2))
				paths = try await core.downloadRawMessages(accountId: account, messageIds: ids, directory: downloads.path)
			}
			for (message, path) in zip(batch, paths) {
				// A message deleted on the server since it was listed is skipped.
				if let path {
					let file = URL(fileURLWithPath: path)
					if try await writer.append(file: file, sender: message.fromEmail, date: message.date) { exported += 1 }
					try? FileManager.default.removeItem(at: file)
				} else {
					skipped += 1
				}
				update(job) { $0.done += 1 }
			}
		}
		try await writer.close()
		if exported == 0 && skipped > 0 { throw CoreError.Network(message: "No email could be downloaded.") }
		return (exported, skipped)
	}

	/// The store only holds the newest mail of each folder, so page back until the range is covered.
	private func loadOlder(_ folder: Folder, account: String, since: Date?, core: MailCore) async throws {
		while true {
			try Task.checkCancellation()
			let count = try core.messageCount(accountId: account, folder: folder)
			if let since, count > 0,
			   let oldest = try core.messages(accountId: account, folder: folder, offset: count - 1, limit: 1).first,
			   oldest.date < since { return }
			let fetched = try await core.fetchOlder(accountId: account, folder: folder)
			// Stop at the end, or when a page only repeats what is stored.
			let after = try core.messageCount(accountId: account, folder: folder)
			if fetched == 0 || after <= count { return }
		}
	}

	/// The folders holding the target's mail, without junk, trash and drafts.
	private static func folders(of target: ExportTarget, core: MailCore) throws -> [Mailbox] {
		let all = try core.mailboxes(accountId: target.accountID)
		let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
		return all.filter { box in
			guard !box.isAccount else { return false }
			var current: Mailbox? = box
			var seen: Set<String> = []
			var inTarget = target.inboxID == nil
			while let node = current, seen.insert(node.id).inserted {
				if ["junk", "trash", "drafts"].contains(node.role ?? "") { return false }
				if node.id == target.inboxID { inTarget = true }
				current = node.parentId.flatMap { byID[$0] }
			}
			return inTarget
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
