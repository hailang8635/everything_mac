import Darwin
import Foundation

public enum IndexDataDirectory {
    public static let directoryName = "everything_mac"
    public static let databaseName = "search.sqlite3"

    public static func prepare(in applicationSupport: URL) throws -> URL {
        let files = FileManager.default
        let current = applicationSupport.appendingPathComponent(directoryName, isDirectory: true)
        let legacy = applicationSupport.appendingPathComponent("FileLens", isDirectory: true)
        guard !files.fileExists(atPath: current.path), files.fileExists(atPath: legacy.path) else { return current }

        let lock: Int32
        do {
            lock = try FileIndex.acquireWriterLock(for: legacy.appendingPathComponent(databaseName))
        } catch {
            if files.fileExists(atPath: current.path) { return current }
            throw error
        }
        defer { close(lock) }

        // Moving the directory together keeps the SQLite database and its WAL sidecars in sync.
        if !files.fileExists(atPath: current.path) {
            try files.moveItem(at: legacy, to: current)
        }
        return current
    }
}
