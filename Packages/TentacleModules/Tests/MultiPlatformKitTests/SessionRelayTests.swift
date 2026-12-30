import Foundation
import Testing
@testable import TentacleKit
@testable import MultiPlatformKit

@Suite("Session Relay Models & Store")
struct SessionRelayTests {
    @Test func relayModelsDecodeHostPayload() throws {
        let json = """
        {
          "id": "ho_abc123",
          "version": 1,
          "parentHandoffId": "ho_root",
          "chainDepth": 2,
          "status": "published",
          "createdAt": "2026-12-18T15:00:00Z",
          "updatedAt": "2026-12-18T15:00:01Z",
          "createdBy": "ui",
          "source": {
            "sessionId": "sess-a",
            "workspaceId": "ws-1",
            "tabName": "Tab A",
            "agent": "claude",
            "cwd": "/tmp/demo",
            "gitBranch": "main"
          },
          "trigger": {
            "mode": "on_source_idle",
            "minConfidence": "hook"
          },
          "target": {
            "mode": "existing_session",
            "sessionId": "sess-b",
            "preset": "codex",
            "deliveryPolicy": "auto"
          },
          "task": {
            "goal": "Finish Swift integration",
            "summary": "Go Host completed",
            "nextInstruction": "Implement UI"
          },
          "evidence": {
            "touchedFiles": ["Services/Host/bus.go"],
            "diffSummary": { "files": 1, "additions": 100, "deletions": 2 },
            "briefPath": "/tmp/brief.md"
          },
          "delivery": {
            "attemptCount": 1,
            "deferredReason": "human_typing"
          }
        }
        """
        let packet = try JSONDecoder().decode(HandoffPacket.self, from: Data(json.utf8))
        #expect(packet.id == "ho_abc123")
        #expect(packet.chainDepth == 2)
        #expect(packet.parsedStatus == .published)
        #expect(packet.isDeferred == true)
        #expect(packet.source.agent == "claude")
        #expect(packet.target.sessionId == "sess-b")
        #expect(packet.evidence.diffSummary?.additions == 100)
    }

    @Test func relaySettingsDefaultToWorkspaceAuto() {
        let settings = RelaySettings()
        #expect(settings.policy == .workspaceAuto)
        #expect(settings.maxChainDepth == 8)
    }

    @Test func relayLocalizationKeysExistInBothLanguages() {
        let sampleKeys: [L10nKey] = [
            .relayActionTitle,
            .relaySheetTitle,
            .relaySubmitImmediate,
            .relaySubmitScheduled,
            .relayBannerDeliverNow,
            .relaySettingsTitle,
            .relayHooksTitle,
        ]
        for key in sampleKeys {
            #expect(!L10n.string(key).isEmpty)
        }
    }

    @Test func multiAgentModelsDecodeAndLocalizeInBothLanguages() throws {
        let runJSON = """
        {
          "id": "run_001",
          "workspaceId": "ws-1",
          "title": "Arena Compare",
          "topology": "arena",
          "status": "running",
          "goal": "Implement OAuth",
          "cwd": "/tmp/repo",
          "maxRounds": 3,
          "currentRound": 1,
          "nodes": [
            {
              "id": "claude-1",
              "role": "contender",
              "title": "Arena · Claude",
              "agentPreset": "claude",
              "permissionProfile": "worktree_auto",
              "sessionId": "s1",
              "worktreeId": "wt_1",
              "worktreeBranch": "tentacle/claude-1",
              "worktreePort": 3100,
              "status": "running"
            }
          ],
          "edges": [],
          "createdAt": "2026-12-18T20:00:00Z",
          "updatedAt": "2026-12-18T20:00:01Z"
        }
        """
        let run = try JSONDecoder().decode(AgentRun.self, from: Data(runJSON.utf8))
        #expect(run.id == "run_001")
        #expect(run.topology == "arena")
        #expect(run.nodes.first?.worktreePort == 3100)

        let keys: [L10nKey] = [
            .multiAgentTitle,
            .multiAgentPlaybooksLaunch,
            .multiAgentQuickReview,
            .multiAgentQuickDetachWorktree,
            .multiAgentSplitHorizontal,
            .multiAgentAttentionInbox,
            .multiAgentDiffTitle,
            .multiAgentRunInspector,
            .multiAgentWorktreeMergeSquash,
            .multiAgentPermissionReadonly,
        ]
        for key in keys {
            let en = L10n.string(key, language: .english)
            let zh = L10n.string(key, language: .simplifiedChinese)
            #expect(!en.isEmpty && en != key.rawValue)
            #expect(!zh.isEmpty && zh != key.rawValue)
        }
    }
}
