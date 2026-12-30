// Privileged, optional closed-display service. No arbitrary command or path IPC.
import Foundation
import Security
import Darwin
import IOKit
import IOKit.ps
import MachO

struct PowerFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Journal-before-change. On restart, undo any interrupted session before serving
// new leases. A setting already owned by another application is left untouched.
final class SleepOverride {
    let read: () throws -> Bool
    let write: (Bool) throws -> Void
    let save: (Bool) throws -> Void
    let clear: () throws -> Void
    var original: Bool?

    init(read: @escaping () throws -> Bool, write: @escaping (Bool) throws -> Void,
         save: @escaping (Bool) throws -> Void, clear: @escaping () throws -> Void) {
        self.read = read; self.write = write; self.save = save; self.clear = clear
    }

    func apply(_ enabled: Bool) throws {
        if enabled {
            if original == nil {
                let before = try read()
                if before { return }
                try save(before)
                original = before
            }
            if try !read() { try write(true) }
        } else if let before = original {
            try write(before)
            try clear()
            original = nil
        }
    }
}

func command(_ path: String, _ arguments: [String]) throws -> String {
    try autoreleasepool {
        let p = Process(), output = Pipe()
        defer {
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
        }
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        try p.run()
        try? output.fileHandleForWriting.close()
        let lock = NSLock()
        var finished = false
        let timeout = DispatchWorkItem {
            lock.lock()
            let shouldTerminate = !finished && p.isRunning
            lock.unlock()
            if shouldTerminate { p.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        lock.lock()
        finished = true
        lock.unlock()
        timeout.cancel()
        guard p.terminationStatus == 0 else { throw PowerFailure(message: "Power management command failed") }
        return String(decoding: data, as: UTF8.self)
    }
}

func sleepDisabledIOKit() -> Bool? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }
    guard let property = IORegistryEntryCreateCFProperty(
        service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0
    )?.takeRetainedValue() else {
        return nil
    }
    return property as? Bool
}

func sleepDisabledPmset() throws -> Bool {
    let text = try command("/usr/bin/pmset", ["-g"])
    for line in text.split(separator: "\n") {
        let fields = line.split(whereSeparator: \.isWhitespace)
        if fields.first == "SleepDisabled", fields.count == 2 {
            if fields[1] == "0" { return false }
            if fields[1] == "1" { return true }
        }
    }
    throw PowerFailure(message: "Cannot read original system sleep setting")
}

func sleepDisabled() throws -> Bool {
    if let value = sleepDisabledIOKit() { return value }
    return try sleepDisabledPmset()
}

struct PowerSource {
    let ac: Bool
    let lowBattery: Bool
}

func powerSourceIOKit() -> PowerSource? {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let providing = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() as String? else {
        return nil
    }
    if providing == kIOPSACPowerValue {
        return PowerSource(ac: true, lowBattery: false)
    }
    guard providing == kIOPSBatteryPowerValue || providing == "UPS Power" || providing == kIOPSOffLineValue,
          let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
        return nil
    }
    for item in list {
        guard let desc = IOPSGetPowerSourceDescription(blob, item)?.takeUnretainedValue() as? [String: Any],
              let current = desc[kIOPSCurrentCapacityKey] as? Int,
              let maxCapacity = desc[kIOPSMaxCapacityKey] as? Int,
              maxCapacity > 0 else { continue }
        let percent = (current * 100) / maxCapacity
        return PowerSource(ac: false, lowBattery: percent <= 15)
    }
    return nil
}

func powerSourcePmset() throws -> PowerSource {
    let text = try command("/usr/bin/pmset", ["-g", "batt"])
    let first = text.split(separator: "\n").first ?? ""
    if first.contains("'AC Power'") { return PowerSource(ac: true, lowBattery: false) }
    guard first.contains("'Battery Power'") || first.contains("'UPS Power'") else {
        throw PowerFailure(message: "Cannot determine power source")
    }
    let expression = try NSRegularExpression(pattern: "([0-9]+)%")
    let range = NSRange(text.startIndex..., in: text)
    guard let match = expression.firstMatch(in: text, range: range),
          let digits = Range(match.range(at: 1), in: text), let percent = Int(text[digits]) else {
        throw PowerFailure(message: "Cannot determine remaining battery")
    }
    return PowerSource(ac: false, lowBattery: percent <= 15)
}

func powerSource() throws -> PowerSource {
    if let source = powerSourceIOKit() { return source }
    return try powerSourcePmset()
}

