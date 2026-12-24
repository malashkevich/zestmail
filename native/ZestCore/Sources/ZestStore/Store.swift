import Foundation
import GRDB
import Synchronization
import ZestCore

public enum StoreError: Error, Sendable, Equatable {
    case accountNotFound
    case messageNotFound
    case mailboxNotFound
    case draftNotFound
}

/// The local mail database, the only place the interface takes data from.
///
/// - Open: `Store.open(directory:)` in the app, `Store.inMemory()` in tests and previews.
/// - Read: the methods in StoreQueries.swift return a `StoreQuery`; each has a one-time read (`fetch()`,
///   `fetchNow()`) and an observation (`values`).
/// - Only the engine can write mail data: the writing methods have the `package` access level. The app has only
///   the account operations, `dismissFailedAction` and the Smart Inbox settings: those never go to the server.
///
/// Texts and metadata are in SQLite, message sources and attachments are files in `filesDirectory`.
public final class Store: Sendable {
    /// Brings text to the form in which it gets into the search index; the query is processed the same way.
    public typealias TextNormalizer = @Sendable (String) -> String

    /// Case does not matter. The index itself removes diacritics from Latin, and replacements such as "ё → е"
    /// are the normalizer's job.
    public static let defaultTextNormalizer: TextNormalizer = { $0.lowercased() }

    /// The normalizer of this database. Words for `match(expression:in:limit:)` must be processed with it too.
    /// If the normalizer has changed, call `reindexFullText()`.
    public let normalizeText: TextNormalizer
    let writer: any DatabaseWriter
    /// The files directory. Paths in the database are relative, so the directory can be moved together with the
    /// database.
    public let filesDirectory: URL
    /// What the calendar edits that can still be undone need to know. Lives in memory, like their `CalendarUndo`.
    let calendarEdits = Mutex(CalendarEditMemory())
    /// The temporary directory of an in-memory database: deleted together with it.
    private let ownsFilesDirectory: Bool

    /// A database on disk: `directory/mail.sqlite` (WAL) and `directory/files/`. The directory is created if
    /// needed.
    public static func open(directory: URL, textNormalizer: @escaping TextNormalizer = defaultTextNormalizer) throws -> Store {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: directory.appending(path: "mail.sqlite").path(percentEncoded: false),
                                    configuration: configuration(textNormalizer))
        return try Store(writer: pool, filesDirectory: directory.appending(path: "files", directoryHint: .isDirectory),
                         ownsFilesDirectory: false, textNormalizer: textNormalizer)
    }

    /// An in-memory database. The files are in a temporary directory that disappears with the object.
    public static func inMemory(textNormalizer: @escaping TextNormalizer = defaultTextNormalizer) throws -> Store {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "zest-store-\(UUID().uuidString)", directoryHint: .isDirectory)
        return try Store(writer: DatabaseQueue(configuration: configuration(textNormalizer)), filesDirectory: directory,
                         ownsFilesDirectory: true, textNormalizer: textNormalizer)
    }

    private init(writer: any DatabaseWriter, filesDirectory: URL, ownsFilesDirectory: Bool,
                 textNormalizer: @escaping TextNormalizer) throws {
        normalizeText = textNormalizer
        self.writer = writer
        self.filesDirectory = filesDirectory
        self.ownsFilesDirectory = ownsFilesDirectory
        try FileManager.default.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
        try Schema.migrator.migrate(writer)
        // Leftovers of the previous launch. A failure does not prevent opening the database: we will try next
        // time.
        try? collectFileGarbage()
    }

    deinit {
        if ownsFilesDirectory { try? FileManager.default.removeItem(at: filesDirectory) }
    }

    private static func configuration(_ normalizer: @escaping TextNormalizer) -> Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { db in db.add(function: TextMatch.function(normalizer)) }
        configuration.foreignKeysEnabled = true
        configuration.label = "ZestStore"
        // A database reopened right after closing may run into the WAL checkpoint.
        configuration.busyMode = .timeout(5)
        return configuration
    }

    // MARK: - Writing

    /// A write transaction; after it, the files of deleted messages are erased.
    func write<T: Sendable>(_ updates: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let result = try await writer.write { db in
            let value = try updates(db)
            let hasGarbage = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM file_garbage)") ?? false
            return (value, hasGarbage)
        }
        if result.1 { try? collectFileGarbage() }
        return result.0
    }

    func read<T: Sendable>(_ value: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.read(value)
    }

    /// Erases directories the database no longer refers to. The record of a directory goes only after it is
    /// deleted.
    private func collectFileGarbage() throws {
        let garbage = try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, directory FROM file_garbage")
                .map { (id: $0["id"] as Int64, directory: $0["directory"] as String) }
        }
        guard !garbage.isEmpty else { return }
        var done: [Int64] = []
        for item in garbage {
            let url = filesDirectory.appending(path: item.directory, directoryHint: .isDirectory)
            do {
                try FileManager.default.removeItem(at: url)
                done.append(item.id)
            } catch CocoaError.fileNoSuchFile {
                done.append(item.id)
            } catch {
                continue
            }
        }
        let ids = done
        try writer.write { db in
            for id in ids { try db.execute(sql: "DELETE FROM file_garbage WHERE id = ?", arguments: [id]) }
        }
    }

    func fileURL(_ relativePath: String) -> URL { filesDirectory.appending(path: relativePath) }
}

