import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

struct LocalhostProxyTests {
    @Test func previewTargetOnlyAcceptsHTTPLoopback() {
        #expect(LocalhostPreviewTarget(url: URL(string: "http://localhost:3000/a?b=1")!)?.port == 3000)
        #expect(LocalhostPreviewTarget(url: URL(string: "http://127.0.0.1:8080/")!)?.port == 8080)
        #expect(LocalhostPreviewTarget(url: URL(string: "http://0.0.0.0:5173/app")!)?.port == 5173)
        #expect(LocalhostPreviewTarget(url: URL(string: "http://[::1]:3000/home")!)?.port == 3000)
        #expect(LocalhostPreviewTarget(url: URL(string: "http://localhost")!)?.port == 80)
        #expect(LocalhostPreviewTarget(url: URL(string: "https://localhost:3000")!) == nil)
        #expect(LocalhostPreviewTarget(url: URL(string: "http://example.com:3000")!) == nil)
    }

    @Test func ephemeralProxyForwardsPrivilegedTargetPort() async throws {
        let target = try #require(LocalhostPreviewTarget(url: URL(string: "http://0.0.0.0:80/hello?x=1")!))
        let proxy = LocalhostPreviewProxy(baseURL: target.upstreamURL) { request in
            RemoteProxyResponse(
                status: 200,
                headers: ["Content-Type": ["text/plain"]],
                body: Data("\(request.method) \(request.url)".utf8)
            )
        }
        let localPort = try await proxy.startEphemeral()
        defer { proxy.stop() }
        #expect(localPort > 0)
        let previewURL = target.previewURL(forLocalPort: localPort)
        var request = URLRequest(url: previewURL)
        request.setValue(proxy.authorization, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == "GET http://127.0.0.1:80/hello?x=1")
    }

    @Test func proxyForwardsGETAndPOSTThroughLoopback() async throws {
        let port = UInt16.random(in: 20000...50000)
        let baseURL = URL(string: "http://localhost:\(port)")!
        let proxy = LocalhostPreviewProxy(baseURL: baseURL) { request in
            #expect(!request.headers.keys.contains { $0.lowercased() == "authorization" })
            let body = "\(request.method) \(request.url) \(String(decoding: request.body, as: UTF8.self))"
            return RemoteProxyResponse(
                status: 200,
                headers: ["Content-Type": ["text/plain; charset=utf-8"]],
                body: Data(body.utf8)
            )
        }
        try await proxy.start(port: port)
        defer { proxy.stop() }
        #expect(proxy.port == port)

        let getURL = URL(string: "http://127.0.0.1:\(port)/hello?q=1")!
        let (_, denied) = try await URLSession.shared.data(from: getURL)
        #expect((denied as? HTTPURLResponse)?.statusCode == 401)
        var get = URLRequest(url: getURL)
        get.setValue(proxy.authorization, forHTTPHeaderField: "Authorization")
        let (getData, getResponse) = try await URLSession.shared.data(for: get)
        #expect((getResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(
            String(decoding: getData, as: UTF8.self)
                == "GET http://localhost:\(port)/hello?q=1 "
        )

        var post = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/echo")!)
        post.httpMethod = "POST"
        post.httpBody = Data("payload".utf8)
        post.setValue(proxy.authorization, forHTTPHeaderField: "Authorization")
        post.setValue("https://example.invalid", forHTTPHeaderField: "Origin")
        let (_, forbidden) = try await URLSession.shared.data(for: post)
        #expect((forbidden as? HTTPURLResponse)?.statusCode == 403)
        post.setValue("http://127.0.0.1:\(port)", forHTTPHeaderField: "Origin")
        let (postData, postResponse) = try await URLSession.shared.data(for: post)
        #expect((postResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(
            String(decoding: postData, as: UTF8.self)
                == "POST http://localhost:\(port)/echo payload"
        )
    }

    @Test func proxyRejectsPrivilegedPorts() async {
        let proxy = LocalhostPreviewProxy(baseURL: URL(string: "http://localhost:80")!) { _ in
            RemoteProxyResponse(status: 200, headers: [:], body: Data())
        }
        do {
            try await proxy.start(port: 80)
            Issue.record("Port 80 should be rejected")
        } catch {
            #expect(error is LocalProxyError)
        }
    }

    @Test func requestURLHandlesUnescapedCharactersAndBlocksPortEscape() {
        let baseURL = URL(string: "http://localhost:3000")!
        // Must never trap on brackets, braces, stray %, or fragments.
        let brackets = LocalhostPreviewProxy.requestURL(target: "/api/items?filter[id]=1&q=100%#frag", baseURL: baseURL, localPort: 54321)
        #expect(brackets?.absoluteString == "http://localhost:3000/api/items?filter%5Bid%5D=1&q=100%25")

        // Must reject absolute-form targets escaping to a different loopback port or external host.
        #expect(LocalhostPreviewProxy.requestURL(target: "http://127.0.0.1:9999/admin", baseURL: baseURL, localPort: 54321) == nil)
        #expect(LocalhostPreviewProxy.requestURL(target: "http://example.com/secret", baseURL: baseURL, localPort: 54321) == nil)

        // Absolute-form matching local proxy port rewrites to upstream baseURL.
        let localAbsolute = LocalhostPreviewProxy.requestURL(target: "http://127.0.0.1:54321/ok?x=1", baseURL: baseURL, localPort: 54321)
        #expect(localAbsolute?.absoluteString == "http://localhost:3000/ok?x=1")
    }

    @Test func redirectLocationRewritesUpstreamLoopbackToEphemeralPort() {
        let baseURL = URL(string: "http://localhost:3000")!
        let rewritten = LocalhostPreviewProxy.rewrittenRedirectLocation("http://localhost:3000/login?next=%2F", baseURL: baseURL, localPort: 54321)
        #expect(rewritten == "http://127.0.0.1:54321/login?next=%2F")
        let external = LocalhostPreviewProxy.rewrittenRedirectLocation("https://example.com/oauth", baseURL: baseURL, localPort: 54321)
        #expect(external == "https://example.com/oauth")
    }
}
