import Cocoa
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let core = VpnCore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        core.refreshServices()
        core.reapplyAll(silent: true)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            if let image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "VPN Router") {
                image.isTemplate = true
                button.image = image
                button.title = ""
            } else {
                // Фолбэк на случай, если SF Symbol почему-то не загрузился — без иконки нужен хоть текст.
                button.title = "VPN"
            }
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        let hosting = NSHostingController(rootView: ContentView(core: core))
        popover = NSPopover()
        popover.contentSize = NSSize(width: 460, height: 640)
        popover.behavior = .transient
        popover.contentViewController = hosting
    }

    @objc func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // Accessory-приложения (.accessory) не получают стандартное menu bar меню автоматически,
    // а без "Edit"-меню с привязанными селекторами cut:/copy:/paste:/selectAll:
    // стандартные сочетания Cmd+C/Cmd+V/Cmd+A/Cmd+Z не работают в текстовых полях SwiftUI.
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(NSMenuItem(title: "Quit VPN Router", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu

        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        NSApp.mainMenu = mainMenu
    }
}
