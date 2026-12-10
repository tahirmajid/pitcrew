import AppKit
import ApplicationServices

@MainActor
enum Jump {
    private static var promptedForAccess = false

    static func to(_ item: Item) {
        var pid = item.pid
        while pid > 1 {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                guard app.bundleIdentifier?.hasPrefix("dev.warp.") == true, isTrusted(), let marker = markTab(of: item) else {
                    app.activate()
                    return
                }
                app.activate()
                let warp = pid
                Task { @MainActor in _ = await cycleToTab(pid: warp, marker: marker) }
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

    /// Sets the session's terminal title to a unique marker. Claude Code retitles the tab on its next update.
    private static func markTab(of item: Item) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, item.pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0,
              info.kp_eproc.e_tdev != -1, let name = devname(info.kp_eproc.e_tdev, S_IFCHR),
              let tty = FileHandle(forWritingAtPath: "/dev/" + String(cString: name)) else { return nil }
        defer { try? tty.close() }
        let marker = "\(item.project) ⏵ \(item.id.suffix(4))"
        tty.write(Data("\u{1b}]0;\(marker)\u{07}".utf8))
        return marker
    }

    /// Warp exposes no tabs to Accessibility, only its menus and the window title of the active tab,
    /// so press "Switch to Next Tab" in each window until the title shows the marker.
    /// Warp exposes no tabs to Accessibility, only its menus and the active tab's window title,
    /// so press "Switch to Next Tab" until the title shows the marker. Fast first, then the slow walk.
    private static func cycleToTab(pid: pid_t, marker: String) async -> Bool {
        if await walkTabs(pid: pid, marker: marker, settle: 30) { return true }
        return await walkTabs(pid: pid, marker: marker, settle: 120)
    }

    private static func walkTabs(pid: pid_t, marker: String, settle: Int) async -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let next = menuItem(in: app, titled: "Switch to Next Tab") else { return false }
        try? await Task.sleep(for: .milliseconds(100))
        let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        for window in windows {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
            var title = await steadyTitle(of: window, after: nil, settle: settle)
            var seen = Set<String>()
            for _ in 0..<40 {
                if matchingTitle(marker, in: [title]) != nil { return true }
                // Back at a title already seen: every tab in this window was tried.
                guard seen.insert(title).inserted else { break }
                AXUIElementPerformAction(next, kAXPressAction as CFString)
                title = await steadyTitle(of: window, after: title, settle: settle)
            }
        }
        return false
    }

    /// The window title once it is non-empty, differs from `previous` and holds for `settle` ms (gives up after ~1 s).
    private static func steadyTitle(of window: AXUIElement, after previous: String?, settle: Int) async -> String {
        var last = ""
        var heldFor = 0
        for _ in 0..<(1000 / 15) {
            try? await Task.sleep(for: .milliseconds(15))
            let title: String = attribute(window, kAXTitleAttribute) ?? ""
            if title.isEmpty || title == previous { heldFor = 0; continue }
            heldFor = title == last ? heldFor + 15 : 0
            last = title
            if heldFor >= settle { return title }
        }
        return last.isEmpty ? (previous ?? "") : last
    }

    private static func isTrusted() -> Bool {
        if AXIsProcessTrusted() { return true }
        guard !promptedForAccess else { return false }
        promptedForAccess = true
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    private static func menuItem(in element: AXUIElement, titled title: String, depth: Int = 0) -> AXUIElement? {
        let root: AXUIElement? = depth == 0 ? attribute(element, kAXMenuBarAttribute) : element
        guard let root, depth < 5 else { return nil }
        if depth > 0, (attribute(root, kAXTitleAttribute) as String?) == title { return root }
        for child in attribute(root, kAXChildrenAttribute) ?? [AXUIElement]() {
            if let found = menuItem(in: child, titled: title, depth: depth + 1) { return found }
        }
        return nil
    }

    /// Writes Warp's accessibility tree (role, title, description, actions) to `path`.
    static func probe(to path: String) {
        let trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        var lines = ["trusted: \(trusted)"]
        func walk(_ element: AXUIElement, _ depth: Int) {
            guard depth < 14 else { return }
            let role: String = attribute(element, kAXRoleAttribute) ?? "?"
            let title: String = attribute(element, kAXTitleAttribute) ?? ""
            let description: String = attribute(element, kAXDescriptionAttribute) ?? ""
            let actions: [String] = { var names: CFArray?; AXUIElementCopyActionNames(element, &names); return names as? [String] ?? [] }()
            lines.append(String(repeating: " ", count: depth) + "\(role) | \(title.prefix(80)) | \(description.prefix(60)) | \(actions.joined(separator: ","))")
            for child in attribute(element, kAXChildrenAttribute) ?? [AXUIElement]() { walk(child, depth + 1) }
        }
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier?.hasPrefix("dev.warp.") == true {
            app.activate()
            Thread.sleep(forTimeInterval: 0.5)
            walk(AXUIElementCreateApplication(app.processIdentifier), 0)
        }
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
