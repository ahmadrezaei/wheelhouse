import Foundation

/// One `metadata.managedFields` entry, reduced to who wrote and when. The field paths are looked at only to tell a status-only
/// write apart and are not kept.
public struct FieldEdit: Sendable, Hashable {
    public var manager: String
    public var time: Date?
    /// True when the write touched nothing but `status` (the status subresource, or `f:status` alone).
    public var statusOnly: Bool

    public init(manager: String, time: Date?, statusOnly: Bool = false) {
        self.manager = manager
        self.time = time
        self.statusOnly = statusOnly
    }

    static func statusOnly(subresource: String?, fields: [String]) -> Bool {
        subresource == "status" || fields == ["f:status"]
    }

    /// The entries of one object as a raw JSON list returns them.
    public static func list(in object: JSONValue) -> [FieldEdit] {
        (object.value(at: "metadata.managedFields")?.arrayValue ?? []).map { entry in
            FieldEdit(manager: entry["manager"]?.stringValue ?? "",
                      time: entry["time"]?.stringValue.flatMap { try? Date.ISO8601FormatStyle().parse($0) },
                      statusOnly: statusOnly(subresource: entry["subresource"]?.stringValue,
                                             fields: entry["fieldsV1"]?.objectValue.map { $0.keys.sorted() } ?? []))
        }
    }
}

/// An object's name and its field-manager writes. Labels, annotations and every value are never decoded.
public struct ObjectEditRecord: Sendable, Hashable {
    public var name: String
    public var namespace: String?
    public var edits: [FieldEdit]

    public init(name: String, namespace: String? = nil, edits: [FieldEdit]) {
        self.name = name
        self.namespace = namespace
        self.edits = edits
    }
}

/// Result of ``KubeClientProtocol/listEditRecords(kind:namespace:continueToken:limit:)``.
public struct EditRecordPage: Sendable {
    public var items: [ObjectEditRecord]
    public var continueToken: String?
    public init(items: [ObjectEditRecord], continueToken: String? = nil) {
        self.items = items
        self.continueToken = continueToken
    }
}
