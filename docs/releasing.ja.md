# パッケージ作成とリリース

[English](releasing.md) · [简体中文](releasing.zh-Hans.md) · **日本語**  |  [プロジェクトのトップ](../README.ja.md)

日常の開発では[ビルドガイド](development.ja.md)のローカル署名を使います。配布用ビルドには Apple の認証情報が必要です。リリースをアップロードするには `upload:true` を明示します。Mac 用インストーラは GitHub へのアップロードが無効でも、作成時に Apple の公証サービスへ送信されます。

## 環境

Xcode 26 以降、Go 1.27.5 以降、Ruby 3.3.10、Bundler、Python 3.11 以降、make、curl、rg を用意し、リポジトリのルートで `bundle install` を実行します。設定のひな型として `fastlane/.env.example` を `fastlane/.env` にコピーできます。秘密鍵はリポジトリの外に保存してください。

- **共通**　`APPLE_TEAM_ID` と `TENTACLE_BUNDLE_ID` を指定します。リリース用の設定が開発用の値より優先されるので、対象アプリと証明書に合っているか確認します。
- **iOS**　Xcode の自動署名を使うか、`IOS_PROVISIONING_PROFILE_PATH` で App Store 用プロファイルを指定します。アップロードには `ASC_KEY_ID`、`ASC_ISSUER_ID`、`ASC_KEY_FILE` の組み合わせ、または `FASTLANE_USER`、`FASTLANE_APPLE_APPLICATION_SPECIFIC_PASSWORD`、`IOS_APP_STORE_ID` の組み合わせを使います。必要に応じて `ASC_PROVIDER_PUBLIC_ID` も指定します。
- **macOS**　Developer ID Application 証明書と秘密鍵を用意し、`MAC_SIGNING_IDENTITY` と `NOTARY_KEYCHAIN_PROFILE` を設定します。公証用の認証情報は `xcrun notarytool store-credentials` でキーチェーンに保存します。GitHub へのアップロードには `GITHUB_RELEASE_REPOSITORY` と、対象リポジトリの Contents への書き込み権限に限定した `GITHUB_TOKEN` も必要です。既定の対象は HEAD です。未コミットの変更がなく、対象のコミットが配布先にプッシュ済みであることを確認してください。

## コマンド

```sh
bundle exec ruby fastlane/tests/release_test.rb
bundle exec fastlane ios beta dry_run:true
bundle exec fastlane ios release dry_run:true
bundle exec fastlane mac release arch:universal dry_run:true
```

実際にビルドするときは `dry_run:true` を外します。iOS beta はバージョン 99.0.0 とタイムスタンプ形式のビルド番号を使い、TestFlight にアップロードします。iOS release の送信先は App Store Connect です。審査への提出と公開は別途行います。Mac release は arm64、x86_64、universal に対応し、DMG と SHA256 ファイルの両方をアップロードしてから下書きを公開します。mac desktop は公証済みのインストーラをデスクトップにコピーします。

release は Config 内の各プラットフォームの xcconfig を読み、ビルド番号を 1 増やし、成果物の生成後に値を書き戻します。version と build は指定することもできます。出力先は `.build/releases/` です。公開前にライセンス表記、アカウント、対象コミット、サポート先を確認してください。未レビューのプルリクエストを実行する環境には署名やアップロードの権限を与えないでください。

## 独自に配布する場合

Bundle ID を変更しても、Host、PtyHost、Power のサービス識別子と状態の保存先は共通のままです。同一ユーザで公式版と派生版のバックグラウンドサービスを同時に実行しないでください。配布前にヘルパーの署名識別子、LaunchAgent と LaunchDaemon の名前、ソケット、状態ディレクトリ、キーチェーンのサービス名、URL スキーム、ブランド素材をまとめて変更します。Power が署名チームの一致と指定したホスト識別子を検証する仕組みは維持してください。[電源管理ヘルパー](../Services/Power/README.ja.md)と[ブランドの取り扱い](../BRANDING.ja.md)もご覧ください。
