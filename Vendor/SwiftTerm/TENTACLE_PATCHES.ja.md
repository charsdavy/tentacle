# Tentacle の SwiftTerm 向けローカルパッチ

[English](TENTACLE_PATCHES.md) · [简体中文](TENTACLE_PATCHES.zh-Hans.md) · **日本語**  |  [プロジェクトのトップ](../../README.ja.md)

ベースは SwiftTerm 1.99.4 です。ソースの入手先とチェックサムは[サードパーティの情報](../../THIRD_PARTY.ja.md)を参照してください。

## プロトコル応答とユーザ入力の区別

従来の SwiftTerm はパーサーの応答、キー入力、貼り付けデータを同じデリゲートに渡していました。OSC の色応答を通常の入力として転送すると、シェルに `rgb:` の断片が現れます。Tentacle は読み取り専用の端末でも応答できるよう、プロトコル応答を別の経路で扱います。

- `Sources/SwiftTerm/Terminal.swift` に `TerminalDelegate.sendResponse(source:data:)` を追加しました。既定の実装は互換性のため `send` を呼びます。すべての `Terminal.sendResponse` オーバーロードが新しい経路を使います。マウスのパケットとクリックは従来どおり `send` を使い、`sendUserInput` は変更しません。
- `Sources/SwiftTerm/Apple/TerminalViewDelegate.swift` にも既定の実装を持つ応答用コールバックを追加しました。
- `Sources/SwiftTerm/Mac/MacTerminalView.swift` と `iOS/iOSTerminalView.swift` が、非同期のクリップボード読み取りを含む応答をメインアクター上で専用のコールバックに転送します。

入力の経路はコールバックの発生元で決まります。対応する長さ制限内の CSI と OSC 色応答だけを `terminal.reply` として接続先の PTY に送ります。キー、貼り付け、マウス、フォーカスの入力には書き込みリースが必要です。未対応の応答はシェルに渡しません。ほかの SwiftTerm 利用側は既定の実装で従来の動作を維持できます。

`Packages/TentacleModules/Tests/MultiPlatformKitTests/TerminalReplyRoutingTests.swift` は実際の OSC 11 問い合わせと同じ応答バイト列をユーザ入力としても送り、別のコールバックが使われることとマウスが通常入力になることを確認します。Host 側では読み取り専用の応答と入力権の制限を検証します。上流に同等の応答経路が用意され、移行後に回帰テストを通過した段階でパッチを外せます。

## 最下行までの正確な距離

macOS と iOS の「一番下にスクロール」ボタンは、表示と非表示に異なる行数のしきい値を使い、ちらつきを防ぎます。

- `Sources/SwiftTerm/Apple/AppleTerminalView.swift` に読み取り専用の `public var linesFromBottom: Int` を追加しました。`linesFromBottomLocked()` は代替画面を含む `!canScroll` の場合に 0、それ以外は `max(0, maxScrollback - displayBuffer.yDisp)` を返します。
- `Sources/SwiftTerm/iOS/iOSTerminalView.swift` の `updateScroller()` は `withTerminal` 内でスクロール情報を取得し、`TerminalLock` を解放してから `contentSize` と `contentOffset` を変更します。サブクラスが位置の変更を監視しても非再帰ロックに再入しません。

`TerminalScrollToBottomTests.swift` は通常の履歴、上下移動、iOS のオフセット監視、代替バッファへの切り替えで `TerminalScrollToBottomState` と `TerminalView.linesFromBottom` を検証します。

## 行単位のスクロール

通常のバッファではホイール、トラックパッド、1 本指の操作で履歴を行単位に移動します。高精度入力はポイントで計測します。最初の 1 行は半セルで反応し、以降は 1 行につき 1 セル分を差し引きます。終了時に 35% 以上の移動が残っていれば 1 行進み、先に反応した分を巻き戻しません。従来のホイールは行単位です。`scrollSensitivity` は 1.15、Option 併用時の `fastScrollSensitivity` は 5 です。慣性は同じジェスチャーに含めます。移動が画面の 4 分の 1 未満でも 1 行に達すれば反映します。

代替画面にはローカルの履歴がありません。アプリがマウス追跡を有効にしてビューが許可している場合は、ポインタ位置でホイールの押下を送ります。トラックパッドと指の移動は慣性を含め 1 セルごとに 1 回です。押下ごとの行数はアプリが決めます。加速した従来のホイールは 1 イベントにつき最大 6 回の押下を送り、使用中のマウスプロトコルで一度に書き込みます。方向の反転やマウス報告、ページキー、ローカル履歴間の切り替え時は端数を破棄します。マウス報告のない全画面アプリには Page Up と Page Down を使い、履歴を呼び出しかねない矢印キーは送りません。

