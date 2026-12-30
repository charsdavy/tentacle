# 终端工作台

**English** · [简体中文](terminal-workbench.zh-Hans.md) · [日本語](terminal-workbench.ja.md)  |  [Project home](../README.md)

## Attachments and input

On Mac, drag files to a pane or paste an image with ⌘V. On iPhone or iPad, tap + above the keyboard to pick photos, the camera when available, or files. Local Mac files use their original paths. Remote paths belong to the host and may be inaccessible inside nested SSH sessions, containers or sandboxes. Inserting a path does not press Return. Send files only to trusted hosts.

Host advertises `fileUpload` in its info response. POST the name, size and requestId to `/v1/sessions/{session}/attachments`, then PUT the bytes to its `/{uploadID}` child. GET returns status, PATCH extends the lifetime of a completed file, and DELETE removes it. Authorization, session and PTY must match. Retrying a request ID reuses the reservation.

- A batch accepts up to 10 regular files of 100 MiB each. Each host allows two concurrent writes, 1 GiB across reservations and completed files, and 1,024 entries.
- Reservations expire in one hour. Completed files last 24 hours after completion or renewal. Host cleans up periodically while running.
- A short path is a hard link in a private temporary directory. The original private path is used if linking fails.

Open the multiline editor with ⌘⇧E or the mobile + menu. Return inserts a newline and ⌘Return sends. Closing the editor keeps an in-memory draft for the current session. Ending the session, destroying the terminal or quitting the app can discard it. Text over 900,000 bytes can become an attachment.

Long pastes, control characters or line breaks open the editor. Paste previews are configurable per host. Without bracketed paste, insertion replaces newlines with spaces. Explicit sending executes line by line. Check the original terminal after queue errors before retrying to avoid duplicate commands. Clipboards do not sync automatically.

## Commands

Use ⌘⇧P or the mobile terminal menu to open the command palette. Filter by command (`>` or `》`), host (`@`), workspace (`#`) or pending session (`!`). The keyboard button lets you record shortcuts, clear bindings or restore defaults for the platform. Shortcuts must include ⌘ to preserve ordinary terminal input and Ctrl and Option combinations.

## Standalone CLI

The default Host provides `tentacle` and the existing `tt` in its bin directory. You can also run `tentacle-host workbench`. The CLI does not read the app’s Keychain. From a Mac shell outside Tentacle, use `tentacle connect` to create a separate local grant and private user configuration. Keep credentials out of Git. Set `ID` to a session ID from the list before running targeted commands.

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

Use `--connection` with an existing private JSON file or `--host NAME` to select `~/.config/tentacle/hosts/NAME.json`. The regular file must be private to the current user and contain `hostId`, `baseURL`, `certificateSHA256` and `token`. Direct HTTPS checks the certificate and host identity. Existing Relay settings can stay unchanged. Revoke access from the host.

- `run` passes argv directly. Use `--wait` or `wait` for the process exit code, independent of agent completion. If the split layout conflicts after creation, the new session survives and its ID is returned.
- `send --target ID --text TEXT` inserts text. Add `--enter` to submit. `resume` uses options supplied by the host. Both stop if another writer holds input. `upload --target ID FILE` prints only the path.
- `focus --target ID` asks the connected local Mac window to focus a session. HTTP 202 means the request was posted. It will not launch the app. If `events --after SEQ` exits on a gap, refresh the snapshot and subscribe again.
- `skill install`, `update`, `status` and `uninstall` support `--agent codex` and `--agent claude`. They manage only the user’s dedicated tentacle skill and preserve manual edits. In-session tt and MCP continue using Relay grants.

## Terminal colors

Choose light and dark themes in Terminal settings on Mac or terminal options on mobile. There are 25 presets including OLED black and high contrast, plus one custom slot per appearance. Saving replaces that slot. The editor previews the 16 ANSI colors and contrast. Reset restores the theme from when the editor opened.