struct Lease {
    let pid: pid_t
    let start: String
    let mode: String
    let expires: TimeInterval
}
func eligible(_ lease: Lease, now: TimeInterval, start: String, source: PowerSource) -> Bool {
    lease.expires > now && !lease.start.isEmpty && lease.start == start
        && !source.lowBattery && (lease.mode == "always" || source.ac)
}
func processStart(_ pid: pid_t) -> String {
    guard pid > 0 else { return "" }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return "" }
    return "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
}

struct FileIdentity: Equatable {
    let dev: dev_t
    let ino: ino_t
    let mtimeSec: Int
    let mtimeNsec: Int
}

func ownExecutablePath() -> String? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    guard size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
    let raw = String(cString: buffer)
    var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
    if realpath(raw, &resolved) != nil {
        return String(cString: resolved)
    }
    return raw
}

func fileIdentity(_ path: String) -> FileIdentity? {
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    return FileIdentity(dev: st.st_dev, ino: st.st_ino, mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec)
}

func watchedPaths(for executablePath: String) -> [String] {
    var paths: [String] = []
    func appendUnique(_ path: String) {
        if !path.isEmpty && !paths.contains(path) { paths.append(path) }
    }
    let url = URL(fileURLWithPath: executablePath)
    appendUnique(url.path)
    let helpersDir = url.deletingLastPathComponent()
    appendUnique(helpersDir.path)
    // Watch the .app bundle root as well so Finder drag-and-drop replacement or
    // moving Tentacle.app to Trash immediately wakes an idle daemon.
    if helpersDir.lastPathComponent == "Helpers" {
        let contentsDir = helpersDir.deletingLastPathComponent()
        if contentsDir.lastPathComponent == "Contents" {
            appendUnique(contentsDir.deletingLastPathComponent().path)
        }
    }
    return paths
}

typealias KEvent = Darwin.kevent

func registerKqueueEvent(_ kq: Int32, ident: UInt, filter: Int16, flags: UInt16, fflags: UInt32 = 0) -> Bool {
    var change = KEvent(ident: ident, filter: filter, flags: flags, fflags: fflags, data: 0, udata: nil)
    return kevent(kq, &change, 1, nil, 0, nil) == 0
}

func ownTeam() throws -> String {
    var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
          team.range(of: "^[A-Z0-9]+$", options: .regularExpression) != nil else {
        throw PowerFailure(message: "Closed-display mode requires a Team-signed, notarized Tentacle build")
    }
    return team
}

func peerRequirement(team: String) throws -> SecRequirement {
    var requirement: SecRequirement?
    let rule = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"cn.charsdavy.tentacle.host\""
    guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement else {
        throw PowerFailure(message: "Cannot compile peer code-signing requirement")
    }
    return requirement
}

func trustedPeer(_ fd: Int32, requirement: SecRequirement) -> Result<pid_t, PowerFailure> {
    var pid: pid_t = 0
    var length = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else {
        return .failure(PowerFailure(message: "Cannot identify local power request peer (errno \(errno))"))
    }
    var code: SecCode?
    let attrs = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
    let copyStatus = SecCodeCopyGuestWithAttributes(nil, attrs, [], &code)
    guard copyStatus == errSecSuccess, let code else {
        return .failure(PowerFailure(message: "Unauthorized power peer (code lookup \(copyStatus))"))
    }
    let validStatus = SecCodeCheckValidity(code, [], requirement)
    guard validStatus == errSecSuccess else {
        return .failure(PowerFailure(message: "Unauthorized power peer (signature status \(validStatus))"))
    }
    return .success(pid)
}

func privateDirectory(_ path: String, mode: mode_t) throws {
    if mkdir(path, mode) != 0 && errno != EEXIST { throw PowerFailure(message: "Cannot create power service directory") }
    var st = stat()
    guard lstat(path, &st) == 0, st.st_uid == 0, (st.st_mode & S_IFMT) == S_IFDIR,
          (st.st_mode & 0o022) == 0 else { throw PowerFailure(message: "Unsafe power service directory") }
}
func listener() throws -> Int32 {
    let directory = "/var/run/cn.charsdavy.tentacle.power"
    try privateDirectory(directory, mode: 0o755)
    let path = directory + "/control.sock"
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw PowerFailure(message: "Cannot create power service socket") }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.copyBytes(from: path.utf8CString.map { UInt8(bitPattern: $0) })
    }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard result == 0, chmod(path, 0o666) == 0, listen(fd, 8) == 0 else {
        close(fd); throw PowerFailure(message: "Cannot bind power service socket")
    }
    return fd
}

