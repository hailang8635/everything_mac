import AppKit
import Carbon
import SwiftUI

extension Notification.Name {
    static let focusFileSearch = Notification.Name("everything_mac.FocusFileSearch")
}

@main
struct EverythingMacApp: App {
    @NSApplicationDelegateAdaptor(EverythingMacDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var model = SearchModel()

    var body: some Scene {
        Window(model.appName, id: "search") {
            SearchView(model: model)
                .onAppear { delegate.showSearch = focusSearch }
        }
        .defaultSize(width: 1160, height: 700)
        .commands {
            CommandGroup(after: .textEditing) {
                Button("聚焦搜索") { focusSearch() }
                    .keyboardShortcut("f", modifiers: .command)
                Button("聚焦搜索栏") { focusSearch() }
                    .keyboardShortcut("l", modifiers: .control)
                Button("打开搜索窗口") { focusSearch() }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
            }
            CommandGroup(after: .appSettings) {
                Button("完全磁盘访问权限…") { model.openDiskAccessSettings() }
            }
            CommandMenu("索引") { indexCommands }
        }

        Window("索引进度", id: "index-progress") {
            IndexProgressView(model: model)
        }
        .defaultSize(width: 760, height: 660)

        MenuBarExtra(model.appName, systemImage: "magnifyingglass") {
            Button("打开搜索") { focusSearch() }
            indexCommands
            Button("完全磁盘访问权限…") { model.openDiskAccessSettings() }
            Divider()
            Button("退出 \(model.appName)") { NSApp.terminate(nil) }
        }
    }

    @ViewBuilder
    private var indexCommands: some View {
        Button("索引进度…") {
            NSApp.activate()
            openWindow(id: "index-progress")
        }
        Button("打开索引日志目录…") { model.openIndexLogs() }
        Divider()
        Button("索引全部文件") {
            focusSearch()
            model.rebuild()
        }
        .disabled(model.roots.isEmpty || model.indexingManually || model.showingDiskAccess)
        Button("索引指定文件夹…") {
            focusSearch()
            model.chooseFolder(reindex: true)
        }
        .disabled(model.indexingManually || model.showingDiskAccess)
        Button("优先文件夹…") {
            focusSearch()
            model.editPriorityFolders()
        }
        .disabled(model.showingDiskAccess)
        Divider()
        Button("建立全部正文索引") {
            focusSearch()
            model.buildContentIndex()
        }
        .disabled(!model.canStartContentIndex)
        Button("建立指定文件夹的正文索引…") {
            focusSearch()
            model.chooseContentFolder()
        }
        .disabled(!model.canStartContentIndex)
        if model.indexingContents {
            Button("停止正文索引") { model.cancelContentIndex() }
        }
        Divider()
        Button("管理忽略规则…") {
            focusSearch()
            model.showingIgnoreRules = true
        }
        .disabled(model.showingDiskAccess)
        Button("编辑索引配置…") { model.editConfiguration() }
    }

    private func focusSearch() {
        NSApp.activate()
        openWindow(id: "search")
        NotificationCenter.default.post(name: .focusFileSearch, object: nil)
    }
}

final class EverythingMacDelegate: NSObject, NSApplicationDelegate {
    var showSearch: (() -> Void)?
    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)
        )
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(), { _, _, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                let delegate = Unmanaged<EverythingMacDelegate>.fromOpaque(context).takeUnretainedValue()
                delegate.showSearch?()
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard status == noErr else { return }
        eventHandler = handler
        let identifier = EventHotKeyID(signature: 0x4556_4D43, id: 1) // EVMC
        var key: EventHotKeyRef?
        if RegisterEventHotKey(
            UInt32(kVK_Space), UInt32(controlKey | optionKey), identifier,
            GetApplicationEventTarget(), 0, &key
        ) == noErr {
            hotKey = key
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }
}
