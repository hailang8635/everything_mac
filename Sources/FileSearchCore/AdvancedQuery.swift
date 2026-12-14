import CSQLite
import Foundation

/// Compiles expressions to parameterized SQLite predicates. Ordinary words keep the existing FTS fast path.
struct AdvancedQuery {
    private enum Token: Equatable {
        case word(String, literal: Bool)
        case open, close, or, not
    }

    private var tokens = [Token]()
    private var position = 0
    private let database: SQLiteConnection
    private let body: Bool
    private(set) var bindings: [SQLiteValue] = []
    private(set) var needsPath = false
    private(set) var needsBody = false
    private(set) var predicate = ""
    private var regexCount = 0

    init?(_ text: String, body: Bool, database: SQLiteConnection) throws {
        self.database = database
        self.body = body
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body && (trimmed.hasPrefix("/") || trimmed.hasPrefix("~/")) && !trimmed.contains(" ext:") &&
            !trimmed.contains("\"") && !trimmed.contains("*") && !trimmed.contains("?") { return nil }
        var word = ""
        var quoted = false
        var literal = false
        var advanced = false
        func flush() {
            if !word.isEmpty {
                tokens.append(.word(word, literal: literal))
                if !literal && (["size:", "dm:", "da:", "folder:", "file:", "regex:", "content:"].contains(where: word.lowercased().hasPrefix)
                    || (!body && word.contains(where: { "*?".contains($0) }))) { advanced = true }
            }
            word = ""
            literal = false
        }
        for c in trimmed {
            if c == "\"" {
                if !quoted && word.isEmpty { literal = true; advanced = true }
                quoted.toggle()
            } else if quoted {
                word.append(c)
            } else if c.isWhitespace {
                flush()
            } else if word.lowercased().hasPrefix("regex:") {
                word.append(c)
            } else if c == "!" && word.isEmpty {
                tokens.append(.not)
                advanced = true
            } else if "()|".contains(c) {
                flush()
                tokens.append(c == "(" ? .open : c == ")" ? .close : .or)
                advanced = true
            } else {
                word.append(c)
            }
        }
        flush()
        guard advanced, !tokens.isEmpty else { return nil }
        guard !quoted, tokens.count <= 256 else { throw IndexFailure("请补齐引号或缩短搜索条件。") }
        predicate = try expression(depth: 0)
        guard position == tokens.count else { throw IndexFailure("请检查括号。") }
    }

    private mutating func expression(depth: Int) throws -> String {
        guard depth < 24 else { throw IndexFailure("括号嵌套过多。") }
        var alternatives = [String]()
        repeat {
            var terms = [String]()
            while position < tokens.count && tokens[position] != .or && tokens[position] != .close {
                var negative = false
                while position < tokens.count && tokens[position] == .not { negative.toggle(); position += 1 }
                guard position < tokens.count else { throw IndexFailure("! 后需要条件。") }
                let token = tokens[position]
                position += 1
                let term: String
                switch token {
                case .open:
                    term = try expression(depth: depth + 1)
                    guard position < tokens.count, tokens[position] == .close else { throw IndexFailure("缺少右括号。") }
                    position += 1
                case .word(let word, let literal):
                    term = try condition(word, literal: literal)
                default: throw IndexFailure("缺少搜索词。")
                }
                terms.append(negative ? "NOT COALESCE((\(term)),0)" : "(\(term))")
            }
            guard !terms.isEmpty else { throw IndexFailure("请补全搜索条件。") }
            alternatives.append(terms.joined(separator: " AND "))
            if position == tokens.count || tokens[position] != .or { break }
            position += 1
            guard position < tokens.count else { throw IndexFailure("| 后需要条件。") }
        } while true
        return "(" + alternatives.joined(separator: " OR ") + ")"
    }

