// cmicrod: owns the Work Louder Creator Micro 2 / Codex Micro over its vendor
// HID interface and serves Claude Code sessions over a local Unix socket.
//
// Wire format (as observed on the device, for interoperability; see also house-of-herdr, MIT): 64-byte
// output/input reports [reportId 6][channel][length][payload <= 61 bytes],
// channel 2 carries JSON-RPC. The device answers newline-terminated JSON and
// emits notifications {"m":"v.oai.hid","p":{"k":KEY,"act":0|1|2}}.
//
//   cmicrod serve      run in the foreground (what `ensure` starts)
//   cmicrod ensure     start a detached daemon unless one answers
//   cmicrod status     print the daemon's state
//   cmicrod stop       ask the daemon to turn the lights off and exit
//   cmicrod demo       show a test pattern for a few seconds

import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit.hid

// MARK: - Paths and config

let home = FileManager.default.homeDirectoryForCurrentUser.path
let supportDir = ProcessInfo.processInfo.environment["CMICRO_DIR"]
  ?? home + "/Library/Application Support/CreatorMicro"
let socketPath = supportDir + "/cmicrod.sock"
let logPath = supportDir + "/cmicrod.log"
let lockPath = supportDir + "/cmicrod.lock"
let configPath = supportDir + "/config.json"
/// Goes with the mod's version; `ensure` replaces a running daemon of another.
let daemonVersion = "1.3.0"

struct Config {
  var dialInvert = false          // true: clockwise lowers effort
  var reassert = true             // re-apply our lights after another host writes
  var idleExitMinutes = 20.0      // exit after this long without sessions
  var brightness = 1.0            // scales every LED write
  var sessionTimeout = 75.0       // seconds without heartbeat before a slot frees
  var productIds: [Int] = [0x8297, 0x8298, 0x8360]
  var pushToTalk = "off"          // shortcut the wide mic key holds: your Claude dictation shortcut ("cmd+d", "ctrl+opt+space", "fn"; "off")
  var pushToTalkMode = "hold"     // "hold": held while the key is; "toggle": tapped on press and release
  var fnDictation = false         // holding Fn alone on the Mac keyboard also holds the push-to-talk shortcut
  /// The two models a short ⚡ press switches between: the label as the app's
  /// model menu shows it, and the id for `/model` when the menu is not usable
  /// (an alias such as "opus" follows the newest model of its family).
  var models: [(label: String, id: String)] = [("Opus", "opus"), ("Sonnet", "sonnet")]
  /// How the app labels its model picker and its fast mode switch (English, German).
  var pickerPrefixes = ["Model:", "Modell:"]
  var fastModeLabels = ["fast mode", "schnellmodus"]
  /// A Claude Projects thread's session on this Mac: its agent key opens the
  /// thread in the app (false: the app's local view of the session).
  var openProjectThreads = true
  /// ACT09 (row 3, right) opens the current Claude Projects project; false
  /// hands it to the session like the other command keys (KEY_ACTIONS).
  var projectKey = true
  /// The joystick: device key name -> "left", "right" (previous / next agent
  /// key's session), "up", "down" (previous / next project) or "off".
  var joystick: [String: String] = joystickDefaults
  /// A project chat (its coordinator, in the cloud) takes an agent key while
  /// it works, waits for the person or has just answered, where a session on
  /// this Mac can see it (see pollProjectChats).
  var projectChats = true

  static func load() -> Config {
    var c = Config()
    guard let data = FileManager.default.contents(atPath: configPath),
          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return c }
    if let v = o["dialInvert"] as? Bool { c.dialInvert = v }
    if let v = o["reassert"] as? Bool { c.reassert = v }
    if let v = o["idleExitMinutes"] as? Double { c.idleExitMinutes = v }
    if let v = o["brightness"] as? Double { c.brightness = max(0.05, min(1, v)) }
    if let v = o["sessionTimeout"] as? Double { c.sessionTimeout = max(20, v) }
    if let v = o["productIds"] as? [Int], !v.isEmpty { c.productIds = v }
    if let v = o["pushToTalk"] as? String { c.pushToTalk = v.lowercased() }
    if let v = o["pushToTalkMode"] as? String, v == "hold" || v == "toggle" { c.pushToTalkMode = v }
    if let v = o["fnDictation"] as? Bool { c.fnDictation = v }
    if let v = o["models"] as? [[String: String]] {
      let pairs = v.compactMap { m -> (label: String, id: String)? in
        guard let l = m["label"], let i = m["id"], !l.isEmpty, !i.isEmpty else { return nil }
        return (l, i)
      }
      if pairs.count >= 2 { c.models = Array(pairs.prefix(2)) }
    }
    if let v = o["pickerPrefixes"] as? [String], !v.isEmpty { c.pickerPrefixes = v }
    if let v = o["fastModeLabels"] as? [String], !v.isEmpty { c.fastModeLabels = v.map { $0.lowercased() } }
    if let v = o["openProjectThreads"] as? Bool { c.openProjectThreads = v }
    if let v = o["projectKey"] as? Bool { c.projectKey = v }
    if let v = o["joystick"] as? [String: String] { c.joystick.merge(v) { _, new in new } }
    if let v = o["projectChats"] as? Bool { c.projectChats = v }
    return c
  }
}

/// The key names the firmware reports for the joystick's four directions:
/// not known yet (no flick has reached the daemon's log). The daemon logs an
/// unmapped key once; map it with "joystick" in config.json.
let joystickDefaults: [String: String] = [:]

/// The keys the daemon itself knows; any other is logged once as unmapped.
let knownKeys: Set<String> = ["AG00", "AG01", "AG02", "AG03", "AG04", "AG05", "ACT06", "ACT07", "ACT08",
                              "ACT09", "ACT10", "ACT11", "ACT12", "ENC_CW", "ENC_CC"]

let config = Config.load()

let isoFormatter = ISO8601DateFormatter()
func nn(_ v: Any?) -> Any { v ?? NSNull() }
func log(_ s: String) {
  FileHandle.standardError.write("\(isoFormatter.string(from: Date())) \(s)\n".data(using: .utf8)!)
}

func jsonString(_ o: Any) -> String {
  guard JSONSerialization.isValidJSONObject(o),
        let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]),
        let s = String(data: d, encoding: .utf8) else { return "{}" }
  // The firmware wants ASCII: escape anything else as \uXXXX.
  var out = ""
  for u in s.utf16 {
    if u < 0x80 { out.unicodeScalars.append(Unicode.Scalar(u)!) } else { out += String(format: "\\u%04x", u) }
  }
  return out
}

// MARK: - Device

final class Device {
  enum State: String { case absent, connected, permissionRequired = "permission_required" }

  private let manager: IOHIDManager
  private var devices: [IOHIDDevice] = []
  private var active: IOHIDDevice?
  private let inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
  private var rx: [UInt8: [UInt8]] = [:]
  private var nextId = 1000 + Int.random(in: 0..<1000)
  private(set) var ownIds = Set<Int>()
  private var ownOrder: [Int] = []          // the same ids, oldest first
  private(set) var state: State = .absent
  private var writeFailing = false

  var onConnect: () -> Void = {}
  var onDisconnect: () -> Void = {}
  var onMessage: ([String: Any], Bool) -> Void = { _, _ in }

