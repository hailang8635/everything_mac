import Darwin
import Foundation

struct ShareSnapshot {
    typealias Reader = (String, String, IndexExclusions, Set<String>) throws -> ShareSnapshot
    let location: RootLocation
    let rows: [String: [DirectoryEntry]]

    static func read(_ path: String, identity: String, config: IndexExclusions,
                     ignored: Set<String>) throws -> Self {
        let location = try RootLocation(path: path, network: true)
        guard location.shareIdentity == identity else { throw IndexFailure("挂载的共享已改变，请重新添加。") }
        var rows: [String: [DirectoryEntry]] = [:]
        var pending = [path]
        while let next = pending.popLast() {
            do {
                let children = try readDirectory(next, on: location.device)
                rows[next] = children
                for item in children where item.kind == .directory {
                    let child = joinPath(next, item.name)
                    if !ignored.contains(child) && !config.matches(child, directoryName: item.name) { pending.append(child) }
                }
            } catch let error as ScanFailure where next != path && [EPERM, EACCES, ENOENT].contains(error.code) {
                continue
            }
        }
        let checked = try RootLocation(path: path, network: true)
        guard checked.device == location.device, checked.inode == location.inode, checked.shareIdentity == identity else {
            throw IndexFailure("扫描时共享已变更。")
        }
        return Self(location: location, rows: rows)
    }
}
