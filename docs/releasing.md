# Packaging and releases

**English** · [简体中文](releasing.zh-Hans.md) · [日本語](releasing.ja.md)  |  [Project home](../README.md)

For everyday development, use the local signing instructions in the [build guide](development.md). Distribution builds need Apple credentials. Uploading a release requires an explicit `upload:true`. Packaging a Mac installer always submits it to Apple for notarization, even when GitHub upload is off.

## Environment

Install Xcode 26+, Go 1.27.5+, Ruby 3.3.10, Bundler, Python 3.11+, make, curl and rg. Run `bundle install` at the repository root. You can copy `fastlane/.env.example` to `fastlane/.env`. Store private keys outside the repository.

- **Both platforms.** Set `APPLE_TEAM_ID` and `TENTACLE_BUNDLE_ID`. Release settings override development values. Check them against the app and signing certificate.
- **iOS.** Use automatic Xcode signing or select an App Store profile with `IOS_PROVISIONING_PROFILE_PATH`. For uploads, set `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_FILE`. Alternatively, use `FASTLANE_USER`, `FASTLANE_APPLE_APPLICATION_SPECIFIC_PASSWORD` and `IOS_APP_STORE_ID`. Add `ASC_PROVIDER_PUBLIC_ID` if needed.
- **macOS.** Install a Developer ID Application certificate with its private key. Set `MAC_SIGNING_IDENTITY` and `NOTARY_KEYCHAIN_PROFILE`. Use `xcrun notarytool store-credentials` to store notarization credentials in Keychain. GitHub uploads also require `GITHUB_RELEASE_REPOSITORY` and a `GITHUB_TOKEN` with Contents write access scoped to the target repository. The default target is HEAD. Check that the working tree is clean and that the commit has been pushed to the target.

## Commands

```sh
bundle exec ruby fastlane/tests/release_test.rb
bundle exec fastlane ios beta dry_run:true
bundle exec fastlane ios release dry_run:true
bundle exec fastlane mac release arch:universal dry_run:true
```

Remove `dry_run:true` for an actual build. iOS beta uses version 99.0.0 and a timestamped build number. Its upload destination is TestFlight. iOS release uploads to App Store Connect. Review submission and publication are separate steps. Mac release supports arm64, x86_64 and universal. It publishes the draft after both the DMG and SHA256 file have uploaded. The mac desktop lane copies the notarized installer to the Desktop.

Release lanes read the platform xcconfig in Config, increment the build number and write the values back after producing the artifact. You may override version and build. Outputs go to `.build/releases/`. Check the notices, account, source commit and support links before publishing. Keep signing and upload permissions away from environments executing unreviewed pull requests.

## Independent distribution

A different bundle ID changes only the app identifier. Host, PtyHost and Power still share Tentacle’s service identifiers and state paths. Avoid running the official and forked background services under the same user. Before distributing a fork, update helper signing identifiers, LaunchAgent and LaunchDaemon names, sockets, state directories, Keychain services, URL schemes and branding together. Preserve Power’s checks for the same signing team and designated host identifier. See the [Power helper](../Services/Power/README.md) and [branding policy](../BRANDING.md).
