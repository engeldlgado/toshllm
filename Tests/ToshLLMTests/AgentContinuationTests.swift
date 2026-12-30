// ToshLLM - run LLMs locally on Intel Macs with AMD GPUs
// Copyright (C) 2026 Engelbert Delgado <engeldlgado@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import ToshLLM

final class AgentContinuationTests: XCTestCase {
    func testPendingContinuationStoresLimit() {
        let id = UUID()
        let first = PendingAgentContinuation(conversationID: id, limit: 20)
        let second = PendingAgentContinuation(conversationID: id, limit: 50)
        XCTAssertEqual(first.limit, 20)
        XCTAssertNotEqual(first, second)
    }

    func testContinuationMessageUsesProvidedLimit() {
        let previous = UserDefaults.standard.string(forKey: SettingsKeys.language)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: SettingsKeys.language)
            } else {
                UserDefaults.standard.removeObject(forKey: SettingsKeys.language)
            }
        }

        let loc = Localizer()
        loc.language = "en"
        XCTAssertEqual(AgentContinuationCard.limitMessage(limit: 20, loc: loc),
                       "The agent reached its 20-turn limit. Continue?")
        XCTAssertEqual(AgentContinuationCard.limitMessage(limit: 1, loc: loc),
                       "The agent reached its 1-turn limit. Continue?")

        loc.language = "es"
        XCTAssertEqual(AgentContinuationCard.limitMessage(limit: 20, loc: loc),
                       "El agente alcanzó el límite de turnos (20). ¿Continuar?")
        XCTAssertEqual(AgentContinuationCard.limitMessage(limit: 1, loc: loc),
                       "El agente alcanzó el límite de turnos (1). ¿Continuar?")
    }

    func testTranslationsKeepLimitPlaceholder() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let langDir = repoRoot.appendingPathComponent("Assets/lang")
        let key = "The agent reached its %@-turn limit. Continue?"
        let staleKey = "The agent reached its 8-turn limit. Continue?"

        let files = try FileManager.default.contentsOfDirectory(at: langDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertTrue(files.contains { $0.lastPathComponent == "_template.json" })

        for file in files {
            let data = try Data(contentsOf: file)
            let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String],
                                     file.lastPathComponent)
            XCTAssertNil(dict[staleKey], "Stale key in \(file.lastPathComponent)")
            if file.lastPathComponent == "_template.json" {
                XCTAssertNotNil(dict[key], "Missing key in _template.json")
            } else if !file.lastPathComponent.hasPrefix("_"),
                      let value = dict[key], !value.isEmpty {
                XCTAssertEqual(value.components(separatedBy: "%@").count, 2,
                               "Expected exactly one %@ placeholder in \(file.lastPathComponent)")
            }
        }
    }
}
