import Foundation
import CloudglideCore
import CloudglideProviders

enum OpenCodeGoTests {
    private actor Recorder {
        var requests: [URLRequest] = []

        func handle(_ request: URLRequest) throws -> (Data, Int) {
            requests.append(request)
            if request.httpMethod == "GET" { return (Data(#"{"usage":{"rolling":{"status":"ok","percent":12}}}"#.utf8), 200) }
            let reply = #"{"spokenReply":"Found","actions":[],"done":true,"needsVerification":false}"#
            let result: [String: Any] = ["choices": [["message": ["content": reply]]],
                                        "usage": ["prompt_tokens": 31, "completion_tokens": 9]]
            return (try JSONSerialization.data(withJSONObject: result), 200)
        }
    }

    static func runAll() async throws {
        let recorder = Recorder()
        let provider = OpenCodeGoProvider(key: "unit-test") { try await recorder.handle($0) }
        try expect(provider.capabilities.supportsImages)
        try expect(!provider.capabilities.streamingVideoInput)
        try await provider.verifySubscription()
        for taskID in [1, 1, 2] {
            let context = TurnContext(turnID: UUID().uuidString, taskID: Int64(taskID), taskTitle: "Test",
                userInstruction: "Find a label", frame: makeFrame(), recentHistory: [], memoryContext: "",
                previousOutcomes: [], stepIndex: 0, maxSteps: 4, displayChangedSinceLastStep: false)
            let decision = try await provider.decide(context: context)
            try expectEqual(decision.spokenReply, "Found")
            try expect(decision.done)
        }
        let requests = await recorder.requests
        try expectEqual(requests.count, 4)
        try expectEqual(requests[0].url?.absoluteString, "https://opencode.ai/inference/go/v1/usage")
        try expect(requests[0].httpBody == nil)
        for req in requests {
            try expectEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer unit-test")
            try expect(req.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Cloudglide/") == true)
        }
        let sessions = requests.dropFirst().compactMap { $0.value(forHTTPHeaderField: "x-opencode-session") }
        try expectEqual(sessions.count, 3)
        try expect(sessions[0] == sessions[1] && sessions[1] != sessions[2])
        for req in requests.dropFirst() {
            try expectEqual(req.url?.absoluteString, "https://opencode.ai/inference/go/openai/v1/chat/completions")
            let payload = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
            try expectEqual(payload?["model"] as? String, OpenCodeGoProvider.defaultModel)
            let messages = payload?["messages"] as? [[String: Any]]
            let parts = messages?.last?["content"] as? [[String: Any]]
            try expectEqual(parts?.last?["type"] as? String, "image_url")
        }
        for status in [301, 401, 403, 429, 503] {
            let denied = OpenCodeGoProvider(key: "unit-test") { _ in (Data("server-secret".utf8), status) }
            do {
                try await denied.verifySubscription()
                throw TestFailure(message: "Accepted an invalid Go entitlement")
            } catch let error as OpenCodeGoProvider.Failure {
                try expect(!error.localizedDescription.contains("server-secret"))
            }
        }
        for invalid in ["{}", "null", "not json", #"{"error":"denied"}"#, #"{"usage":{}}"#] {
            let unexpected = OpenCodeGoProvider(key: "unit-test") { _ in (Data(invalid.utf8), 200) }
            do {
                try await unexpected.verifySubscription()
                throw TestFailure(message: "Accepted malformed Go usage")
            } catch OpenCodeGoProvider.Failure.unavailable {}
        }
        for model in OpenCodeGoProvider.visionModels {
            let go = OpenCodeGoProvider(model: model, key: "unit-test") { request in
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                try expectEqual(body?["model"] as? String, model)
                let reply = #"{"actions":[{"kind":"click","x":75,"y":85}],"done":false,"needsVerification":true}"#
                let response: [String: Any] = ["choices": [["message": ["content": reply]]]]
                return (try JSONSerialization.data(withJSONObject: response), 200)
            }
            let ctx = TurnContext(turnID: UUID().uuidString, taskID: 6, taskTitle: "Test",
                userInstruction: "Click a button", frame: makeFrame(), recentHistory: [], memoryContext: "",
                previousOutcomes: [], stepIndex: 0, maxSteps: 2, displayChangedSinceLastStep: false)
            let decision = try await go.decide(context: ctx)
            try expectEqual(decision.actions.first?.kind, .click)
            try expect(decision.needsVerification && !decision.done)
        }
        let cancelled = OpenCodeGoProvider(key: "unit-test") { _ in
            try await Task.sleep(for: .seconds(5))
            return (Data(), 200)
        }
        let task = Task { try await cancelled.verifySubscription() }
        task.cancel()
        do {
            try await task.value
            throw TestFailure(message: "Cancelled Go lookup returned normally")
        } catch is CancellationError {}
        let absent = OpenCodeGoProvider(key: nil) { _ in throw TestFailure(message: "Unexpected transport") }
        let health = await absent.healthCheck()
        try expect(!health.available)
        do {
            try await absent.verifySubscription()
            throw TestFailure(message: "Accepted missing key")
        } catch OpenCodeGoProvider.Failure.key {}
    }
}
