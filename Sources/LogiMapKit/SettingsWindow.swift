import AppKit
import SwiftUI

/// The standard macOS settings window: a toolbar of pages, titled after the one showing.
@MainActor
final class SettingsWindow: NSWindow, NSToolbarDelegate {
    private final class Selection: ObservableObject { @Published var tab = SettingsView.Tab.buttons }

    private struct Root: View {
        let model: AppModel
        @ObservedObject var selection: Selection
        var body: some View { SettingsView(model: model, tab: selection.tab) }
    }

    private let selection = Selection()

    convenience init(model: AppModel) {
        self.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let hosting = NSHostingController(rootView: Root(model: model, selection: selection))
        hosting.sizingOptions = .preferredContentSize
        contentViewController = hosting
        isReleasedWhenClosed = false
        // Follow the user, so switching desktops never jumps back to this window.
        collectionBehavior = .moveToActiveSpace
        let toolbar = NSToolbar(identifier: "Settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbarStyle = .preference
        self.toolbar = toolbar
        show(.buttons)
    }

    func show(_ tab: SettingsView.Tab) {
        selection.tab = tab
        title = tab.rawValue
        toolbar?.selectedItemIdentifier = .init(tab.rawValue)
    }

    @objc private func choose(_ item: NSToolbarItem) {
        if let tab = SettingsView.Tab(rawValue: item.itemIdentifier.rawValue) { show(tab) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsView.Tab.allCases.map { .init($0.rawValue) }
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = SettingsView.Tab(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.rawValue
        item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil)
        item.target = self
        item.action = #selector(choose)
        return item
    }
}
