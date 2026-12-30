# ターミナルの操作ガイド

[English](terminal-workbench.md) · [简体中文](terminal-workbench.zh-Hans.md) · **日本語**  |  [プロジェクトのトップ](../README.ja.md)

## 添付ファイルと入力

Mac ではファイルをペインにドラッグするか、⌘V で画像を貼り付けます。iPhone と iPad ではキーボード上の「+」から写真、カメラ、ファイルを選べます。カメラは利用可能な場合にだけ表示されます。Mac 上のローカルファイルは元のパスを使います。リモートのパスは接続先のもので、そこからさらに SSH 接続した環境やコンテナ、サンドボックスでは参照できない場合があります。パスを挿入しても自動で実行されません。ファイルの送信先は信頼できるホストに限ってください。

Host は info 応答で `fileUpload` を通知します。`/v1/sessions/{session}/attachments` に名前、サイズ、requestId を POST し、その下の `/{uploadID}` にバイト列を PUT します。GET で状態を確認し、PATCH で転送済みファイルの期限を延長し、DELETE で削除します。認証情報、セッション、PTY が一致する必要があります。同じリクエスト ID で再試行すると予約を再利用します。

- 1 回につき通常ファイル 10 個まで、各 100 MiB までです。ホストごとに同時書き込みは 2 件、予約と転送済みの合計は 1 GiB、最大 1,024 件です。
- 未完了の予約は 1 時間、転送済みファイルは完了または更新から 24 時間で失効します。Host が稼働中に定期的に削除します。
- 短縮パスには非公開の一時ディレクトリ内のハードリンクを使い、作成できない場合は元の非公開パスを使います。

⌘⇧E またはモバイルの「+」から複数行エディタを開きます。Return で改行、⌘Return で送信します。エディタを閉じると下書きは現在のセッションのメモリに残ります。セッションやアプリの終了、ターミナルの破棄で失われる場合があります。900,000 バイトを超える文章はテキストファイルとして添付できます。

制御文字や改行を含む内容、長い文章の貼り付けではエディタが開きます。貼り付け前のプレビューはホストごとに設定できます。ブラケットペーストが無効の場合、挿入時に改行を空白に置換し、明示的に送信すると行ごとに実行します。キューのエラー時は重複実行を防ぐため、元のセッションを確認してから再試行してください。クリップボードは自動同期されません。

## コマンド

⌘⇧P またはモバイルのターミナルメニューからコマンドパレットを開きます。`>` または `》` でコマンド、`@` でホスト、`#` でワークスペース、`!` で要対応のセッションに絞り込めます。キーボードボタンでショートカットの登録、割り当ての解除、プラットフォームごとの初期設定への復元ができます。通常の文字入力や Ctrl、Option の組み合わせを妨げないよう、ショートカットには ⌘ が必要です。

## 単体 CLI

既定の Host を起動すると、その bin ディレクトリに `tentacle` と従来の `tt` が用意されます。`tentacle-host workbench` でも実行できます。CLI はアプリのキーチェーンを読み取りません。初回は Tentacle の外で Mac のシェルから `tentacle connect` を実行して、ローカル用の権限とユーザ専用の設定を作成します。認証情報はコミットしないでください。対象を指定するコマンドでは、一覧で確認したセッション ID を `ID` に設定します。

```sh
export PATH="$HOME/Library/Application Support/Tentacle/Host/bin:$PATH"
tentacle connect
tentacle hosts --json
tentacle ls --json
tentacle activity --pending
tentacle run --label tests --cwd "$PWD" --wait -- make test
tentacle capture --target "$ID" --lines 100 --json
tentacle run --target "$ID" --split below --label logs -- tail -f /path/to/log
tentacle events --type program.changed --json
tentacle skill status --agent codex
```

別の Host に接続するには `--connection` で既存の非公開 JSON を指定するか、`--host NAME` で `~/.config/tentacle/hosts/NAME.json` を選びます。ファイルは現在のユーザだけがアクセスできる通常ファイルで、`hostId`、`baseURL`、`certificateSHA256`、`token` が必要です。HTTPS で直接接続して証明書とホストの識別情報を検証します。Relay 設定は変更不要です。承認はホスト側で取り消せます。

- `run` は argv を直接渡します。`--wait` または `wait` でプロセスの終了コードを取得できます。エージェントの完了状態とは独立しています。生成後に分割レイアウトの書き込みが競合した場合も、新しいセッションを保持して ID を返します。
- `send --target ID --text TEXT` はテキストを挿入します。確定には `--enter` を付けます。`resume` は Host が示した再開オプションを使います。どちらも他の端末が入力権を持つ場合は停止します。`upload --target ID FILE` はパスだけを出力します。
- `focus --target ID` は接続中のローカル Mac のメインウインドウにフォーカス移動を要求します。202 は要求の送信を示します。ウインドウがなくてもアプリは起動しません。`events --after SEQ` が欠落で終了したら、スナップショットを再取得してから購読します。
- `skill install`、`update`、`status`、`uninstall` は `--agent codex` と `--agent claude` に対応します。ユーザディレクトリ内の tentacle 専用スキルだけを管理し、手動の変更を保持します。セッション内の tt と MCP は引き続き Relay の権限を使います。

## ターミナルの配色

Mac は設定のターミナル、モバイルはターミナルのオプションでライトとダークの配色を選びます。OLED ブラックと高コントラストを含む 25 種類のプリセットと、外観ごとに一つのカスタム枠があります。保存するとその枠を上書きします。エディタでは ANSI 16 色と文字のコントラストを確認できます。リセットすると編集開始時の配色に戻ります。