    private mutating func condition(_ word: String, literal: Bool) throws -> String {
        let parts = word.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let key = !literal && parts.count == 2 ? parts[0].lowercased() : ""
        let value = String(parts.last ?? "")
        switch key {
        case "file", "folder":
            let kind = key == "folder" ? 2 : 1
            return value.isEmpty ? "e.kind = \(kind)" : "e.kind = \(kind) AND " + match(value, column: "e.folded")
        case "ext":
            let values = value.split(whereSeparator: { ",;".contains($0) })
            guard !values.isEmpty else { throw IndexFailure("请输入扩展名。") }
            for ext in values { bindings.append(.text(foldSearchText(String(ext.drop(while: { $0 == "." }))))) }
            return "e.kind != 2 AND e.extension IN (" + Array(repeating: "?", count: values.count).joined(separator: ",") + ")"
        case "dm", "da", "size":
            return try comparison(key, value.lowercased())
        case "regex":
            guard let regex = try? NSRegularExpression(pattern: value, options: .caseInsensitive), !value.isEmpty else {
                throw IndexFailure("正则表达式无效。")
            }
            regexCount += 1
            let name = "name_regex_\(regexCount)"
            let code = sqlite3_create_function_v2(database.handle, name, 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                Unmanaged.passRetained(regex).toOpaque(), { ctx, _, args in
                    guard let ctx, let ptr = sqlite3_user_data(ctx), let data = sqlite3_value_text(args?[0]) else { return }
                    let rx = Unmanaged<NSRegularExpression>.fromOpaque(ptr).takeUnretainedValue()
                    let text = String(cString: data)
                    sqlite3_result_int(ctx, rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil ? 0 : 1)
                }, nil, nil, { ptr in
                    if let ptr { Unmanaged<NSRegularExpression>.fromOpaque(ptr).release() }
                })
            guard code == SQLITE_OK else { throw database.failure(code) }
            return "\(name)(e.name)"
        default: break
        }
        if key == "path" || (!body && !literal && word.contains("/") && key != "content" && !word.contains("://")) {
            let path = key == "path" ? value : word
            guard !path.isEmpty else { throw IndexFailure("请输入路径。") }
            let expanded = (path as NSString).expandingTildeInPath
            needsPath = true
            if expanded.hasPrefix("/"), !expanded.contains(where: { "*?".contains($0) }) {
                let folder = (try? canonicalPath(expanded)) ?? expanded
                if try SearchReader.directoryID(folder, database: database) != nil {
                    let prefix = foldSearchText(folder == "/" ? "/" : folder + "/")
                    bindings.append(.text(prefix))
                    return "instr(rtrim(folder.folded,'/') || '/', ?) = 1"
                }
            }
            return match(expanded, column: "rtrim(folder.folded,'/') || '/' || e.folded")
        }
        if body || key == "content" {
            needsBody = true
            return match(key == "content" ? value : word, column: "c.body", literal: true)
        }
        return match(word, column: "e.folded", literal: literal)
    }

    private mutating func match(_ text: String, column: String, literal: Bool = false) -> String {
        let pattern = foldSearchText(text)
        if !literal && pattern.contains(where: { "*?".contains($0) }) {
            bindings.append(.text(pattern.replacingOccurrences(of: "[", with: "[[]")))
            return "(\(column)) GLOB ?"
        }
        bindings.append(.text(pattern))
        return "instr(\(column), ?) > 0"
    }

    private mutating func comparison(_ key: String, _ input: String) throws -> String {
        let column = key == "size" ? "e.size_bytes" : (key == "dm" ? "e.modified_ms" : "e.accessed_ms")
        let op = [">=", "<=", ">", "<", "="].first(where: input.hasPrefix) ?? ""
        let parts = String(input.dropFirst(op.count)).components(separatedBy: "..")
        guard parts.count <= 2 && (parts.count == 1 || op.isEmpty) else { throw IndexFailure("范围格式无效。") }
        if key == "size" {
            let values = try parts.map(Self.bytes)
            bindings += values.map(SQLiteValue.integer)
            return values.count == 2 ? "\(column) BETWEEN ? AND ?" : "\(column) \(op.isEmpty ? "=" : op) ?"
        }
        let start = try Self.period(parts[0])
        if op.isEmpty || op == "=" {
            let end = try Self.period(parts.last!)
            bindings += [.integer(start.0), .integer(end.1)]
            return "\(column) >= ? AND \(column) < ?"
        }
        bindings.append(.integer(op == ">" || op == "<=" ? start.1 : start.0))
        return "\(column) \(op.hasPrefix(">") ? ">=" : "<") ?"
    }

    static func bytes(_ text: String) throws -> Int64 {
        let number = text.prefix { $0.isNumber || $0 == "." }
        let units = ["b", "kb", "mb", "gb", "tb"]
        let suffix = String(text.dropFirst(number.count))
        guard let n = Double(number), let power = units.firstIndex(of: suffix.isEmpty ? "b" : suffix) else {
            throw IndexFailure("大小格式示例 size:>100mb")
        }
        let value = n * pow(1024, Double(power))
        guard value >= 0, value < Double(Int64.max) else { throw IndexFailure("大小超出范围。") }
        return Int64(value)
    }

    static func period(_ text: String, now: Date = Date()) throws -> (Int64, Int64) {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
        var date = now
        let unit: Calendar.Component
        switch text {
        case "today": unit = .day
        case "yesterday": unit = .day; date = calendar.date(byAdding: .day, value: -1, to: now)!
        case "thisweek": unit = .weekOfYear
        case "thismonth": unit = .month
        case "thisyear": unit = .year
        default:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            guard let parsed = formatter.date(from: text), formatter.string(from: parsed) == text else {
                throw IndexFailure("日期示例 dm:today、dm:thisweek 或 dm:2026-12-14")
            }
            date = parsed
            unit = .day
        }
        guard let span = calendar.dateInterval(of: unit, for: date) else { throw IndexFailure("日期范围无效。") }
        return (Int64(span.start.timeIntervalSince1970 * 1000), Int64(span.end.timeIntervalSince1970 * 1000))
    }
}
