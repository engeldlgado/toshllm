// ToshLLM - run LLMs locally on Intel Macs with AMD GPUs
// Copyright (C) 2026 Engelbert Delgado <engeldlgado@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import ToshLLM

final class DeterministicRequestTests: XCTestCase {
    private func makeBody(reversed: Bool) -> [String: Any] {
        var props: [String: Any] = [:]
        var nested: [String: Any] = [:]
        if reversed {
            nested["zeta"] = ["type": "string", "description": "last"]
            nested["alpha"] = ["type": "integer", "minimum": 0]
            props["query"] = ["type": "string", "description": "search text"]
            props["options"] = ["type": "object", "properties": nested, "additionalProperties": false]
        } else {
            nested["alpha"] = ["minimum": 0, "type": "integer"]
            nested["zeta"] = ["description": "last", "type": "string"]
            props["options"] = ["additionalProperties": false, "properties": nested, "type": "object"]
            props["query"] = ["description": "search text", "type": "string"]
        }

        let schema: [String: Any] = reversed
            ? ["required": ["query"], "properties": props, "type": "object"]
            : ["type": "object", "properties": props, "required": ["query"]]
        let toolDef: [String: Any] = reversed
            ? ["function": ["parameters": schema, "name": "mcp_docs_search", "description": "Search docs"], "type": "function"]
            : ["type": "function", "function": ["name": "mcp_docs_search", "description": "Search docs", "parameters": schema]]

        var message: [String: Any] = [:]
        if reversed {
            message["content"] = "Find it"
            message["role"] = "user"
        } else {
            message["role"] = "user"
            message["content"] = "Find it"
        }

        var body: [String: Any] = [:]
        if reversed {
            body["tools"] = [toolDef]
            body["stream_options"] = ["include_usage": true]
            body["stream"] = true
            body["messages"] = [message]
            body["chat_template_kwargs"] = ["reasoning_effort": "high", "enable_thinking": true]
            body["cache_prompt"] = true
        } else {
            body["cache_prompt"] = true
            body["chat_template_kwargs"] = ["enable_thinking": true, "reasoning_effort": "high"]
            body["messages"] = [message]
            body["stream"] = true
            body["stream_options"] = ["include_usage": true]
            body["tools"] = [toolDef]
        }
        return body
    }

    func testEncodeRequestBodyProducesIdenticalBytesAcrossNestedDictOrders() throws {
        // Without `.sortedKeys`, JSONSerialization emits NSDictionary/Swift Dictionary hash-table
        // enumeration order, which is not guaranteed to be stable within a process (it can change
        // across dictionary construction, rehashing, or round-trips) and varies across runs
        // because Swift randomizes Hasher seed per process. The exact assertion below checks the
        // canonical output; `encodedVariants.count == 1` alone is not enough inside one process.
        var encodedVariants = Set<Data>()
        for i in 0..<20 {
            let data = try ChatStore.encodeRequestBody(makeBody(reversed: i.isMultiple(of: 2)))
            encodedVariants.insert(data)
        }
        XCTAssertEqual(encodedVariants.count, 1)

        let json = String(decoding: try XCTUnwrap(encodedVariants.first), as: UTF8.self)
        let expected = #"{"cache_prompt":true,"chat_template_kwargs":{"enable_thinking":true,"reasoning_effort":"high"},"messages":[{"content":"Find it","role":"user"}],"stream":true,"stream_options":{"include_usage":true},"tools":[{"function":{"description":"Search docs","name":"mcp_docs_search","parameters":{"properties":{"options":{"additionalProperties":false,"properties":{"alpha":{"minimum":0,"type":"integer"},"zeta":{"description":"last","type":"string"}},"type":"object"},"query":{"description":"search text","type":"string"}},"required":["query"],"type":"object"}},"type":"function"}]}"#
        XCTAssertEqual(json, expected)
    }
}
