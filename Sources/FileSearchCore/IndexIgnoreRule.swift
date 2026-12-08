import Foundation

public struct IndexIgnoreRule: Identifiable, Hashable, Sendable {
    public let path: String
    public let isDirectory: Bool

    public var id: String { path }

    public init(path: String, isDirectory: Bool) {
        self.path = path
        self.isDirectory = isDirectory
    }
}