  init() {
    manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let match: [String: Any] = [
      kIOHIDVendorIDKey: 0x303A,
      kIOHIDDeviceUsagePageKey: 0xFF00,
      kIOHIDDeviceUsageKey: 1,
    ]
    IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
    let ctx = Unmanaged.passUnretained(self).toOpaque()
    IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
      Unmanaged<Device>.fromOpaque(ctx!).takeUnretainedValue().added(device)
    }, ctx)
    IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
      Unmanaged<Device>.fromOpaque(ctx!).takeUnretainedValue().removed(device)
    }, ctx)
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
  }

  func open() {
    let r = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    if r == kIOReturnNotPermitted {
      state = .permissionRequired
      log("HID open not permitted: grant Input Monitoring to the app that starts cmicrod")
      _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    } else if r != kIOReturnSuccess {
      log(String(format: "HID manager open returned 0x%08X", r))
    }
  }

  private func productId(_ d: IOHIDDevice) -> Int {
    (IOHIDDeviceGetProperty(d, kIOHIDProductIDKey as CFString) as? Int) ?? 0
  }

  private func added(_ d: IOHIDDevice) {
    let pid = productId(d)
    guard config.productIds.contains(pid) else {
      log(String(format: "ignoring Work Louder device 0x%04X", pid)); return
    }
    devices.append(d)
    let transport = (IOHIDDeviceGetProperty(d, kIOHIDTransportKey as CFString) as? String) ?? "?"
    log(String(format: "device added: 0x%04X over %@", pid, transport))
    if active == nil { activate(d) }
  }

  private func removed(_ d: IOHIDDevice) {
    devices.removeAll { $0 == d }
    guard active == d else { return }
    active = nil
    rx.removeAll()
    // Writes still queued were for this device: drop them.
    lock.lock(); queued.removeAll(); writeTarget = nil; lock.unlock()
    state = .absent
    log("device removed")
    onDisconnect()
    if let next = devices.first { activate(next) }
  }

  private func activate(_ d: IOHIDDevice) {
    active = d
    state = .connected
    let ctx = Unmanaged.passUnretained(self).toOpaque()
    IOHIDDeviceRegisterInputReportCallback(d, inputBuffer, 64, { ctx, _, _, _, _, report, length in
      Unmanaged<Device>.fromOpaque(ctx!).takeUnretainedValue().report(report, length)
    }, ctx)
    onConnect()
  }

  private func report(_ p: UnsafeMutablePointer<UInt8>, _ length: CFIndex) {
    guard length >= 3, p[0] == 6 else { return }
    let channel = p[1]
    let n = min(Int(p[2]), 61, length - 3)
    guard n > 0 else { return }
    var buf = rx[channel, default: []]
    buf.append(contentsOf: UnsafeBufferPointer(start: p + 3, count: n))
    while let nl = buf.firstIndex(of: 0x0A) {
      let line = Array(buf[..<nl])
      buf.removeSubrange(...nl)
      if channel == 2, let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] {
        var own = false
        if let id = o["id"] as? Int { own = ownIds.remove(id) != nil }
        onMessage(o, own)
      }
    }
    rx[channel] = buf.count > 65536 ? [] : buf
  }

  // Writes go out on their own queue: over Bluetooth each report takes long
  // enough that writing on the main thread stalled the socket. Lighting is
  // coalesced: a newer thstatus/rgbcfg replaces one not yet sent.
  private let writeQueue = DispatchQueue(label: "cmicrod.hid-write")
  private var queued: [(method: String, bytes: [UInt8])] = []
  private var draining = false
  private var writeTarget: IOHIDDevice?     // the active device, for the write queue
  private let lock = NSLock()

  @discardableResult
  func send(_ method: String, _ params: Any) -> Bool {
    guard let d = active else { return false }
    let id = nextId
    nextId = nextId >= 999_999 ? 1000 : nextId + 1
    // Remember the newest 256 ids, so a late answer to one is still ours.
    ownIds.insert(id)
    ownOrder.append(id)
    if ownOrder.count > 256 { ownIds.remove(ownOrder.removeFirst()) }
    let bytes = Array(jsonString(["method": method, "params": params, "id": id]).utf8)
    lock.lock()
    writeTarget = d
    if method == "v.oai.thstatus" || method == "v.oai.rgbcfg", let i = queued.firstIndex(where: { $0.method == method }) {
      queued[i] = (method, bytes)
    } else {
      queued.append((method, bytes))
    }
    let start = !draining
    draining = true
    lock.unlock()
    if start { writeQueue.async { [weak self] in self?.drain() } }
    return true
  }

  /// Writes the queue to the device active now (one plugged in while the
  /// queue drained included), never to one that is gone.
  private func drain() {
    while true {
      lock.lock()
      guard let d = writeTarget, !queued.isEmpty else { queued.removeAll(); draining = false; lock.unlock(); return }
      let (method, bytes) = queued.removeFirst()
      lock.unlock()
      var off = 0
      var report = [UInt8](repeating: 0, count: 64)
      var failed: IOReturn?
      while off < bytes.count {
        let n = min(61, bytes.count - off)
        for i in 0..<64 { report[i] = 0 }
        report[0] = 6; report[1] = 2; report[2] = UInt8(n)
        for i in 0..<n { report[3 + i] = bytes[off + i] }
        let r = IOHIDDeviceSetReport(d, kIOHIDReportTypeOutput, 6, report, 64)
        if r != kIOReturnSuccess { failed = r; break }
        off += n
      }
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        if let r = failed {
          guard self.state == .connected else { return }   // the device left mid-write
          if !self.writeFailing { log(String(format: "write failed 0x%08X (%@); macOS refuses HID access while the Mac is locked, retrying", r, method)) }
          self.writeFailing = true
        } else if self.writeFailing {
          self.writeFailing = false
          log("writes work again")
        }
      }
    }
  }
}

// MARK: - Push to talk: the wide mic key holds a keyboard shortcut

/// Posts a shortcut such as "cmd+d" or "fn" to the frontmost app as real key
/// events (the Claude app's dictation listens for its shortcut).
final class PushToTalk {
  private let modifierKeys: [(name: String, code: CGKeyCode, flag: CGEventFlags)] = [
    ("cmd", 55, .maskCommand), ("shift", 56, .maskShift), ("opt", 58, .maskAlternate),
    ("alt", 58, .maskAlternate), ("ctrl", 59, .maskControl), ("fn", 63, .maskSecondaryFn),
  ]
  private let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
    "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35,
    "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, "space": 49, "return": 36, "escape": 53,
    "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80,
  ]
  private var held = Set<String>()
  private var posted = false          // a hold-mode chord is down right now
  private let source = CGEventSource(stateID: .hidSystemState)
  /// Marks our own key events so the Fn bridge's tap can tell them apart.
  static let marker: Int64 = 0xC41C

  private func parse() -> (mods: [(code: CGKeyCode, flag: CGEventFlags)], key: CGKeyCode?)? {
    guard config.pushToTalk != "off", !config.pushToTalk.isEmpty else { return nil }
    var mods: [(CGKeyCode, CGEventFlags)] = []
    var key: CGKeyCode?
    for part in config.pushToTalk.split(separator: "+").map(String.init) {
      if let m = modifierKeys.first(where: { $0.name == part }) { mods.append((m.code, m.flag)) }
      else if let k = keyCodes[part] { key = k }
      else { log("pushToTalk: unknown key \(part)"); return nil }
    }
    return (mods, key)
  }

  private func post(down: Bool) {
    guard let chord = parse() else { return }
    var flags: CGEventFlags = []
    let order = down ? chord.mods : chord.mods.reversed()
    if down {
      for m in order {
        flags.insert(m.flag)
        let e = CGEvent(keyboardEventSource: source, virtualKey: m.code, keyDown: true)
        e?.type = .flagsChanged; e?.flags = flags; e?.setIntegerValueField(.eventSourceUserData, value: PushToTalk.marker); e?.post(tap: .cghidEventTap)
      }
      if let k = chord.key {
        let e = CGEvent(keyboardEventSource: source, virtualKey: k, keyDown: true)
        e?.flags = flags; e?.setIntegerValueField(.eventSourceUserData, value: PushToTalk.marker); e?.post(tap: .cghidEventTap)
      }
    } else {
      flags = chord.mods.reduce(into: CGEventFlags()) { $0.insert($1.flag) }
      if let k = chord.key {
        let e = CGEvent(keyboardEventSource: source, virtualKey: k, keyDown: false)
        e?.flags = flags; e?.setIntegerValueField(.eventSourceUserData, value: PushToTalk.marker); e?.post(tap: .cghidEventTap)
      }
      for m in order {
        flags.remove(m.flag)
        let e = CGEvent(keyboardEventSource: source, virtualKey: m.code, keyDown: false)
        e?.type = .flagsChanged; e?.flags = flags; e?.setIntegerValueField(.eventSourceUserData, value: PushToTalk.marker); e?.post(tap: .cghidEventTap)
      }
    }
  }

  /// The shortcut is the Claude app's own: only post it while Claude is in front.
  private func claudeInFront() -> Bool {
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.anthropic.claudefordesktop"
  }

  /// Both halves of the wide key (ACT10, ACT11) and a bare Fn count as one key.
  func key(_ k: String, _ act: Int) {
    let wasHeld = !held.isEmpty
    if act == 1 { held.insert(k) } else if act == 0 { held.remove(k) } else { return }
    if held.isEmpty == !wasHeld { return }
    transition(pressed: !held.isEmpty)
  }

  private func transition(pressed: Bool) {
    if config.pushToTalkMode == "toggle" {
      guard claudeInFront() else { log("push to talk: Claude is not in front"); return }
      log("push to talk tap (\(config.pushToTalk))")
      post(down: true); post(down: false)
    } else if pressed {
      guard claudeInFront() else { log("push to talk: Claude is not in front"); return }
      log("push to talk down (\(config.pushToTalk))")
      post(down: true); posted = true
    } else if posted {
      log("push to talk up (\(config.pushToTalk))")
      post(down: false); posted = false
    }
  }

  /// Lets go of keys whose release can no longer arrive (device gone, daemon
  /// exiting, Fn combo); nil lets go of all of them.
  func release(_ keys: Set<String>? = nil) {
    let wasHeld = !held.isEmpty
    if let keys = keys { held.subtract(keys) } else { held.removeAll() }
    if wasHeld && held.isEmpty { transition(pressed: false) }
  }
}

/// Holding Fn (or the globe key) alone holds the push-to-talk shortcut, since
/// the Claude app takes no bare Fn as its dictation shortcut. Fn together with
/// another key (Fn+arrow, Fn+Delete) is left alone.
final class FnBridge {
  private var tap: CFMachPort?
  private var fnDown = false
  private var otherKey = false
  private var sent = false
  private var pending: DispatchWorkItem?
  private let ptt: PushToTalk
  init(ptt: PushToTalk) { self.ptt = ptt }

