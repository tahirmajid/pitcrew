import AppKit
import SwiftUI
import os

private let log = Logger(subsystem: "dev.tahirmajid.pitstop", category: "notch")

@MainActor
@Observable
final class Notch {
    private let inbox: Inbox
    private let panel = NotchPanel(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
    )
    private var current: Item?
    private var queue: [Item] = []
    private var timer: Task<Void, Never>?
    private var closing = false
    private var expanding = false
    private var measuredHeight: CGFloat?
    private var hovered = false
    private var deadline: Date?
    private var remaining: TimeInterval = 0
    private var screenFrame = NSRect.zero
    private var notchHeight: CGFloat = 32
    private var maxContentHeight: CGFloat = 400
    private let width: CGFloat = 460

    init(inbox: Inbox) {
        self.inbox = inbox
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // macOS can leave the panel on another Space (seen with full-screen Spaces); bring it back on every switch.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureOnActiveSpace("space changed") }
        }
    }

    private func ensureOnActiveSpace(_ reason: String) {
        guard current != nil, !closing, !panel.isOnActiveSpace else { return }
        log.info("reshow \(self.current?.id ?? "", privacy: .public): \(reason, privacy: .public)")
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    func update(arrivals: [Item]) {
        let present = Set(inbox.items.map(\.id))
        queue.removeAll { !present.contains($0.id) }
        // Hooks older than 0.3.0 still send an end-of-turn Done pill; drop it until those sessions restart.
        for item in arrivals {
            if case .pill(.done, _) = item.payload {
                log.info("dropped \(item.id, privacy: .public): done pill")
                inbox.spool.remove(item)
            } else {
                queue.append(item)
            }
        }
        for item in arrivals { log.info("arrived \(item.id, privacy: .public) kind=\(String(describing: item.payload).prefix(40), privacy: .public)") }
        if let current, !present.contains(current.id) {
            log.info("fold \(current.id, privacy: .public): item file removed")
            fold()
        } else {
            showNext()
        }
    }

    private func showNext() {
        guard current == nil, !closing, !queue.isEmpty,
              let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else {
            if !queue.isEmpty { log.info("show skipped: current=\(self.current?.id ?? "nil", privacy: .public) closing=\(self.closing) screen=\(NSScreen.main != nil)") }
            return
        }
        let item = queue.removeFirst()
        current = item
        expanding = true
        measuredHeight = nil
        hovered = false
        remaining = style(for: item).seconds
        NSSound(named: style(for: item).sound)?.play()
        screenFrame = screen.frame
        notchHeight = max(screen.safeAreaInsets.top, 32)
        maxContentHeight = min(560, screen.visibleFrame.height - 48)
        let host = NotchHost(rootView: content(for: item))
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(collapsedFrame, display: false)
        panel.orderFrontRegardless()
        log.info("show \(item.id, privacy: .public) screen=\(NSStringFromRect(screen.frame), privacy: .public) notch=\(self.notchHeight) visible=\(self.panel.isVisible) onActiveSpace=\(self.panel.isOnActiveSpace) frame=\(NSStringFromRect(self.panel.frame), privacy: .public)")

        let height = item.isPill ? 66 : min(250, maxContentHeight) + 22
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.34, 1.4, 0.64, 1)
            panel.animator().setFrame(expandedFrame(height: height), display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.current?.id == item.id, !self.closing else { return }
                log.info("expanded \(item.id, privacy: .public) frame=\(NSStringFromRect(self.panel.frame), privacy: .public) visible=\(self.panel.isVisible)")
                self.expanding = false
                self.ensureOnActiveSpace("off the active Space after expanding")
                if let height = self.measuredHeight { self.resize(to: height) }
                self.resumeTimer()
            }
        })
    }

    private var collapsedFrame: NSRect {
        NSRect(x: screenFrame.midX - 100, y: screenFrame.maxY - notchHeight, width: 200, height: notchHeight)
    }

    private func expandedFrame(height: CGFloat) -> NSRect {
        NSRect(x: screenFrame.midX - width / 2, y: screenFrame.maxY - notchHeight - height,
               width: width, height: notchHeight + height)
    }

    private func resize(to height: CGFloat) {
        measuredHeight = height
        guard !closing, !expanding else { return }
        panel.setFrame(expandedFrame(height: height + 22), display: true)
    }

    private func fold() {
        guard let item = current, !closing else { return }
        closing = true
        timer?.cancel()
        deadline = nil
        if item.isPill { inbox.spool.remove(item) }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(collapsedFrame, display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.panel.orderOut(nil)
                self.panel.contentView = nil
                self.current = nil
                self.closing = false
                self.showNext()
            }
        })
    }

    private func hover(_ inside: Bool) {
        guard !closing, inside != hovered else { return }
        hovered = inside
        if inside {
            timer?.cancel()
            if let deadline { remaining = max(0, deadline.timeIntervalSinceNow) }
            deadline = nil
        } else {
            resumeTimer()
        }
    }

    private func resumeTimer() {
        guard !hovered, !expanding, !closing else { return }
        timer?.cancel()
        deadline = Date().addingTimeInterval(remaining)
        timer = Task { [weak self, remaining] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            log.info("fold: timer ended")
            self?.fold()
        }
    }

    private func jump(_ item: Item) {
        log.info("jump \(item.id, privacy: .public)")
        Jump.to(item)
        fold()
    }

    private func style(for item: Item) -> (color: Color, symbol: String, seconds: Double, sound: String) {
        let style: Item.Style
        switch item.payload {
        case .pill(let pillStyle, _): style = pillStyle
        case .permission: style = .permission
        case .question: style = .info
        }
        switch style {
        case .permission: return (Color(red: 1, green: 0.62, blue: 0.20), "hand.raised.fill", 20, "Funk")
        case .done: return (Color(red: 0.85, green: 0.47, blue: 0.34), "sparkles", 7, "Pop")
        case .success: return (Color(red: 0.20, green: 0.84, blue: 0.45), "checkmark.circle.fill", 10, "Glass")
        case .error: return (Color(red: 1, green: 0.30, blue: 0.30), "xmark.octagon.fill", 15, "Basso")
        case .info: return (Color(red: 0.40, green: 0.60, blue: 1), "bell.fill", item.isPill ? 8 : 20, "Ping")
        }
    }

    private func content(for item: Item) -> some View {
        NotchContent(
            item: item, inbox: inbox, notch: self, style: style(for: item),
            width: width, notchHeight: notchHeight, maxContentHeight: maxContentHeight
        )
    }

    private struct NotchContent: View {
        let item: Item
        let inbox: Inbox
        let notch: Notch
        let style: (color: Color, symbol: String, seconds: Double, sound: String)
        let width: CGFloat
        let notchHeight: CGFloat
        let maxContentHeight: CGFloat
        @State private var promptHeight: CGFloat = 250

        var body: some View {
            VStack(spacing: 0) {
                if case .pill(_, let message) = item.payload {
                    HStack(spacing: 14) {
                        badge
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.sessionName ?? item.location).font(.system(size: 14, weight: .semibold))
                            Text(item.sessionName == nil ? message : "\(message)  ·  \(item.location)").font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.72))
                        }
                        .lineLimit(1)
                        Spacer()
                        Button("Hide") { notch.fold() }
                        Button("Jump") { notch.jump(item) }
                            .accessibilityHint("Jump to session")
                    }
                    .controlSize(.small)
                    .padding(.horizontal, 28)
                    .frame(height: 57)
                } else {
                    HStack(alignment: .top, spacing: 14) {
                        badge
                        ScrollView {
                            PromptView(item: item, inbox: inbox, jump: { notch.jump(item) }, hide: { notch.fold() })
                                .padding(.trailing, 4)
                                .fixedSize(horizontal: false, vertical: true)
                                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                                    promptHeight = max(52, min(height + 1, maxContentHeight))
                                    if !notch.closing && notch.current?.id == item.id {
                                        notch.resize(to: promptHeight)
                                    }
                                }
                        }
                        .frame(height: promptHeight)
                        .defaultScrollAnchor(.top)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 6)
                }
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: notch.hovered)) { timeline in
                    let progress = notch.deadline?.timeIntervalSince(timeline.date) ?? notch.remaining
                    Capsule()
                        .fill(style.color.opacity(0.85))
                        .frame(width: (width - 60) * min(1, max(0, progress / style.seconds)), height: 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 30)
                        .padding(.bottom, 6)
                }
                .accessibilityHidden(true)
            }
            .frame(width: width)
            .padding(.top, notchHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background {
                ZStack {
                    Color.black
                    LinearGradient(stops: [.init(color: style.color.opacity(0.16), location: 0), .init(color: .clear, location: 0.6)],
                                   startPoint: .bottom, endPoint: .top)
                }
            }
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 26, bottomTrailingRadius: 26))
            .onHover { notch.hover($0) }
            .preferredColorScheme(.dark)
            .environment(\.colorScheme, .dark)
        }

        private var badge: some View {
            Image(systemName: style.symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(style.color)
                .frame(width: 38, height: 38)
                .background(style.color.opacity(0.18), in: Circle())
                .accessibilityHidden(true)
        }
    }
}

private final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class NotchHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
