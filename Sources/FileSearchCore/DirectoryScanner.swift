import CDirectoryScan
import Darwin
import CryptoKit
import Foundation

struct ScanFailure: LocalizedError {
    let path: String
    let code: Int32

    var errorDescription: String? {
        "\(path) · \(String(cString: strerror(code)))"
    }
}

struct RootLocation {
    let path: String
    let device: dev_t
    let inode: UInt64
    let mountPath: String

    let shareIdentity: String?

    init(path: String, network: Bool = false) throws {
        var device: dev_t = 0
        var inode: UInt64 = 0
        var localAPFS = false
        var mountPath = [CChar](repeating: 0, count: Int(PATH_MAX))
        var share = mountPath
        let capacity = mountPath.count
        let status = ms_root_info(path, &device, &inode, &localAPFS, &mountPath, capacity, &share, capacity)
        guard status == 0 else { throw ScanFailure(path: path, code: status) }
        if network {
            guard share[0] != 0 else { throw IndexFailure("未挂载网络共享，或该目录是本地文件夹。") }
            shareIdentity = "share:" + Data(SHA256.hash(data: Data(String(cString: share).utf8))).base64EncodedString()
        } else if localAPFS {
            shareIdentity = nil
        } else {
            throw IndexFailure("首版支持本机挂载的 APFS 目录。")
        }

        self.path = path
        self.device = device
        self.inode = inode
        self.mountPath = String(cString: mountPath)
    }
}

func canonicalPath(_ path: String) throws -> String {
    guard let canonical = realpath(path, nil) else {
        throw ScanFailure(path: path, code: errno)
    }
    defer { free(canonical) }
    return String(cString: canonical)
}

private final class ScanEntries {
    var values: [DirectoryEntry] = []
}

func readDirectory(_ path: String, on device: dev_t) throws -> [DirectoryEntry] {
    let entries = ScanEntries()
    let context = Unmanaged.passUnretained(entries).toOpaque()
    let append: ms_entry_callback = { bytes, length, metadata, context in
        guard let bytes, let metadata, let context else { return }
        let entries = Unmanaged<ScanEntries>.fromOpaque(context).takeUnretainedValue()
        let rawName = UnsafeRawBufferPointer(start: bytes, count: length)
        let name = String(decoding: rawName, as: UTF8.self)
        let info = metadata.pointee
        entries.values.append(DirectoryEntry(
            name: name, kind: FileKind(rawValue: Int(info.kind)) ?? .other, inode: info.inode, hidden: info.hidden,
            sizeBytes: info.size_bytes >= 0 ? info.size_bytes : nil,
            modifiedMilliseconds: milliseconds(info.modified),
            changedMilliseconds: milliseconds(info.changed),
            accessedMilliseconds: info.kind == MS_KIND_FILE ? milliseconds(info.accessed) : nil
        ))
    }
    var status = ms_read_children(path, device, true, append, context)
    if [ENOTSUP, ENOSYS, EINVAL, EIO].contains(status) {
        entries.values.removeAll(keepingCapacity: true)
        status = ms_read_children(path, device, false, append, context)
    }
    guard status == 0 else { throw ScanFailure(path: path, code: status) }
    return entries.values
}

func milliseconds(_ timestamp: timespec) -> Int64? {
    let (seconds, secondsOverflow) = Int64(timestamp.tv_sec).multipliedReportingOverflow(by: 1_000)
    let (value, fractionOverflow) = seconds.addingReportingOverflow(Int64(timestamp.tv_nsec) / 1_000_000)
    return secondsOverflow || fractionOverflow ? nil : value
}