UTF-8 の Ghostty 配色テキストを 64 KiB まで読み込めます。`background`、`foreground`、`cursor-color`、`palette` の 0～15 番に対応します。RGB は 6 桁の 16 進数で、先頭の # は省略できます。未指定の値は現在の色を維持します。他の設定は無視し、コマンドの実行や参照先ファイルの読み込みは行いません。ライトとダークの区分が一致し、本文と背景のコントラスト比が 4.5 対 1 以上である必要があります。書き出しには正規化した色設定だけを含めます。

## 性能と検証

通常のセッション一覧はバックグラウンドで取得したプロセス、ディレクトリ、使用量を再利用します。プレビューは現在の出力を読みます。ターミナルの生存状態と Git ブランチは毎秒確認します。全ターミナルがアイドル状態なら、プロセスと作業ディレクトリの取得間隔は約 5 秒になります。新規ターミナル、出力、前景プロセスグループの変更があると次のポーリングで取得します。メタデータ通知は 200 ミリ秒の間に起きた変更をまとめます。負荷により遅れることがあります。同期取得には `GET /v1/sessions?refresh=1`、通知の振り分けにはディレクトリ情報だけを返す `GET /v1/sessions?view=snapshot` を使います。

次のコマンドは `Services/Host` で実行します。最初のテストは一時 PTY を 20 個作り、5 万行の履歴末尾の読み取り、プロセス取得、使用量、要約を測定します。二つ目はローカル TLS WebSocket と PTY 間の往復時間を測定します。デバイス名はプロトコルのパラメータです。描画、LAN、通知操作は別に測定します。三つ目は入力権、スキル更新、添付ファイル、履歴の切り詰め、作業ディレクトリの並行処理を検証します。

```sh
TENTACLE_PROFILE=1 go test -run '^TestWorkbenchProfile$' -count=1 -v
go test -run '^TestTerminalEchoBaseline$' -count=5 -v
go test -race -count=1 -run 'Test(Workbench|Attachment|SessionMetadataLive|SessionPreview|TerminalEchoBaseline)'
```

差分再生ログはターミナルごとに 24 MiB または 8,192 フレームのうち先に達した方が上限です。クライアントのシーケンス番号が範囲外なら完全なスナップショットを送ります。プレビューと PTY 復元のバッファはそれぞれ最大 16 KiB、256 KiB まで必要に応じて拡張します。

次はリポジトリのルートで実行します。アイドル測定では一時ターミナル 5 個を準備し、予備実行後に 1 秒間隔で 10 回取得して Host と子プロセスの CPU 時間を個別に記録します。Go の B/op は 1 操作あたりの平均割り当てバイト数です。常駐メモリと消費電力は別途測定してください。

```sh
(cd Services/Host && TENTACLE_PROFILE=1 go test -run '^TestIdlePollProfile$' -count=1 -v)
(cd Services/Host && go test -run '^$' -bench 'BenchmarkStreamIngest/single-byte' -benchtime=50000x -benchmem)
(cd Services/Host && go test -run '^$' -bench 'BenchmarkStreamIngest/48KiB|BenchmarkResumeLatest' -benchtime=200x -benchmem)
(cd Services/PtyHost && go test -run '^$' -bench BenchmarkCrashRingPrompt -benchtime=3000x -benchmem)
swift test --package-path Packages/TentacleModules --filter ConnectionLifetimeTests --maximum-repetitions 100
```

### macOS ターミナルのメモリ回帰テスト

ルートで `python3 scripts/test-macos-memory.py` を実行します。専用識別子の最適化済み Debug アプリをビルドし、一時ディレクトリで Host と PtyHost を起動して 14 個のシェルを作成します。ウインドウを表示したままにしてください。各タブを順に開いた後、5 万行の出力がある先頭のタブに戻り、内容を比較してテスト用インスタンスを終了します。

macOS の `footprint` でアプリ、Host、PtyHost の物理メモリを合計し、シェルとその子プロセスは除外します。基準ウインドウは 1400 × 900 ポイントです。切り替え中は毎秒測定し最大値を報告します。戻って 2 秒後から 3 秒おきに 6 回測定し、各回 300 MB（十進）以下が目安です。表示倍率、分割数、継続的な出力、履歴の閲覧によって値は変動します。

macOS はタブ切り替え後もビュー、パーサー、接続を保持します。ビューがウインドウから外れ、描画が停止したときに Metal リソースを解放します。使用中なら後で再試行します。履歴の行をグループ化して共通セルを共有し、差分だけを個別に記録します。切り替え時に追加のスナップショットは不要です。テストは先頭のターミナルのインスタンスと全文が一致するか確認します。

Host は書式付きの履歴を直近 5 万行まで保持します。新しい行は ANSI テキストのまま、古い行はブロック単位で圧縮します。大きな差分フレームは効果が十分なら S2 で圧縮し、24 MiB の上限は元のサイズで計算します。送信前に元のデータとシーケンス番号を復元します。バックグラウンドを含め閲覧者がいれば休止しません。閲覧者がいない場合は実行中のセッションで 60 秒、終了済みで 5 秒のアイドル後に休止できます。メモリ内の休止では履歴とプレビューを保持します。クライアントの履歴上限は 8 MiB で、ディスクのチェックポイントには従来の形式と制限を使います。
