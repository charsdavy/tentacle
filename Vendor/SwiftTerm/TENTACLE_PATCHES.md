# Tentacle local SwiftTerm patch

**English** · [简体中文](TENTACLE_PATCHES.zh-Hans.md) · [日本語](TENTACLE_PATCHES.ja.md)  |  [Project home](../../README.md)

Base: SwiftTerm 1.99.4 (source archive identity is recorded in the [third-party notices](../../THIRD_PARTY.md)).

## Preserve terminal response provenance

Tentacle routes terminal protocol replies separately from user input, including for read-only viewers. SwiftTerm previously delivered both parser-generated terminal responses and keyboard/paste bytes through the same delegate callback. Forwarding an OSC color response as ordinary input caused `rgb:` fragments to appear in the user's shell.

Changes:

- `Sources/SwiftTerm/Terminal.swift`: add `TerminalDelegate.sendResponse(source:data:)` with a backwards-compatible default that calls `send`. All `Terminal.sendResponse` overloads use it. Mouse packet and semantic mouse-click paths continue using ordinary `send`; `sendUserInput` is unchanged.
- `Sources/SwiftTerm/Apple/TerminalViewDelegate.swift`: add an analogous optional-by-default response callback.
- `Sources/SwiftTerm/Mac/MacTerminalView.swift` and `iOS/iOSTerminalView.swift`: forward generated responses through the distinct view delegate callback on the main actor, including asynchronous clipboard-read replies.

Tentacle accepts only bounded supported CSI and OSC color responses from the new callback, and sends them as `terminal.reply` to the attachment's own PTY. Keyboard, paste, mouse and focus input remain on the writer-lease-protected ordinary input path. The callback's provenance, rather than inspection of user text, selects the path. Unsupported protocol responses are not injected into the shell. Other SwiftTerm hosts retain their previous behavior through default implementations.

Regression: `Packages/TentacleModules/Tests/MultiPlatformKitTests/TerminalReplyRoutingTests.swift` feeds an actual OSC 11 query, then submits the identical reply bytes as user input, and verifies distinct callbacks. It also verifies a mouse event remains ordinary input. Host tests verify allowed readonly replies and reject arbitrary reply payloads without bypassing writer ownership.

Remove this patch only when the vendored upstream provides an equivalent explicit response channel and the provenance regression passes after migration. No upstream PR has been submitted.

## Expose exact `linesFromBottom` scroll distance

Tentacle shows a contextual "scroll to bottom" control on both macOS and iOS using line-based hysteresis rather than pixel or percentage thresholds.

Changes:

- `Sources/SwiftTerm/Apple/AppleTerminalView.swift`: add read-only `public var linesFromBottom: Int` (backed by `linesFromBottomLocked()`), returning `0` when `!canScroll` (including alternate-screen apps) and `max(0, maxScrollback - displayBuffer.yDisp)` otherwise.
- `Sources/SwiftTerm/iOS/iOSTerminalView.swift`: snapshot `displayBuffer` scroll metrics inside `withTerminal` and release `TerminalLock` before mutating `contentSize` and `contentOffset` in `updateScroller()`, preventing non-recursive lock re-entry when subclasses observe `contentOffset` changes.

Regression: `Packages/TentacleModules/Tests/MultiPlatformKitTests/TerminalScrollToBottomTests.swift` exercises `TerminalScrollToBottomState` and `TerminalView.linesFromBottom` across normal scrollback, scrolling up/down, iOS `updateScroller()`/`contentOffset` observation without lock re-entry, and alternate-buffer switches.

## Line-based wheel and swipe scrolling

