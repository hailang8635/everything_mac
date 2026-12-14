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
                .background(WindowReference { delegate.searchWindow = $0 })
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
                    if note.object as? NSWindow === delegate.searchWindow { delegate.layoutIndexProgress() }
                }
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
                .background(WindowReference { delegate.indexProgressWindow = $0 })
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                    if note.object as? NSWindow === delegate.indexProgressWindow { delegate.layoutIndexProgress() }
                }
        }
        .defaultSize(width: 928, height: 560)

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
            if delegate.searchWindow?.isVisible != true { openWindow(id: "search") }
            openWindow(id: "index-progress")
            delegate.layoutIndexProgress()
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
        Button("添加网络共享目录…") { focusSearch(); model.chooseShare() }
            .disabled(model.showingDiskAccess)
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

private struct WindowReference: NSViewRepresentable {
    let attach: (NSWindow) -> Void

    func makeNSView(context: Context) -> Observer {
        Observer(attach: attach)
    }

    func updateNSView(_ view: Observer, context: Context) {
        view.attach = attach
    }

    final class Observer: NSView {
        var attach: (NSWindow) -> Void

        init(attach: @escaping (NSWindow) -> Void) {
            self.attach = attach
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { return nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attach(window) }
        }
    }
}

final class EverythingMacDelegate: NSObject, NSApplicationDelegate {
    var showSearch: (() -> Void)?
    weak var searchWindow: NSWindow?
    weak var indexProgressWindow: NSWindow?
    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?

    func layoutIndexProgress() {
        guard let parent = searchWindow, parent.isVisible,
              let progress = indexProgressWindow, progress.isVisible else { return }
        if progress.parent !== parent { parent.addChildWindow(progress, ordered: .above) }
        let bounds = parent.frame
        let frame = bounds.insetBy(dx: bounds.width * 0.1, dy: bounds.height * 0.1)
        if progress.frame != frame { progress.setFrame(frame, display: true) }
    }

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
