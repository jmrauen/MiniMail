import Foundation

struct GraphList<T: Decodable>: Decodable {
    let value: [T]
    let nextLink: String?

    enum CodingKeys: String, CodingKey {
        case value
        case nextLink = "@odata.nextLink"
    }
}

struct IDOnly: Decodable { let id: String }

/// Ein Postfach: das eigene ("me") oder ein freigegebenes ("users/adresse").
struct Mailbox: Codable, Hashable, Identifiable {
    let id: String
    let name: String

    static func shared(_ address: String) -> Mailbox {
        Mailbox(id: "users/\(address)", name: address)
    }
}

struct FolderRef: Codable, Hashable {
    let mailbox: Mailbox
    let folderID: String
    let name: String

    static let unifiedID = "unified"
    static let unified = FolderRef(mailbox: Mailbox(id: unifiedID, name: "Alle Posteingänge"),
                                   folderID: unifiedID, name: "Alle Posteingänge")
    var isUnified: Bool { mailbox.id == Self.unifiedID }
}

struct MailFolder: Codable, Identifiable, Hashable {
    let id: String
    let displayName: String
    var unreadItemCount: Int?
    var totalItemCount: Int?
    var childFolderCount: Int?
}

struct EmailAddress: Codable, Hashable {
    var name: String?
    var address: String?
}

struct Recipient: Codable, Hashable {
    var emailAddress: EmailAddress

    var display: String {
        let n = emailAddress.name ?? ""
        return n.isEmpty ? (emailAddress.address ?? "") : n
    }

    var full: String {
        let a = emailAddress.address ?? ""
        if let n = emailAddress.name, !n.isEmpty, n != a { return "\(n) <\(a)>" }
        return a
    }
}

struct ItemBody: Codable, Hashable {
    var contentType: String
    var content: String
}

struct Message: Codable, Identifiable, Hashable {
    let id: String
    var subject: String?
    var from: Recipient?
    var toRecipients: [Recipient]?
    var ccRecipients: [Recipient]?
    var receivedDateTime: Date?
    var isRead: Bool?
    var bodyPreview: String?
    var hasAttachments: Bool?
    var body: ItemBody?
    var uniqueBody: ItemBody?
    var categories: [String]?
    var parentFolderId: String?
    var conversationId: String?
    var internetMessageId: String?
    var isDraft: Bool?
    var singleValueExtendedProperties: [ExtProp]?
}

struct ExtProp: Codable, Hashable {
    let id: String
    var value: String?
}

struct Attachment: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    var contentType: String?
    var size: Int?
    var isInline: Bool?
    var contentId: String?
    var contentBytes: String?
}

enum ComposeKind: String, Codable {
    case new, reply, replyAll, forward, draft
}

struct ComposeRequest: Codable, Hashable {
    var id = UUID()
    var kind: ComposeKind
    var mailbox: Mailbox?
    var messageID: String?
    var to: String? = nil
    // Aus einem mailto:-Link
    var cc: String? = nil
    var subject: String? = nil
    var body: String? = nil
    /// Anhänge aus dem Druckdialog oder „Öffnen mit“
    var files: [URL]? = nil
}

extension Date {
    var listString: String {
        Calendar.current.isDateInToday(self)
            ? formatted(date: .omitted, time: .shortened)
            : formatted(.dateTime.day(.twoDigits).month(.twoDigits).year(.twoDigits))
    }
}

extension Int {
    var byteString: String { ByteCountFormatter.string(fromByteCount: Int64(self), countStyle: .file) }
}
