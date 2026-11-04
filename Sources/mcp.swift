// MCP: `deskhand mcp` serves the command table over stdio JSON-RPC.
import Foundation

func serveMCP() -> Never {
    FileHandle.standardError.write("deskhand mcp: not implemented yet\n".data(using: .utf8)!)
    exit(1)
}

let mcpTests: [(String, () throws -> Void)] = []