  func start() {
    guard config.fnDictation, config.pushToTalk != "fn" else { return }
    let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
    let ctx = Unmanaged.passUnretained(self).toOpaque()
    tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                            eventsOfInterest: CGEventMask(mask), callback: { _, type, event, ctx in
      Unmanaged<FnBridge>.fromOpaque(ctx!).takeUnretainedValue().handle(type, event)
      return Unmanaged.passUnretained(event)
    }, userInfo: ctx)
    guard let tap = tap else { log("Fn bridge: no event tap (Input Monitoring missing?)"); return }
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    log("Fn bridge on: hold Fn to dictate")
  }

  private func handle(_ type: CGEventType, _ event: CGEvent) {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      // Events were missed, the Fn release among them perhaps: let go.
      if let tap = tap { CGEvent.tapEnable(tap: tap, enable: true) }
      fnDown = false; pending?.cancel()
      if sent { sent = false; ptt.key("FN", 0) }
      return
    }
    if event.getIntegerValueField(.eventSourceUserData) == PushToTalk.marker { return }
    if type == .keyDown { if fnDown { combo() }; return }
    guard type == .flagsChanged else { return }
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    guard code == 63 || code == 179 else { if fnDown { combo() }; return }
    let down = event.flags.contains(.maskSecondaryFn)
    if down && !fnDown {
      fnDown = true; otherKey = false; sent = false
      let w = DispatchWorkItem { [weak self] in
        guard let self = self, self.fnDown, !self.otherKey else { return }
        self.sent = true
        self.ptt.key("FN", 1)
      }
      pending = w
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    } else if !down && fnDown {
      fnDown = false
      pending?.cancel()
      if sent { sent = false; ptt.key("FN", 0) }
    }
  }

  /// Fn with another key is a combo (Fn+arrow, Fn+Delete): no dictation, and
  /// one already started is let go at once.
  private func combo() {
    otherKey = true
    pending?.cancel()
    if sent { sent = false; ptt.key("FN", 0) }
  }
}

// MARK: - ⚡: switch the model with the Claude app's own picker

/// Clicks the model picker of Claude's front window and chooses the other
/// model (Opus <-> Sonnet by default, see config.models), so the app's own setting and label change, not just
/// the session's. Only while Claude is the frontmost app; the pointer is put
/// back. Calls `fallback` when anything is not as expected.
final class AppModelSwitcher {
  private let queue = DispatchQueue(label: "cmicrod.model-switch")
  private var busy = false

  private func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil }
  private func str(_ e: AXUIElement, _ a: String) -> String { (attr(e, a) as? String) ?? "" }
  private func text(_ e: AXUIElement) -> String { [str(e, kAXTitleAttribute), str(e, kAXDescriptionAttribute), (attr(e, kAXValueAttribute) as? String) ?? ""].joined(separator: " ") }
  private func frame(_ e: AXUIElement) -> CGRect {
    var p = CGPoint.zero, sz = CGSize.zero
    if let v = attr(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = attr(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &sz) }
    return CGRect(origin: p, size: sz)
  }
  private func walk(_ e: AXUIElement, _ depth: Int = 0, _ out: inout [AXUIElement]) {
    if depth > 70 || out.count > 20_000 { return }
    out.append(e)
    for k in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(k, depth + 1, &out) }
  }
  private func click(_ p: CGPoint) {
    let src = CGEventSource(stateID: .hidSystemState)
    for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
      CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
      usleep(40_000)
    }
  }

  enum Action { case model, fast }
  /// switched: the app now shows the choice; notAttempted: nothing was
  /// clicked (another way may be tried); unverified: a click happened but the
  /// result could not be confirmed (do not try another way).
  enum PickResult { case switched(String), notAttempted, unverified }

  func toggle(_ action: Action = .model, done: @escaping (PickResult) -> Void) {
    guard !busy else { return }
    guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.anthropic.claudefordesktop" else {
      log("⚡: Claude is not in front"); done(.notAttempted); return
    }
    busy = true
    queue.async { [weak self] in
      guard let self = self else { return }
      let result = self.run(pid: app.processIdentifier, action: action)
      DispatchQueue.main.async { self.busy = false; done(result) }
    }
  }

  private func stillInFront(_ pid: pid_t) -> Bool {
    NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
  }

  private func findPicker(_ win: AXUIElement) -> AXUIElement? {
    var all: [AXUIElement] = []
    walk(win, 0, &all)
    return all.first { e in str(e, kAXRoleAttribute) == "AXPopUpButton" && config.pickerPrefixes.contains { str(e, kAXTitleAttribute).hasPrefix($0) } }
  }

  private func escape(_ pid: pid_t) {
    let src = CGEventSource(stateID: .hidSystemState)
    for d in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: d)?.postToPid(pid) }
  }

  private func run(pid: pid_t, action: Action) -> PickResult {
    let ax = AXUIElementCreateApplication(pid)
    guard let winRef = attr(ax, kAXFocusedWindowAttribute) else { log("⚡: no focused Claude window"); return .notAttempted }
    let win = winRef as! AXUIElement
    guard let picker = findPicker(win) else { log("⚡: no model picker in the front window"); return .notAttempted }
    let current = str(picker, kAXTitleAttribute)
    let onSecond = current.lowercased().contains(config.models[1].label.lowercased())
    let want = onSecond ? config.models[0].label : config.models[1].label
    // Baseline and later scans cover the same root, the whole app.
    var before: [AXUIElement] = []
    walk(ax, 0, &before)
    let key: (AXUIElement) -> String = { "\(self.str($0, kAXRoleAttribute))|\(self.text($0))|\(self.frame($0))" }
    let beforeKeys = Set(before.map(key))
    let saved = CGEvent(source: nil)?.location ?? .zero
    defer {
      let src = CGEventSource(stateID: .hidSystemState)
      CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: saved, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    let pf = frame(picker)
    // The web menu opens on a real click only; click only while Claude is in front.
    guard stillInFront(pid) else { return .notAttempted }
    click(CGPoint(x: pf.midX, y: pf.midY))
    var option: AXUIElement?
    for _ in 0..<12 {
      usleep(100_000)
      var now: [AXUIElement] = []
      walk(ax, 0, &now)
      // Only real menu entries that appeared with the menu.
      let items = now.filter { str($0, kAXRoleAttribute) == "AXMenuItem" && frame($0).width > 0 && !beforeKeys.contains(key($0)) }
      if action == .fast {
        option = items.first { e in let t = text(e).lowercased(); return config.fastModeLabels.contains { t.contains($0) } }
      } else {
        let w = want.lowercased()
        let label: (AXUIElement) -> String = { self.text($0).trimmingCharacters(in: .whitespaces).lowercased() }
        option = items.first { label($0) == w || label($0).hasPrefix(w + " ") } ?? items.first { label($0).contains(w) }
      }
      if option != nil { break }
    }
    guard let o = option else {
      log("⚡: the menu showed no entry for \(action == .fast ? "fast mode" : want)")
      escape(pid)
      return .notAttempted
    }
    // Before the second click: Claude still in front, picker where it was.
    guard stillInFront(pid), frame(picker) == pf else { escape(pid); return .notAttempted }
    log("⚡: choosing '\(text(o).trimmingCharacters(in: .whitespaces).prefix(50))'")
    let of = frame(o)
    click(CGPoint(x: of.midX, y: of.midY))
    // Read the result from the picker's title (re-found: the old element may be stale).
    var after = current
    for _ in 0..<12 where after == current {
      usleep(120_000)
      after = findPicker(win).map { str($0, kAXTitleAttribute) } ?? current
    }
    log("⚡: picker now '\(after)'")
    if after == current { return .unverified }
    if action == .fast {
      // The title gains a word when fast mode turns on and loses it when off.
      let was = Set(current.lowercased().split(separator: " ")), now = Set(after.lowercased().split(separator: " "))
      if !now.subtracting(was).isEmpty && was.subtracting(now).isEmpty { return .switched("fast on") }
      if !was.subtracting(now).isEmpty && now.subtracting(was).isEmpty { return .switched("fast off") }
      return .unverified
    }
    return after.lowercased().contains(want.lowercased()) ? .switched(want) : .unverified
  }
}

// MARK: - The Claude app's own session records (read only)

/// The desktop app keeps one JSON record per session with its title, the
/// activity its sidebar sorts by and whether it is archived. Read when changed.
/// `projectChild`: a session the app started on this Mac for a Claude Projects
/// thread (Remote Control), as its `remoteControlSpawn` says.
struct AppSession { let local: String; let title: String; let activity: Date; let archived: Bool; let projectChild: Bool }

/// The title the app gives a project thread's session until it names it; not
/// a name worth showing.
let placeholderTitles: Set<String> = ["Local session (from a project)"]

final class AppSessions {
  private let root = home + "/Library/Application Support/Claude/claude-code-sessions"
  private var mtimes: [String: Date] = [:]
  private var localByPath: [String: String] = [:]
  private(set) var byCli: [String: AppSession] = [:]

  func scan() {
    let fm = FileManager.default
    guard let e = fm.enumerator(atPath: root) else { return }
    var seen = Set<String>()
    while let rel = e.nextObject() as? String {
      guard rel.hasSuffix(".json"), (rel as NSString).lastPathComponent.hasPrefix("local_") else { continue }
      let path = root + "/" + rel
      seen.insert(path)
      guard let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { continue }
      if mtimes[path] == m { continue }
      mtimes[path] = m
      guard let d = fm.contents(atPath: path),
            let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
            let local = o["sessionId"] as? String else { continue }
      let title = o["title"] as? String ?? ""
      let spawn = o["remoteControlSpawn"] as? [String: Any]
      let rec = AppSession(
        local: local,
        title: placeholderTitles.contains(title) ? "" : title,
        activity: Date(timeIntervalSince1970: ((o["lastActivityAt"] as? Double) ?? 0) / 1000),
        archived: o["isArchived"] as? Bool ?? false,
        projectChild: spawn?["projectThreadChild"] as? Bool ?? false)
      localByPath[path] = local
      for key in ["cliSessionId", "lastAssistantCliSessionId"] {
        if let cli = o[key] as? String { byCli[cli] = rec }
      }
    }
    // A record the app deleted: forget what it said.
    for path in mtimes.keys where !seen.contains(path) {
      mtimes[path] = nil
      if let local = localByPath.removeValue(forKey: path) { byCli = byCli.filter { $0.value.local != local } }
    }
  }
}

