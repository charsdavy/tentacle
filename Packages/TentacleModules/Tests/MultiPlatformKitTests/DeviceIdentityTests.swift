import Foundation
import Testing
@testable import TentacleKit
@testable import ConnectAPI

struct DeviceIdentityTests {
    @Test func marketingModelMappingCoversKnownAndUnknownIdentifiers() {
        #expect(DevicePlatform.marketingModelName(for: "iPhone17,1") == "iPhone 16 Pro")
        #expect(DevicePlatform.marketingModelName(for: "iPhone17,2") == "iPhone 16 Pro Max")
        #expect(DevicePlatform.marketingModelName(for: "iPhone18,1") == "iPhone 17 Pro")
        #expect(DevicePlatform.marketingModelName(for: "iPad16,3") == "iPad Pro 11-inch (M4)")
        #expect(DevicePlatform.marketingModelName(for: "Mac16,8") == "MacBook Pro (14-inch, Nov 2024)")
        #expect(DevicePlatform.marketingModelName(for: "iPhone99,9") == "iPhone99,9")
        #expect(DevicePlatform.marketingModelName(for: "  ") == "")
    }

    @Test func localDeviceModelIsNonEmptyOnMacOS() {
        let model = DevicePlatform.localDeviceModel
        #expect(!model.isEmpty)
    }

    @Test func percentEncodedHeaderValueProducesSafeASCII() {
        let chinese = DevicePlatform.percentEncodedHeaderValue("张三的 iPhone")
        #expect(chinese == "%E5%BC%A0%E4%B8%89%E7%9A%84%20iPhone")
        #expect(chinese.unicodeScalars.allSatisfy { $0.isASCII })

        let macModel = DevicePlatform.percentEncodedHeaderValue("MacBook Pro (14-inch, Nov 2024)")
        #expect(macModel == "MacBook%20Pro%20%2814-inch%2C%20Nov%202024%29")
        #expect(macModel.removingPercentEncoding == "MacBook Pro (14-inch, Nov 2024)")

        let curly = DevicePlatform.percentEncodedHeaderValue("Chars’s MacBook Pro")
        #expect(curly.unicodeScalars.allSatisfy { $0.isASCII })
        #expect(curly.removingPercentEncoding == "Chars’s MacBook Pro")
    }

    @Test func hostClientAttachesDeviceIdentityHeaders() throws {
        let pin = String(repeating: "a", count: 64)
        let client = HostClient(
            connection: HostConnection(
                hostId: "host-1",
                baseURL: URL(string: "https://127.0.0.1:8443")!,
                token: "secret-token",
                certificateSHA256: pin
            )
        )
        let req = try client.request("v1/info")
        let nameHeader = try #require(req.value(forHTTPHeaderField: "X-Tentacle-Client-Name"))
        let modelHeader = try #require(req.value(forHTTPHeaderField: "X-Tentacle-Client-Model"))
        let platformHeader = try #require(req.value(forHTTPHeaderField: "X-Tentacle-Client-Platform"))

        #expect(!nameHeader.isEmpty)
        #expect(nameHeader.unicodeScalars.allSatisfy { $0.isASCII })
        #expect(modelHeader.removingPercentEncoding == DevicePlatform.localDeviceModel)
        #expect(platformHeader == DevicePlatform.current.rawValue)
    }
}
