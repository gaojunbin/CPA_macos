import AppKit

/// CPA never shows a menu bar, but key equivalents still go through the main menu.
/// These menus give text fields copy and paste, and windows Command-W.
@MainActor
enum MainMenu {
    static func install() {
        let menu = NSMenu()
        menu.addItem(submenu(NSMenu(title: "CPA"), items: [
            item("退出 CPA", #selector(NSApplication.terminate(_:)), "q")
        ]))
        menu.addItem(submenu(NSMenu(title: "编辑"), items: [
            item("撤销", Selector(("undo:")), "z"),
            item("重做", Selector(("redo:")), "Z"),
            .separator(),
            item("剪切", #selector(NSText.cut(_:)), "x"),
            item("拷贝", #selector(NSText.copy(_:)), "c"),
            item("粘贴", #selector(NSText.paste(_:)), "v"),
            item("全选", #selector(NSText.selectAll(_:)), "a")
        ]))
        menu.addItem(submenu(NSMenu(title: "窗口"), items: [
            item("关闭", #selector(NSWindow.performClose(_:)), "w"),
            item("最小化", #selector(NSWindow.performMiniaturize(_:)), "m")
        ]))
        NSApp.mainMenu = menu
    }

    private static func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        NSMenuItem(title: title, action: action, keyEquivalent: key)
    }

    private static func submenu(_ menu: NSMenu, items: [NSMenuItem]) -> NSMenuItem {
        items.forEach(menu.addItem)
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}