// MARK: - Sessions and lighting

let effortLevels = ["low", "medium", "high", "xhigh", "max"]
let effortColors: [Int] = [0x00FF4C, 0xFFD000, 0xFF6D00, 0xFF0033, 0xC000FF]

// Lighting effect codes: 0 off, 1 solid, 2 snake, 3 rainbow, 4 breath, 5 gradient, 6 shallow breath
struct Light: Equatable { var c = 0, b = 0.0, e = 0, s = 0.0 }

/// A Claude Projects thread: project id (chan_…), thread id (cmsg_…), project name.
struct ProjectRef: Equatable { let id: String; let thread: String?; let name: String? }

/// The Claude Projects projects this Mac has worked for, learnt from project
/// threads' sessions and kept in projects.json, so the joystick can switch
/// between them: [{"id": "chan_…", "name": "…"}].
final class KnownProjects {
  private let path = supportDir + "/projects.json"
  private(set) var byId: [String: String] = [:]   // id -> name
  struct Entry { let id: String; let name: String }

  init() {
    guard let d = FileManager.default.contents(atPath: path),
          let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
    for o in a {
      if let id = o["id"] as? String, id.hasPrefix("chan_") { byId[id] = o["name"] as? String ?? id }
    }
  }

  func ordered() -> [Entry] {
    byId.map { Entry(id: $0.key, name: $0.value) }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  func learn(_ id: String, _ name: String?) {
    let n = name ?? byId[id] ?? id
    guard byId[id] != n else { return }
    byId[id] = n
    log("project \(id) known as \(n)")
    let a = ordered().map { ["id": $0.id, "name": $0.name] }
    if let d = try? JSONSerialization.data(withJSONObject: a, options: [.prettyPrinted, .sortedKeys]) {
      try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
  }
}

final class Session {
  let id: String
  var name: String
  var status = "idle"   // idle | working | awaiting | unread | error
  var effort: String?
  var slot: Int?
  var lastSeen = Date()
  var lastActive = Date.distantPast   // last prompt, turn or key press of the person
  let registered = Date()
  var events: [[String: Any]] = []
  var waiter: Conn?
  var waiterTimer: DispatchWorkItem?
  var awaitingSince: Date?
  var decisionWaiter: Conn?        // a PermissionRequest hook waiting for ✓ / ✕
  var version = "?"
  var host: String?                    // the app's id, for claude:// links
  var projectChild = false             // runs on this Mac for a Claude Projects thread
  var project: ProjectRef?             // that thread, as the session's mod found it
  var projectAsked = false             // the daemon asked its mod to look for the project
  var lastActivity = Date.distantPast  // start, turns, prompts, views: what "newest" means
  var lastViewed = Date.distantPast
  /// A project chat (the project's coordinator in the cloud), not a session
  /// on this Mac: id "chat:<project id>", status from ListAgents.
  var coordinator = false
  var chatStatus = ""                  // its status as ListAgents last said it
  /// When this session last listed the person's sessions for the project
  /// chats, and whether its listing showed any.
  var listing: (at: Date, cloud: Bool)?
  init(id: String, name: String) { self.id = id; self.name = name }
}

/// Whether a session's mod is version `v` or newer.
func modAtLeast(_ s: Session, _ v: String) -> Bool {
  s.version.first?.isNumber == true && s.version.compare(v, options: .numeric) != .orderedAscending
}

final class Hub {
  let device = Device()
  let app = AppSessions()
  let ptt = PushToTalk()
  let modelSwitch = AppModelSwitcher()
  lazy var fn = FnBridge(ptt: ptt)
  var sessions: [String: Session] = [:]
  var selectedId: String?
  var overlayUntil = Date.distantPast
  var overlayLevel = 0
  var lastKeys: [Light] = []
  var lastAmbient: Light?
  var reassertWork: DispatchWorkItem?
  var effortWork: [String: DispatchWorkItem] = [:]
  var emptySince: Date? = Date()
  /// Which session each app client (desktop-2, ...) shows, and since when.
  var viewers: [String: (sid: String, at: Date)] = [:]
  /// Clients seen attaching or detaching: once there is one, a client that
  /// left a session without joining a known one shows a session without
  /// this mod, and the dial must not fall back to another session.
  var knownClients = Set<String>()
  var lastClientEvent: Date?          // an app client attached or detached
  var demoUntil = Date.distantPast
  let startedAt = Date()
  let projects = KnownProjects()
  var currentProject: (id: String, at: Date)?   // the project the device opened last
  var deviceInfo: [String: Any] = [:]
  var unmappedKeys = Set<String>()     // keys logged once as unknown
  var seenListing = Set<String>()      // ListAgents sections and statuses logged once

  init() {
    device.onConnect = { [unowned self] in
      self.lastKeys = []; self.lastAmbient = nil
      self.device.send("device.status", NSNull())
      self.render(force: true)
    }
    device.onDisconnect = { [unowned self] in
      self.lastKeys = []; self.lastAmbient = nil
      self.ptt.release(["ACT10", "ACT11"])   // the device can no longer send their release
    }
    device.onMessage = { [unowned self] in self.message($0, own: $1) }
  }

  func start() {
    device.open()
    fn.start()
    Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [unowned self] _ in self.tick() }
    app.scan()
    Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [unowned self] _ in
      self.app.scan()
      let before = self.sessions.values.map { "\($0.id)=\($0.slot ?? -1)" }.sorted()
      self.assignSlots()
      if before != self.sessions.values.map({ "\($0.id)=\($0.slot ?? -1)" }).sorted() { self.render() }
    }
    Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [unowned self] _ in
      self.device.send("device.status", NSNull())
      self.render(force: true)
    }
    Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [unowned self] _ in self.pollProjectChats() }
  }

  // MARK: device messages

  func message(_ o: [String: Any], own: Bool) {
    let method = (o["method"] ?? o["m"]) as? String ?? ""
    if let id = o["id"] as? Int {
      if method == "device.status", let r = o["result"] as? [String: Any] {
        deviceInfo = r
      }
      if !own, method == "v.oai.thstatus" || method == "v.oai.rgbcfg" {
        foreignWrite(method)
      }
      if let err = o["error"] as? [String: Any], own {
        log("device error for \(method): \(err)")
      }
      return
    }
    if method == "v.oai.hid", let p = (o["params"] ?? o["p"]) as? [String: Any] {
      key(p["k"] as? String ?? "", p["act"] as? Int ?? 0)
    }
  }

  func foreignWrite(_ method: String) {
    guard config.reassert, !sessions.isEmpty else { return }
    reassertWork?.cancel()
    let w = DispatchWorkItem { [unowned self] in
      log("another host wrote \(method); re-applying")
      self.render(force: true)
    }
    reassertWork = w
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
  }

  // MARK: keys

  func key(_ k: String, _ act: Int) {
    if !(k.hasPrefix("ENC_C") && act == 2) { log("key \(k) act \(act)") }
    else if Date().timeIntervalSince(lastTickLog) > 2 { lastTickLog = Date(); log("dial \(k)") }
    if !k.isEmpty, !knownKeys.contains(k), !k.hasPrefix("ENC"), config.joystick[k] == nil, unmappedKeys.insert(k).inserted {
      log("unmapped key \(k): a joystick direction? Map it in config.json: \"joystick\": {\"\(k)\": \"left\"}")
    }
    if k == "ACT10" || k == "ACT11" { ptt.key(k, act); return }
    // ⚡ short: the app's own model picker (config.models), else /model.
    // ⚡ held 0.6 s or more: the app's fast mode switch, as on the Codex Micro.
    if k == "ACT06" && act == 1 { fastKeyDown = Date(); return }
    if k == "ACT06" && act == 0 {
      let held = fastKeyDown.map { Date().timeIntervalSince($0) } ?? 0
      fastKeyDown = nil
      if held >= 0.6 {
        modelSwitch.toggle(.fast) { [weak self] result in
          guard let self = self else { return }
          if case .switched(let c) = result { log("⚡ long: \(c)"); self.flashRing(c == "fast on" ? 0xFFD000 : 0x404040) }
          else { self.flashNoTarget() }
        }
        return
      }
      modelSwitch.toggle { [weak self] result in
        guard let self = self else { return }
        switch result {
        case .switched(let m):
          self.flashRing(m == config.models[1].label ? 0xC000FF : 0xFF6D00)
        case .notAttempted:
          // No usable picker: the session picks the other model with /model,
          // reading its own current model.
          if let t = self.target() {
            self.push(t, ["type": "model", "models": config.models.map { ["id": $0.id, "label": $0.label] }])
          } else {
            self.flashNoTarget()
          }
        case .unverified:
          self.flashNoTarget()   // a click happened; do not switch a second way
        }
      }
      return
    }
    if k.hasPrefix("AG0") && act != 1 { return }   // agent key released
    if k.count == 4, k.hasPrefix("AG0"), let slot = Int(k.suffix(1)), (0..<6).contains(slot), act == 1 {
      selectSlot(slot)
      return
    }
    // ACT09: the current project in Claude Projects.
    if k == "ACT09" && config.projectKey {
      if act == 1 {
        if let id = currentProjectId() { openProject(id) } else { flashNoTarget() }
      }
      return
    }
    if let dir = config.joystick[k] {
      guard act == 1 else { return }
      switch dir {
      case "left": stepSession(-1)
      case "right": stepSession(1)
      case "up": stepProject(-1)
      case "down": stepProject(1)
      default: break
      }
      return
    }
    if (k == "ACT07" || k == "ACT08") && act == 1 {
      // ✓ / ✕ answer only the question of the session the app shows: a press
      // never allows a call the person cannot see.
      if let t = target(), let w = t.decisionWaiter {
        t.decisionWaiter = nil
        log("-> \(t.id.prefix(8)): \(k == "ACT07" ? "approve" : "reject")")
        w.respond(["decision": k == "ACT07" ? "approve" : "reject"])
        return
      }
      // Another session is asking: open it with its (orange) agent key first.
      // Do not fall through, or ✕ would stop the shown session's turn.
      if sessions.values.contains(where: { $0.decisionWaiter != nil }) { flashNoTarget(); return }
    }
    guard let target = target() else {
      // Nobody to act on yet: flash the ring red. Press an agent key or type
      // in a session to choose one.
      if act == 2 || act == 1 { flashNoTarget() }
      return
    }
    switch (k, act) {
    case ("ENC_CW", 2), ("ENC_CC", 2):
      // The firmware reports a turn to the right as ENC_CC: right raises effort.
      var dir = k == "ENC_CC" ? 1 : -1
      if config.dialInvert { dir = -dir }
      let cur = effortLevels.firstIndex(of: target.effort ?? "high") ?? 2
      let next = max(0, min(effortLevels.count - 1, cur + dir))
      target.effort = effortLevels[next]
      showEffort(target)
      effortWork[target.id]?.cancel()
      let tid = target.id
      let w = DispatchWorkItem { [unowned self, weak target] in
        self.effortWork[tid] = nil
        guard let t = target, let e = t.effort else { return }
        self.push(t, ["type": "effort", "level": e])
      }
      effortWork[target.id] = w
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
    case _ where k.hasPrefix("ENC") && act == 1:
      showEffort(target)
      push(target, ["type": "key", "key": k, "act": act])
    case _ where act == 1:
      push(target, ["type": "key", "key": k, "act": act])
    default: break
    }
  }

  /// Where the dial and command keys act: the session the app shows (the one
  /// a desktop client attached to last, or whose agent key was pressed last),
  /// else the one the person most recently typed in.
  func target() -> Session? {
    let shown = viewers.values.filter { sessions[$0.sid] != nil }
    if let v = shown.max(by: { $0.at < $1.at }) {
      // An agent key pressed after the last switch wins over the view.
      if let id = selectedId, let k = sessions[id], k.lastViewed > v.at { return k }
      return sessions[v.sid]
    }
    if let id = selectedId, let k = sessions[id] { return k }
    // The app shows a session this daemon does not know: act on nothing (for a
    // while; with no app client heard from in 10 min, fall back to typing).
    if let t = lastClientEvent, Date().timeIntervalSince(t) < 600 { return nil }
    return sessions.values.filter { $0.lastActive != .distantPast }.max { $0.lastActive < $1.lastActive }
  }

  /// Shows the session in the Claude app, as clicking it in the sidebar does.
  func openInApp(_ host: String) {
    openLink("claude://claude.ai/epitaxy/\(host)")
  }

  /// Opens a claude:// link in the Claude app.
  func openLink(_ link: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = [link]
    do { try p.run() } catch { log("open \(link) failed: \(error)") }
  }

  /// What an agent key does: that session becomes the dial's and ✓ / ✕'s
  /// target and the app shows it (a project thread's session: its thread).
  func selectSlot(_ slot: Int) {
    guard let s = sessions.values.first(where: { $0.slot == slot }) else { return }
    // A project chat's key opens the project; the dial and ✓ / ✕ stay where they were.
    if s.coordinator, let p = s.project {
      openProject(p.id)
      return
    }
    selectedId = s.id
    s.lastActive = Date()
    s.lastViewed = Date()
    if s.projectChild, config.openProjectThreads, let p = s.project, let t = p.thread {
      currentProject = (p.id, Date())
      openLink("claude://claude.ai/code/project/\(p.id)?thread=\(t)")
    } else if let h = s.host {
      openInApp(h)
    }
    if s.status == "unread" || s.status == "error" { s.status = "idle" }
    push(s, ["type": "select", "slot": slot])
    showEffort(s)
  }

  /// Joystick left / right: the session on the previous / next lit agent key.
  /// Flicks within 10 s go on from the key the last one chose (a project
  /// chat's key does not change the shown session).
  var lastStep: (slot: Int, at: Date)?
  func stepSession(_ d: Int) {
    let lit = sessions.values.compactMap { $0.slot }.sorted()
    guard !lit.isEmpty else { flashNoTarget(); return }
    let recent = lastStep.flatMap { Date().timeIntervalSince($0.at) < 10 ? $0.slot : nil }
    let from = recent ?? target()?.slot
    let i = from.flatMap { lit.firstIndex(of: $0) }
    let next = i.map { (($0 + d) % lit.count + lit.count) % lit.count } ?? (d > 0 ? 0 : lit.count - 1)
    lastStep = (lit[next], Date())
    selectSlot(lit[next])
  }

  /// The project the device acts on: the one it opened last or that of the
  /// project thread the app shows, whichever came later; else that of the
  /// newest project thread, else the first known project.
  func currentProjectId() -> String? {
    var shown: (id: String, at: Date)?
    if let t = target(), let p = t.project { shown = (p.id, max(t.lastViewed, t.lastActive)) }
    if let c = currentProject, let v = shown { return v.at > c.at ? v.id : c.id }
    if let c = currentProject ?? shown { return c.id }
    let newest = sessions.values.filter { $0.project != nil && !$0.coordinator }.max { activity($0) < activity($1) }
    return newest?.project?.id ?? projects.ordered().first?.id
  }

  /// Opens the project's chat in the Claude app; its answer counts as seen.
  func openProject(_ id: String) {
    currentProject = (id, Date())
    log("open project \(id) (\(projects.byId[id] ?? "?"))")
    openLink("claude://claude.ai/code/project/\(id)")
    if let c = sessions["chat:" + id], c.status == "unread" {
      c.status = "idle"
      assignSlots()
      render()
    }
  }

  /// Joystick up / down: the previous / next project, in name order.
  func stepProject(_ d: Int) {
    let list = projects.ordered()
    guard !list.isEmpty else { flashNoTarget(); return }
    let i = currentProjectId().flatMap { id in list.firstIndex { $0.id == id } }
    let next = i.map { (($0 + d) % list.count + list.count) % list.count } ?? (d > 0 ? 0 : list.count - 1)
    openProject(list[next].id)
  }

  var ringFlash: (color: Int, until: Date)?
  /// Shows a colour on the ring for a moment (the model a ⚡ press switched to).
  func flashRing(_ color: Int) {
    ringFlash = (color, Date().addingTimeInterval(1.5))
    render()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.55) { [weak self] in self?.render() }
  }

  var lastTickLog = Date.distantPast
  var fastKeyDown: Date?
  var noTargetUntil = Date.distantPast
  func flashNoTarget() {
    guard Date() > noTargetUntil else { return }
    noTargetUntil = Date().addingTimeInterval(0.7)
    render()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in self?.render() }
  }

  func showEffort(_ s: Session) {
    overlayLevel = effortLevels.firstIndex(of: s.effort ?? "high") ?? 2
    overlayUntil = Date().addingTimeInterval(1.6)
    render()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.65) { [weak self] in self?.render() }
  }

  // MARK: lighting

  /// What a session shows: a fresh "awaiting" keeps the previous look until
  /// it has lasted a moment, so asks that settle by themselves do not flash.
  func shown(_ s: Session) -> String {
    if s.status == "awaiting", let t = s.awaitingSince, Date().timeIntervalSince(t) < 1.2 { return "working" }
    return s.status
  }

  func light(for status: String, selected: Bool) -> Light {
    switch status {
    case "working": return Light(c: 0x304FFE, b: 1, e: 4, s: 0.4)
    case "awaiting": return Light(c: 0xFF6D00, b: 1, e: 4, s: 0.7)
    case "unread": return Light(c: 0x00FF4C, b: 1, e: 1, s: 0)
    case "error": return Light(c: 0xFF0033, b: 1, e: 1, s: 0)
    default: return Light(c: 0xFFFFFF, b: selected ? 1.0 : 0.5, e: 1, s: 0)
    }
  }

  func render(force: Bool = false) {
    guard device.state == .connected else { return }
    var keys = Array(repeating: Light(), count: 6)
    var ambient = Light()
    let target = self.target()
    if Date() < demoUntil {
      for (i, st) in ["working", "awaiting", "unread", "error", "idle"].enumerated() { keys[i] = light(for: st, selected: false) }
      ambient = Light(c: 0xFF6D00, b: 0.8, e: 6, s: 0.6)
    } else if Date() < noTargetUntil {
      ambient = Light(c: 0xFF0033, b: 0.9, e: 1, s: 0)
      for s in sessions.values { if let slot = s.slot { keys[slot] = light(for: shown(s), selected: false) } }
    } else if Date() < overlayUntil {
      // Effort gauge: keys 1..n lit in the level's color, ring the same.
      let color = effortColors[overlayLevel]
      for i in 0...overlayLevel { keys[i] = Light(c: color, b: 1, e: 1, s: 0) }
      ambient = Light(c: color, b: 0.25 + 0.75 * Double(overlayLevel) / 4, e: 1, s: 0)
    } else {
      for s in sessions.values { if let slot = s.slot { keys[slot] = light(for: shown(s), selected: s.id == target?.id) } }
      if sessions.values.contains(where: { shown($0) == "awaiting" }) {
        ambient = Light(c: 0xFF6D00, b: 0.8, e: 6, s: 0.6)
      } else if sessions.values.contains(where: { !$0.coordinator && ($0.status == "working" || $0.status == "awaiting") }) {
        // A project chat at work shows on its key only: it works often.
        ambient = Light(c: 0x304FFE, b: 0.6, e: 2, s: 0.4)
      }
    }
    if let f = ringFlash, Date() < f.until, Date() >= demoUntil { ambient = Light(c: f.color, b: 1, e: 1, s: 0) }
    let k = config.brightness
    keys = keys.map { Light(c: $0.c, b: $0.b * k, e: $0.e, s: $0.s) }
    ambient.b *= k
    if force || keys != lastKeys {
      let params = keys.enumerated().map { i, l in ["id": i, "c": l.c, "b": l.b, "e": l.e, "s": l.s, "sk": 0, "sa": 0] }
      if device.send("v.oai.thstatus", params) { lastKeys = keys }
    }
    if force || ambient != lastAmbient {
      let side: [String: Any] = ["e": ambient.e, "b": ambient.b, "s": ambient.s, "m": 0, "c": ambient.c]
      let off: [String: Any] = ["e": 0, "b": 0, "s": 0, "m": 0, "c": 0]
      if device.send("v.oai.rgbcfg", ["ambient": side, "keys": off]) { lastAmbient = ambient }
    }
  }

  func lightsOff() {
    let params = (0..<6).map { ["id": $0, "c": 0, "b": 0, "e": 0, "s": 0] }
    device.send("v.oai.thstatus", params)
    let off: [String: Any] = ["e": 0, "b": 0, "s": 0, "m": 0, "c": 0]
    device.send("v.oai.rgbcfg", ["ambient": off, "keys": off])
  }

  // MARK: sessions

  /// The six keys show the six sessions with the most recent activity (start,
  /// turn, prompt, opening it in the app). A key stays with its session until a
  /// newer one needs it; a session waiting for the person keeps its key.
  /// The app's own activity time when it has a record of the session (what
  /// its sidebar sorts by), else what this daemon saw.
  func activity(_ s: Session) -> Date {
    return max(app.byCli[s.id]?.activity ?? .distantPast, s.lastActivity, s.lastViewed)
  }

  func assignSlots() {
    for s in sessions.values {
      if let a = app.byCli[s.id] {
        if a.projectChild { s.projectChild = true }
        if !a.title.isEmpty { s.name = a.title }
        s.host = s.host ?? a.local
      }
      if s.projectChild {
        if app.byCli[s.id]?.title.isEmpty ?? true, let n = s.project?.name { s.name = "\(n) (project thread)" }
        // The thread in Claude Projects says what needs the person; its
        // session finishing a turn on this Mac is not news to light green.
        if s.status == "unread" { s.status = "idle" }
        // Its mod reads the project from the transcript once asked (mod 1.3.0).
        if s.project == nil, !s.projectAsked, modAtLeast(s, "1.3.0") {
          s.projectAsked = true
          push(s, ["type": "scan-project"])
        }
      }
    }
    // Waiting and working sessions first, then the newest of the rest; an idle
    // project thread's session only after every other idle session. A project
    // chat only while it works, waits or has an answer to read, and only
    // waiting ranks it ahead of idle sessions (it works often).
    func busy(_ s: Session) -> Int { s.status == "awaiting" ? 2 : s.status == "working" && !s.coordinator ? 1 : 0 }
    func own(_ s: Session) -> Int { s.projectChild && busy(s) == 0 ? 0 : 1 }
    let ranked = sessions.values
      .filter { app.byCli[$0.id]?.archived != true }
      .filter { !$0.coordinator || $0.status != "idle" }
      .sorted { (busy($0), own($0), activity($0)) > (busy($1), own($1), activity($1)) }
    let keep = Set(ranked.prefix(6).map { $0.id })
    for s in sessions.values where s.slot != nil && !keep.contains(s.id) { s.slot = nil }
    let used = Set(sessions.values.compactMap { $0.slot })
    var free = (0..<6).filter { !used.contains($0) }
    for s in ranked where keep.contains(s.id) && s.slot == nil {
      guard !free.isEmpty else { break }
      s.slot = free.removeFirst()
    }
  }

  func upsert(_ b: [String: Any]) -> Session? {
    guard let id = b["id"] as? String, !id.isEmpty else { return nil }
    let isNew = sessions[id] == nil
    let s = sessions[id] ?? Session(id: id, name: b["name"] as? String ?? id)
    if isNew {
      sessions[id] = s
      emptySince = nil
      log("session \(id.prefix(8)) registered (\(s.name))")
    }
    s.lastSeen = Date()
    if let n = b["name"] as? String, app.byCli[id] == nil { s.name = n }
    if let v = b["v"] as? String { s.version = v }
    if let h = b["host"] as? String, h.hasPrefix("local_") { s.host = h }
    if let p = b["project"] as? [String: Any], let pid = p["id"] as? String, pid.hasPrefix("chan_") {
      let thread = (p["thread"] as? String).flatMap { $0.hasPrefix("cmsg_") ? $0 : nil }
      let ref = ProjectRef(id: pid, thread: thread, name: p["name"] as? String)
      if ref != s.project { log("session \(id.prefix(8)) is project thread \(pid) \(thread ?? "?")") }
      s.project = ref
      s.projectChild = true
      projects.learn(pid, ref.name)
    }
    if let ms = b["startedAt"] as? Double {
      let started = Date(timeIntervalSince1970: ms / 1000)
      if started > s.lastActivity { s.lastActivity = started }
    }
    // A session that starts while the app shows it (opening a session that
    // was not running starts it): provisional until a client moves.
    // Only for a session process that has just started (new to a daemon that
    // has been up a while), not for a plugin reload or a daemon restart.
    if b["viewed"] as? String == "provisional", isNew, Date().timeIntervalSince(startedAt) > 30 {
      log("session \(id.prefix(8)) on screen at start")
      viewers["provisional"] = (id, Date())
      s.lastViewed = Date()
    }
    if let how = b["viewed"] as? String, how.hasPrefix("attach") {
      viewers["provisional"] = nil
      viewers["seed"] = nil
      let client = String(how.split(separator: ":").last ?? "app")
      log("session \(id.prefix(8)) shown by \(client)")
      knownClients.insert(client)
      lastClientEvent = Date()
      selectedId = nil
      viewers[client] = (id, Date())
      s.lastViewed = Date()
      s.lastActivity = Date()
      if s.status == "unread" || s.status == "error" { s.status = "idle" }
    }
    if let how = b["unviewed"] as? String {
      viewers["provisional"] = nil
      viewers["seed"] = nil
      let client = String(how.split(separator: ":").last ?? "app")
      log("session \(id.prefix(8)) no longer shown by \(client)")
      knownClients.insert(client)
      lastClientEvent = Date()
      selectedId = nil
      if viewers[client]?.sid == id { viewers[client] = nil }
      s.lastViewed = .distantPast
    }

    if let p = b["permission"] as? String { log("session \(id.prefix(8)) permission wait ended: \(p)") }
    if let o = b["origin"] as? String { log("session \(id.prefix(8)) prompt from \(o)\(b["active"] as? Bool == true ? " (person)" : "")") }
    if let e = b["effort"] as? String, effortLevels.contains(e), effortWork[id] == nil {
      s.effort = e
    }
    if let st = b["status"] as? String, ["idle", "working", "awaiting", "unread", "error"].contains(st), st != s.status {
      // A heartbeat only seeds a session the daemon did not know (it restarted);
      // it must not clear an unread mark the person has not seen.
      if isNew || !(b["heartbeat"] as? Bool ?? false) {
        log("session \(id.prefix(8)) \(s.status) -> \(st)")
        s.status = st
        if st != "idle" { s.lastActivity = Date() }
        if st == "awaiting" {
          s.awaitingSince = Date()
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) { [weak self] in self?.render() }
        } else {
          s.awaitingSince = nil
        }
      }
    }
    // Mod 0.1 also flagged every turn start (scheduled tasks included) as
    // the person's activity; only its prompt-submit flag counts.
    let legacyTurn = s.version == "?" && (b["status"] as? String) == "working"
    if b["active"] as? Bool == true && !legacyTurn { s.lastActive = Date(); s.lastActivity = Date() }
    assignSlots()
    render()
    return s
  }

  func remove(_ id: String) {
    guard let s = sessions.removeValue(forKey: id) else { return }
    log(s.coordinator ? "project chat \(s.name) no longer listed" : "session \(id.prefix(8)) ended")
    if let w = s.waiter { w.respond(["events": [], "ended": true]) }
    s.waiterTimer?.cancel()
    if selectedId == id { selectedId = nil }
    for (c, v) in viewers where v.sid == id { viewers[c] = nil }
    // Without a session on this Mac nothing lists the project chats any more.
    if !sessions.values.contains(where: { !$0.coordinator }) {
      sessions = sessions.filter { !$0.value.coordinator }
      if emptySince == nil { emptySince = Date() }
    }
    assignSlots()
    render()
  }

  func push(_ s: Session, _ event: [String: Any]) {
    if event["type"] as? String != "agents" { log("-> \(s.id.prefix(8)): \(jsonString(event))") }
    s.events.append(event)
    if s.events.count > 50 { s.events.removeFirst(s.events.count - 50) }
    flush(s)
  }

  func flush(_ s: Session) {
    guard let w = s.waiter, !s.events.isEmpty else { return }
    s.waiter = nil
    s.waiterTimer?.cancel()
    w.respond(["events": s.events])
    s.events = []
  }

  func tick() {
    let now = Date()
    for s in sessions.values where !s.coordinator && s.waiter == nil && now.timeIntervalSince(s.lastSeen) > config.sessionTimeout {
      log("session \(s.id.prefix(8)) timed out")
      remove(s.id)
    }
    // Project chats: gone from the listings for 2.5 min, or an answer
    // nobody opened for 30 min (read elsewhere, as likely as not).
    for s in sessions.values where s.coordinator {
      if now.timeIntervalSince(s.lastSeen) > 150 { remove(s.id) }
      else if s.status == "unread", now.timeIntervalSince(s.lastActivity) > 1800 { s.status = "idle"; assignSlots(); render() }
    }
    if let since = emptySince, now.timeIntervalSince(since) > config.idleExitMinutes * 60 {
      log("no sessions for \(Int(config.idleExitMinutes)) min; exiting")
      ptt.release()
      lightsOff()
      exit(0)
    }
  }

  // MARK: project chats

  /// A project chat is its project's coordinator, a cloud session: nothing on
  /// this Mac reports it. ListAgents, called by a session's mod, lists the
  /// person's other sessions, cloud ones too where Remote Control is connected
  /// (a project thread's session on this Mac has it). Every 30 s one session
  /// lists them (one whose listing showed cloud sessions before, else a project
  /// thread's, else the newest); one whose listing showed none is asked again
  /// after 10 min at the earliest. Without such a session nothing changes.
  func pollProjectChats() {
    guard config.projectChats else { return }
    let now = Date()
    func ready(_ s: Session) -> Bool {
      guard !s.coordinator, s.waiter != nil, modAtLeast(s, "1.3.0") else { return false }
      guard let l = s.listing else { return true }
      return l.cloud || now.timeIntervalSince(l.at) > 600
    }
    func rank(_ s: Session) -> (Int, Int, Date) { (s.listing?.cloud == true ? 1 : 0, s.projectChild ? 1 : 0, activity(s)) }
    guard let s = sessions.values.filter(ready).max(by: { rank($0) < rank($1) }) else { return }
    s.listing = (now, s.listing?.cloud ?? false)
    push(s, ["type": "agents"])
  }

  /// letters and digits only, lower case: "Garden Plans" -> "gardenplans"
  func squash(_ t: String) -> String { String(t.lowercased().filter { $0.isLetter || $0.isNumber }) }

  /// The known project whose coordinator a listed session is, from its name
  /// (as the app titles it: `Project coordinator ("Garden Plans")`).
  func chatProject(_ name: String) -> String? {
    let n = squash(name)
    guard n.contains("coordinator") else { return nil }
    let hits = projects.byId.filter { !squash($0.value).isEmpty && n.contains(squash($0.value)) }
    return hits.max { squash($0.value).count < squash($1.value).count }?.key
  }

  /// working / awaiting / idle from the status a listing shows; the words are
  /// a guess until a listing on the Mac shows them (each is logged once).
  func chatStatus(_ raw: String) -> String {
    let r = raw.lowercased()
    if ["requires", "action", "block", "wait", "input", "permission", "needs"].contains(where: { r.contains($0) }) { return "awaiting" }
    if ["run", "work", "busy", "active", "think"].contains(where: { r.contains($0) }) { return "working" }
    return "idle"
  }

  /// What a session's ListAgents call showed: {id, sections: [{kind, rows:
  /// [{name, id, type, status}]}]} or {id, error}.
  func noteAgents(_ b: [String: Any]) {
    guard let sid = b["id"] as? String, let lister = sessions[sid] else { return }
    let now = Date()
    if let err = b["error"] as? String {
      lister.listing = (now, false)
      log("project chats: \(sid.prefix(8)) could not list sessions: \(err)")
      return
    }
    var cloud = false
    var chats: [String: String] = [:]   // project id -> status as listed
    for sec in b["sections"] as? [[String: Any]] ?? [] {
      let kind = sec["kind"] as? String ?? "?"
      let rows = sec["rows"] as? [[String: Any]] ?? []
      if seenListing.insert("kind:" + kind).inserted {
        let sample = rows.prefix(3).map { $0["name"] as? String ?? "?" }.joined(separator: " | ")
        log("project chats: listing section '\(kind)', \(rows.count) rows, e.g. \(sample)")
      }
      let k = kind.lowercased()
      if k.contains("cloud") || k.contains("remote") { cloud = true }
      for r in rows {
        let raw = r["status"] as? String ?? ""
        if seenListing.insert("status:\(kind):\(raw)").inserted { log("project chats: status '\(raw)' in '\(kind)'") }
        guard let pid = chatProject(r["name"] as? String ?? "") else { continue }
        cloud = true
        chats[pid] = raw
      }
    }
    if lister.listing?.cloud != cloud { log("project chats: \(sid.prefix(8)) \(cloud ? "sees" : "does not see") cloud sessions") }
    lister.listing = (now, cloud)
    for (pid, raw) in chats { noteChat(pid, raw, now) }
    assignSlots()
    render()
  }

  /// A project chat that works or waits shows so on a key; one whose turn
  /// ended has an answer to read (green) until its key or the projects key
  /// opens it.
  func noteChat(_ pid: String, _ raw: String, _ now: Date) {
    let id = "chat:" + pid
    let name = projects.byId[pid] ?? pid
    let s: Session
    if let old = sessions[id] {
      s = old
    } else {
      s = Session(id: id, name: "\(name) (project chat)")
      s.coordinator = true
      s.version = "chat"
      s.project = ProjectRef(id: pid, thread: nil, name: name)
      sessions[id] = s
    }
    s.lastSeen = now
    let listed = chatStatus(raw)
    let was = s.status
    let next = listed == "idle" && (was == "working" || was == "awaiting" || was == "unread") ? "unread" : listed
    if raw != s.chatStatus || next != was { log("project chat \(name): '\(raw)' \(was) -> \(next)") }
    s.chatStatus = raw
    guard next != was else { return }
    s.status = next
    if next != "idle" { s.lastActivity = now }
    s.awaitingSince = next == "awaiting" ? now : nil
  }

  func stateJSON() -> [String: Any] {
    [
      "device": device.state.rawValue,
      "deviceStatus": deviceInfo,
      "daemon": daemonVersion,
      "selected": nn(selectedId),
      "currentProject": nn(currentProject?.id),
      "projects": projects.ordered().map { ["id": $0.id, "name": $0.name] },
      "joystick": config.joystick,
      "target": nn(target()?.id),
      "sessions": sessions.values.sorted { ($0.slot ?? 9) < ($1.slot ?? 9) }.map(sessionJSON),
    ]
  }

  func sessionJSON(_ s: Session) -> [String: Any] {
    let now = Date()
    var d: [String: Any] = [
      "id": s.id, "name": s.name, "status": s.status, "effort": nn(s.effort),
      "slot": nn(s.slot), "secondsSinceSeen": Int(now.timeIntervalSince(s.lastSeen)),
      "polling": s.waiter != nil, "v": s.version, "host": nn(s.host),
      "archived": app.byCli[s.id]?.archived ?? false,
      "projectChild": s.projectChild,
    ]
    let act = activity(s)
    d["activityAgo"] = act == .distantPast ? -1 : Int(now.timeIntervalSince(act))
    d["viewedAgo"] = s.lastViewed == .distantPast ? -1 : Int(now.timeIntervalSince(s.lastViewed))
    if let p = s.project { d["project"] = ["id": p.id, "thread": nn(p.thread), "name": nn(p.name)] as [String: Any] }
    if s.coordinator { d["projectChat"] = true; d["chatStatus"] = s.chatStatus }
    if let l = s.listing { d["listing"] = ["secondsAgo": Int(now.timeIntervalSince(l.at)), "cloud": l.cloud] as [String: Any] }
    return d
  }

  // MARK: HTTP routes

  func handle(_ req: Request, _ conn: Conn) {
    switch (req.method, req.path) {
    case ("GET", "/state"):
      conn.respond(stateJSON())
    case ("POST", "/session"):
      if let s = upsert(req.json) { conn.respond(["ok": true, "slot": nn(s.slot), "effort": nn(s.effort)]) }
      else { conn.respond(["ok": false], status: 400) }
    case ("POST", "/session/end"):
      if let id = req.json["id"] as? String { remove(id) }
      conn.respond(["ok": true])
    case ("POST", "/agents"):
      noteAgents(req.json)
      conn.respond(["ok": true])
    case ("GET", "/decision"):
      guard let id = req.query["id"], let s = sessions[id] else { conn.respond(["decision": NSNull()]); return }
      if let old = s.decisionWaiter { old.respond(["decision": NSNull()]) }
      s.decisionWaiter = conn
      conn.onClose = { [weak s] in if s?.decisionWaiter === conn { s?.decisionWaiter = nil } }
      let timeout = min(max(Double(req.query["timeout"] ?? "2") ?? 2, 0.5), 10)
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak s] in
        if s?.decisionWaiter === conn { s?.decisionWaiter = nil }
        conn.respond(["decision": NSNull()])
      }
    case ("GET", "/events"):
      guard let id = req.query["id"], let s = sessions[id] else {
        conn.respond(["events": [], "unknown": true]); return
      }
      s.lastSeen = Date()
      if let old = s.waiter { old.respond(["events": []]) }
      s.waiterTimer?.cancel()
      s.waiter = conn
      conn.onClose = { [weak s] in if s?.waiter === conn { s?.waiter = nil; s?.lastSeen = Date() } }
      let timeout = min(max(Double(req.query["timeout"] ?? "20") ?? 20, 1), 55)
      let t = DispatchWorkItem { [weak s] in
        guard let s = s else { conn.respond(["events": []]); return }
        guard s.waiter === conn else { return }
        s.waiter = nil
        s.lastSeen = Date()
        conn.respond(["events": []])
      }
      s.waiterTimer = t
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: t)
      flush(s)
    case ("POST", "/demo"):
      demo()
      conn.respond(["ok": true])
    case ("POST", "/stop"):
      conn.respond(["ok": true])
      ptt.release()
      lightsOff()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
    default:
      conn.respond(["error": "not found"], status: 404)
    }
  }

  /// A six-second test pattern drawn over the real state (which keeps running).
  func demo() {
    demoUntil = Date().addingTimeInterval(6)
    render(force: true)
    DispatchQueue.main.asyncAfter(deadline: .now() + 6.05) { [weak self] in self?.render(force: true) }
  }
}

