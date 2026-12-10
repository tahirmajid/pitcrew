import Darwin
import Foundation
import Observation

struct Item: Decodable, Identifiable {
    struct Question: Decodable {
        struct Option: Decodable {
            let label: String
            let description: String
        }

        let question: String
        let header: String
        let options: [Option]
        let multiSelect: Bool
    }

    enum Payload {
        case question([Question])
        case permission(tool: String, summary: String, rule: String?, canAllow: Bool)
        case pill(Style, String)
    }

    enum Style: String, Decodable {
        case done, info, success, error, permission
    }

    let id: String
    let sessionId: String
    let pid: pid_t
    let createdAt: Date
    let cwd: String
    let project: String
    let branch: String?
    let title: String?
    let mesh: String?
    let context: String?
    let tabTitle: String?
    let payload: Payload

    var location: String { [project, branch].compactMap { $0 }.joined(separator: " · ") }
    var sessionName: String? { mesh ?? title }
    var isPill: Bool {
        if case .pill = payload { return true }
        return false
    }

    private enum Kind: String, Decodable { case question, permission, pill }
    private enum Key: String, CodingKey {
        case v, id, kind, sessionId, pid, createdAt, cwd, project, branch, title, mesh, context, tabTitle
        case questions, tool, summary, rule, canAllow, style, message
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        guard try fields.decode(Int.self, forKey: .v) == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .v, in: fields, debugDescription: "Unsupported version")
        }
        id = try fields.decode(String.self, forKey: .id)
        sessionId = try fields.decode(String.self, forKey: .sessionId)
        pid = try fields.decode(pid_t.self, forKey: .pid)
        guard Spool.validID(id), pid > 0 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid ID or PID"))
        }
        let timestamp = try fields.decode(String.self, forKey: .createdAt)
        let format = ISO8601DateFormatter()
        format.formatOptions.insert(.withFractionalSeconds)
        let fractionalDate = format.date(from: timestamp)
        format.formatOptions.remove(.withFractionalSeconds)
        guard let date = fractionalDate ?? format.date(from: timestamp) else {
            throw DecodingError.dataCorruptedError(forKey: .createdAt, in: fields, debugDescription: "Invalid timestamp")
        }
        createdAt = date
        cwd = try fields.decode(String.self, forKey: .cwd)
        project = try fields.decode(String.self, forKey: .project)
        branch = try fields.decodeIfPresent(String.self, forKey: .branch)
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        mesh = try fields.decodeIfPresent(String.self, forKey: .mesh)
        context = try fields.decodeIfPresent(String.self, forKey: .context)
        tabTitle = try fields.decodeIfPresent(String.self, forKey: .tabTitle)
        switch try fields.decode(Kind.self, forKey: .kind) {
        case .question:
            let questions = try fields.decode([Question].self, forKey: .questions)
            guard !questions.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .questions, in: fields, debugDescription: "Empty question list")
            }
            payload = .question(questions)
        case .permission:
            payload = try .permission(
                tool: fields.decode(String.self, forKey: .tool),
                summary: fields.decode(String.self, forKey: .summary),
                rule: fields.decodeIfPresent(String.self, forKey: .rule),
                canAllow: fields.decode(Bool.self, forKey: .canAllow)
            )
        case .pill:
            let style = try fields.decode(Style.self, forKey: .style)
            guard style != .permission else {
                throw DecodingError.dataCorruptedError(forKey: .style, in: fields, debugDescription: "Invalid pill style")
            }
            payload = try .pill(style, fields.decode(String.self, forKey: .message))
        }
    }
}

struct QuestionResponse {
    var selected: Set<String> = []
    var other = ""

    func answer(for question: Item.Question) -> String? {
        if !other.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return other }
        let labels = question.options.map(\.label).filter { selected.contains($0) }
        guard !labels.isEmpty, question.multiSelect || labels.count == 1 else { return nil }
        return labels.joined(separator: ", ")
    }
}

struct Answer: Encodable {
    enum Decision: String, Encodable {
        case allowOnce = "allow_once"
        case allowAlways = "allow_always"
        case deny
    }

    let v = 1
    let id: String
    let answers: [String: String]?
    let decision: Decision?

    init(id: String, decision: Decision) {
        self.id = id
        self.decision = decision
        answers = nil
    }

