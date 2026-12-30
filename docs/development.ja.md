# ビルドと検証

[English](development.md) · [简体中文](development.zh-Hans.md) · **日本語**  |  [プロジェクトのトップ](../README.ja.md)

Xcode 26 以降と Swift 6.2 以降を使用します。最小対応 OS は iOS 17.0 と macOS 15.0 です。プロジェクト設定は `project.yml` で管理します。ソースファイルの追加後や設定の変更後は `xcodegen generate` を実行し、生成されたプロジェクトとスキームもコミットしてください。

## 内蔵 Tailscale フレームワークの準備

新しい Mac にクローンしたら、Xcode を開く前に次のコマンドを実行します。生成される `TailscaleKit.xcframework` は、Git の管理対象外の `Packages/TentacleModules/.tailscale-kit/` に保存されます。

```sh
scripts/tailscale-kit-build.sh
```

両方の Go サービスに Go 1.27.5 以降が必要です。TailscaleKit は Host と同じツールチェーンと同じバージョンの x/net、x/crypto を使います。バージョンが変わるとキャッシュは無効になります。

スクリプトは `tailscale/libtailscale` の指定コミットを取得し、現在の Mac 向けの `macos` と `ios-arm64`、`ios-simulator` をビルドします。最小対応 OS をそろえ、各スライスに `PrivacyInfo.xcprivacy` を追加します。Fastlane の `ios beta`、`ios release`、`mac release` では、必要なフレームワークがなければこのスクリプトが自動で実行されます。

## 開発用の署名

ローカルでは以下のコマンドを使えます。実機用には `Config/Local.xcconfig.example` を `Config/Local.xcconfig` にコピーし、自分の Team と Bundle ID を記入します。このファイルはコミットしないでください。Bundle ID を変えてもシステムサービスとホストデータは共有されます。公式版をインストール済みの場合はテスト用の macOS ユーザを別に用意してください。[独自配布の注意点](releasing.ja.md)もご覧ください。

## iOS シミュレータ

```sh
xcodebuild -project Tentacle.xcodeproj -scheme Tentacle-iOS \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/ios \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES ARCHS=arm64 build
```

シミュレータで動作を検証するときはアドホック署名を有効にしてください。署名を完全に無効にすると、コンパイルできてもキーチェーンが `-34018` を返す場合があります。認証情報の平文ファイルへの保存は避けてください。Intel Mac では ARCHS を調整します。

## macOS

```sh
xcodebuild -project Tentacle.xcodeproj -scheme Tentacle-macOS \
  -destination 'platform=macOS' -derivedDataPath .build/macos \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES \
  CODE_SIGN_STYLE=Manual CODE_SIGN_ENTITLEMENTS='' ARCHS=arm64 build
```

このコマンドは、制限付きのエンタイトルメントを一時的に外してアドホック署名を行います。プロビジョニングプロファイルがなくても、キーチェーンとターミナルを検証できます。配布や制限付きのシステムサービスにはチーム署名と適切なプロファイルが必要です。

Go、C コンパイラ、make、curl、rg を用意します。`scripts/host-build.sh` は Host と PtyHost を `Contents/Helpers` にコピーして署名します。`ARCHS` には `arm64`、`x86_64`、またはユニバーサル版の `arm64 x86_64` を指定できます。スクリプトが依存関係をクロスコンパイルし、`lipo` で結合します。

## ローカル Host と Tailscale

「接続 → このMacを共有」ではサービスの起動と停止、ネットワークの待ち受け、招待の作成、接続の承認、デバイス単位の取り消し、ログイン時の起動を設定できます。単独で起動する場合は、次の保存先を自分だけがアクセスできるディレクトリの絶対パスに置き換えます。

```sh
scripts/host-build.sh
.build/host/tentacle-host serve --state-dir /absolute/private/host-state \
  --listen 127.0.0.1:8443 --pty-host "$PWD/.build/host/tentacle-pty-host"
```

