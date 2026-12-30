import Foundation
import Testing
import TentacleKit

@Suite
struct AppMetadataTests {
    @Test func formatsCompactVersionAndBuild() {
        #expect(AppMetadata.formattedVersion(shortVersion: "1.0", build: "2") == "1.0(2)")
        #expect(AppMetadata.formattedVersion(shortVersion: "0.1.0", build: "2612021025") == "0.1.0(2612021025)")
        #expect(AppMetadata.formattedVersion(shortVersion: " 1.2 ", build: " 34 ") == "1.2(34)")
    }

    @Test func handlesMissingVersionComponents() {
        #expect(AppMetadata.formattedVersion(shortVersion: "1.0", build: nil) == "1.0")
        #expect(AppMetadata.formattedVersion(shortVersion: "1.0", build: "   ") == "1.0")
        #expect(AppMetadata.formattedVersion(shortVersion: nil, build: "2") == "2")
        #expect(AppMetadata.formattedVersion(shortVersion: "", build: "") == "—")
    }

    @Test func exposesExpectedTelegramAndAppStoreURLs() {
        #expect(AppMetadata.telegramURL.absoluteString == "https://t.me/takosoftware")
        #expect(AppMetadata.telegramHandle == "t.me/takosoftware")
        #expect(AppMetadata.appStoreURL.absoluteString == "https://apps.apple.com/app/id6840213965")
        #expect(AppMetadata.appStoreURL.path == "/app/id6840213965")
        #expect(AppMetadata.appStoreReviewURL.absoluteString == "https://apps.apple.com/app/id6840213965?action=write-review")
    }
}
