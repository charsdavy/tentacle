import Foundation
import Testing
@testable import ConnectAPI

struct HostClientPreviewTests {
    @Test func queryComponentEscapesGoSensitiveCharacters() {
        let encoded = HostClient.percentEncodedQueryComponent("a+b c#d&e=f%g;h中")
        #expect(encoded == "a%2Bb%20c%23d%26e%3Df%25g%3Bh%E4%B8%AD")
    }

    @Test func requestBuildsEncodedPathQuery() throws {
        let connection = HostConnection(
            hostId: "host",
            baseURL: URL(string: "http://localhost:1")!,
            token: "token"
        )
        let client = HostClient(connection: connection, requiresPin: false)
        let request = try client.request(
            "v1/sessions/session/file",
            query: [URLQueryItem(name: "path", value: "a+b c#d&e=f%g;h")]
        )
        let url = try #require(request.url)
        #expect(url.path == "/v1/sessions/session/file")
        #expect(
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery
                == "path=a%2Bb%20c%23d%26e%3Df%25g%3Bh"
        )
    }

    @Test func preferredFileNameDecodesHeadersAndAddsExtensions() {
        #expect(
            HostClient.preferredFileName(
                header: "My%20File.png",
                fallbackPath: "/a/b.png",
                contentType: "image/png"
            ) == "My File.png"
        )
        #expect(
            HostClient.preferredFileName(
                header: nil,
                fallbackPath: "/a/b",
                contentType: "image/png"
            ) == "b.png"
        )
        #expect(
            HostClient.preferredFileName(
                header: nil,
                fallbackPath: "/a/b",
                contentType: "application/pdf"
            ) == "b.pdf"
        )
        #expect(
            HostClient.preferredFileName(
                header: nil,
                fallbackPath: "/a/b.txt",
                contentType: "application/octet-stream"
            ) == "b.txt"
        )
    }

    @Test func fileExtensionMapsCommonContentTypes() {
        #expect(HostClient.fileExtension(forContentType: "text/plain; charset=utf-8") == "txt")
        #expect(HostClient.fileExtension(forContentType: "image/svg+xml") == "svg")
        #expect(HostClient.fileExtension(forContentType: "application/zip") == nil)
    }

    @Test func hostInfoDetectsURLFetchCapability() throws {
        let json = #"{"protocolVersion":1,"hostId":"h","name":"Mac","capabilities":["filePreview","urlFetch","sessionDiff","sessionTranscript","agentSessionCatalog"]}"#
        let info = try JSONDecoder().decode(HostInfo.self, from: Data(json.utf8))
        #expect(info.supportsURLFetch)
        #expect(info.supportsFilePreview)
        #expect(info.supportsSessionDiff)
        #expect(info.supportsSessionTranscript)
        #expect(info.supportsAgentSessionCatalog)
        #expect(!info.supportsLocalhostProxy)
    }

    @Test func decodesAgentSessionCatalogAndTranscriptPayloads() throws {
        let pageJSON = """
        {
          "sessions": [{
            "id": "codex-abc",
            "agent": "codex",
            "title": "Add history",
            "preview": "Implemented",
            "cwd": "/repo",
            "branch": "develop",
            "model": "gpt-5",
            "createdAt": "2026-12-09T10:00:00Z",
            "updatedAt": "2026-12-09T10:05:00Z",
            "messageCount": 4,
            "transcriptPath": "/Users/me/.codex/sessions/rollout.jsonl",
            "sessionKey": "abc",
            "resumeCommand": "codex resume 'abc'",
            "match": "…hidden history panel phrase…",
            "activeSessionId": "sess-1",
            "activeSessionState": "running",
            "activeSessionTitle": "Terminal"
          }],
          "total": 1,
          "hasMore": false,
          "deepTruncated": true
        }
        """
        let page = try JSONDecoder().decode(RemoteAgentSessionPage.self, from: Data(pageJSON.utf8))
        #expect(page.total == 1)
        #expect(page.sessions.first?.agent == "codex")
        #expect(page.sessions.first?.messageCount == 4)
        #expect(page.sessions.first?.resumeCommand == "codex resume 'abc'")
        #expect(page.sessions.first?.match?.contains("history panel") == true)
        #expect(page.sessions.first?.activeSessionId == "sess-1")
        #expect(page.sessions.first?.activeSessionState == "running")
        #expect(page.deepTruncated == true)

        let transcriptJSON = """
        {
          "id": "codex-abc",
          "agent": "codex",
          "title": "Add history",
          "cwd": "/repo",
          "turns": [{"id": "t1", "role": "assistant", "text": "done"}],
          "hasMore": false,
          "totalTurns": 1,
          "truncated": false
        }
        """
        let transcript = try JSONDecoder().decode(RemoteAgentSessionTranscript.self, from: Data(transcriptJSON.utf8))
        #expect(transcript.turns.count == 1)
        #expect(transcript.totalTurns == 1)

        let connection = HostConnection(hostId: "host", baseURL: URL(string: "http://localhost:1")!, token: "token")
        let client = HostClient(connection: connection, requiresPin: false)
        let request = try client.request(
            "v1/agent-sessions",
            query: [
                URLQueryItem(name: "q", value: "history panel"),
                URLQueryItem(name: "offset", value: "50"),
                URLQueryItem(name: "limit", value: "50")
            ]
        )
        #expect(request.url?.path == "/v1/agent-sessions")
        #expect(request.url?.query == "q=history%20panel&offset=50&limit=50")
    }

    @Test func decodesSessionDiffAndTranscriptPayloads() throws {
        let diffJSON = """
        {
          "source": "git+claude",
          "cwd": "/repo",
          "summary": {"files": 1, "additions": 2, "deletions": 1},
          "files": [{"path": "src/app.swift", "status": "modified", "source": "git", "additions": 2, "deletions": 1, "unifiedDiff": "@@ -1 +1,2 @@\\n-old\\n+new\\n+more"}],
          "truncated": false
        }
        """
        let diff = try JSONDecoder().decode(RemoteSessionDiff.self, from: Data(diffJSON.utf8))
        #expect(diff.source == "git+claude")
        #expect(diff.files.count == 1)
        #expect(diff.summary.additions == 2)

        let transcriptJSON = """
        {
          "source": "claude",
          "agent": "claude",
          "cwd": "/repo",
          "turns": [{"id": "t1", "role": "assistant", "text": "Updated file", "tools": [{"name": "Edit", "summary": "src/app.swift", "path": "src/app.swift", "diff": "+new"}]}],
          "terminalHistory": "line 1\\nline 2",
          "truncated": false
        }
        """
        let transcript = try JSONDecoder().decode(RemoteSessionTranscript.self, from: Data(transcriptJSON.utf8))
        #expect(transcript.agent == "claude")
        #expect(transcript.turns.count == 1)
        #expect(transcript.turns.first?.tools?.first?.diff == "+new")
        #expect(transcript.terminalHistory == "line 1\nline 2")

        let connection = HostConnection(hostId: "host", baseURL: URL(string: "http://localhost:1")!, token: "token")
        let client = HostClient(connection: connection, requiresPin: false)
        let req = try client.request("v1/sessions/s1/transcript", query: [URLQueryItem(name: "turns", value: "60")])
        #expect(req.url?.path == "/v1/sessions/s1/transcript")
        #expect(req.url?.query == "turns=60")
    }
}
