import CoreServices
import Darwin
import Foundation

struct FileEvent {
    let path: String
    let flags: FSEventStreamEventFlags
    let id: FSEventStreamEventId

    func has(_ flag: Int) -> Bool { flags & FSEventStreamEventFlags(flag) != 0 }
}

struct VolumeEvents {
    let relativeRoot: String
    let identity: String?
    let lastID: FSEventStreamEventId

    init(location: RootLocation) throws {
        if containsPath(location.mountPath, location.path) {
            let suffix = location.path.utf8.dropFirst(location.mountPath.utf8.count)
            relativeRoot = String(decoding: suffix.drop(while: { $0 == UInt8(ascii: "/") }), as: UTF8.self)
        } else {
            // The APFS Data volume is also presented at locations such as /Users.
            let suffixed = joinPath(location.mountPath, String(location.path.drop(while: { $0 == "/" })))
            var info = stat()
            guard lstat(suffixed, &info) == 0,
                  info.st_dev == location.device, info.st_ino == location.inode else {
                throw IndexFailure("无法识别该目录在 APFS 卷上的位置。")
            }
            relativeRoot = String(location.path.drop(while: { $0 == "/" }))
        }
        let uuid = FSEventsCopyUUIDForDevice(location.device)
        identity = uuid.map { CFUUIDCreateString(kCFAllocatorDefault, $0) as String }
        lastID = FSEventsGetLastEventIdForDeviceBeforeTime(location.device, Date().timeIntervalSince1970)
    }

    func resolve(_ path: String, root: String) -> String? {
        let volumePath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if volumePath == relativeRoot { return root }
        if relativeRoot.isEmpty { return joinPath(root, volumePath) }
        if volumePath.isEmpty || relativeRoot.hasPrefix(volumePath + "/") { return root }
        let prefix = relativeRoot + "/"
        guard volumePath.hasPrefix(prefix) else { return nil }
        return joinPath(root, String(decoding: volumePath.utf8.dropFirst(prefix.utf8.count), as: UTF8.self))
    }
}

final class FileEventStream {
    private final class Receiver {
        let receive: ([FileEvent]) -> Void
        init(_ receive: @escaping ([FileEvent]) -> Void) { self.receive = receive }
    }

    private let stream: FSEventStreamRef

    init(device: dev_t, path: String, since: FSEventStreamEventId?, queue: DispatchQueue,
         receive: @escaping ([FileEvent]) -> Void) throws {
        let receiver = Receiver(receive)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(receiver).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<Receiver>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                if let info { Unmanaged<Receiver>.fromOpaque(info).release() }
            },
            copyDescription: nil
        )
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagIgnoreSelf
        let paths = [path] as CFArray

        guard let stream = FSEventStreamCreateRelativeToDevice(
            kCFAllocatorDefault, { _, info, count, eventPaths, eventFlags, ids in
                guard let info else { return }
                let receiver = Unmanaged<Receiver>.fromOpaque(info).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as NSArray
                var batch: [FileEvent] = []
                batch.reserveCapacity(count)
                for index in 0..<count {
                    guard let path = paths[index] as? String else { continue }
                    batch.append(FileEvent(path: path, flags: eventFlags[index], id: ids[index]))
                }
                receiver.receive(batch)
            }, &context, device, paths, since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.18, FSEventStreamCreateFlags(flags)
        ) else {
            throw IndexFailure("无法创建文件变更监听。")
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw IndexFailure("无法启动文件变更监听。")
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
