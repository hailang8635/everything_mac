import Darwin
import Foundation

struct IndexExclusions {
    private let rules: [IgnorePattern]

    init(patterns: [String] = []) {
        rules = patterns.compactMap(IgnorePattern.init)
    }

    init(_ rawPaths: [String], directoryNames: [String] = []) {
        self.init(patterns: IndexConfiguration.convertLegacyPatterns(paths: rawPaths, names: directoryNames))
    }

    var explicitDirectoryPaths: Set<String> {
        Set(rules.compactMap(\.literalDirectoryPath).filter {
            matches($0, directoryName: ($0 as NSString).lastPathComponent)
        })
    }

    func matches(_ path: String, directoryName: String? = nil) -> Bool {
        matchingRule(path, directoryName: directoryName)?.excludes == true
    }

    private func matchingRule(_ path: String, directoryName: String?) -> IgnorePattern? {
        guard !rules.isEmpty else { return nil }
        let name = directoryName ?? (path as NSString).lastPathComponent
        return rules.reversed().first { $0.matches(path, name: name, isDirectory: directoryName != nil) }
    }

    func excludes(_ path: String, isDirectory: Bool = true) -> Bool {
        exclusionRule(for: path, isDirectory: isDirectory) != nil
    }

    func exclusionRule(for path: String, isDirectory: Bool, mountedShare: Bool = false) -> String? {
        guard !rules.isEmpty else { return nil }
        var current = path
        var directory = isDirectory
        while !current.isEmpty {
            if mountedShare && current == "/Volumes" { break }
            let name = directory ? (current as NSString).lastPathComponent : nil
            if let rule = matchingRule(current, directoryName: name), rule.excludes { return rule.source }
            if current == "/" { break }
            current = (current as NSString).deletingLastPathComponent
            directory = true
        }
        return nil
    }

}

struct IgnorePattern {
    private enum Component {
        case literal(String)
        case glob(String)
        case recursive

        init(_ value: String) {
            if value == "**" {
                self = .recursive
            } else if let literal = Self.unescape(value) {
                self = .literal(literal)
            } else {
                self = .glob(value)
            }
        }

        var literal: String? {
            guard case .literal(let value) = self else { return nil }
            return value
        }

        func matches(_ value: String) -> Bool {
            switch self {
            case .literal(let literal): return literal == value
            case .glob(let pattern): return fnmatch(pattern, value, FNM_PATHNAME) == 0
            case .recursive: return true
            }
        }

        private static func unescape(_ pattern: String) -> String? {
            var result = ""
            var iterator = pattern.makeIterator()
            while let character = iterator.next() {
                switch character {
                case "*", "?", "[": return nil
                case "\\":
                    guard let next = iterator.next() else { return nil }
                    result.append(next)
                default: result.append(character)
                }
            }
            return result
        }
    }

    private struct PathPattern {
        let components: [Component]
        let prefix: String
        let exact: Bool

        init(_ components: [Component], anchored: Bool) {
            self.components = components
            let literals = components.prefix { $0.literal != nil }.compactMap(\.literal)
            prefix = anchored ? "/" + literals.joined(separator: "/") : ""
            exact = anchored && literals.count == components.count
        }

        func matches(_ path: String) -> Bool {
            if exact { return path == prefix }
            guard prefix.isEmpty || containsPath(prefix, path) else { return false }
            let segments = path.split(separator: "/").map(String.init)
            var segment = 0
            var pattern = 0
            var retry: (pattern: Int, segment: Int)?
            while segment < segments.count {
                if pattern < components.count {
                    if case .recursive = components[pattern] {
                        retry = (pattern + 1, segment)
                        pattern += 1
                        continue
                    }
                    if components[pattern].matches(segments[segment]) {
                        pattern += 1
                        segment += 1
                        continue
                    }
                }
                guard let last = retry, last.segment < segments.count else { return false }
                segment = last.segment + 1
                pattern = last.pattern
                retry = (pattern, segment)
            }
            return components[pattern...].allSatisfy {
                if case .recursive = $0 { return true }
                return false
            }
        }
    }

    let source: String
    let excludes: Bool
    private let directoryOnly: Bool
    private let basename: Component?
    private let paths: [PathPattern]
    let literalDirectoryPath: String?

    init?(_ raw: String) {
        var pattern = raw
        while pattern.hasSuffix(" ") {
            let backslashes = pattern.dropLast().reversed().prefix { $0 == "\\" }.count
            if !backslashes.isMultiple(of: 2) { break }
            pattern.removeLast()
        }
        guard !pattern.isEmpty, !pattern.hasPrefix("#") else { return nil }
        let positive = !pattern.hasPrefix("!")
        if !positive { pattern.removeFirst() }
        guard !pattern.isEmpty else { return nil }

        source = raw
        excludes = positive
        let rootOnly = pattern.allSatisfy { $0 == "/" }
        directoryOnly = pattern.hasSuffix("/")
        let home = pattern.hasPrefix("~/")
        let anchored = pattern.hasPrefix("/") || home
        if home { pattern.removeFirst(2) }
        let segments = pattern.split(separator: "/").map { Component(String($0)) }
        if !anchored, segments.count == 1 {
            basename = segments[0]
            paths = []
            literalDirectoryPath = nil
            return
        }

        basename = nil
        var components = home ? NSHomeDirectory().split(separator: "/").map { Component.literal(String($0)) } : []
        components += segments
        if !anchored, !pattern.hasPrefix("**/") { components.insert(.recursive, at: 0) }
        if !rootOnly, case .recursive? = components.last {
            // A trailing /** matches descendants, starting one level below the directory.
            components.append(.glob("*"))
        }
        var variants = [PathPattern(components, anchored: anchored)]
        if anchored {
            let literals = components.prefix { $0.literal != nil }.compactMap(\.literal)
            let prefix = "/" + literals.joined(separator: "/")
            let resolved = Self.resolvedPrefix(prefix)
            if resolved != prefix {
                let canonical = resolved.split(separator: "/").map { Component.literal(String($0)) }
                variants.append(PathPattern(canonical + components.dropFirst(literals.count), anchored: true))
            }
        }
        paths = variants
        literalDirectoryPath = positive && directoryOnly && variants[0].exact ? variants.last?.prefix : nil
    }

    var literalDirectoryName: String? {
        excludes && directoryOnly ? basename?.literal : nil
    }

    func matches(_ path: String, name: String, isDirectory: Bool) -> Bool {
        guard !directoryOnly || isDirectory else { return false }
        if let basename { return basename.matches(name) }
        return paths.contains { $0.matches(path) }
    }

    static func literal(_ path: String, directory: Bool) -> String {
        var path = path
        while directory && path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        let escaped = path.enumerated().map { index, character in
            if index == 0 && (character == "#" || character == "!") { return "\\" + String(character) }
            switch character {
            case "*", "?", "[", "\\": return "\\" + String(character)
            default: return String(character)
            }
        }.joined()
        if directory { return escaped.hasSuffix("/") ? escaped : escaped + "/" }
        return escaped.hasSuffix(" ") ? String(escaped.dropLast()) + #"\ "# : escaped
    }

    private static func resolvedPrefix(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath
        if let resolved = try? canonicalPath(standardized) { return resolved }
        // Resolve aliases even when the last part of the prefix does not exist yet.
        guard standardized != "/" else { return standardized }
        let parent = (standardized as NSString).deletingLastPathComponent
        return joinPath(resolvedPrefix(parent), (standardized as NSString).lastPathComponent)
    }
}
