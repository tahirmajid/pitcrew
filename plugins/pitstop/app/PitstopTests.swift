import XCTest

final class PitstopTests: XCTestCase {
    private let question = """
        {"question":"Pick a color","header":"Color","options":[{"label":"Red","description":"Warm","preview":"ignored"},{"label":"Blue","description":"Cool"}],"multiSelect":false}
        """
    private let multi = """
        {"question":"Pick toppings","header":"Toppings","options":[{"label":"Olives","description":""},{"label":"Peppers","description":""}],"multiSelect":true}
        """

    func testReadDecodesEveryKindAndSkipsMalformedAndTemporaryFiles() throws {
        try withSpool { spool in
            try writeItem("question", payload: #""kind":"question","questions":["# + question + "]", to: spool)
            try writeItem("permission", payload: #""kind":"permission","tool":"Bash","summary":"git push","rule":"Bash(git push:*)","canAllow":true"#, to: spool)
            for style in ["done", "info", "success", "error"] {
                try writeItem(style, payload: #""kind":"pill","style":"\#(style)","message":"Build finished""#, to: spool)
            }
            try writeItem("incomplete", payload: #""kind":"permission","tool":"Bash""#, to: spool)
            try Data("{".utf8).write(to: spool.items.appendingPathComponent("broken.json"))
            try Data(contentsOf: spool.items.appendingPathComponent("done.json"))
                .write(to: spool.items.appendingPathComponent("done.tmp"))

            let items = try spool.read()
            XCTAssertEqual(Set(items.map(\.id)), ["question", "permission", "done", "info", "success", "error"])
            let questionItem = try XCTUnwrap(items.first { $0.id == "question" })
            guard case .question(let questions) = questionItem.payload else { return XCTFail("Expected question") }
            XCTAssertEqual(questions.first?.options.first?.description, "Warm")
            XCTAssertEqual(questionItem.location, "pitcrew · feature")
            XCTAssertEqual(questionItem.sessionName, "mesh-address")
            let permission = try XCTUnwrap(items.first { $0.id == "permission" })
            guard case .permission(let tool, let summary, let rule, let canAllow) = permission.payload else {
                return XCTFail("Expected permission")
            }
            XCTAssertEqual(tool, "Bash")
            XCTAssertEqual(summary, "git push")
            XCTAssertEqual(rule, "Bash(git push:*)")
            XCTAssertTrue(canAllow)
            for pill in items.filter(\.isPill) {
                guard case .pill(let style, let message) = pill.payload else { return XCTFail("Expected pill") }
                XCTAssertEqual(style.rawValue, pill.id)
                XCTAssertEqual(message, "Build finished")
            }
        }
    }

    func testSingleQuestionAnswer() throws {
        let questions = try decodeQuestions(question)
        let answer = try XCTUnwrap(Answer(id: "toolu_1", questions: questions, responses: [0: .init(selected: ["Blue"])]))
        let object = try json(answer)
        XCTAssertEqual(object["v"] as? Int, 1)
        XCTAssertEqual(object["id"] as? String, "toolu_1")
        XCTAssertEqual(object["answers"] as? [String: String], ["Pick a color": "Blue"])
        XCTAssertNil(object["decision"])
    }

    func testMultiSelectAnswerUsesOptionOrderAndCommaSpace() throws {
        let questions = try decodeQuestions(multi)
        let answer = try XCTUnwrap(Answer(id: "toolu_1", questions: questions, responses: [0: .init(selected: ["Peppers", "Olives"])]))
        XCTAssertEqual(try json(answer)["answers"] as? [String: String], ["Pick toppings": "Olives, Peppers"])
    }

    func testOtherAnswerPreservesText() throws {
        let questions = try decodeQuestions(question)
        let answer = try XCTUnwrap(Answer(id: "toolu_1", questions: questions, responses: [0: .init(other: "Green, please")]))
        XCTAssertEqual(try json(answer)["answers"] as? [String: String], ["Pick a color": "Green, please"])
    }

    func testSeveralQuestionsRequireAllResponses() throws {
        let questions = try decodeQuestions(question + "," + multi)
        let responses: [Int: QuestionResponse] = [0: .init(selected: ["Red"]), 1: .init(other: "Mushrooms")]
        let answer = try XCTUnwrap(Answer(id: "toolu_1", questions: questions, responses: responses))
        XCTAssertEqual(try json(answer)["answers"] as? [String: String],
                       ["Pick a color": "Red", "Pick toppings": "Mushrooms"])
        XCTAssertNil(Answer(id: "toolu_1", questions: questions, responses: [0: .init(selected: ["Red"])]))
    }

    func testPermissionDecisions() throws {
        let cases: [(Answer.Decision, String)] = [(.allowOnce, "allow_once"), (.allowAlways, "allow_always"), (.deny, "deny")]
        for (decision, expected) in cases {
            let object = try json(Answer(id: "toolu_1", decision: decision))
            XCTAssertEqual(object["v"] as? Int, 1)
            XCTAssertEqual(object["id"] as? String, "toolu_1")
            XCTAssertEqual(object["decision"] as? String, expected)
            XCTAssertNil(object["answers"])
        }
    }

    func testAtomicWritePublishesOnlyJSONAndCleansUpTemporaryFileOnFailure() throws {
        try withSpool { spool in
            let answer = Answer(id: "toolu_1", decision: .allowOnce)
            let files = FileManager.default
            XCTAssertThrowsError(try spool.write(answer))
            XCTAssertEqual(try files.contentsOfDirectory(atPath: spool.answers.path), [])
            try writeItem(answer.id, payload: #""kind":"permission","tool":"Bash","summary":"git push","canAllow":true"#, to: spool)
            try spool.write(answer)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: spool.answers.path), ["toolu_1.json"])
            let data = try Data(contentsOf: spool.answers.appendingPathComponent("toolu_1.json"))
            XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, try json(answer) as NSDictionary)
            XCTAssertEqual(try spool.read().map(\.id), [answer.id])
        }
    }

    func testSweepDeletesOnlyDeadProcessItems() throws {
        try withSpool { spool in
            let payload = #""kind":"pill","style":"done","message":"Done""#
            try writeItem("live", payload: payload, to: spool)
            try writeItem("dead", pid: .max, payload: payload, to: spool)
            let items = try spool.read()
            XCTAssertEqual(items.count, 2)
            spool.sweep(items)
            XCTAssertEqual(try spool.read().map(\.id), ["live"])
        }
    }

    func testWarpTabTitleMatch() {
        let titles = ["feature/red", "Session: Feature/Blue — Warp", "feature/blue backup"]
        XCTAssertEqual(Jump.matchingTitle("feature/blue", in: titles), 1)
        XCTAssertNil(Jump.matchingTitle("absent", in: titles))
        XCTAssertNil(Jump.matchingTitle("", in: titles))
    }

    private func withSpool(_ test: (Spool) throws -> Void) throws {
        let spool = Spool(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: spool.root) }
        try spool.prepare()
        try test(spool)
    }

    private func writeItem(_ id: String, pid: pid_t = getpid(), payload: String, to spool: Spool) throws {
        let item = """
            {"v":1,"id":"\(id)","sessionId":"session","pid":\(pid),"createdAt":"2026-12-10T00:00:00.123Z",
             "cwd":"/tmp/pitcrew","project":"pitcrew","branch":"feature","mesh":"mesh-address",\(payload)}
            """
        try Data(item.utf8).write(to: spool.items.appendingPathComponent("\(id).json"))
    }

    private func decodeQuestions(_ entries: String) throws -> [Item.Question] {
        try JSONDecoder().decode([Item.Question].self, from: Data("[\(entries)]".utf8))
    }

    private func json(_ answer: Answer) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(answer)) as? [String: Any])
    }
}