Import up to 64 KiB of UTF-8 Ghostty color text. Supported keys are `background`, `foreground`, `cursor-color` and `palette` entries 0–15. Use six-digit hexadecimal RGB with an optional # prefix. Missing values retain current colors. Other settings are ignored. The importer executes no commands and reads no referenced files. Light or dark appearance must match, and foreground contrast must be at least 4.5 to 1. Export includes normalized colors only.

## Performance and tests

Session lists reuse background process, directory and usage samples. Previews read current output. Host checks terminal liveness and Git branches every second. When all terminals are idle, process and working directory sampling slows to about five seconds. New terminals, output or foreground process group changes trigger sampling on the next poll. Metadata notifications have a separate 200 ms debounce. System load can affect timing. Request `GET /v1/sessions?refresh=1` for synchronous sampling. Notification routing uses the directory snapshot at `GET /v1/sessions?view=snapshot`.

Run these in `Services/Host`. The first test creates 20 temporary PTYs and measures tail reads on 50,000 lines, process sampling, usage and summaries. The second measures local TLS WebSocket to PTY round trips. Device names are protocol parameters. Measure drawing, LAN latency and notification interactions separately. The third checks concurrent access to writer leases, skill updates, attachments, history truncation and active directories.

```sh
TENTACLE_PROFILE=1 go test -run '^TestWorkbenchProfile$' -count=1 -v
go test -run '^TestTerminalEchoBaseline$' -count=5 -v
go test -race -count=1 -run 'Test(Workbench|Attachment|SessionMetadataLive|SessionPreview|TerminalEchoBaseline)'
```

The per-terminal replay journal holds at most 24 MiB or 8,192 frames, whichever comes first. Host sends a full snapshot if the client sequence predates the available range. Preview and PTY recovery buffers grow on demand up to 16 KiB and 256 KiB respectively.

Run these from the repository root. The idle test warms up five temporary terminals, then polls ten times at one-second intervals, recording Host and child CPU time separately. Go’s B/op measures average bytes allocated per operation. Measure resident memory and energy separately.

```sh
(cd Services/Host && TENTACLE_PROFILE=1 go test -run '^TestIdlePollProfile$' -count=1 -v)
(cd Services/Host && go test -run '^$' -bench 'BenchmarkStreamIngest/single-byte' -benchtime=50000x -benchmem)
(cd Services/Host && go test -run '^$' -bench 'BenchmarkStreamIngest/48KiB|BenchmarkResumeLatest' -benchtime=200x -benchmem)
(cd Services/PtyHost && go test -run '^$' -bench BenchmarkCrashRingPrompt -benchtime=3000x -benchmem)
swift test --package-path Packages/TentacleModules --filter ConnectionLifetimeTests --maximum-repetitions 100
```

### macOS terminal memory regression

Run `python3 scripts/test-macos-memory.py` from the repository root. It builds an optimized Debug app with a separate identifier, starts temporary Host and PtyHost processes and creates 14 shells. Keep the window visible. The script visits each tab, returns to the first tab with 50,000 lines, compares terminal contents and closes the test instances.

The test sums physical footprint for the app, Host and PtyHost using macOS `footprint`. Shells and their children are excluded. The reference window is 1400 × 900 points. During switching it samples once per second and reports the maximum. After returning, it waits two seconds and takes six readings three seconds apart. Each should be at most 300 decimal MB. Display scaling, splits, continuous output and history browsing can affect results.

macOS retains each tab’s terminal view, parser and connection. Detached views release Metal resources only when the renderer is idle, retrying later if busy. Groups of history rows share identical cells and keep individual differences. Switching back requires no extra snapshot. The test checks the identity and complete text of the first terminal.

Host keeps 50,000 styled lines. Recent lines are directly readable ANSI, older lines are compressed in blocks. Large replay frames use S2 when worthwhile. The 24 MiB limit counts original bytes. Sending restores original data and sequence numbers. Any attached viewer, including background viewers, prevents suspension. With no viewers, running sessions can suspend after 60 idle seconds and exited sessions after 5 seconds. In-memory suspension retains history blocks and previews. Client snapshots retain the 8 MiB history budget. Disk checkpoints keep the previous format and limits.
