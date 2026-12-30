import SwiftUI
import MailflareCore

/// How a connection is secured.
enum ConnectionSecurity: String, CaseIterable, Identifiable, Hashable {
	case tls = "SSL/TLS"
	case startTLS = "STARTTLS"
	case none = "None"
	var id: String { rawValue }

	var transport: TransportSecurity {
		switch self {
		case .tls: .tls
		case .startTLS: .startTls
		case .none: .none
		}
	}
}

/// One server endpoint (incoming or outgoing).
struct ServerEndpoint: Hashable {
	var host: String
	var port: Int
	var security: ConnectionSecurity

	/// A server that is switched off: the core takes an empty host as "this account doesn't use it".
	static let off = ServerEndpoint(host: "", port: 0, security: .tls)

	var core: MailEndpoint {
		MailEndpoint(host: host.trimmingCharacters(in: .whitespaces), port: UInt16(clamping: port), security: security.transport)
	}
}

enum MailProtocol: String, CaseIterable, Identifiable, Hashable {
	case jmap = "JMAP"
	case imap = "IMAP"
	var id: String { rawValue }
}

/// What the sign-in form needs for a provider.
enum ProviderKind: Hashable {
	/// Mailflare: found over JMAP; the password is the account password or an app password.
	case mailflare
	/// IMAP/SMTP with known servers, filled in by default and open to review.
	case imap(incoming: ServerEndpoint, outgoing: ServerEndpoint)
	/// Every field is entered by hand.
	case custom
}

enum UsernameStyle: Hashable {
	case email       // the full address
	case localPart   // the part before the @
}

struct MailProvider: Identifiable, Hashable {
	let id: String
	let name: String
	/// Letter badge colour (no brand artwork).
	let color: UInt32
	let kind: ProviderKind
	let username: UsernameStyle
	/// Domains that select this provider automatically.
	let domains: [String]
	/// Set when the provider signs in through the browser (OAuth2) instead of a password.
	var oauth: OAuthProvider? = nil

	var initial: String { String(name.prefix(1)) }

	func username(for email: String) -> String {
		switch username {
		case .email: email
		case .localPart: email.split(separator: "@").first.map(String.init) ?? email
		}
	}

	static func imap(
		_ id: String, _ name: String, color: UInt32, imap: String, smtp: String, smtpPort: Int = 465,
		domains: [String], username: UsernameStyle = .email, oauth: OAuthProvider? = nil
	) -> MailProvider {
		MailProvider(
			id: id, name: name, color: color,
			kind: .imap(
				incoming: ServerEndpoint(host: imap, port: 993, security: .tls),
				outgoing: ServerEndpoint(host: smtp, port: smtpPort, security: smtpPort == 587 ? .startTLS : .tls)),
			username: username, domains: domains, oauth: oauth)
	}
}

enum MailProviders {
	static let mailflare = MailProvider(id: "mailflare", name: "Mailflare", color: 0xF4511E, kind: .mailflare, username: .email, domains: [])
	static let custom = MailProvider(id: "custom", name: "Other mail server", color: 0x757575, kind: .custom, username: .email, domains: [])

	/// Common providers with their published IMAP and SMTP settings.
	static let common: [MailProvider] = {
		guard let data = bloodBytes(capacity: 4096, write: { mf_providers($0.baseAddress, .init($0.count)) }),
			  let records = try? JSONDecoder().decode([ProviderRecord].self, from: data) else { return [] }
		return records.map { record in
			.imap(record.id, record.name, color: record.color, imap: record.imap, smtp: record.smtp,
				  smtpPort: record.port, domains: record.domains, oauth: record.microsoft ? .microsoft : nil)
		}
	}()

	static func match(email: String) -> MailProvider? {
		var value = email
		let index = value.withUTF8 { Int(mf_provider_for($0.baseAddress, .init($0.count))) - 1 }
		return common.indices.contains(index) ? common[index] : nil
	}
}

/// A coloured letter badge standing in for a provider's logo.
struct ProviderBadge: View {
	let provider: MailProvider
	var size: CGFloat = 26

	var body: some View {
		Group {
			if provider.id == "custom" {
				Text("···").font(.system(size: size * 0.5, weight: .bold))
			} else {
				Text(provider.initial).font(.system(size: size * 0.5, weight: .semibold))
			}
		}
		.foregroundStyle(.white)
		.frame(width: size, height: size)
		.background(Color(nsColor: NSColor(rgb: provider.color)), in: Circle())
	}
}
