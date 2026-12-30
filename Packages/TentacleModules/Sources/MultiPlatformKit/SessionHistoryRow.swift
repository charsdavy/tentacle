import Foundation
import ConnectAPI

/// A flat, renderable row for session history. A turn always contributes one
/// message row; every tool call contributes its own row so a turn with hundreds
/// of tool calls cannot force the UI to materialize one enormous card.
public struct SessionHistoryRow: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case message
        case tool
    }

    public let id: String
    public let kind: Kind
    public let turnID: String
    public let role: String
    public let timestamp: String?
    public let text: String
    public let tool: RemoteTranscriptToolCall?
    public let toolIndex: Int?

    public init(
        id: String,
        kind: Kind,
        turnID: String,
        role: String,
        timestamp: String?,
        text: String,
        tool: RemoteTranscriptToolCall? = nil,
        toolIndex: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.turnID = turnID
        self.role = role
        self.timestamp = timestamp
        self.text = text
        self.tool = tool
        self.toolIndex = toolIndex
    }
}

public enum SessionHistoryRowBuilder {
    public static func rows(for turns: [RemoteTranscriptTurn]) -> [SessionHistoryRow] {
        var rows: [SessionHistoryRow] = []
        rows.reserveCapacity(turns.reduce(0) { $0 + 1 + ($1.tools?.count ?? 0) })

        for turn in turns {
            rows.append(SessionHistoryRow(
                id: "\(turn.id)-message",
                kind: .message,
                turnID: turn.id,
                role: turn.role,
                timestamp: turn.timestamp,
                text: turn.text
            ))
            for (index, tool) in (turn.tools ?? []).enumerated() {
                rows.append(SessionHistoryRow(
                    id: "\(turn.id)-tool-\(index)",
                    kind: .tool,
                    turnID: turn.id,
                    role: turn.role,
                    timestamp: turn.timestamp,
                    text: "",
                    tool: tool,
                    toolIndex: index
                ))
            }
        }
        return rows
    }
}
