struct RecentIndexFiles {
    private static let capacity = 12
    private var paths: [String] = []
    private var next = 0

    mutating func append(_ path: String) {
        if paths.count < Self.capacity {
            paths.append(path)
        } else {
            paths[next] = path
        }
        next = (next + 1) % Self.capacity
    }

    var newestFirst: [String] {
        (0..<paths.count).map { offset in
            paths[(next + paths.count - 1 - offset) % paths.count]
        }
    }
}
