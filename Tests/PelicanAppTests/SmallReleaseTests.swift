import Foundation
import Testing
import PelicanCore
@testable import PelicanSentinel

@Suite @MainActor
struct SmallReleaseTests {
    @Test func switchingFromUltraToLunaSavesSupportedEffort() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try AppModel(root: root, testing: true)
        let script = root.appendingPathComponent("codex")
        try """
        #!/bin/sh
        [ "$*" = "debug models" ] || exit 1
        cat <<'JSON'
        {"models":[{"slug":"gpt-sol","visibility":"list","supported_reasoning_levels":[{"effort":"high"},{"effort":"max"},{"effort":"ultra"}]},{"slug":"gpt-luna","visibility":"list","supported_reasoning_levels":[{"effort":"high"},{"effort":"max"}]}]}
        JSON
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let draft = SettingsDraft()
        draft.reset(from: model)
        await draft.loadModels(executablePath: script.path)
        draft.selectCodexModel("gpt-sol")
        draft.reasoning = "ultra"
        draft.selectCodexModel("gpt-luna")
        #expect(draft.selectedEntry?.reasoningOptions == ["high", "max"])
        #expect(draft.reasoning == "max")
        #expect(model.saveConfiguration(draft.configuration))
        #expect(try model.store.settings().selectedConfiguration.request(for: .codex).reasoning == "max")
        draft.selectCodexModel("gpt-sol")
        #expect(draft.reasoning == "max")
        #expect(draft.selectedEntry?.reasoningOptions.contains("ultra") == true)
    }

    @Test func comparisonDefaultsToNewestMatchingSuccessfulPair() {
        func record(_ time: Int, version: String, status: GenerationStatus = .success) -> ResultRecord {
            var r = ResultRecord(providerId: .codex, startedAt: Date(timeIntervalSince1970: Double(time)), generationMode: .ask, scheduleInterval: 4, status: status)
            r.executionProfile = "codex-cli;cli-version=" + version
            return r
        }
        let lone = record(5, version: "2"), newest = record(4, version: "1"), older = record(2, version: "1")
        let comparison = HistoryComparison([older, lone, record(3, version: "1", status: .apiError), newest, record(1, version: "unknown")])
        #expect(comparison.left == newest.id)
        #expect(comparison.right == older.id)
        #expect(comparison.records.count == 4)
        #expect(HistoryComparison([lone]).right == nil)
        #expect(HistoryComparison([]).left == nil)
    }
}