// MARK: - Query

/// One read from the database: run it once or observe it.
///
/// ```swift
/// for try await rows in store.messages(in: inbox, limit: 100).values { … }
/// ```
public struct StoreQuery<Value: Sendable & Equatable>: Sendable {
    let reader: any DatabaseReader
    /// What to observe. nil means GRDB derives the region from the queries themselves (tables and columns).
    let regions: [any DatabaseRegionConvertible & Sendable]?
    let perform: @Sendable (Database) throws -> Value

    /// A one-time read off the current thread.
    public func fetch() async throws -> Value {
        try await reader.read(perform)
    }

    /// A one-time read on the current thread. For the first frame of a window: the reads are short and the
    /// writer does not block them.
    public func fetchNow() throws -> Value {
        try reader.read(perform)
    }

    /// The current value and then every new one. Repeats of equal values are dropped; if the consumer is too
    /// slow, intermediate values are skipped. The observation lives as long as the iteration.
    public var values: StoreValues<Value> { StoreValues(query: self) }
}

public struct StoreValues<Value: Sendable & Equatable>: AsyncSequence, Sendable {
    public typealias Element = Value
    public typealias Failure = any Error
    let query: StoreQuery<Value>

    public func makeAsyncIterator() -> AsyncIterator {
        let perform = query.perform
        let reader = query.reader
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Value.self, bufferingPolicy: .bufferingNewest(1))
        let cancellable: AnyDatabaseCancellable
        if let regions = query.regions {
            cancellable = ValueObservation.tracking(regions: regions, fetch: perform).removeDuplicates()
                .start(in: reader, scheduling: .task, onError: { continuation.finish(throwing: $0) },
                       onChange: { continuation.yield($0) })
        } else {
            cancellable = ValueObservation.tracking(perform).removeDuplicates()
                .start(in: reader, scheduling: .task, onError: { continuation.finish(throwing: $0) },
                       onChange: { continuation.yield($0) })
        }
        return AsyncIterator(base: stream.makeAsyncIterator(), cancellable: cancellable)
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        var base: AsyncThrowingStream<Value, any Error>.AsyncIterator
        /// The observation stops when the iterator is released.
        let cancellable: AnyDatabaseCancellable

        public mutating func next() async throws -> Value? { try await base.next() }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws -> Value? {
            try await base.next(isolation: actor)
        }
    }
}