`AppleTerminalView.swift` は代替画面の処理とマウスの符号化を共有します。`MacTerminalView.swift` は `scrollUp` と `scrollDown` を行単位で呼びます。`iOSTerminalView.swift` は 1 本指のドラッグと連続ポインタ入力に対応し、2 本指の標準操作も維持します。`TerminalSurface.swift` は Mac の感度を設定します。`SwiftTermScrollTests` は各操作、端数、慣性、Option による加速、マウス報告、ページキーへの切り替えを検証します。

## スクロール中のスナップショット行の再利用

描画スナップショットは画面上の位置で行を保持します。従来は 1 行移動するだけで全表示行の文字列を作り直し、Metal の行キャッシュが無効になっていました。特にスマートフォンでは大きな負荷でした。

- `Sources/SwiftTerm/Apple/TerminalSnapshot.swift` はバッファ形状が同じまま `firstRow` が変わると表示範囲に合わせてキャッシュ行を回転し、端に現れた行だけをコピーします。描画前には全行の識別子と世代を検証します。
- `Sources/SwiftTerm/Apple/FrameDriver.swift` と `Apps/Tentacle.iOS/Info.plist` は最大リフレッシュレートを要求し、iPhone で ProMotion を有効にします。
- `Packages/TentacleModules/Sources/TerminalUI/TerminalSurface.swift` は一度のロックで `canScroll` と `linesFromBottom` を読み、フレームごとに Task を作る代わりに減光タイマーを延長します。

`TerminalSnapshotTests.scrollingReusesRowsInsteadOfCopyingTheViewport` は 1 行移動したときのコピーが最大 1 行で、内容がバッファと一致することを確認します。`largeViewportJumpRefreshesCorrectly` は 1 画面を超える移動を検証します。

## iOS の Metal ビューを表示領域に固定

iOS の `TerminalView` は `UIScrollView` で、スクロールのたびに Metal のサブビューを `bounds` に合わせます。従来は位置の変更に約 0.25 秒のアニメーションが付き、ドラッグで繰り返し再開していました。移動中のグリッドとバッキングストアのコピーが重なると、古い描画や未初期化の黒い領域が現れ、重複行、文字の欠け、黒い帯、空行が発生しました。

`Sources/SwiftTerm/iOS/iOSTerminalView.swift` では位置と境界の暗黙のアニメーションを禁止し、アクションを無効にしてフレームを固定します。Metal が有効で背景が不透明なら `draw(_:)` がバッキングストア全体を背景色で塗ります。半透明の場合は `layer.backgroundColor` との二重合成を防ぐため透明のままにします。背景色の変更でストアを無効化し、部分更新は表示領域全体に広げます。グリッドがビュー幅以内なら水平オフセットを解除します。

`SwiftTermIOSScrollTests.repeatedScrollKeepsTheMetalSurfaceAndBackingStoreIntact` はアニメーション中に `scrollTo(row:)` を呼び、表示位置、アニメーションの残存、`yDisp`、背景色の変更、部分更新、反転表示、半透明時の再描画を検証します。

## macOS で動作中の端末を維持しながら履歴を圧縮

`TerminalView.compactScrollback()` はターミナルのロック内で通常画面の履歴をグループ化し、バッチごとに処理を譲ります。編集可能なグリッドと代替画面は常駐します。各グループは共通行と各行の差分セルの範囲を保持し、圧縮で大きくなる場合は変更しません。`PackedCell` は元の領域に残します。行オブジェクト、世代、意味情報、画像を維持し、変更時は該当ページだけを復元します。テキストの書き出しには一時コピーを使用できます。

`TerminalView.releaseDetachedRendererIfIdle()` はビューがウインドウから外れ、描画ループが停止してから描画ロックを試し、待ち時間ゼロで GPU セマフォを確認します。使用中は現在の描画面を維持します。通常終了は従来の同期手順を使います。

`TerminalScrollToBottomTests.swift` はセルの一致、非圧縮時と同じ再レイアウト、検索、選択、スクロール位置、ビューの切り離しをまたいで分割受信した OSC、使用中または接続中のレンダラーが解放されないことを検証します。