// MARK: - Minimal HTTP over a Unix socket

struct Request {
  var method = "", path = "", query: [String: String] = [:], body = Data()
  var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
}

final class Conn {
  let fd: Int32
  var buf = Data()
  var source: DispatchSourceRead?
  var closed = false
  var onClose: (() -> Void)?
  init(fd: Int32) { self.fd = fd }

  func respond(_ o: Any, status: Int = 200) {
    guard !closed else { return }
    let body = Array(jsonString(o).utf8)
    let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    let all = Array(head.utf8) + body
    var off = 0
    let deadline = Date().addingTimeInterval(2)
    while off < all.count && Date() < deadline {
      let n = all[off...].withUnsafeBufferPointer { Darwin.write(fd, $0.baseAddress, $0.count) }
      if n > 0 { off += n } else if n < 0 && errno != EAGAIN && errno != EINTR { break } else { usleep(1000) }
    }
    close()
  }

  func close() {
    guard !closed else { return }
    closed = true
    source?.cancel()
    onClose?()
    onClose = nil
  }
}

final class Server {
  let fd: Int32
  var acceptSource: DispatchSourceRead?
  var conns: [ObjectIdentifier: Conn] = [:]
  let handler: (Request, Conn) -> Void

  init?(path: String, handler: @escaping (Request, Conn) -> Void) {
    self.handler = handler
    fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    unlink(path)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { p in
      for (i, b) in bytes.enumerated() { p[i] = b }
      p[bytes.count] = 0
    }
    let ok = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard ok == 0, listen(fd, 32) == 0 else { log("bind/listen failed: \(errno)"); return nil }
    chmod(path, 0o600)
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    src.setEventHandler { [unowned self] in self.accept() }
    src.resume()
    acceptSource = src
  }

