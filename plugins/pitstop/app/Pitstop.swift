import AppKit
import ServiceManagement
import SwiftUI

@main
struct PitstopApp: App {
    @NSApplicationDelegateAdaptor(PitstopDelegate.self) private var app

    var body: some Scene {
        MenuBarExtra {
            InboxView(inbox: app.inbox, app: app)
        } label: {
            let count = app.inbox.pending.count
            Image(nsImage: statusImage(count: count))
                .accessibilityLabel(count == 0 ? "Pitstop" : "Pitstop, \(count) pending")
        }
        .menuBarExtraStyle(.window)
    }

    private func statusImage(count: Int) -> NSImage {
        let symbol = NSImage(systemSymbolName: "bell", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        let text = String(count) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold),
            .foregroundColor: NSColor.black,
        ]
        let textSize = text.size(withAttributes: attributes)
        let badgeWidth = max(14, ceil(textSize.width) + 6)
        let size = NSSize(width: count == 0 ? 18 : 19 + badgeWidth, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            symbol?.draw(in: NSRect(x: 1, y: 1, width: 16, height: 16))
            if count > 0 {
                let badge = NSRect(x: 19, y: 2.5, width: badgeWidth, height: 13)
                NSColor.black.setStroke()
                NSBezierPath(roundedRect: badge.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6).stroke()
                text.draw(at: NSPoint(x: badge.midX - textSize.width / 2, y: badge.midY - textSize.height / 2), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

@MainActor
@Observable
final class PitstopDelegate: NSObject, NSApplicationDelegate {
    let inbox = Inbox(spool: Spool(root: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/pitstop", isDirectory: true)))
    private var notch: Notch?
    private(set) var launchesAtLogin = false
    private(set) var loginError: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let index = CommandLine.arguments.firstIndex(of: "--ax-probe"), index + 1 < CommandLine.arguments.count {
            Jump.probe(to: CommandLine.arguments[index + 1])
            exit(0)
        }
        let service = SMAppService.mainApp
        launchesAtLogin = service.status == .enabled || service.status == .requiresApproval
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "didConfigureLogin") {
            defaults.set(true, forKey: "didConfigureLogin")
            if !launchesAtLogin { setLaunchAtLogin(true) }
        }

        let notch = Notch(inbox: inbox)
        self.notch = notch
        inbox.onChange = { [weak notch] arrivals in
            if arrivals.contains(where: { !$0.isPill }) { NSSound(named: "Tink")?.play() }
            notch?.update(arrivals: arrivals)
        }
        inbox.start()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        launchesAtLogin = service.status == .enabled || service.status == .requiresApproval
        if service.status == .requiresApproval, loginError == nil {
            loginError = "Allow Pitstop in System Settings → Login Items."
        }
    }
}

private struct InboxView: View {
    let inbox: Inbox
    let app: PitstopDelegate

    var body: some View {
        let prompts = inbox.items.filter { !$0.isPill }
        let sessions = Dictionary(grouping: prompts, by: \.sessionId).sorted {
            ($0.value[0].createdAt, $0.key) > ($1.value[0].createdAt, $1.key)
        }
        VStack(alignment: .leading, spacing: 0) {
            if sessions.isEmpty {
                Text("No pending prompts")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(sessions, id: \.key) { _, session in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(session[0].sessionName ?? session[0].location)
                                    .font(.headline)
                                ForEach(session) { item in
                                    PromptView(item: item, inbox: inbox) { Jump.to(item) }
                                        .padding(12)
                                        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
                                }
                            }
                        }
                    }
                    .padding()
                }
                .frame(height: 440)
            }
            Divider()
            HStack {
                Toggle("Launch at login", isOn: Binding(get: { app.launchesAtLogin }, set: { app.setLaunchAtLogin($0) }))
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .padding(12)
            if let error = app.loginError {
                Text(error).font(.caption).foregroundStyle(.secondary)
                    .padding([.horizontal, .bottom], 12)
            }
        }
        .frame(width: 440)
    }
}

struct PromptView: View {
    let item: Item
    let inbox: Inbox
    let jump: () -> Void
    /// Notch only: folds the notch; the item stays in the menu-bar list until it is answered.
    var hide: (() -> Void)?

    @ViewBuilder private var actions: some View {
        if let hide { Button("Hide", action: hide) }
        Button("Jump", action: jump)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.sessionName ?? item.location).font(.subheadline.weight(.semibold))
                if item.sessionName != nil {
                    Text(item.location).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let context = item.context, !context.isEmpty {
                Text(context).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }

            switch item.payload {
            case .question(let questions):
                if !isSent {
                    let immediate = questions.count == 1 && !questions[0].multiSelect
                    ForEach(questions.indices, id: \.self) { index in
                        questionCard(questions[index], at: index, immediately: immediate)
                    }
                    HStack {
                        if !immediate {
                            let answer = questionAnswer(questions)
                            Button("Submit") {
                                if let answer { inbox.send(answer) }
                            }
                            .disabled(answer == nil)
                        }
                        Spacer()
                        actions
                    }
                }
            case .permission(let tool, let summary, let rule, let canAllow):
                Text(tool).font(.headline)
                Text(summary).font(.callout).textSelection(.enabled)
                if !isSent {
                    if canAllow, let rule {
                        Text(rule).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    HStack {
                        if canAllow {
                            Button("Allow once") { decide(.allowOnce) }
                            if rule != nil {
                                Button("Always allow") { decide(.allowAlways) }
                            }
                        }
                        Button("Deny") { decide(.deny) }
                        Spacer()
                        actions
                    }
                }
            case .pill:
                EmptyView()
            }

            if isSent {
                HStack {
                    Label("Sent", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                    Spacer()
                    actions
                }
            }
            if let error = inbox.errors[item.id] {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var isSent: Bool { inbox.sent.contains(item.id) }

    private func questionCard(_ question: Item.Question, at index: Int, immediately: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(question.header).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(question.question).font(.headline)
            ForEach(question.options.indices, id: \.self) { optionIndex in
                let option = question.options[optionIndex]
                let selected = response(at: index).selected.contains(option.label)
                if question.multiSelect {
                    Toggle(isOn: Binding(get: { selected }, set: { checked in
                        var response = response(at: index)
                        if checked {
                            response.selected.insert(option.label)
                            response.other = ""
                        } else {
                            response.selected.remove(option.label)
                        }
                        setResponse(response, at: index)
                    })) {
                        optionLabel(option)
                    }
                    .toggleStyle(.checkbox)
                } else {
                    Button {
                        setResponse(QuestionResponse(selected: [option.label]), at: index)
                        if immediately, let answer = questionAnswer([question]) { inbox.send(answer) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                .accessibilityHidden(true)
                            optionLabel(option)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                TextField("Other", text: Binding(get: { response(at: index).other }, set: { text in
                    var response = response(at: index)
                    response.other = text
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        response.selected.removeAll()
                    }
                    setResponse(response, at: index)
                }))
                .onSubmit {
                    if immediately, let answer = questionAnswer([question]) { inbox.send(answer) }
                }
                if immediately {
                    let answer = questionAnswer([question])
                    Button("Send") {
                        if let answer { inbox.send(answer) }
                    }
                    .disabled(response(at: index).other.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(8)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private func optionLabel(_ option: Item.Question.Option) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(option.label).font(.callout.weight(.medium))
            if !option.description.isEmpty {
                Text(option.description).font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func response(at index: Int) -> QuestionResponse {
        inbox.responses[item.id]?[index] ?? QuestionResponse()
    }

    private func setResponse(_ response: QuestionResponse, at index: Int) {
        inbox.responses[item.id, default: [:]][index] = response
    }

    private func questionAnswer(_ questions: [Item.Question]) -> Answer? {
        Answer(id: item.id, questions: questions, responses: inbox.responses[item.id] ?? [:])
    }

    private func decide(_ decision: Answer.Decision) {
        inbox.send(Answer(id: item.id, decision: decision))
    }
}
