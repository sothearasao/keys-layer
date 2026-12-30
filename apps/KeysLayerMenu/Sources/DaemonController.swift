import AppKit
import Darwin
import Foundation

struct KeyboardItem: Identifiable, Equatable {
  /// Stable id so short patterns and full product names collapse.
  var id: String { Self.canonicalKey(name) }
  let name: String
  /// `true` = keyboard produces input (remapped). `false` = muted completely.
  var enabled: Bool

  static func canonicalKey(_ name: String) -> String {
    let n = name.lowercased()
    if n.contains("apple internal") { return "apple-internal" }
    if n.contains("moonlander") { return "moonlander" }
    return n
  }

  static func sameDevice(_ a: String, _ b: String) -> Bool {
    if canonicalKey(a) == canonicalKey(b) { return true }
    let al = a.lowercased()
    let bl = b.lowercased()
    return al == bl || al.contains(bl) || bl.contains(al)
  }
}

/// Talks to `keys-layer-ctl`.
/// Turn On/Off need admin once. Mute/unmute writes user config (no password).
/// Keyboard list = live connected only (never the config allowlist).
enum DaemonController {
  enum Action: String {
    case status, on, off, restart, devices
  }

  struct Result {
    let exitCode: Int32
    let output: String
  }

  static func remapperBinaryPath() -> String {
    if let env = ProcessInfo.processInfo.environment["KEYS_LAYER_BIN"], !env.isEmpty {
      return env
    }
    for path in [
      "/opt/homebrew/opt/keys-layer/bin/keys-layer",
      "/usr/local/opt/keys-layer/bin/keys-layer",
      "/usr/local/bin/keys-layer",
    ] where FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
    return "/opt/homebrew/opt/keys-layer/bin/keys-layer"
  }

  static func ctlPath() -> String {
    if let env = ProcessInfo.processInfo.environment["KEYS_LAYER_CTL"], !env.isEmpty {
      return env
    }
    let macOS = Bundle.main.bundleURL
      .appendingPathComponent("Contents/MacOS", isDirectory: true)
    let candidates = [
      macOS.appendingPathComponent("keys-layer-ctl").path,
      "/opt/homebrew/bin/keys-layer-ctl",
      "/usr/local/bin/keys-layer-ctl",
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
    return "keys-layer-ctl"
  }

  /// Whether a process named exactly `keys-layer` exists. Polled every 2s, so ask
  /// the kernel directly instead of spawning a login shell each time.
  static func statusOn() -> Bool {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
    let stride = MemoryLayout<kinfo_proc>.stride
    var size = 0
    guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else { return false }
    // Leave room for processes started between the two calls.
    size += 64 * stride
    var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
    size = procs.count * stride
    guard sysctl(&mib, UInt32(mib.count), &procs, &size, nil, 0) == 0 else { return false }
    return procs.prefix(size / stride).contains { proc in
      withUnsafeBytes(of: proc.kp_proc.p_comm) { raw in
        raw.prefix { $0 != 0 }.elementsEqual("keys-layer".utf8)
      }
    }
  }

  static func clearConnectedKeyboardsFile() {
    try? FileManager.default.removeItem(at: connectedKeyboardsURL())
  }

  private static func configDir() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/keys-layer")
  }

  private static let deniedLock = NSLock()
  private static var deniedCache: (size: Int, modified: Date, denied: Bool)?