  private func accept() {
    while true {
      let c = Darwin.accept(fd, nil, nil)
      if c < 0 { return }
      _ = fcntl(c, F_SETFL, O_NONBLOCK)
      var one: Int32 = 1
      setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
      let conn = Conn(fd: c)
      let key = ObjectIdentifier(conn)
      conns[key] = conn
      let src = DispatchSource.makeReadSource(fileDescriptor: c, queue: .main)
      conn.source = src
      var parsed = false
      src.setEventHandler { [unowned self] in
        var tmp = [UInt8](repeating: 0, count: 8192)
        let n = Darwin.read(c, &tmp, tmp.count)
        if n <= 0 { if n == 0 || (errno != EAGAIN && errno != EINTR) { conn.close() }; return }
        if parsed { return }
        conn.buf.append(contentsOf: tmp[0..<n])
        if conn.buf.count > 1_000_000 { conn.respond(["error": "too large"], status: 413); return }
        if let req = Server.parse(conn.buf) { parsed = true; self.handler(req, conn) }
      }
      src.setCancelHandler { [unowned self] in Darwin.close(c); self.conns[key] = nil }
      src.resume()
    }
  }

  static func parse(_ data: Data) -> Request? {
    guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    guard let head = String(data: data[..<sep.lowerBound], encoding: .utf8) else { return nil }
    let lines = head.components(separatedBy: "\r\n")
    let parts = lines.first?.split(separator: " ") ?? []
    guard parts.count >= 2 else { return nil }
    var req = Request()
    req.method = String(parts[0]).uppercased()
    let target = String(parts[1])
    let comps = URLComponents(string: "http://x" + target)
    req.path = comps?.path ?? target
    for item in comps?.queryItems ?? [] { req.query[item.name] = item.value ?? "" }
    var length = 0
    for l in lines.dropFirst() {
      let kv = l.split(separator: ":", maxSplits: 1)
      if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
        length = Int(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
      }
    }
    let bodyStart = sep.upperBound
    guard data.count - bodyStart >= length else { return nil }
    req.body = data[bodyStart..<(bodyStart + length)]
    return req
  }
}

