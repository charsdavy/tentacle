# サードパーティの情報

[English](THIRD_PARTY.md) · [简体中文](THIRD_PARTY.zh-Hans.md) · **日本語**  |  [プロジェクトのトップ](README.ja.md)

## SwiftTerm

- [開発元のリポジトリ](https://github.com/migueldeicaza/SwiftTerm) · [バージョン 1.99.4 のアーカイブ](https://codeload.github.com/migueldeicaza/SwiftTerm/tar.gz/refs/tags/v1.99.4) · [MIT ライセンス原文（英語）](Vendor/SwiftTerm/LICENSE)
- アーカイブの SHA256 は `6c25bcbb3dbe5e0449319c59da8eb0abe39731db4e8a1d53c11bf7163c5f0299` です。

Xcode のビルド中にクローンする必要がないよう、ソースを `Vendor/SwiftTerm` に同梱しています。元のマニフェストは `Package.upstream.swift` です。ローカルの `Package.swift` では Apple 向けライブラリ、ビルド情報の生成ツールとプラグインを維持し、他のプラットフォーム向けの PNG、CLI、文書生成用の依存関係を除外しています。ターミナルの応答、スクロール、描画、メモリ管理の変更は [SwiftTerm のローカルパッチ](Vendor/SwiftTerm/TENTACLE_PATCHES.ja.md)をご覧ください。Swift 6.2 が必要です。

## Tailscale（`tsnet` / `libtailscale`）

- Host は BSD-3-Clause の `tailscale.com/tsnet` を使用しています。バージョンとチェックサムは `Services/Host/go.mod` と `go.sum` に記録されています。
- `scripts/tailscale-kit-build.sh` は `tailscale/libtailscale` のコミット `6e39932dde8ba75d13a79281cb0792d78e74e79f` から iOS と macOS 用の `TailscaleKit.xcframework` をビルドし、各スライスに `PrivacyInfo.xcprivacy` を追加します。出力先は Git 管理外の `Packages/TentacleModules/.tailscale-kit` です。

## cvt / ultraviolet

ホスト側のヘッドレス端末モデルは `charm.land/cvt` v1.0.0（Apache-2.0）と `github.com/charmbracelet/ultraviolet`（MIT）を使っています。バージョンとチェックサムは `Services/Host/go.mod` と `go.sum` を参照してください。

## Mermaid

TerminalUI は [Mermaid 11.17.2 の npm パッケージ](https://registry.npmjs.org/mermaid/-/mermaid-11.17.2.tgz)に含まれる `dist/mermaid.min.js` をオフラインで読み込みます。[MIT ライセンス原文（英語）](Packages/TentacleModules/Sources/TerminalUI/Resources/mermaid-LICENSE.txt)

JavaScript ファイルの SHA256 は `581ed7d74bd9048d0e3a91363927d72ef22942d7722546b27f7cc29e35390eb8` です。

## ネイティブの依存関係と同梱のライセンス表記

Host、PtyHost、libtailscale は coder/websocket、charmbracelet/x/ansi、klauspost/compress、creack/pty、golang.org/x/sys などを使います。libtailscale のモジュールのバージョンは Host と異なる場合があります。[第三者のライセンス表記原文（英語）](Packages/TentacleModules/Sources/TerminalUI/Resources/ThirdPartyNotices.txt)には Go ツールチェーン、各モジュールのルートにあるライセンス、SwiftTerm の表記が含まれます。Mermaid のライセンスとともに TerminalUI のリソースバンドルに同梱されます。

表記の更新はクリーンな作業ツリーで行います。既定のパスで `scripts/tailscale-kit-build.sh` を実行した後、`python3 scripts/third-party-notices.py` を実行します。配布前に実際のコードと照らしてサブディレクトリの表記やフロントエンドの依存関係も確認します。Vendor 配下のサンプル、ツール、テスト素材には開発元のライセンスが適用されます。