struct Request: Decodable { let mode: String }
struct Reply: Encodable { let state: String; var error: String? }
func readRequest(_ fd: Int32) -> Request? {
    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var data = Data(), bytes = [UInt8](repeating: 0, count: 256)
    while data.count < 1024 {
        let count = recv(fd, &bytes, min(bytes.count, 1024 - data.count), 0)
        if count < 0 && errno == EINTR && !stopping { continue }
        if count <= 0 { return nil }
        data.append(contentsOf: bytes.prefix(count))
        if let newline = data.firstIndex(of: 10) {
            return try? JSONDecoder().decode(Request.self, from: data[..<newline])
        }
    }
    return nil
}
func respond(_ fd: Int32, _ reply: Reply) {
    guard var data = try? JSONEncoder().encode(reply) else { return }
    data.append(10)
    data.withUnsafeBytes { bytes in _ = send(fd, bytes.baseAddress, bytes.count, 0) }
}
var stopping = false

func serve() throws {
    guard geteuid() == 0 else { throw PowerFailure(message: "Install this optional helper through Tentacle") }
    let executablePath = ownExecutablePath()
    let initialExecutable = executablePath.flatMap(fileIdentity)
    let stateDirectory = "/var/db/cn.charsdavy.tentacle.power"
    try privateDirectory(stateDirectory, mode: 0o700)
    let lock = open(stateDirectory + "/service.lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw PowerFailure(message: "Power service already running") }
    defer { close(lock) }
    let journal = URL(fileURLWithPath: stateDirectory + "/restore.json")
    let override = SleepOverride(read: sleepDisabled, write: { disabled in
        _ = try command("/usr/bin/pmset", ["-a", "disablesleep", disabled ? "1" : "0"])
        guard try sleepDisabledPmset() == disabled else { throw PowerFailure(message: "System sleep setting did not change") }
    }, save: { original in
        let data = try JSONEncoder().encode(original)
        try data.write(to: journal, options: .atomic)
        chmod(journal.path, 0o600)
        // Persist the rollback record before touching the global setting.
        let fd = open(journal.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw PowerFailure(message: "Cannot open sleep recovery journal") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw PowerFailure(message: "Cannot persist sleep recovery journal") }
    }, clear: { try FileManager.default.removeItem(at: journal) })
    if FileManager.default.fileExists(atPath: journal.path) {
        override.original = try JSONDecoder().decode(Bool.self, from: Data(contentsOf: journal))
        try override.apply(false)
    }
    // Recovery precedes signing checks, so an update/signing issue cannot strand
    // an override from an earlier helper instance.
    let team = try ownTeam()
    let requirement = try peerRequirement(team: team)
    let fd = try listener()
    defer { close(fd); unlink("/var/run/cn.charsdavy.tentacle.power/control.sock") }
    let kq = kqueue()
    guard kq >= 0 else { throw PowerFailure(message: "Cannot create power service event queue") }
    defer { close(kq) }
    signal(SIGPIPE, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    guard registerKqueueEvent(kq, ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_ENABLE)),
          registerKqueueEvent(kq, ident: UInt(SIGTERM), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD | EV_ENABLE)),
          registerKqueueEvent(kq, ident: UInt(SIGINT), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD | EV_ENABLE)) else {
        throw PowerFailure(message: "Cannot register power service events")
    }
    var watchedFDs: [Int32] = []
    if let executablePath {
        let vnodeFlags = UInt32(NOTE_DELETE | NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB | NOTE_LINK | NOTE_RENAME | NOTE_REVOKE)
        for path in watchedPaths(for: executablePath) {
            let vfd = open(path, O_EVTONLY)
            if vfd >= 0 {
                if registerKqueueEvent(kq, ident: UInt(vfd), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR), fflags: vnodeFlags) {
                    watchedFDs.append(vfd)
                } else {
                    close(vfd)
                }
            }
        }
    }
    defer { for vfd in watchedFDs { close(vfd) } }
    var leases: [pid_t: Lease] = [:]
    defer { try? override.apply(false) }
    while !stopping {
        autoreleasepool {
            if let executablePath, let initialExecutable, fileIdentity(executablePath) != initialExecutable {
                // App bundle was upgraded or removed; exit cleanly so launchd spawns the updated helper.
                stopping = true
                return
            }
            var events = [KEvent](repeating: KEvent(), count: 8)
            // Sleep indefinitely in the kernel with zero timer wakeups when no Host holds a lease,
            // preventing any background energy impact after Tentacle quits.
            let idle = leases.isEmpty && override.original == nil
            let available: Int32
            if idle {
                available = kevent(kq, nil, 0, &events, Int32(events.count), nil)
            } else {
                var timeout = timespec(tv_sec: 1, tv_nsec: 0)
                available = kevent(kq, nil, 0, &events, Int32(events.count), &timeout)
            }
            var socketReady = false
            var vnodeChanged = false
            if available > 0 {
                for i in 0..<Int(available) {
                    let event = events[i]
                    if event.filter == Int16(EVFILT_SIGNAL) {
                        stopping = true
                    } else if event.filter == Int16(EVFILT_VNODE) {
                        vnodeChanged = true
                    } else if event.filter == Int16(EVFILT_READ) && event.ident == UInt(fd) {
                        socketReady = true
                    }
                }
            }
            if vnodeChanged, let executablePath, let initialExecutable, fileIdentity(executablePath) != initialExecutable {
                stopping = true
            }
            if stopping { return }
            var client: Int32 = -1
            var requester: pid_t?
            var requestMode: String?
            if socketReady {
                client = accept(fd, nil, nil)
                if client >= 0 {
                    switch trustedPeer(client, requirement: requirement) {
                    case .success(let pid):
                        if let request = readRequest(client), ["off", "ac", "always"].contains(request.mode) {
                            requester = pid; requestMode = request.mode
                            if request.mode == "off" { leases.removeValue(forKey: pid) }
                            else {
                                let start = processStart(pid)
                                if !start.isEmpty && (leases[pid] != nil || leases.count < 64) {
                                    leases[pid] = Lease(pid: pid, start: start, mode: request.mode,
                                                        expires: ProcessInfo.processInfo.systemUptime + 10)
                                }
                            }
                        } else {
                            respond(client, Reply(state: "error", error: "Invalid power request"))
                            close(client); client = -1
                        }
                    case .failure(let failure):
                        respond(client, Reply(state: "error", error: failure.message))
                        close(client); client = -1
                    }
                }
            }
            do {
                let now = ProcessInfo.processInfo.systemUptime
                leases = leases.filter { $0.value.expires > now && processStart($0.key) == $0.value.start }
                let source = leases.isEmpty ? PowerSource(ac: false, lowBattery: false) : try powerSource()
                let wanted = leases.values.contains { eligible($0, now: now, start: $0.start, source: source) }
                try override.apply(wanted)
                if client >= 0 {
                    let state: String
                    if requestMode == "off" { state = "off" }
                    else if source.lowBattery { state = "lowBattery" }
                    else if let requester, let lease = leases[requester], eligible(lease, now: now, start: lease.start, source: source) { state = "active" }
                    else { state = "waitingForPower" }
                    respond(client, Reply(state: state))
                }
            } catch {
                try? override.apply(false)
                if client >= 0 { respond(client, Reply(state: "error", error: error.localizedDescription)) }
            }
            if client >= 0 { close(client) }
        }
    }
    try override.apply(false)
}