// MARK: - Client side (ensure, status, stop)

func request(_ method: String, _ path: String, body: String? = nil, timeout: Int = 3) -> String? {
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  guard fd >= 0 else { return nil }
  defer { close(fd) }
  var tv = timeval(tv_sec: timeout, tv_usec: 0)
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  var addr = sockaddr_un()
  addr.sun_family = sa_family_t(AF_UNIX)
  let bytes = Array(socketPath.utf8)
  withUnsafeMutableBytes(of: &addr.sun_path) { p in
    for (i, b) in bytes.enumerated() { p[i] = b }
    p[bytes.count] = 0
  }
  let ok = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
  }
  guard ok == 0 else { return nil }
  let b = body ?? ""
  let msg = "\(method) \(path) HTTP/1.1\r\nHost: cmicrod\r\nContent-Type: application/json\r\nContent-Length: \(b.utf8.count)\r\nConnection: close\r\n\r\n\(b)"
  _ = msg.withCString { write(fd, $0, strlen($0)) }
  var out = Data()
  var tmp = [UInt8](repeating: 0, count: 8192)
  while true {
    let n = read(fd, &tmp, tmp.count)
    if n <= 0 { break }
    out.append(contentsOf: tmp[0..<n])
  }
  guard let s = String(data: out, encoding: .utf8), let r = s.range(of: "\r\n\r\n") else { return nil }
  return String(s[r.upperBound...])
}