  static func currentSessionDeniedPrivacy() -> Bool {
    let log = "/var/log/keys-layer.log"
    // Polled every 2s; only re-read the log when it changed.
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: log),
          let size = attrs[.size] as? Int,
          let modified = attrs[.modificationDate] as? Date
    else { return false }
    deniedLock.lock()
    defer { deniedLock.unlock() }
    if let c = deniedCache, c.size == size, c.modified == modified { return c.denied }
    let denied = scanLogForDenial(log)
    deniedCache = (size, modified, denied)
    return denied
  }

  private static func scanLogForDenial(_ log: String) -> Bool {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: log)),
          let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    else { return false }

    let marker = "keys-layer starting"
    let session: String
    if let range = text.range(of: marker, options: .backwards) {
      session = String(text[range.lowerBound...])
    } else {
      session = String(text.suffix(8192))
    }
    return session.contains("not permitted")
  }

  /// LaunchDaemon start/stop — password once (macOS caches briefly afterward).
  static func setEnabled(_ enabled: Bool) throws {
    let action = enabled ? "on" : "off"
    let r = try runPrivileged(action)
    if r.exitCode != 0 {
      throw ControllerError.commandFailed(action, r.output)
    }
    if !enabled {
      clearConnectedKeyboardsFile()
    }
  }

  /// Live connected keyboards only (from remapper-published file).
  static func listConnectedKeyboards() -> [KeyboardItem] {
    // Stale file from an old session must not pretend boards are plugged in.
    guard statusOn() else { return [] }
    guard connectedKeyboardsFileIsFresh() else { return [] }

    let live = dedupeDeviceNames(readConnectedKeyboardsFile())
    let muted = readStringArray(key: "disabled_devices")
    return live.map { name in
      let isMuted = muted.contains { KeyboardItem.sameDevice(name, $0) }
      return KeyboardItem(name: name, enabled: !isMuted)
    }
    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  /// Mute/unmute via user config — no admin prompt. Daemon hot-reloads.
  static func setKeyboardEnabled(name: String, enabled: Bool) throws {
    let action = enabled ? "device-enable" : "device-disable"
    let r = runCtl(action, extraArg: name)
    if r.exitCode != 0 {
      throw ControllerError.commandFailed(action, r.output)
    }
  }

  static func openPrivacyHelp() {
    let path = remapperBinaryPath()
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(path, forType: .string)

    let urls = [
      "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
      "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
      "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
    ]
    for s in urls {
      if let u = URL(string: s) {
        NSWorkspace.shared.open(u)
        break
      }
    }
  }

  private static func configURL() -> URL {
    configDir().appendingPathComponent("config.toml")
  }

  private static func connectedKeyboardsURL() -> URL {
    configDir().appendingPathComponent("connected_keyboards")
  }

  /// Remapper rewrites this every 30s while running; allow for a missed beat.
  private static func connectedKeyboardsFileIsFresh() -> Bool {
    let path = connectedKeyboardsURL().path
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let modified = attrs[.modificationDate] as? Date
    else { return false }
    return Date().timeIntervalSince(modified) < 75
  }

  private static func readConnectedKeyboardsFile() -> [String] {
    guard let text = try? String(contentsOf: connectedKeyboardsURL(), encoding: .utf8) else {
      return []
    }
    return text
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
  }

  private static func readStringArray(key: String) -> [String] {
    guard let text = try? String(contentsOf: configURL(), encoding: .utf8) else { return [] }
    // Anchor at line start so `devices` does not match inside `disabled_devices`.
    let pattern = #"(?m)^\#(NSRegularExpression.escapedPattern(for: key))\s*=\s*\[(.*?)\]"#
    guard let regex = try? NSRegularExpression(
      pattern: pattern,
      options: [.dotMatchesLineSeparators]
    ) else { return [] }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: range),
          let bodyRange = Range(match.range(at: 1), in: text)
    else { return [] }
    let body = String(text[bodyRange])
    let partRegex = try? NSRegularExpression(pattern: #""([^"]*)"|'([^']*)'"#)
    var out: [String] = []
    let bodyRangeNS = NSRange(body.startIndex..<body.endIndex, in: body)
    partRegex?.enumerateMatches(in: body, options: [], range: bodyRangeNS) { m, _, _ in
      guard let m else { return }
      for i in 1...2 {
        if let r = Range(m.range(at: i), in: body) {
          let s = String(body[r])
          if !s.isEmpty { out.append(s) }
          break
        }
      }
    }
    return out
  }

  private static func dedupeDeviceNames(_ raw: [String]) -> [String] {
    var out: [String] = []
    for name in raw {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      if let idx = out.firstIndex(where: { KeyboardItem.sameDevice($0, trimmed) }) {
        if trimmed.count > out[idx].count {
          out[idx] = trimmed
        }
      } else {
        out.append(trimmed)
      }
    }
    return out
  }

  private static func runCtl(_ action: String, extraArg: String? = nil) -> Result {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/bash")
    var cmd = shellEscape(ctlPath()) + " " + shellEscape(action)
    if let extraArg {
      cmd += " " + shellEscape(extraArg)
    }
    proc.arguments = ["-lc", cmd]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    do {
      try proc.run()
      proc.waitUntilExit()
    } catch {
      return Result(exitCode: 127, output: error.localizedDescription)
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return Result(exitCode: proc.terminationStatus, output: text)
  }

  private static func runPrivileged(_ action: String, extraArg: String? = nil) throws -> Result {
    let ctl = ctlPath()
    var inner = "\(shellEscape(ctl)) \(action)"
    if let extraArg {
      inner += " \(shellEscape(extraArg))"
    }
    let shell = "/bin/bash -lc \(shellEscape(inner))"
    let apple = """
    do shell script \(appleString(shell)) with administrator privileges
    """
    var error: NSDictionary?
    guard let script = NSAppleScript(source: apple) else {
      throw ControllerError.appleScriptUnavailable
    }
    let descriptor = script.executeAndReturnError(&error)
    if let error {
      // stderr also carries progress lines; the reason is the last one.
      let full = error[NSAppleScript.errorMessage] as? String ?? "authorization failed"
      let msg = full.split(whereSeparator: \.isNewline).last.map(String.init) ?? full
      let code = (error[NSAppleScript.errorNumber] as? Int) ?? 1
      if code == -128 {
        throw ControllerError.cancelled
      }
      throw ControllerError.commandFailed(action, msg)
    }
    let text = descriptor.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return Result(exitCode: 0, output: text)
  }

  private static func shellEscape(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  private static func appleString(_ s: String) -> String {
    "\"" + s
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      + "\""
  }

  enum ControllerError: LocalizedError {
    case appleScriptUnavailable
    case cancelled
    case commandFailed(String, String)

    var errorDescription: String? {
      switch self {
      case .appleScriptUnavailable:
        return "Could not run admin AppleScript."
      case .cancelled:
        return "Cancelled."
      case .commandFailed(let action, let detail):
        return "Could not turn \(action): \(detail)"
      }
    }
  }
}
