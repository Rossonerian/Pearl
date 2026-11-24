import XCTest
import PearlCore
import PearlTools
@testable import PearlMCP

private struct StubTool: PearlTool {
    let name: String
    let description: String
    let tier: ToolTier = .t0Observe
    let requiredTCC: [TCCService] = []
    let isReversible: Bool = true
    let argumentDescriptors: [ToolArgumentDescriptor]

    func execute(args: [String: String], context: ToolExecutionContext) async throws -> ToolResult {
        ToolResult(success: true, message: "ok")
    }
}

final class MCPServerProtocolTests: XCTestCase {
    private func makeServer() -> MCPServer {
        MCPServer(registry: ToolRegistry(), policyEngine: PolicyEngine())
    }

    func testParseErrorReturnsMinus32700AndNullId() async throws {
        let server = makeServer()
        let rawResponse = await server.handleMessage("{not json")
        let responseString = try XCTUnwrap(rawResponse)
        let data = try XCTUnwrap(responseString.data(using: .utf8))
        let response = try JSONDecoder().decode(JSONRPCResponse.self, from: data)

        XCTAssertEqual(response.jsonrpc, "2.0")
        XCTAssertEqual(response.error?.code, -32700)
        XCTAssertTrue(response.id == nil || response.id == .null)
        XCTAssertNil(response.result)
    }

    func testNotificationReturnsNil() async {
        let server = makeServer()
        let response = await server.handleMessage(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(response)
    }

    func testUnknownMethodReturnsMinus32601() async throws {
        let server = makeServer()
        let rawResponse = await server.handleMessage(#"{"jsonrpc":"2.0","id":7,"method":"unknown/method"}"#)
        let responseString = try XCTUnwrap(rawResponse)
        let data = try XCTUnwrap(responseString.data(using: .utf8))
        let response = try JSONDecoder().decode(JSONRPCResponse.self, from: data)

        XCTAssertEqual(response.id, .int(7))
        XCTAssertEqual(response.error?.code, -32601)
    }

    func testPingReturnsEmptyObjectResult() async throws {
        let server = makeServer()
        let rawResponse = await server.handleMessage(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#)
        let responseString = try XCTUnwrap(rawResponse)
        let data = try XCTUnwrap(responseString.data(using: .utf8))
        let response = try JSONDecoder().decode(JSONRPCResponse.self, from: data)

        XCTAssertEqual(response.id, .string("p1"))
        XCTAssertNil(response.error)
        XCTAssertEqual(response.result, .object([:]))
    }

    func testJSONValueRoundTripAndDecodingLiteral() throws {
        let values: [JSONValue] = [
            .string("hello"),
            .int(42),
            .double(3.5),
            .bool(true),
            .null,
            .object(["k": .string("v")]),
            .array([.int(1), .bool(false)])
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for value in values {
            let encoded = try encoder.encode(value)
            let decoded = try decoder.decode(JSONValue.self, from: encoded)
            XCTAssertEqual(decoded, value)
        }

        let literalData = Data(#"{"a":1,"b":true,"c":null,"d":[1,"x"]}"#.utf8)
        let decodedLiteral = try decoder.decode(JSONValue.self, from: literalData)
        let dict = try XCTUnwrap(decodedLiteral.objectValue)
        XCTAssertEqual(dict["a"]?.intValue, 1)
        XCTAssertEqual(dict["b"], .bool(true))
        XCTAssertEqual(dict["c"], .null)
        XCTAssertEqual(dict["d"]?.arrayValue, [.int(1), .string("x")])
        XCTAssertEqual(JSONValue.string("abc").stringValue, "abc")
    }

    func testToolSchemaGenerationWithArguments() {
        let tool = StubTool(
            name: "sample_tool",
            description: "A sample stub tool",
            argumentDescriptors: [
                ToolArgumentDescriptor(
                    name: "query",
                    type: "string",
                    description: "Search query",
                    isRequired: true
                ),
                ToolArgumentDescriptor(
                    name: "mode",
                    type: "string",
                    description: "Execution mode",
                    isRequired: false,
                    allowedValues: ["fast", "deep"]
                )
            ]
        )

        let info = MCPServer.schema(for: tool.name, tool: tool)
        XCTAssertEqual(info.name, "sample_tool")
        XCTAssertEqual(info.description, "A sample stub tool")
        XCTAssertEqual(info.inputSchema.type, "object")
        XCTAssertEqual(info.inputSchema.required, ["query"])
        XCTAssertEqual(info.inputSchema.properties["query"]?.type, "string")
        XCTAssertEqual(info.inputSchema.properties["query"]?.description, "Search query")
        XCTAssertEqual(info.inputSchema.properties["mode"]?.type, "string")
        XCTAssertEqual(info.inputSchema.properties["mode"]?.description, "Execution mode")
        XCTAssertEqual(info.inputSchema.properties["mode"]?.enum, ["fast", "deep"])
    }

    func testToolSchemaGenerationWithoutArguments() {
        let tool = StubTool(
            name: "empty_tool",
            description: "Tool with no args",
            argumentDescriptors: []
        )

        let info = MCPServer.schema(for: tool.name, tool: tool)
        XCTAssertEqual(info.inputSchema.type, "object")
        XCTAssertTrue(info.inputSchema.properties.isEmpty)
        XCTAssertNil(info.inputSchema.required)
    }
}
