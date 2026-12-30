# 打包与发布

[English](releasing.md) · **简体中文** · [日本語](releasing.ja.md)  |  [项目首页](../README.zh-Hans.md)

日常开发按[构建指南](development.zh-Hans.md)使用本地签名。发布脚本需要 Apple 发布凭据。所有上传均需显式传入 `upload:true`。Mac 安装包始终会提交 Apple 公证，即使未开启 GitHub 上传。

## 环境

使用 Xcode 26 或更新版本、Go 1.27.5 或更新版本、Ruby 3.3.10、Bundler、Python 3.11 或更新版本、make、curl 和 rg。在仓库根目录运行 `bundle install`。可复制 `fastlane/.env.example` 为 `fastlane/.env`。私钥放在仓库外。

- 两个平台都要指定 `APPLE_TEAM_ID` 与 `TENTACLE_BUNDLE_ID`。发布参数覆盖开发配置，检查它们与目标 App 及证书一致。
- iOS 使用 Xcode 自动签名或通过 `IOS_PROVISIONING_PROFILE_PATH` 选择 App Store profile。上传可以使用 `ASC_KEY_ID`、`ASC_ISSUER_ID`、`ASC_KEY_FILE`，或使用 `FASTLANE_USER`、`FASTLANE_APPLE_APPLICATION_SPECIFIC_PASSWORD`、`IOS_APP_STORE_ID`，需要时填写 `ASC_PROVIDER_PUBLIC_ID`。
- macOS 需可用的 Developer ID Application 证书与私钥，设置 `MAC_SIGNING_IDENTITY` 和 `NOTARY_KEYCHAIN_PROFILE`。使用 `xcrun notarytool store-credentials` 将公证凭据保存到钥匙串。GitHub 上传另需明确的 `GITHUB_RELEASE_REPOSITORY` 和仅有目标仓库 Contents 写权限的 `GITHUB_TOKEN`。默认发布当前 HEAD，先确保工作区干净且该提交已推送到目标仓库。

## 命令

```sh
bundle exec ruby fastlane/tests/release_test.rb
bundle exec fastlane ios beta dry_run:true
bundle exec fastlane ios release dry_run:true
bundle exec fastlane mac release arch:universal dry_run:true
```

去掉 `dry_run:true` 后执行实际构建。iOS beta 使用 99.0.0 和时间戳，上传目标为 TestFlight。iOS release 上传到 App Store Connect，提审和上架另行操作。Mac release 支持 arm64、x86_64、universal，上传时先创建草稿，DMG 和 SHA256 均上传后才发布。mac desktop 将公证后的安装包复制到桌面。

release 默认从 Config 下各平台 xcconfig 读取版本，构建号加一，成功生成产物后回写。可显式指定 version 和 build。构建产物位于 `.build/releases/`。发布前复核许可声明、目标账户、源码提交与支持链接。不要在运行未审阅 PR 代码的环境中提供签名或上传权限。

## 独立分发

自定义 Bundle ID 只改变应用标识。Mac Host、PtyHost 与 Power 仍使用 Tentacle 的服务标识和状态路径。请勿在同一用户下将衍生版本和官方版同时作为后台服务运行。独立分发前统一更名 helper 签名、LaunchAgent 和 LaunchDaemon、socket、状态目录、Keychain service、URL scheme 及品牌资源。保持 Power 对同一签名团队和指定 helper 标识的校验。参见 [Power](../Services/Power/README.zh-Hans.md) 和[品牌说明](../BRANDING.zh-Hans.md)。