Normal-buffer wheel, trackpad, and one-finger travel scrolls local scrollback by rows, matching
Orca/xterm. Precise deltas are points. The first row of a gesture leads at half a cell, and each
row subtracts a full cell so sustained travel stays one row per cell. A gesture that ends with
at least 35% of a cell still commits that row; the early-row debt is not reversed. Classic
notches are already in lines. `scrollSensitivity` (Orca's 1.15) multiplies that travel, and
Option uses `fastScrollSensitivity` (Orca's 5). Trackpad momentum is part of the same gesture,
so inertia moves the buffer after the fingers lift. Travel shorter than a quarter viewport must
still move when it covers a row — that is what makes `ls` output readable.

The alternate screen has no local scrollback. When a full-screen program enables mouse
tracking and the view permits it, a wheel notch sends a wheel press at the pointer.
Trackpad and finger travel accumulate one press per cell height, including trackpad
momentum. The application controls the number of rows it scrolls per press. Accelerated
classic wheel events send up to six presses. Each event uses one input write, encoded
with the active mouse protocol. Reversing direction or switching between mouse reports,
page keys and local scrollback discards the previous fractional travel.

Full-screen programs without mouse reporting keep Page Up/Page Down. Scrolling never
generates cursor keys that might recall prompt history.

Changes:

- `Sources/SwiftTerm/Apple/AppleTerminalView.swift` shares alternate-screen scroll routing
  and mouse encoding across both platforms.
- `Sources/SwiftTerm/Mac/MacTerminalView.swift`: map normal-buffer wheel events, including momentum,
  to `scrollUp`/`scrollDown` by rows.
- `Sources/SwiftTerm/iOS/iOSTerminalView.swift`: one-finger drags and continuous pointer scrolls
  move the normal buffer by rows. Two-finger native scrolling remains available.
- `Packages/TentacleModules/Sources/TerminalUI/TerminalSurface.swift`: macOS uses Orca's 1.15
  scroll sensitivity and Option multiplier of 5.

The `SwiftTermScrollTests` target covers row scrolling, fractional travel, momentum,
Option fast scroll, mouse reports, page-key fallback and iOS one-finger and pointer scrolling.

## Reuse snapshot rows while scrolling

The render snapshot stores rows by screen position. When the viewport moved by whole rows, every
visible row compared against a different buffer line and was copied again, rebuilding its text
and discarding the Metal renderer's per-line prepared-row cache. Scrolling a long history
therefore did work proportional to the visible rows on every frame, which showed up most on
phones.

Changes:

- `Sources/SwiftTerm/Apple/TerminalSnapshot.swift`: when `firstRow` moves and the buffer shape is
  unchanged, rotate the cached rows with the viewport. Only rows exposed at the edge are copied;
  the refresh loop still validates every row's identity and generation before drawing.
- `Sources/SwiftTerm/Apple/FrameDriver.swift` and `Apps/Tentacle.iOS/Info.plist`: request the
  display's maximum refresh rate and opt into ProMotion on iPhone.
- `Packages/TentacleModules/Sources/TerminalUI/TerminalSurface.swift`: read `canScroll` and
  `linesFromBottom` under one lock and extend the idle-dim timer instead of recreating a Task on
  every scroll frame.

Regression: `TerminalSnapshotTests.scrollingReusesRowsInsteadOfCopyingTheViewport` asserts a
one-row scroll copies at most the newly exposed row and still matches the buffer, and
`largeViewportJumpRefreshesCorrectly` covers jumps beyond the screen.

## Keep the iOS Metal surface glued to the visible rect

iOS `TerminalView` is a `UIScrollView`, and the Metal grid is a subview whose frame is
set to `bounds` on every content offset so it stays on screen. That assignment runs
inside the scroll view's animation transaction, so the layer position animates for
about a quarter second after each row. Repeated drags restart the animation. The
sliding grid overlaps the scroll view's blit of this view's backing store. With Metal
enabled, `draw(_:)` previously returned without painting that store, so the blit was
uninitialized black or a stale Core Graphics frame.

That combination is the duplicated lines, characters missing where a row is clipped,
dark horizontal and vertical strips, and blank rows.

Changes:

- `Sources/SwiftTerm/iOS/iOSTerminalView.swift`: the Metal view refuses implicit
  position and bounds animations, and its frame is pinned with actions disabled.
  While Metal is active, `draw(_:)` fills the whole backing store with an opaque
  layer background so a scroll blit cannot show glyphs or uninitialized black.
  A translucent background is left cleared, so it is not composited on top of
  `layer.backgroundColor`. Writing that layer color invalidates the store.
  A partial display is expanded to the full bounds. A horizontal content offset
  is cleared when the grid is no wider than the view.

Regression: `SwiftTermIOSScrollTests.repeatedScrollKeepsTheMetalSurfaceAndBackingStoreIntact`
calls `scrollTo(row:)` inside an animation transaction and checks that the Metal view
stays on the visible rect, that no position animation is left behind, that `yDisp`
follows the requested row, and that the backing store is repainted for a background
change, a partial invalidation, reverse video, and a translucent opacity.

## Compact macOS history while retaining the live terminal

On macOS, `TerminalView.compactScrollback()` groups primary history rows under the terminal lock. It yields after each batch. The editable grid and alternate screen stay resident. Each group stores a common row and the range of packed cells that differs on each line. Groups that would grow are left alone. The contents are typed `PackedCell` values in the original arena. The terminal keeps each line object, generation, semantic mark and image. Mutating a compacted line restores its own page. Plain text export can read a temporary copy.

`TerminalView.releaseDetachedRendererIfIdle()` only acts after the view has left its window and the render loop has stopped. It tries the render lock and checks the GPU semaphore with a zero timeout. Contention leaves the existing surface intact. Normal shutdown still uses the original synchronization path.

`TerminalScrollToBottomTests.swift` covers packed cell equality, reflow against an uncompacted terminal, search, selection, scroll position, a split OSC received across detachment, and skipping renderer eviction while busy or attached.
