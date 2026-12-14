import CryptoKit
import Darwin
import Foundation

public struct DuplicateReport: Sendable {
    public var groups: [[SearchResult]] = []
    public var skipped = 0
}

public enum DuplicateFinder {
    /// Hash only equal-sized regular files. Count a device/inode once, even across hard links.
    public static func find(_ items: [SearchResult], cancellation: SearchCancellation) throws -> DuplicateReport {
        try cancellation.check()
        let buckets = Dictionary(grouping: items.filter { $0.kind == .file && $0.sizeBytes != nil }, by: \.sizeBytes)
        var report = DuplicateReport()
        var seen = Set<String>()
        for candidates in buckets.values where candidates.count > 1 {
            var hashes: [Data: [SearchResult]] = [:]
            for item in candidates {
                try cancellation.check()
                do {
                    if let digest = try digest(item, seen: &seen, cancellation: cancellation) {
                        hashes[digest, default: []].append(item)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { report.skipped += 1 }
            }
            report.groups += hashes.values.filter { $0.count > 1 }
        }
        report.groups.sort { ($0[0].sizeBytes ?? 0) > ($1[0].sizeBytes ?? 0) }
        return report
    }

    private static func digest(_ item: SearchResult, seen: inout Set<String>,
                               cancellation: SearchCancellation) throws -> Data? {
        let fd = open(item.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ScanFailure(path: item.path, code: errno) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_size == item.sizeBytes else { throw IndexFailure("文件已变化") }
        let identity = "\(before.st_dev):\(before.st_ino)"
        guard !seen.contains(identity) else { return nil }
        var hash = SHA256()
        while let block = try file.read(upToCount: 512 * 1024), !block.isEmpty {
            try cancellation.check()
            hash.update(data: block)
        }
        guard fstat(fd, &after) == 0, after.st_size == before.st_size,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw IndexFailure("文件已变化") }
        seen.insert(identity)
        return Data(hash.finalize())
    }
}
