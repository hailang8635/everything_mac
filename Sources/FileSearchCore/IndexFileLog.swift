import Darwin
import Foundation

final class IndexFileLog {
    private static let retention: TimeInterval = 24 * 60 * 60
    private static let filenamePattern = #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}"#
        + #"(?:-incremental|T[0-9]{2}-[0-9]{2}-[0-9]{2}Z-(?:files|content|incremental)-"#
        + #"[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})\.jsonl\z"#

    enum Kind: String {
        case files, content, incremental
    }

    private struct Entry: Encodable {
        let path: String
    }

    private let url: URL
    private let openMode: Int32
    private let encoder = JSONEncoder()
    private let onError: (String) -> Void
    private var handle: FileHandle?
    private var failed = false

    init(in directory: URL, kind: Kind, onError: @escaping (String) -> Void) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        switch kind {
        case .incremental:
            url = directory.appendingPathComponent("\(timestamp.prefix(10))-incremental.jsonl")
            openMode = O_APPEND | O_NOFOLLOW | O_NONBLOCK
        case .files, .content:
            let time = timestamp.replacingOccurrences(of: ":", with: "-")
            url = directory.appendingPathComponent("\(time)-\(kind.rawValue)-\(UUID().uuidString).jsonl")
            openMode = O_EXCL
        }
        encoder.outputFormatting = .withoutEscapingSlashes
        self.onError = onError
    }

    deinit { try? handle?.close() }

    static func removeExpired(in directory: URL, now: Date = Date()) throws {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard folder >= 0 else {
            let code = errno
            if code == ENOENT { return }
            throw ScanFailure(path: directory.path, code: code)
        }
        defer { close(folder) }

        let cutoff = now.timeIntervalSince1970 - retention
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
            where name.range(of: filenamePattern, options: .regularExpression) != nil {
            try removeExpiredFile(name, in: directory, descriptor: folder, before: cutoff)
        }
    }

    private static func removeExpiredFile(_ name: String, in directory: URL,
                                          descriptor folder: Int32, before cutoff: TimeInterval) throws {
        let path = directory.appendingPathComponent(name).path
        let file = openat(folder, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else {
            let code = errno
            if code == ENOENT || code == ELOOP { return }
            throw ScanFailure(path: path, code: code)
        }
        defer { close(file) }

        // A long-running content job may still be writing to a log with an old modification time.
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            if code == EWOULDBLOCK { return }
            throw ScanFailure(path: path, code: code)
        }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw ScanFailure(path: path, code: errno) }
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        guard info.st_mode & S_IFMT == S_IFREG, modified < cutoff else { return }

        guard unlinkat(folder, name, 0) == 0 || errno == ENOENT else { throw ScanFailure(path: path, code: errno) }
    }

    func begin() {
        guard handle == nil, !failed else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let descriptor = open(url.path, O_WRONLY | O_CREAT | O_CLOEXEC | openMode, 0o600)
            guard descriptor >= 0 else { throw ScanFailure(path: url.path, code: errno) }
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw ScanFailure(path: url.path, code: errno) }
            guard info.st_mode & S_IFMT == S_IFREG else { throw ScanFailure(path: url.path, code: EINVAL) }
            guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else { throw ScanFailure(path: url.path, code: errno) }
        } catch {
            report(error)
        }
    }

    func append(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        begin()
        guard let handle, !failed else { return }
        do {
            var data = Data()
            for path in paths {
                try data.append(encoder.encode(Entry(path: path)))
                data.append(0x0A)
            }
            try handle.write(contentsOf: data)
        } catch {
            report(error)
        }
    }

    private func report(_ error: Error) {
        failed = true
        onError("无法写入索引日志：\(error.localizedDescription)")
    }
}
