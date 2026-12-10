import AppKit
import ApplicationServices

@MainActor
enum Jump {
    private static var promptedForAccess = false

    static func to(_ item: Item) {
        var pid = item.pid
        while pid > 1 {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                app.activate()
                if app.bundleIdentifier?.hasPrefix("dev.warp.") == true, let title = item.tabTitle, !title.isEmpty {
                    focusWarpTab(pid: pid, title: title)
                }
                return
            }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return }
            let parent = info.kp_eproc.e_ppid
            guard parent != pid else { return }
            pid = parent
        }
    }

    nonisolated static func matchingTitle(_ query: String, in titles: [String]) -> Int? {
        guard !query.isEmpty else { return nil }
        return titles.firstIndex { $0.localizedCaseInsensitiveContains(query) }
    }

    private static func focusWarpTab(pid: pid_t, title: String) {
        if !AXIsProcessTrusted() {
            guard !promptedForAccess else { return }
            promptedForAccess = true
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            guard AXIsProcessTrustedWithOptions(options) else { return }
        }

        let app = AXUIElementCreateApplication(pid)
        let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        for window in windows {
            let tabs = tabs(in: window)
            let titles = tabs.map { tab in
                let title: String? = attribute(tab, kAXTitleAttribute)
                let description: String? = attribute(tab, kAXDescriptionAttribute)
                return [title, description].compactMap { $0 }.joined(separator: " ")
            }
            if let index = matchingTitle(title, in: titles) {
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementPerformAction(tabs[index], kAXPressAction as CFString)
                return
            }
        }
        let titles = windows.map { (attribute($0, kAXTitleAttribute) as String?) ?? "" }
        if let index = matchingTitle(title, in: titles) {
            AXUIElementPerformAction(windows[index], kAXRaiseAction as CFString)
        }
    }

    private static func tabs(in element: AXUIElement, insideTabGroup: Bool = false) -> [AXUIElement] {
        let role: String? = attribute(element, kAXRoleAttribute)
        if role == "AXTab" || role == "AXTabButton" || (insideTabGroup && role == kAXRadioButtonRole) {
            return [element]
        }
        if role == kAXTabGroupRole, let tabs: [AXUIElement] = attribute(element, kAXTabsAttribute), !tabs.isEmpty {
            return tabs
        }
        if role == kAXTextAreaRole || role == kAXScrollAreaRole { return [] }
        let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
        return children.flatMap { tabs(in: $0, insideTabGroup: insideTabGroup || role == kAXTabGroupRole) }
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