func ensure() -> Int32 {
  if let st = request("GET", "/state") {
    // A daemon started from a context without HID access never gets it, and
    // an older one (the plugin was updated) lacks what newer mods ask for:
    // replace it with one started from here. Never a newer one, or sessions
    // still on the old mod and those on the new would take turns replacing it.
    let denied = st.contains("\"device\":\"permission_required\"")
    var running = ""
    if let r = st.range(of: "\"daemon\":\""), let end = st[r.upperBound...].firstIndex(of: "\"") {
      running = String(st[r.upperBound..<end])
    }
    let older = running.isEmpty || running.compare(daemonVersion, options: .numeric) == .orderedAscending
    guard denied || older else { print("running"); return 0 }
    if older { print("replacing daemon \(running.isEmpty ? "before 1.3.0" : running) with \(daemonVersion)") }
    _ = request("POST", "/stop")
    usleep(500_000)
  }
  try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
  let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
  var attr: posix_spawnattr_t?
  posix_spawnattr_init(&attr)
  posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
  var actions: posix_spawn_file_actions_t?
  posix_spawn_file_actions_init(&actions)
  posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
  posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
  posix_spawn_file_actions_addopen(&actions, 2, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
  var pid: pid_t = 0
  let argv: [UnsafeMutablePointer<CChar>?] = [strdup(exe), strdup("serve"), nil]
  let rc = posix_spawn(&pid, exe, &actions, &attr, argv, environ)
  posix_spawn_file_actions_destroy(&actions)
  posix_spawnattr_destroy(&attr)
  guard rc == 0 else { print("spawn failed: \(rc)"); return 1 }
  for _ in 0..<40 {
    usleep(100_000)
    if request("GET", "/state") != nil { print("started \(pid)"); return 0 }
  }
  print("daemon did not answer; see \(logPath)")
  return 1
}

// MARK: - Main

let command = CommandLine.arguments.dropFirst().first ?? "status"
switch command {
case "serve":
  try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
  // Keep the log small: start over once it passes 2 MB (one old copy kept).
  if let size = (try? FileManager.default.attributesOfItem(atPath: logPath))?[.size] as? Int, size > 2_000_000 {
    try? FileManager.default.removeItem(atPath: logPath + ".1")
    try? FileManager.default.moveItem(atPath: logPath, toPath: logPath + ".1")
    FileManager.default.createFile(atPath: logPath, contents: nil)
    freopen(logPath, "a", stderr)
  }
  let lock = open(lockPath, O_CREAT | O_RDWR, 0o600)
  if lock < 0 || flock(lock, LOCK_EX | LOCK_NB) != 0 { log("another cmicrod holds the lock"); exit(0) }
  signal(SIGPIPE, SIG_IGN)
  let hub = Hub()
  guard let server = Server(path: socketPath, handler: { hub.handle($0, $1) }) else { exit(1) }
  _ = server
  let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
  signal(SIGTERM, SIG_IGN)
  term.setEventHandler { hub.ptt.release(); hub.lightsOff(); exit(0) }
  term.resume()
  log("cmicrod serving on \(socketPath)")
  hub.start()
  RunLoop.main.run()
case "ensure":
  exit(ensure())
case "status":
  if let s = request("GET", "/state") { print(s) } else { print("not running"); exit(1) }
case "stop":
  print(request("POST", "/stop") ?? "not running")
case "demo":
  if ensure() != 0 { exit(1) }
  print(request("POST", "/demo") ?? "no answer")
default:
  print("usage: cmicrod serve|ensure|status|stop|demo")
  exit(2)
}
