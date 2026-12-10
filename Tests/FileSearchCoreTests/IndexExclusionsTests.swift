import Foundation
import Testing
@testable import FileSearchCore

struct IndexExclusionsTests {
    @Test func testGlobMatchingAndNegation() {
        let rules = IndexExclusions(patterns: [
            "# comment", "  ", "node_modules/", "games/com.netease/", "**/build/**/tmp?.[ch]",
            "/scope/cache/**", "!/scope/cache/**/keep.txt", "*.log", "!important.log",
            "/scope/blocked/", "!/scope/blocked/keep.txt", "\\#draft", #"\!draft"#,
            #"file\[draft].txt"#, #"trailing\ "#, "trimmed   ",
        ])

        #expect(rules.excludes("/a/node_modules/source.js", isDirectory: false))
        #expect(!rules.excludes("/a/node_modules", isDirectory: false))
        #expect(rules.excludes("/a/games/com.netease"))
        #expect(!rules.excludes("/a/games/other/com.netease"))
        #expect(rules.excludes("/build/tmp1.c", isDirectory: false))
        #expect(rules.excludes("/project/build/deep/tmp2.h", isDirectory: false))
        #expect(!rules.excludes("/project/build/deep/tmp22.h", isDirectory: false))
        #expect(!rules.excludes("/scope/cache"))
        #expect(!rules.excludes("/scope/cache/keep.txt", isDirectory: false))
        #expect(rules.excludes("/scope/cache/deep/keep.txt", isDirectory: false))
        #expect(!rules.excludes("/elsewhere/scope/cache/drop.txt", isDirectory: false))
        #expect(rules.excludes("/scope/blocked/keep.txt", isDirectory: false))
        #expect(rules.excludes("/a/ordinary.log", isDirectory: false))
        #expect(!rules.excludes("/a/important.log", isDirectory: false))
        for name in ["#draft", "!draft", "file[draft].txt", "trailing ", "trimmed"] {
            #expect(rules.excludes("/a/" + name, isDirectory: false))
        }
        #expect(!rules.excludes("/a/trailing", isDirectory: false))
        #expect(!rules.excludes("/a/# comment", isDirectory: false))
    }

    @Test func testHomeAndAbsoluteAnchors() {
        let rules = IndexExclusions(patterns: ["~/Downloads/*.tmp", "/cache?/"])
        let home = NSHomeDirectory()
        #expect(rules.excludes(home + "/Downloads/file.tmp", isDirectory: false))
        #expect(!rules.excludes(home + "/Downloads/sub/file.tmp", isDirectory: false))
        #expect(!rules.excludes("/other/Downloads/file.tmp", isDirectory: false))
        #expect(rules.excludes("/cache1/entry", isDirectory: false))
        #expect(!rules.excludes("/other/cache1/entry", isDirectory: false))
    }
}