func openFileDescriptorCount() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
}

func selfTest() throws {
    var value = false, saved: Bool?, calls: [Bool] = []
    let power = SleepOverride(read: { value }, write: { value = $0; calls.append($0) }, save: { saved = $0 }, clear: { saved = nil })
    try power.apply(true); try power.apply(true)
    precondition(value && saved == false && calls == [true])
    // Simulate process death after changing the setting, then a fresh daemon.
    let recovered = SleepOverride(read: { value }, write: { value = $0 }, save: { saved = $0 }, clear: { saved = nil })
    recovered.original = saved
    try recovered.apply(false)
    precondition(!value && saved == nil)
    value = true
    let existing = SleepOverride(read: { value }, write: { value = $0 }, save: { saved = $0 }, clear: { saved = nil })
    try existing.apply(true); try existing.apply(false)
    precondition(value && saved == nil) // Never clear an existing external override.
    let failed = SleepOverride(read: { false }, write: { _ in preconditionFailure("must not write without journal") }, save: { _ in throw PowerFailure(message: "disk full") }, clear: {})
    do { try failed.apply(true); preconditionFailure("expected failure") } catch {}
    let lease = Lease(pid: 1, start: "original", mode: "ac", expires: 10)
    precondition(eligible(lease, now: 1, start: "original", source: .init(ac: true, lowBattery: false)))
    precondition(!eligible(lease, now: 11, start: "original", source: .init(ac: true, lowBattery: false)))
    precondition(!eligible(lease, now: 1, start: "reused PID", source: .init(ac: true, lowBattery: false)))
    precondition(!eligible(lease, now: 1, start: "original", source: .init(ac: false, lowBattery: false)))
    let battery = Lease(pid: 1, start: "original", mode: "always", expires: 10)
    precondition(eligible(battery, now: 1, start: "original", source: .init(ac: false, lowBattery: false)))
    precondition(!eligible(battery, now: 1, start: "original", source: .init(ac: false, lowBattery: true)))
    // Verify processStart via proc_pidinfo and non-leaking command() pipe cleanup.
    let selfStart = processStart(getpid())
    precondition(!selfStart.isEmpty && selfStart == processStart(getpid()))
    precondition(processStart(999_999).isEmpty)
    _ = try command("/usr/bin/true", [])
    let beforeFDs = openFileDescriptorCount()
    precondition(beforeFDs > 0)
    for _ in 0..<60 {
        _ = try command("/usr/bin/true", [])
    }
    let afterFDs = openFileDescriptorCount()
    precondition(afterFDs <= beforeFDs + 2, "command() leaked file descriptors: before=\(beforeFDs) after=\(afterFDs)")
    // Verify read-only IOKit/pmset probes and executable replacement detection.
    _ = try powerSource()
    _ = try sleepDisabled()
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tentacle-power-test-\(getpid())")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let probeFile = tempDir.appendingPathComponent("helper")
    try Data("v1".utf8).write(to: probeFile)
    let id1 = fileIdentity(probeFile.path)
    precondition(id1 != nil && id1 == fileIdentity(probeFile.path))
    let replacement = tempDir.appendingPathComponent("helper.new")
    try Data("v2".utf8).write(to: replacement)
    _ = rename(replacement.path, probeFile.path)
    let id2 = fileIdentity(probeFile.path)
    precondition(id2 != nil && id2 != id1)
    try FileManager.default.removeItem(at: probeFile)
    precondition(fileIdentity(probeFile.path) == nil)
    // Verify kqueue EVFILT_VNODE wakes immediately on app-bundle replacement.
    let bundleWatchPaths = watchedPaths(for: "/Applications/Tentacle.app/Contents/Helpers/tentacle-power")
    precondition(bundleWatchPaths == [
        "/Applications/Tentacle.app/Contents/Helpers/tentacle-power",
        "/Applications/Tentacle.app/Contents/Helpers",
        "/Applications/Tentacle.app",
    ])
    let fakeBundle = tempDir.appendingPathComponent("Tentacle.app")
    let fakeHelpers = fakeBundle.appendingPathComponent("Contents/Helpers")
    try FileManager.default.createDirectory(at: fakeHelpers, withIntermediateDirectories: true)
    let fakeHelper = fakeHelpers.appendingPathComponent("tentacle-power")
    try Data("v1".utf8).write(to: fakeHelper)
    let kq = kqueue()
    precondition(kq >= 0)
    defer { close(kq) }
    let bundleFD = open(fakeBundle.path, O_EVTONLY)
    precondition(bundleFD >= 0)
    defer { close(bundleFD) }
    precondition(registerKqueueEvent(kq, ident: UInt(bundleFD), filter: Int16(EVFILT_VNODE),
                                     flags: UInt16(EV_ADD | EV_CLEAR),
                                     fflags: UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)))
    let movedBundle = tempDir.appendingPathComponent("Tentacle.old.app")
    try FileManager.default.moveItem(at: fakeBundle, to: movedBundle)
    var ev = KEvent()
    var ts = timespec(tv_sec: 1, tv_nsec: 0)
    precondition(kevent(kq, nil, 0, &ev, 1, &ts) == 1 && ev.filter == Int16(EVFILT_VNODE))
    print("PASS power rollback, crash recovery, external ownership, failed journal, lease expiry, PID reuse, AC and low battery policies, FD leak check, IOKit probes, kqueue zero-wakeup bundle upgrade detection")
}

do {
    if CommandLine.arguments == [CommandLine.arguments[0], "--self-test"] { try selfTest() }
    else if CommandLine.arguments.count == 1 { try serve() }
    else { throw PowerFailure(message: "Unsupported arguments") }
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
