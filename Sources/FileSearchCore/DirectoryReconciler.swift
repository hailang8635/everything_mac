import Darwin
import Foundation

struct IndexedDirectory {
    let id: Int64
    let path: String
    let recursive: Bool
    let hidden: Bool
}

struct DirectoryReconciler {
    let store: IndexStore
    let root: Int64
    let location: RootLocation
    let excluded: String
    let ignored: Set<String>
    let configuration: IndexExclusions
    var snapshot: [String: [DirectoryEntry]]? = nil
    var homeLibraryPath: String? = nil
    var willIndexFile: ((String) -> Void)? = nil
    var didWriteFile: ((String) -> Void)? = nil

    func reconcile(_ start: IndexedDirectory, didScan: ((String, Int, Int) -> Void)? = nil) throws {
        var pending = [start]
        while let directory = pending.popLast() {
            let result = try reconcileDirectory(directory)
            pending.append(contentsOf: result.children.reversed())
            didScan?(directory.path, result.items, result.children.count)
        }
    }

    func reconcileDirectory(_ directory: IndexedDirectory) throws -> (items: Int, children: [IndexedDirectory]) {
        let actual: [DirectoryEntry]
        do {
            if let snapshot {
                guard let rows = snapshot[directory.path] else { throw ScanFailure(path: directory.path, code: EACCES) }
                actual = rows
            } else {
                actual = try readDirectory(directory.path, on: location.device)
            }
        } catch let error as ScanFailure {
            if directory.path == location.path { throw error }
            try store.block(directory.id, true)
            return (0, [])
        }
        var children: [IndexedDirectory] = []
        try store.block(directory.id, false)
        var previous = try store.children(directory.id)
        let inheritedHidden = directory.hidden && directory.path != homeLibraryPath
        for var entry in actual {
            let childPath = joinPath(directory.path, entry.name)
            guard childPath != excluded, !ignored.contains(childPath),
                  !configuration.matches(childPath, directoryName: entry.kind == .directory ? entry.name : nil),
                  entry.name != ".DS_Store" || entry.kind == .directory else { continue }
            if entry.kind == .file { willIndexFile?(childPath) }
            entry.hidden = inheritedHidden || entry.hidden
            let old = previous.removeValue(forKey: Data(entry.name.utf8))
            if let old, old.entry.kind == entry.kind, old.entry.inode == entry.inode {
                if let indexedRead = old.indexedReadMilliseconds, entry.accessedMilliseconds == indexedRead {
                    entry.accessedMilliseconds = old.entry.accessedMilliseconds
                }
                // A scan can report an older atime than a recent open recorded by the app.
                if let recorded = old.entry.accessedMilliseconds, recorded > (entry.accessedMilliseconds ?? .min) {
                    entry.accessedMilliseconds = recorded
                }
                let visibilityChanged = old.entry.hidden != entry.hidden
                if visibilityChanged || old.entry.sizeBytes != entry.sizeBytes
                    || old.entry.modifiedMilliseconds != entry.modifiedMilliseconds
                    || old.entry.changedMilliseconds != entry.changedMilliseconds
                    || old.entry.accessedMilliseconds != entry.accessedMilliseconds {
                    try store.updateMetadata(old.id, entry: entry)
                    if entry.kind == .file { didWriteFile?(childPath) }
                }
                if entry.kind == .directory && (directory.recursive || old.blocked || visibilityChanged) {
                    children.append(IndexedDirectory(id: old.id, path: childPath, recursive: true, hidden: entry.hidden))
                }
                continue
            }
            if let old { try store.removeTree(old.id) }
            let id = try store.insert(entry, parent: directory.id, root: root)
            if entry.kind == .file { didWriteFile?(childPath) }
            if entry.kind == .directory {
                children.append(IndexedDirectory(id: id, path: childPath, recursive: true, hidden: entry.hidden))
            }
        }
        for removed in previous.values {
            try store.removeTree(removed.id)
        }
        return (actual.count, children)
    }

    func nearestIndexedDirectory(to path: String, startingAt rootEntry: Int64,
                                 recursive: Bool) throws -> IndexedDirectory {
        var directory = IndexedDirectory(id: rootEntry, path: location.path, recursive: recursive, hidden: false)
        guard containsPath(location.path, path) else { return directory }
        let components = path.utf8.dropFirst(location.path.utf8.count).split(separator: UInt8(ascii: "/"))
        let child = try store.database.prepare("""
            SELECT id, hidden FROM entries WHERE parent_id = ? AND name = ? AND kind = 2 AND blocked = 0
            """)
        for rawName in components {
            let name = String(decoding: rawName, as: UTF8.self)
            let path = joinPath(directory.path, name)
            try child.bind([.integer(directory.id), .text(name)])
            guard try child.step() else { break }
            directory = IndexedDirectory(id: child.integer(0), path: path, recursive: recursive, hidden: child.integer(1) != 0)
        }
        return directory
    }
}
