import AppKit
import KeyboardShortcuts

@MainActor final class AppPresence {
    var menu: NSMenu?
    private(set) var item: NSStatusItem?
    private var applying = false

    func apply(_ model: SettingsModel) {
        guard !applying, let menu else { return }
        applying = true
        defer { applying = false }
        model.presenceError = nil
        let policy: NSApplication.ActivationPolicy = model.dock ? .regular : .accessory
        if NSApp.activationPolicy() != policy && !NSApp.setActivationPolicy(policy) {
            model.dock = NSApp.activationPolicy() == .regular
            model.presenceError = "macOS could not change Dock visibility."
        }
        if !model.dock && !model.menuBar && KeyboardShortcuts.Name.toggleNote.shortcut == nil {
            model.menuBar = true
            model.presenceError = "Set a Show Note shortcut before hiding both icons."
        }
        UserDefaults.standard.set(model.dock,forKey:"showDock")
        UserDefaults.standard.set(model.menuBar,forKey:"showMenuBar")
        if model.menuBar {
            let icon = item ?? NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
            if item == nil {
                icon.menu = menu
                let image = NSImage(systemSymbolName:"text.page",accessibilityDescription:"Memoize")
                    ?? NSImage(systemSymbolName:"note.text",accessibilityDescription:"Memoize")
                image?.isTemplate = true
                icon.button?.image = image
                item = icon
            }
            if !icon.isVisible { icon.isVisible = true }
            NativeWindowPrivacy.statusBarWindow = icon.button?.window
        } else if let item {
            NSStatusBar.system.removeStatusItem(item)
            self.item = nil
            NativeWindowPrivacy.statusBarWindow = nil
        }
    }
}