    init?(id: String, questions: [Item.Question], responses: [Int: QuestionResponse]) {
        self.id = id
        decision = nil
        var answers: [String: String] = [:]
        for (index, question) in questions.enumerated() {
            guard let answer = responses[index]?.answer(for: question) else { return nil }
            answers[question.question] = answer
        }
        self.answers = answers
    }
}

struct Spool {
    let root: URL
    var items: URL { root.appendingPathComponent("items", isDirectory: true) }
    var answers: URL { root.appendingPathComponent("answers", isDirectory: true) }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".." && !id.contains("/") && !id.utf8.contains(0)
    }

    func prepare() throws {
        for directory in [items, answers] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    func read() throws -> [Item] {
        try FileManager.default.contentsOfDirectory(at: items, includingPropertiesForKeys: nil)
            .compactMap { url -> Item? in
                guard url.pathExtension == "json",
                      let data = try? Data(contentsOf: url),
                      let item = try? JSONDecoder().decode(Item.self, from: data),
                      url.lastPathComponent == "\(item.id).json" else { return nil }
                return item
            }
            .sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
    }

    func remove(_ item: Item) {
        try? FileManager.default.removeItem(at: items.appendingPathComponent("\(item.id).json"))
    }

    func sweep(_ entries: [Item]) {
        for item in entries where kill(item.pid, 0) == -1 && errno == ESRCH {
            remove(item)
        }
    }

    func answerExists(for id: String) -> Bool {
        FileManager.default.fileExists(atPath: answers.appendingPathComponent("\(id).json").path)
    }

    func write(_ answer: Answer) throws {
        guard Self.validID(answer.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let itemURL = items.appendingPathComponent("\(answer.id).json")
        let target = answers.appendingPathComponent("\(answer.id).json")
        let temp = answers.appendingPathComponent("\(answer.id).tmp")
        try JSONEncoder().encode(answer).write(to: temp, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard FileManager.default.fileExists(atPath: itemURL.path) else { throw CocoaError(.fileNoSuchFile) }
        guard rename(temp.path, target.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        if !FileManager.default.fileExists(atPath: itemURL.path) {
            try? FileManager.default.removeItem(at: target)
        }
    }
}

@MainActor
@Observable
final class Inbox {
    let spool: Spool
    private(set) var items: [Item] = []
    private(set) var sent: Set<String> = []
    private(set) var errors: [String: String] = [:]
    var responses: [String: [Int: QuestionResponse]] = [:]
    var onChange: ([Item]) -> Void = { _ in }

    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var sweeper: DispatchSourceTimer?

    init(spool: Spool) { self.spool = spool }

    var pending: [Item] { items.filter { !$0.isPill && !sent.contains($0.id) } }

    func start() {
        guard sweeper == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.watch()
                self?.refresh(sweep: true)
            }
        }
        sweeper = timer
        timer.resume()
    }

    private func watch() {
        guard watcher == nil else { return }
        try? spool.prepare()
        let descriptor = open(spool.items.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: .main)
        source.setCancelHandler { close(descriptor) }
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let watcher = self.watcher else { return }
                if !watcher.data.intersection([.rename, .delete, .revoke]).isEmpty {
                    watcher.cancel()
                    self.watcher = nil
                    self.watch()
                }
                self.refresh()
            }
        }
        watcher = source
        source.resume()
    }

    func refresh(sweep: Bool = false) {
        guard var current = try? spool.read() else { return }
        if sweep {
            spool.sweep(current)
            guard let remaining = try? spool.read() else { return }
            current = remaining
        }
        let previousIDs = Set(items.map(\.id))
        let currentIDs = Set(current.map(\.id))
        items = current
        sent.formIntersection(currentIDs)
        let arrivals = current.filter { !previousIDs.contains($0.id) }
        for item in arrivals where !item.isPill && spool.answerExists(for: item.id) {
            sent.insert(item.id)
        }
        responses = responses.filter { currentIDs.contains($0.key) }
        errors = errors.filter { currentIDs.contains($0.key) }
        onChange(arrivals.filter { !sent.contains($0.id) }.reversed())
    }

    func send(_ answer: Answer) {
        guard !sent.contains(answer.id) else { return }
        do {
            try spool.write(answer)
            sent.insert(answer.id)
            errors.removeValue(forKey: answer.id)
        } catch {
            refresh()
            if items.contains(where: { $0.id == answer.id }) {
                errors[answer.id] = error.localizedDescription
            }
        }
    }
}
