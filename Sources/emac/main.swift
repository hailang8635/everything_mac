import FileSearchCore
import Foundation

let usage = """
emac [--db PATH] [--hidden] [--content] [--limit N] [--sort name|path|size|modified|accessed]
     [--asc|--desc] [--format txt|json|csv|nul] [--] '查询'
示例  emac --format json --limit 20 'ext:pdf;docx !备份'
默认只读现有索引，按最近访问倒序输出全部路径。-0 输出 NUL 分隔路径。
"""
enum ArgumentError: Error { case invalid }

func run() throws {
    var database = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(IndexDataDirectory.directoryName).appendingPathComponent(IndexDataDirectory.databaseName)
    var words = [String]()
    var format = OutputFormat.txt
    var limit: Int?
    var hidden = false, content = false, positional = false, ascending = false
    var field = SearchOrdering.Field.accessed
    var args = CommandLine.arguments.dropFirst().makeIterator()
    while let argument = args.next() {
        if positional { words.append(argument); continue }
        switch argument {
        case "--": positional = true
        case "--db":
            guard let path = args.next() else { throw ArgumentError.invalid }
            database = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        case "--format":
            guard let value = OutputFormat(rawValue: args.next() ?? "") else { throw ArgumentError.invalid }
            format = value
        case "--limit":
            guard let value = Int(args.next() ?? ""), value > 0 else { throw ArgumentError.invalid }
            limit = value
        case "--sort":
            guard let value = SearchOrdering.Field(rawValue: args.next() ?? "") else { throw ArgumentError.invalid }
            field = value
        case "--hidden": hidden = true
        case "--content": content = true
        case "--asc": ascending = true
        case "--desc": ascending = false
        case "-0": format = .nul
        case "-h", "--help": print(usage); return
        default:
            guard !argument.hasPrefix("-") else { throw ArgumentError.invalid }
            words.append(argument)
        }
    }
    guard !words.isEmpty else { throw ArgumentError.invalid }
    let request = SearchRequest(text: words.joined(separator: " "), showHidden: hidden, searchContents: content,
                                ordering: .init(field: field, ascending: ascending))
    try FileIndex(database: database).write(request, to: .standardOutput, format: format, limit: limit)
}

do { try run() }
catch {
    let message = error is ArgumentError ? usage : error.localizedDescription
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(error is ArgumentError ? 2 : 1)
}