「ログイン時にリモートサービスを起動」を選ぶと、SMAppService が同梱の LaunchAgent を登録します。必要に応じてシステム設定でバックグラウンド項目を許可します。待ち受け設定と、その後アプリからサービスを起動した際の設定変更が保存されます。登録はユーザの操作でのみ行い、ビルドやテストでは登録しません。単体 CLI では `scripts/host-install-launch-agent.sh --install /absolute/path/to/helpers` を使えます。同じ Host を両方の方法で管理しないでください。ウインドウを閉じてもターミナルは動作を続けます。

Tailscale を利用する場合は内蔵または単体のクライアントで両端を同じネットワークに接続し、到達可能な Tailscale IP または MagicDNS 名を指定します。アカウント用サーバー、OAuth、Sign in with Apple、APNs の設定は不要です。自己署名証明書を含め、クライアントは DER 証明書の SHA256 フィンガープリントを固定して検証します。HTTP は明示的に指定した開発用ループバック接続に限ります。

## 配布用の署名

Host は macOS の現在のユーザ権限で CLI を起動します。Mac 版は App Sandbox を無効にし、Developer ID で署名して公証を受け、ストア外で配布します。Mac App Store 向けにはサンドボックスの設計を見直す必要があります。実機には正しい Team、App ID、プロビジョニングプロファイルが必要です。

iOS ベータ版、iOS 正式版、macOS の GitHub リリースには Fastlane を使います。[パッケージ作成とリリース](releasing.ja.md)を参照してください。release は成果物の生成後にバージョンファイルを更新します。Mac アプリと 3 つのヘルパーは Developer ID で署名し、セキュアタイムスタンプを付けます。

## テスト

```sh
swift test --package-path Packages/TentacleModules
(cd Services/Host && go test -race ./...)
(cd Services/PtyHost && go test ./...)
python3 scripts/test-end-to-end.py
python3 scripts/test-ssh.py
```

Swift テストは証明書の固定と有効期限、リダイレクトの拒否、入力順、接続の移行、ペアリング情報の変換を検証します。Host のテストは招待の分離、承認、拒否、期限切れ、再利用の拒否、デバイスごとの取り消しを確認します。

`test-end-to-end.py` には `websocket-client==1.9.0` が必要です。一時的な Host と証明書、実際の PtyHost を使い、Swift のペアリング、TLS、WebSocket 入出力、入力権の引き継ぎ、サイズ変更、再接続、承認の取り消しを検証します。既定のキーチェーンと Host には書き込みません。`test-ssh.py` は一時鍵と隔離した sshd を使い、SSH の初期設定、転送、キャンセル時の後処理を検証します。

証明書テストは検証日を固定しています。リポジトリに含めるのは公開証明書だけです。DEBUG ビルドで `TENTACLE_UI_TEST_HOST_STATE` に絶対パスを設定すると、手動起動したテスト用 Host がそのディレクトリを使います。ポートはシステムが割り当て、クライアントはディレクトリ内の `runtime.json` から `baseURL` を読み取ります。このモードではログイン時のサービス登録が無効になります。

署名と公証、SMAppService の承認、再ログイン時の起動、iOS 17 と macOS 15 の実機、外部ネットワーク切り替え、負荷時の性能は別途検証してください。配布前にはアイコン、ライセンス、ストア用資料も確認します。

## 入力エコーの基準測定

Services/Host で `go test -run '^TestTerminalEchoBaseline$' -count=1 -v` を実行します。一時証明書と専用 PTY を使い、2 つのローカル WebSocket クライアントが順に入力権を取得します。デバイス設定ごとに 1 回の予備実行後、入力送信から対応する出力の受信までを 40 回測定します。実機のネットワーク、入力メソッド、画面描画は含みません。実機ではキー入力から描画までの時間、起動済み端末の切り替え、4 ペインの連続出力、通信断からの再接続についても 95 パーセンタイルを記録します。
