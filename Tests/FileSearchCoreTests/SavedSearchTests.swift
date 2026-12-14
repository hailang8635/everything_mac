import Testing
import Foundation
@testable import FileSearchCore

struct SavedSearchTests {
    @Test func bookmarkRoundTripAndHistoryPrivacy() throws {
        var library = SearchLibrary()
        let state = SavedSearch(text: "合同 !草稿", scope: "全部索引", fileType: "文档", hidden: true,
                                contents: false, field: .path, ascending: true)
        library.record(state)
        #expect(library.history.isEmpty)
        library.historyEnabled = true
        library.record(state)
        library.record(state)
        #expect(library.history == [state])
        var item = SearchBookmark(name: "测试", search: state)
        library.save(item)
        item.search.text = "*.sql"
        library.save(item)
        let data = try JSONEncoder().encode(library)
        let saved = try JSONDecoder().decode(SearchLibrary.self, from: data)
        #expect(saved.custom == [item])
        #expect(saved.history.first?.field == .path)
        #expect(SearchLibrary.builtins.count == 6)
        library.historyEnabled = false
        #expect(library.history.isEmpty)
    }
}
