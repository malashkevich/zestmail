import Foundation
import ZestCore

/// A person in the address book: the contacts of one or several accounts that share an address.
public struct AddressBookPerson: Identifiable, Hashable, Sendable {
    /// What edits go to first: the user's own contact, then a saved one, then a collected one. Never empty.
    public var contacts: [Contact]
    public var primary: Contact { contacts[0] }
    public var id: ContactID { primary.id }

    public init(_ contact: Contact) { contacts = [contact] }

    public var name: String? { contacts.lazy.compactMap(\.name).first }
    public var displayName: String { name ?? emails.first ?? "No Name" }
    public var note: String { primary.note }
    public var isSaved: Bool { contacts.contains(where: \.isSaved) }

    /// The addresses of all the contacts, without repeats.
    public var emails: [String] {
        var seen: Set<String> = []
        return contacts.flatMap(\.emails).filter { seen.insert(Store.addressKey($0)).inserted }
    }
}

public enum AddressBook {
    /// Joins the contacts of different accounts and lists that share an address, and sorts the people by name.
    /// Two contacts of the same list stay two people even with a common address: the user keeps them apart.
    public static func people(_ contacts: [Contact]) -> [AddressBookPerson] {
        func rank(_ kind: Contact.Kind) -> Int { switch kind { case .local: 0; case .saved: 1; case .other: 2 } }
        var people: [AddressBookPerson] = [], byAddress: [String: [Int]] = [:]
        for contact in contacts.sorted(by: { (rank($0.kind), $0.id.rawValue) < (rank($1.kind), $1.id.rawValue) }) {
            let keys = contact.emails.map(Store.addressKey)
            let known = keys.lazy.flatMap { byAddress[$0] ?? [] }.first { index in
                !people[index].contacts.contains { $0.accountID == contact.accountID && $0.kind == contact.kind }
            }
            let index = known ?? people.count
            if known == nil { people.append(AddressBookPerson(contact)) } else { people[index].contacts.append(contact) }
            for key in keys where byAddress[key]?.contains(index) != true { byAddress[key, default: []].append(index) }
        }
        return people.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id.rawValue < $1.id.rawValue : order == .orderedAscending
        }
    }
}
