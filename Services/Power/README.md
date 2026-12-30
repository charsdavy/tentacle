# Tentacle closed-lid helper

**English** · [简体中文](README.zh-Hans.md) · [日本語](README.ja.md)  |  [Project home](../../README.md)

Closed-lid operation is **off by default** and requires no third-party app or server. Host uses the system `caffeinate` tool for ordinary idle sleep prevention.

## Requirements and behavior

1. Use a team-signed, notarized build containing `tentacle-power`, preferably installed in `/Applications`. Ad-hoc development builds do not register the helper.
2. Under **Share This Mac → Keep Mac Awake**, choose AC power only (default) or AC and battery. Ordinary idle sleep prevention has its own switch.
3. Enable **Keep Running with the Lid Closed**. The app registers a bundled LaunchDaemon with `SMAppService.daemon`. An administrator must approve it in System Settings. Until then the app shows approval pending.
4. Host requests a lease only while sharing is active and the power policy allows it. Quitting Tentacle completely, disabling the mode or stopping sharing releases that host’s lease. On battery, operation pauses at 15% or below.

Closed-lid mode temporarily applies the system-wide setting `pmset -a disablesleep 1`. This affects even manual sleep. Keep the Mac ventilated and out of a bag while running. Avoid other tools that change this setting concurrently. The system has no common ownership mechanism for competing tools.

The current `pmset` manual does not list this setting. Compatibility across releases is uncertain. The helper reads back `SleepDisabled` after each change. Verify actual lid closure and network continuity on the target Mac and OS version.

## Trust and lifecycle

- The `cn.charsdavy.tentacle.power` LaunchDaemon runs only with administrator approval. Building the app, opening settings and normal idle prevention do not register it.
- IPC uses only `/var/run/cn.charsdavy.tentacle.power/control.sock` in a root-owned directory. The helper obtains the peer PID from the kernel and verifies the running code’s Apple signing chain, matching Team ID and `cn.charsdavy.tentacle.host` identifier. It rejects ad-hoc signatures and unrelated processes.
- Requests accept only `off/ac/always`. Commands, paths, PIDs and environment variables are excluded. A lease belongs to the socket peer.
- Host renews every two seconds. A lease expires after ten seconds. Checking process start time prevents PID reuse from extending it. Each host and user has an independent lease. Restoration occurs after the last valid lease ends.
- Before a change, the helper saves the original value in the root-private file `/var/db/cn.charsdavy.tentacle.power/restore.json` and verifies the new value after writing. If sleep was already disabled, it leaves that setting in place on exit.
- Normal exit and SIGTERM restore the original value. When launchd KeepAlive restarts the helper after a crash, it restores the recorded setting before accepting leases. On failure it retains the record and reports the failure. Recovery depends on launchd still being able to start the helper.
- The helper reads process start time, power and `SleepDisabled` using `proc_pidinfo` and `IOKit`. It calls `pmset` by fixed absolute path only for changes or fallback. No IPC input reaches a shell.
- With no leases, `kqueue` waits without a timer. `EVFILT_VNODE` watches the binary and app directory so replacement or removal triggers restoration and launchd can start the new daemon. After a LaunchDaemon plist change, the app waits for background task management to settle before registering again. It also restores registration when `closedDisplay` is enabled and the service is `notRegistered`. The helper uses the app’s signing identity and installs no sudoers or password exemptions.

## Verification

```sh
# Policy and recovery simulations without root or system setting changes
.build/host/tentacle-power --self-test

# Real idle assertion, release and abnormal exit with an isolated host
python3 scripts/test-keep-awake.py
```

On 2026-11-30, checks covered the macOS build, Go race tests, the ordinary idle assertion lifecycle, simulated recovery, lease and power policies, and Chinese and English Mac UI. Automated tests used an isolated host with registration disabled. Administrator approval, real system setting changes and restoration, recovery after a real helper crash, and Tailscale continuity with the lid closed still need physical testing.

See `ServiceManagement/SMAppService.h` in the Apple SDK and the [IOKit header](https://github.com/apple-oss-distributions/IOKitUser/blob/main/pwr_mgt.subproj/IOPMLib.h). The `--self-test` mode uses in-memory substitutes and executes no system commands.
