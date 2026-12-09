import Darwin
import Foundation

final class IndexFileLog {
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
