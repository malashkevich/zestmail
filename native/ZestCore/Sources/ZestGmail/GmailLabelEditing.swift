import Foundation
import ZestAuth
import ZestCore

/// Labels made by the user: create, rename, delete. Nesting exists only in names ("Projects/2026"), and the API does
/// not rename or delete the nested labels together with the outer one, so that is done here, one by one.
extension GmailBackend {
    public func createMailbox(named name: String, in parent: RemoteMailboxID?) async throws -> RemoteMailboxID {
        try Self.checkLabelName(name)
        var full = name
        if let parent { full = try await self.label(parent, among: try await userLabels()).name + "/" + name }
        let body = try Self.json(GmailLabelBody(name: full, labelListVisibility: "labelShow", messageListVisibility: "show"))
        let created: GmailLabel = try Self.decode(try await send(GmailRequest(
            method: "POST", path: "labels", body: body, cost: GmailCost.labelChange, interactive: true, repeatable: false)))
        return RemoteMailboxID(created.id)
    }

    @discardableResult
    public func renameMailbox(_ id: RemoteMailboxID, named name: String) async throws -> [RemoteMailboxID: RemoteMailboxID] {
        try Self.checkLabelName(name)
        let labels = try await userLabels(), label = try self.label(id, among: labels)
        // The outer part stays only if it is a label too: otherwise the user sees the whole name, slashes and all.
        let outer = label.name.lastIndex(of: "/").map { String(label.name[..<$0]) }
        let isNested = outer.map { outer in labels.contains { $0.name == outer } } ?? false
        let full = isNested ? outer! + "/" + name : name
        guard full != label.name else { return [:] }
        for affected in [label] + Self.nested(in: label, labels) {
            let body = try Self.json(GmailLabelBody(name: full + affected.name.dropFirst(label.name.count)))
            _ = try await send(GmailRequest(method: "PATCH", path: "labels/\(URLEncoding.escape(affected.id))", body: body,
                                            cost: GmailCost.labelChange, interactive: true))
        }
        return [:]
    }

    /// The messages stay and lose the label.
    public func deleteMailbox(_ id: RemoteMailboxID) async throws {
        let labels = try await userLabels()
        guard let label = labels.first(where: { $0.id == id.rawValue }) else {
            if GmailLabels.roles[id.rawValue] != nil { throw Self.unsupported("This label belongs to Gmail and can’t be changed.") }
            return
        }
        for doomed in Self.nested(in: label, labels).reversed() + [label] {
            do {
                _ = try await send(GmailRequest(method: "DELETE", path: "labels/\(URLEncoding.escape(doomed.id))",
                                                cost: GmailCost.labelChange, interactive: true))
            } catch BackendError.notFound {}
        }
    }

    private func userLabels() async throws -> [GmailLabel] {
        let list: GmailLabelList = try await get("labels", cost: GmailCost.labels, interactive: true)
        return (list.labels ?? []).filter { $0.type == "user" }
    }

    private func label(_ id: RemoteMailboxID, among labels: [GmailLabel]) throws -> GmailLabel {
        if let label = labels.first(where: { $0.id == id.rawValue }) { return label }
        if GmailLabels.roles[id.rawValue] != nil { throw Self.unsupported("This label belongs to Gmail and can’t be changed.") }
        throw BackendError.notFound
    }

    /// Outer ones first.
    private static func nested(in label: GmailLabel, _ labels: [GmailLabel]) -> [GmailLabel] {
        labels.filter { $0.name.hasPrefix(label.name + "/") }.sorted { $0.name < $1.name }
    }

    private static func checkLabelName(_ name: String) throws {
        if name.contains("/") { throw unsupported("The name can’t contain “/”.") }
    }
}

struct GmailLabelBody: Encodable, Sendable {
    var name: String
    var labelListVisibility: String?
    var messageListVisibility: String?
}
