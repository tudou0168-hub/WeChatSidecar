import AppKit
import ApplicationServices
import ScreenCaptureKit

typealias Sink = @convention(c) (UnsafePointer<CChar>) -> Void

struct Snapshot: Encodable {
  var status: String
  var source: String
  var window: UInt32
  var revision: Int
  var dock: String
  var result: Readout?
}
struct Target {
  let id: CGWindowID
  let frame: CGRect  // AppKit points, origin bottom left of main display
}

enum WeChatWindow {
  static let bundle = "com.tencent.xinWeChat"
  static func current() -> Target? {
    guard
      let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first(
        where: { !$0.isHidden }),
      let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
        as? [[String: Any]],
      let top = NSScreen.screens.first?.frame.maxY
    else { return nil }
    for row in list
    where row[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier
      && row[kCGWindowLayer as String] as? Int == 0
    {
      guard let raw = row[kCGWindowBounds as String] as? [String: Any],
        var r = CGRect(dictionaryRepresentation: raw as CFDictionary),
        let id = row[kCGWindowNumber as String] as? CGWindowID
      else { continue }
      // Do not select a conversation behind a modal dialog.
      if r.width < 340 || r.height < 300 { return nil }
      r.origin.y = top - r.maxY
      return Target(id: id, frame: r)
    }
    return nil
  }
  static func fetch(_ id: CGWindowID, completion: @escaping (SCWindow?) -> Void) {
    SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, _ in
      let w = content?.windows.first {
        $0.windowID == id && $0.owningApplication?.bundleIdentifier == bundle
      }
      DispatchQueue.main.async { completion(w) }
    }
  }
  static func capture(_ window: SCWindow, size: CGSize, done: @escaping (CGImage?) -> Void) {
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let config = SCStreamConfiguration()
    let scale = min(2.0, 3200 / max(size.width, size.height))
    config.width = Int(size.width * scale)
    config.height = Int(size.height * scale)
    config.ignoreShadowsSingleWindow = true
    config.showsCursor = false
    SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { img, _ in
      DispatchQueue.main.async { done(img) }
    }
  }
}
final class DemoView: NSView {
  var selected = 0
  var current: CGImage = Sample.image(0)
  var changed: ((Int) -> Void)?
  override var isFlipped: Bool { true }
  override func draw(_ dirtyRect: NSRect) {
    NSImage(cgImage: current, size: bounds.size).draw(in: bounds)
  }
  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    if p.x < 248 && p.y >= 60 && p.y < 252 { changed?(Int((p.y - 60) / 64)) }
  }
  func select(_ i: Int) {
    selected = i
    current = Sample.image(i)
    needsDisplay = true
  }
}

final class Controller {
  static let shared = Controller()
  weak var panel: NSWindow?
  var sink: Sink?
  var demo: NSWindow?
  var mode = "idle", state = "", dock = "free"
  var tick: Timer?
  var epoch = 0, revision = 0, left = -1, bottom = 148
  var panelHome: CGRect?
  var id: UInt32 = 0
  var window: SCWindow?
  var busy = false
  var due = 0.0
  var header: Int?
  var content: Int?
  var pending: Int?
  var result: Readout?
  var candidate: (top: Int, lines: Int, read: Readout)?
  var lastSize = CGSize.zero
  var preferLeft = false
  var hasBound = false
  var isLocked = false
  var screenLockObservers: [NSObjectProtocol] = []
  init() {
    for flag in [true, false] {
      let name = flag ? "com.apple.screenIsLocked" : "com.apple.screenIsUnlocked"
      screenLockObservers.append(
        DistributedNotificationCenter.default().addObserver(
          forName: Notification.Name(name), object: nil, queue: .main
        ) { [weak self] _ in
          guard let self else { return }
          self.isLocked = flag
          if flag && self.mode != "idle" { self.stop("locked") }
        })
    }
  }
  func push(_ status: String, _ read: Readout? = nil) {
    state = status
    result = read
    revision += 1
    let event = Snapshot(
      status: status, source: mode, window: id, revision: revision, dock: dock, result: read)
    guard let data = try? JSONEncoder().encode(event) else { return }
    String(decoding: data, as: UTF8.self).withCString { sink?($0) }
  }
  func invalidate() {
    epoch += 1
    candidate = nil
    busy = false
    due = 0
    header = nil
    content = nil
    pending = nil
    window = nil
    lastSize = .zero
  }
  func stop(_ message: String = "idle") {
    tick?.invalidate()
    tick = nil
    invalidate()
    mode = "idle"
    id = 0
    dock = "free"
    hasBound = false
    demo?.orderOut(nil)
    demo = nil
    panel?.level = .normal
    if let home = panelHome { panel?.setFrame(home, display: true) }
    panelHome = nil
    if let panel, !panel.isVisible { panel.orderFront(nil) }
    push(message)
  }
  func start(_ source: String) {
    stop()
    if source == "live" && !CGPreflightScreenCaptureAccess() {
      CGRequestScreenCaptureAccess()
      if !CGPreflightScreenCaptureAccess() {
        push("permission")
        return
      }
    }
    mode = source
    panelHome = panel?.frame
    if source == "sample" {
      let size = CGSize(width: 824, height: 606)
      let screen = panel?.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
      let frame = CGRect(
        x: max(screen.minX, screen.midX - 593), y: screen.midY - 303, width: size.width,
        height: size.height)
      let w = NSWindow(
        contentRect: frame, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered,
        defer: false)
      w.title = "模拟聊天 · 点击左侧客户切换"
      w.isReleasedWhenClosed = false
      let v = DemoView(frame: NSRect(origin: .zero, size: size))
      v.changed = { [weak self] i in self?.select(i) }
      w.contentView = v
      demo = w
      w.orderFront(nil)
    }
    push("waiting")
    let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.update() }
    RunLoop.main.add(timer, forMode: .common)
    tick = timer
    update()
  }
  func select(_ index: Int) {
    guard let v = demo?.contentView as? DemoView else { return }
    v.select(index)
    invalidate()
    push("scanning")
    update()
  }
  func position(_ r: CGRect) {
    guard let panel,
      let screen = NSScreen.screens.max(by: { $0.frame.overlap(r) < $1.frame.overlap(r) })
    else { return }
    let frame = Dock.frame(for: r, work: screen.visibleFrame, preferLeft: preferLeft)
    let side = frame.intersects(r) ? "overlay" : (frame.minX >= r.maxX ? "right" : "left")
    if panel.frame != frame { panel.setFrame(frame, display: true) }
    if panel.level != .floating && (mode == "live" || NSApp.isActive) { panel.level = .floating }
    if !panel.isVisible && !panel.isMiniaturized { panel.orderFront(nil) }
    if dock != side {
      dock = side
      push(state, result)
    }
  }
  func active() -> Bool {
    let p = NSWorkspace.shared.frontmostApplication
    return !isLocked
      && (p?.bundleIdentifier == WeChatWindow.bundle || p?.processIdentifier == getpid())
  }
  func update() {
    guard mode != "idle", let panel else { return }
    if panel.isMiniaturized {
      if state != "paused" {
        invalidate()
        push("paused")
      }
      return
    }
    if mode == "sample" {
      panel.level = NSApp.isActive ? .floating : .normal
    }
    if !active() && mode == "live" {
      if state != "paused" {
        invalidate()
        id = 0
        push("paused")
        panel.level = .normal
      }
      if hasBound && panel.isVisible { panel.orderOut(nil) }
      return
    }
    let target: Target
    if let demo {
      if !demo.isVisible || demo.isMiniaturized {
        stop()
        return
      }
      target = Target(id: UInt32(demo.windowNumber), frame: demo.frame)
    } else {
      guard let t = WeChatWindow.current() else {
        if state != "waiting" {
          invalidate()
          id = 0
          dock = "free"
          panel.level = .normal
          push("waiting")
        }
        if hasBound && NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() {
          panel.orderOut(nil)
        }
        return
      }
      target = t
    }
    hasBound = true
    if target.id != id || lastSize != target.frame.size {
      invalidate()
      id = target.id
      lastSize = target.frame.size
      push("scanning")
    }
    position(target.frame)
    guard !busy, ProcessInfo.processInfo.systemUptime >= due else { return }
    busy = true
    let e = epoch
    if let sample = demo?.contentView as? DemoView {
      analyze(sample.current, size: sample.bounds.size, token: e)
      return
    }
    if let window {
      WeChatWindow.capture(window, size: target.frame.size) { [weak self] img in
        guard let self, self.epoch == e else { return }
        guard let img else {
          self.failed()
          return
        }
        self.analyze(img, size: target.frame.size, token: e)
      }
    } else {
      WeChatWindow.fetch(id) { [weak self] win in
        guard let self, self.epoch == e else { return }
        guard let win else {
          self.failed()
          return
        }
        self.window = win
        self.busy = false
      }
    }
  }
  func failed() {
    invalidate()
    due = ProcessInfo.processInfo.systemUptime + 1.5
    push("failed")
  }
  func analyze(_ img: CGImage, size: CGSize, token: Int) {
    let crop = left
    let foot = bottom
    let prev = header
    let prior = content
    let stable = pending
    let isSample = mode == "sample"
    let saved = candidate
    DispatchQueue.global(qos: .userInitiated).async {
      autoreleasepool {
        let raster = Raster(img, size: size)
        let split = raster.split(crop)
        let end = raster.headerEnd(inset: split)
        let top = raster.fingerprint(x: split + 8, y: max(4, end - 53), end: end - 1)
        let lines = raster.fingerprint(x: split + 40, y: end + 3, end: raster.height - foot)
        let changed = prev != top || prior != lines
        // Drop stale UI on a header change, and await the next consistent frame.
        let wait = !isSample && top != prev && stable != top
        let confirming = saved?.top == top && saved?.lines == lines
        let read: Readout? =
          changed && !wait && !confirming
          ? try? VisionReader.read(img, raster: raster, inset: split, bottom: foot) : nil
        DispatchQueue.main.async {
          guard self.epoch == token else { return }
          self.busy = false
          guard isSample || (self.active() && WeChatWindow.current()?.id == self.id) else {
            self.update()
            return
          }
          self.due = ProcessInfo.processInfo.systemUptime + (wait ? 0.10 : (isSample ? 10 : 0.48))
          self.candidate = nil
          if wait {
            self.pending = top
            self.header = nil
            self.content = nil
            if self.state != "scanning" { self.push("scanning") }
            return
          }
          guard changed else { return }
          // A long OCR task may finish after the user changes conversations.
          // Never publish live text before a fresh frame confirms its origin.
          if !isSample && !confirming {
            guard let read else {
              self.failed()
              return
            }
            self.candidate = (top, lines, read)
            self.due = 0
            return
          }
          guard let read = confirming ? saved?.read : read else {
            self.failed()
            return
          }
          self.header = top
          self.content = lines
          self.pending = nil
          self.push(read.title.isEmpty ? "uncertain" : "reading", read)
        }
      }
    }
  }
}
extension CGRect {
  func overlap(_ other: CGRect) -> CGFloat {
    let r = intersection(other)
    return r.isNull ? 0 : r.width * r.height
  }
}

// All AppKit work runs on the main thread. Only JSON, never window pixels, crosses this boundary.
@_cdecl("sidecar_action")
public func action(
  _ handle: UnsafeMutableRawPointer, _ op: Int32, _ a: Int32, _ b: Int32,
  _ callback: @escaping @convention(c) (UnsafePointer<CChar>) -> Void
) {
  dispatchPrecondition(condition: .onQueue(.main))
  let controller = Controller.shared
  controller.panel = Unmanaged<NSWindow>.fromOpaque(handle).takeUnretainedValue()
  controller.sink = callback
  switch op {
  case 1: controller.start("live")
  case 2: controller.start("sample")
  case 3: controller.select(Int(a))
  case 4:
    controller.preferLeft.toggle()
    controller.update()
  case 5:
    controller.left = Int(a)
    controller.bottom = Int(b)
    controller.invalidate()
    if controller.mode != "idle" {
      controller.push("scanning")
      controller.update()
    }
  case 6:
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    {
      NSWorkspace.shared.open(url)
    }
  case 7:
    controller.invalidate()
    if controller.mode != "idle" {
      controller.push("scanning")
      controller.update()
    }
  case 8:
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      NSWorkspace.shared.open(url)
    }
  default: controller.stop()
  }
}

// MARK: - Safe one-click fill

private struct FillResult {
  let status: String
  let message: String
  let diagnostic: String
}

private struct AXFetch {
  let code: AXError
  let value: CFTypeRef?
}

private struct FillCandidate {
  let element: AXUIElement
  let role: String
  let frame: CGRect
  let score: Double
}

enum InputOCRClass: Equatable {
  case empty
  case content(String)
}

private enum Readback {
  case matched
  case empty
  case mismatch
  case unknown
}

// Pure helpers kept internal so FillCheck.swift can test them offline.
func fillNormalize(_ text: String) -> String {
  let drop = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
  return String(
    text.unicodeScalars.filter { !drop.contains($0) }.map(Character.init)
  )
}

func fillLooksLikePlaceholder(_ text: String, placeholder: String) -> Bool {
  let n = fillNormalize(text)
  let p = fillNormalize(placeholder)
  guard !n.isEmpty else { return true }
  if !p.isEmpty {
    return n == p || p.contains(n) || n.contains(p)
  }
  let phrases = [
    "输入消息", "发送消息", "输入内容", "输入文字", "按住说话", "说点什么", "聊点什么", "输入",
  ]
  return phrases.contains { n == $0 || (n.hasPrefix($0) && n.count <= $0.count + 4) }
}

func classifyInputOCR(_ texts: [String], placeholder: String) -> InputOCRClass {
  let cleaned = texts.map(normalizedTitle).filter { !$0.isEmpty }
  if cleaned.isEmpty { return .empty }
  if cleaned.allSatisfy({ fillLooksLikePlaceholder($0, placeholder: placeholder) }) {
    return .empty
  }
  return .content(cleaned.joined(separator: " "))
}

func fillOCRMatches(_ recognized: String, _ expected: String) -> Bool {
  let a = fillNormalize(recognized)
  let b = fillNormalize(expected)
  return !a.isEmpty && !b.isEmpty && a == b
}

func canDirectType(_ text: String) -> Bool {
  !text.isEmpty
    && text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
}

private func axErrorName(_ code: AXError) -> String {
  switch code.rawValue {
  case 0: return "ok"
  case -25200: return "failure(-25200)"
  case -25201: return "illegalArgument(-25201)"
  case -25202: return "invalidUIElement(-25202)"
  case -25204: return "cannotComplete(-25204)"
  case -25205: return "attributeUnsupported(-25205)"
  case -25206: return "actionUnsupported(-25206)"
  case -25211: return "apiDisabled(-25211)"
  case -25212: return "noValue(-25212)"
  case -25213: return "parameterizedAttributeUnsupported(-25213)"
  default: return "AX(\(code.rawValue))"
  }
}

private func axFetch(_ element: AXUIElement, _ attribute: String) -> AXFetch {
  var raw: CFTypeRef?
  let code = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
  return AXFetch(code: code, value: raw)
}

private func axElementList(_ value: CFTypeRef?) -> [AXUIElement] {
  guard let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
  let array = value as! CFArray
  var result: [AXUIElement] = []
  for i in 0..<CFArrayGetCount(array) {
    guard let raw = CFArrayGetValueAtIndex(array, i) else { continue }
    let item = unsafeBitCast(raw, to: CFTypeRef.self)
    if CFGetTypeID(item) == AXUIElementGetTypeID() {
      result.append(unsafeBitCast(raw, to: AXUIElement.self))
    }
  }
  return result
}

private func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
  var value: CFTypeRef?
  let code = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
  return code == .success ? value : nil
}

private func axText(_ element: AXUIElement, _ attribute: String) -> String? {
  axValue(element, attribute) as? String
}

private func axElement(_ value: CFTypeRef?) -> AXUIElement? {
  guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
  return (value as! AXUIElement)
}

private func axParentWindow(_ element: AXUIElement) -> AXUIElement? {
  var current = element
  for _ in 0..<12 {
    if axText(current, kAXRoleAttribute) == "AXWindow" { return current }
    guard let parent = axElement(axValue(current, kAXParentAttribute)) else { return nil }
    current = parent
  }
  return nil
}

private func axFrame(_ element: AXUIElement) -> CGRect? {
  guard let pv = axValue(element, kAXPositionAttribute),
    let sv = axValue(element, kAXSizeAttribute),
    CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID()
  else { return nil }
  var point = CGPoint.zero
  var size = CGSize.zero
  guard AXValueGetValue(pv as! AXValue, .cgPoint, &point),
    AXValueGetValue(sv as! AXValue, .cgSize, &size)
  else { return nil }
  return CGRect(origin: point, size: size)
}

private func normalizedTitle(_ text: String) -> String {
  text.replacingOccurrences(of: "\n", with: " ")
    .replacingOccurrences(of: "\r", with: " ")
    .trimmingCharacters(in: .whitespacesAndNewlines)
}

// Re-read the latest WeChat frame right before filling so a stale UI snapshot
// can never place a reply into a conversation the user just switched away from.
private func freshCustomerTitle(_ completion: @escaping (String?) -> Void) {
  guard let target = WeChatWindow.current() else {
    completion(nil)
    return
  }
  WeChatWindow.fetch(target.id) { win in
    guard let win else {
      completion(nil)
      return
    }
    WeChatWindow.capture(win, size: target.frame.size) { img in
      guard let img else {
        completion(nil)
        return
      }
      let left = Controller.shared.left
      let foot = Controller.shared.bottom
      DispatchQueue.global(qos: .userInitiated).async {
        let raster = Raster(img, size: target.frame.size)
        let split = raster.split(left)
        guard let read = try? VisionReader.read(img, raster: raster, inset: split, bottom: foot),
          read.confidence >= 0.55
        else {
          DispatchQueue.main.async { completion(nil) }
          return
        }
        let title = normalizedTitle(read.title)
        DispatchQueue.main.async { completion(title) }
      }
    }
  }
}

private func fillCallback(
  _ status: String, _ message: String, _ diagnostic: String = "", _ sink: Sink
) {
  var payload: [String: String] = ["status": status, "message": message]
  if !diagnostic.isEmpty { payload["diagnostic"] = diagnostic }
  guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
  String(decoding: data, as: UTF8.self).withCString { sink($0) }
}

private func axFrameMatches(_ ax: CGRect, _ appKit: CGRect) -> Bool {
  let height = NSScreen.screens.first?.frame.maxY ?? 0
  let converted = CGRect(
    x: ax.minX, y: height - ax.maxY, width: ax.width, height: ax.height)
  return abs(converted.minX - appKit.minX) < 48
    && abs(converted.minY - appKit.minY) < 48
    && abs(converted.width - appKit.width) < 64
    && abs(converted.height - appKit.height) < 64
}

private func locateWindow(
  _ app: AXUIElement, _ target: Target
) -> (window: AXUIElement?, diagnostic: String) {
  _ = AXUIElementSetMessagingTimeout(app, 0.25)
  var labels: [String] = []
  var match: AXUIElement?
  func consider(_ raw: CFTypeRef?, _ label: String) {
    guard match == nil, let element = axElement(raw) else { return }
    _ = AXUIElementSetMessagingTimeout(element, 0.25)
    guard let frame = axFrame(element) else {
      labels.append("\(label)=noFrame")
      return
    }
    if axFrameMatches(frame, target.frame) {
      match = element
      labels.append("\(label)=match")
    } else {
      labels.append("\(label)=mismatch")
    }
  }
  consider(axFetch(app, kAXFocusedWindowAttribute).value, "focused")
  consider(axFetch(app, kAXMainWindowAttribute).value, "main")
  let windows = axFetch(app, kAXWindowsAttribute)
  if windows.code == .success {
    let list = axElementList(windows.value)
    labels.append("windows=\(list.count)")
    for (i, w) in list.enumerated() { consider(w, "w\(i)") }
  } else {
    labels.append("windows=\(axErrorName(windows.code))")
  }
  return (match, labels.joined(separator: ","))
}

private func isSearchLike(_ subrole: String, _ placeholder: String, _ title: String) -> Bool {
  let p = placeholder.lowercased()
  let t = title.lowercased()
  return subrole == "AXSearchField"
    || placeholder.contains("搜") || placeholder.contains("查找")
    || p.contains("search") || t.contains("搜") || t.contains("查找") || t.contains("search")
}

private func isPlausibleInputFrame(_ frame: CGRect, _ window: CGRect) -> Bool {
  guard frame.width >= 90, frame.height >= 16, frame.height <= window.height * 0.55 else {
    return false
  }
  guard window.insetBy(dx: -4, dy: -4).contains(
    CGPoint(x: frame.midX, y: frame.midY))
  else { return false }
  return frame.midY > window.minY + window.height * 0.48
    && frame.midX > window.minX + window.width * 0.18
}

private func collectInputs(
  root: AXUIElement, windowFrame: CGRect, focused: AXUIElement?
) -> [FillCandidate] {
  var found: [FillCandidate] = []
  var visited = 0
  func walk(_ element: AXUIElement, depth: Int) {
    guard depth <= 12, visited < 500 else { return }
    visited += 1
    _ = AXUIElementSetMessagingTimeout(element, 0.25)
    let role = axText(element, kAXRoleAttribute) ?? ""
    if let frame = axFrame(element), isPlausibleInputFrame(frame, windowFrame),
      role == "AXTextArea" || role == "AXTextField"
    {
      let subrole = axText(element, kAXSubroleAttribute) ?? ""
      let placeholder = axText(element, kAXPlaceholderValueAttribute) ?? ""
      let title = axText(element, kAXTitleAttribute) ?? ""
      if !isSearchLike(subrole, placeholder, title) {
        var score = role == "AXTextArea" ? 100.0 : 40.0
        score += Double(min(frame.width, 800)) / 20.0
        score += Double(frame.midY - windowFrame.midY) / 10.0
        if let focused, CFEqual(element, focused) { score += 1000 }
        found.append(
          FillCandidate(element: element, role: role, frame: frame, score: score))
      }
    }
    if let children = axFetch(element, kAXChildrenAttribute).value {
      for child in axElementList(children) { walk(child, depth: depth + 1) }
    }
  }
  walk(root, depth: 0)
  return found.sorted { $0.score > $1.score }
}

private func currentInput(
  _ app: AXUIElement, _ field: AXUIElement, _ frame: CGRect
) -> AXUIElement? {
  let fetched = axFetch(app, kAXFocusedUIElementAttribute)
  guard fetched.code == .success, let focused = axElement(fetched.value) else { return nil }
  if CFEqual(focused, field) { return focused }
  let role = axText(focused, kAXRoleAttribute) ?? ""
  guard role == "AXTextArea" || role == "AXTextField", let f = axFrame(focused),
    abs(f.midX - frame.midX) < 28, abs(f.midY - frame.midY) < 28
  else { return nil }
  return focused
}

private func capTitle() async -> String? {
  await withCheckedContinuation { continuation in
    freshCustomerTitle { continuation.resume(returning: $0) }
  }
}

private func captureTarget(_ target: Target) async -> CGImage? {
  await withCheckedContinuation { continuation in
    WeChatWindow.fetch(target.id) { window in
      guard let window else {
        continuation.resume(returning: nil)
        return
      }
      WeChatWindow.capture(window, size: target.frame.size) { image in
        continuation.resume(returning: image)
      }
    }
  }
}

private func waitFrontmost(_ running: NSRunningApplication) async -> Bool {
  for attempt in 0..<16 {
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier {
      return true
    }
    if attempt < 15 { try? await Task.sleep(nanoseconds: 100_000_000) }
  }
  return false
}

private func inputRegion(
  field: CGRect, windowAX: CGRect, size: CGSize
) -> CGRect {
  let local = CGRect(
    x: field.minX - windowAX.minX, y: field.minY - windowAX.minY,
    width: field.width, height: field.height)
  return local.insetBy(dx: -6, dy: -4).intersection(CGRect(origin: .zero, size: size))
}

private func ocrInput(
  _ target: Target, _ windowAX: CGRect, _ fieldFrame: CGRect, _ placeholder: String
) async -> (classification: InputOCRClass?, diagnostic: String) {
  guard WeChatWindow.current()?.id == target.id else {
    return (nil, "OCR=windowChanged")
  }
  guard let image = await captureTarget(target) else {
    return (nil, "OCR=captureFail")
  }
  let region = inputRegion(field: fieldFrame, windowAX: windowAX, size: target.frame.size)
  guard region.width > 40, region.height > 12 else {
    return (nil, "OCR=regionSmall")
  }
  let marks = (try? VisionReader.marks(image, in: region, size: target.frame.size)) ?? []
  let texts = marks.map(\.text).filter { !$0.isEmpty }
  let classification = classifyInputOCR(texts, placeholder: placeholder)
  let label: String
  switch classification {
  case .empty: label = "OCR=emptyOrPlaceholder"
  case .content: label = "OCR=text"
  }
  return (classification, label)
}

private func clickAt(_ point: CGPoint, pid: pid_t) -> Bool {
  guard
    let source = CGEventSource(stateID: .combinedSessionState),
    let move = CGEvent(
      mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point,
      mouseButton: .left),
    let down = CGEvent(
      mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point,
      mouseButton: .left),
    let up = CGEvent(
      mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point,
      mouseButton: .left)
  else { return false }
  if CGPreflightPostEventAccess() {
    move.post(tap: .cghidEventTap)
    usleep(20_000)
    down.post(tap: .cghidEventTap)
    usleep(35_000)
    up.post(tap: .cghidEventTap)
  } else {
    move.postToPid(pid)
    usleep(20_000)
    down.postToPid(pid)
    usleep(35_000)
    up.postToPid(pid)
  }
  return true
}

private func postPaste(_ text: String, pid: pid_t) -> Bool {
  let pasteboard = NSPasteboard.general
  if pasteboard.string(forType: .string) != text {
    pasteboard.clearContents()
    guard pasteboard.setString(text, forType: .string) else { return false }
  }
  guard
    let source = CGEventSource(stateID: .combinedSessionState),
    let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
    let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
  else { return false }
  down.flags = .maskCommand
  up.flags = .maskCommand
  if CGPreflightPostEventAccess() {
    down.post(tap: .cghidEventTap)
    usleep(50_000)
    up.post(tap: .cghidEventTap)
  } else {
    down.postToPid(pid)
    usleep(50_000)
    up.postToPid(pid)
  }
  return true
}

private func postUnicodeChar(_ character: Character, source: CGEventSource, pid: pid_t) -> Bool {
  let units = Array(String(character).utf16)
  guard
    let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
    let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
  else { return false }
  units.withUnsafeBufferPointer { buffer in
    guard let base = buffer.baseAddress else { return }
    down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
    up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
  }
  if CGPreflightPostEventAccess() {
    down.post(tap: .cghidEventTap)
    usleep(8_000)
    up.post(tap: .cghidEventTap)
  } else {
    down.postToPid(pid)
    usleep(8_000)
    up.postToPid(pid)
  }
  usleep(14_000)
  return true
}

private func readbackAX(
  _ field: AXUIElement, _ expected: String
) -> (Readback, String) {
  let fetched = axFetch(field, kAXValueAttribute)
  if fetched.code == .success, let value = fetched.value as? String {
    if value == expected { return (.matched, "AX:match") }
    if value.isEmpty { return (.empty, "AX:empty") }
    return (.mismatch, "AX:other")
  }
  if fetched.code == .success {
    return (.unknown, "AXValue=nonString")
  }
  if fetched.code.rawValue == -25205 || fetched.code.rawValue == -25212 {
    return (.unknown, "AXValue=\(axErrorName(fetched.code))")
  }
  return (.unknown, "AXValue=\(axErrorName(fetched.code))")
}

private func verifyInput(
  _ target: Target, _ windowAX: CGRect, _ field: AXUIElement, _ fieldFrame: CGRect,
  _ placeholder: String, _ expected: String
) async -> (Readback, String) {
  let ax = readbackAX(field, expected)
  switch ax.0 {
  case .matched, .empty, .mismatch:
    return ax
  case .unknown:
    let ocr = await ocrInput(target, windowAX, fieldFrame, placeholder)
    guard let classification = ocr.classification else {
      return (.unknown, "\(ax.1),\(ocr.diagnostic)")
    }
    switch classification {
    case .empty:
      return (.empty, "\(ax.1),\(ocr.diagnostic)")
    case .content(let text):
      if fillOCRMatches(text, expected) {
        return (.matched, "\(ax.1),\(ocr.diagnostic):match")
      }
      return (.mismatch, "\(ax.1),\(ocr.diagnostic):other")
    }
  }
}

private func typeDirectly(
  _ running: NSRunningApplication, _ target: Target, _ app: AXUIElement,
  _ field: AXUIElement, _ fieldFrame: CGRect, _ windowAX: CGRect,
  _ placeholder: String, _ text: String
) async -> FillResult {
  guard canDirectType(text) else {
    return FillResult(
      status: "unsafe",
      message: "粘贴未生效；内容含换行或特殊控制字符，未直接输入；已保留复制，请手动粘贴。",
      diagnostic: "type=controlChars")
  }
  guard
    let source = CGEventSource(stateID: .combinedSessionState)
  else {
    return FillResult(
      status: "unsafe", message: "无法创建输入事件；已保留复制，请手动粘贴。",
      diagnostic: "type=noEventSource")
  }
  for character in text {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
      WeChatWindow.current()?.id == target.id,
      currentInput(app, field, fieldFrame) != nil
    else {
      return FillResult(
        status: "unsafe",
        message: "输入过程中焦点或窗口发生变化，已立即停止；请核对输入框；未发送，已保留复制。",
        diagnostic: "type=abortedFocusChanged")
    }
    guard postUnicodeChar(character, source: source, pid: running.processIdentifier) else {
      return FillResult(
        status: "unsafe", message: "直接输入事件发送失败；未发送，已保留复制，请手动粘贴。",
        diagnostic: "type=postFailed")
    }
    try? await Task.sleep(nanoseconds: 10_000_000)
  }
  try? await Task.sleep(nanoseconds: 300_000_000)
  let verified = await verifyInput(
    target, windowAX, field, fieldFrame, placeholder, text)
  switch verified.0 {
  case .matched:
    return FillResult(
      status: "filled", message: "已填入微信输入框，请核对后由您本人发送。",
      diagnostic: "type=unicode,readback=\(verified.1)")
  case .mismatch:
    return FillResult(
      status: "unsafe",
      message: "直接输入后内容校验不一致，请核对微信输入框；未发送，已保留复制。",
      diagnostic: "type=unicode,readback=\(verified.1)")
  case .empty, .unknown:
    return FillResult(
      status: "unsafe",
      message: "已尝试直接输入，但无法确认内容已写入，请核对输入框；未发送，已保留复制。",
      diagnostic: "type=unicode,readback=\(verified.1)")
  }
}

struct GeometricInput {
  let rect: CGRect  // window capture points, origin top-left
  let point: CGPoint  // screen point to focus the chat input
}

func geometricInput(_ windowFrame: CGRect) -> GeometricInput {
  let w = windowFrame.width, h = windowFrame.height
  let rect = CGRect(x: w * 0.36, y: h * 0.785, width: w * 0.58, height: h * 0.135)
  let point = CGPoint(
    x: windowFrame.minX + w * 0.60, y: windowFrame.minY + h * 0.845)
  return GeometricInput(rect: rect, point: point)
}

private func ocrRegion(
  _ target: Target, _ region: CGRect
) async -> (InputOCRClass?, String) {
  guard WeChatWindow.current()?.id == target.id else {
    return (nil, "OCR=windowChanged")
  }
  guard let image = await captureTarget(target) else {
    return (nil, "OCR=captureFail")
  }
  let marks = (try? VisionReader.marks(image, in: region, size: target.frame.size)) ?? []
  let texts = marks.map(\.text).filter { !$0.isEmpty }
  let classification = classifyInputOCR(texts, placeholder: "")
  switch classification {
  case .empty: return (classification, "OCR=empty")
  case .content: return (classification, "OCR=text")
  }
}

private func regionSignature(
  _ image: CGImage, _ region: CGRect, _ windowSize: CGSize
) -> [UInt8]? {
  let sx = CGFloat(image.width) / windowSize.width
  let sy = CGFloat(image.height) / windowSize.height
  let px = CGRect(
    x: region.minX * sx, y: region.minY * sy,
    width: region.width * sx, height: region.height * sy
  ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
  guard px.width >= 2, px.height >= 2, let cropped = image.cropping(to: px) else { return nil }
  let w = min(cropped.width, 240), h = min(cropped.height, 120)
  var buffer = [UInt8](repeating: 0, count: w * h * 4)
  let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
    guard
      let ctx = CGContext(
        data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return false }
    ctx.interpolationQuality = .low
    ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
    return true
  }
  return ok ? buffer : nil
}

func changedFraction(_ a: [UInt8], _ b: [UInt8]) -> Double {
  guard a.count == b.count, !a.isEmpty else { return 1 }
  var changed = 0
  var i = 0
  while i + 3 < a.count {
    if abs(Int(a[i]) - Int(b[i])) > 24 || abs(Int(a[i + 1]) - Int(b[i + 1])) > 24
      || abs(Int(a[i + 2]) - Int(b[i + 2])) > 24
    {
      changed += 1
    }
    i += 4
  }
  return Double(changed) / Double(a.count / 4)
}

private func probePoint(_ point: CGPoint, pid: pid_t) -> String {
  let sys = AXUIElementCreateSystemWide()
  let app = AXUIElementCreateApplication(pid)
  var parts: [String] = []
  for (name, root) in [("sys", sys), ("app", app)] {
    var found: AXUIElement?
    let code = AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found)
    guard code == .success, let el = found else {
      parts.append("\(name)=\(axErrorName(code))")
      continue
    }
    let role = axText(el, kAXRoleAttribute) ?? "?"
    let sub = axText(el, kAXSubroleAttribute) ?? ""
    var settable: DarwinBoolean = false
    _ = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
    var names: CFArray?
    _ = AXUIElementCopyActionNames(el, &names)
    let actions = (names as? [String])?.joined(separator: "|") ?? ""
    parts.append("\(name)=\(role)/\(sub),set=\(settable.boolValue),act=\(actions)")
  }
  return parts.joined(separator: ";")
}

// WeChat 4.2 does not expose its chat input through Accessibility. Fall back to
// its fixed bottom-right input geometry, OCR emptiness/readback, and screenshot
// change detection so an unverified paste is never retried or overwritten.
private func performGeometricFill(
  _ running: NSRunningApplication, _ text: String, _ target: Target,
  _ windowAX: CGRect, baseDiag: String
) async -> FillResult {
  let baseDiag =
    "\(baseDiag),axTrusted=\(AXIsProcessTrusted()),postTrusted=\(CGPreflightPostEventAccess())"
  let geo = geometricInput(windowAX)
  let pointDiag = probePoint(geo.point, pid: running.processIdentifier)
  if let pre = await ocrRegion(target, geo.rect).0 {
    if case .content = pre {
      return FillResult(
        status: "occupied", message: "微信输入框已有内容，未覆盖；已保留复制。",
        diagnostic: "\(baseDiag),geo=1,pre=occupied")
    }
  } else {
    return FillResult(
      status: "unsafe", message: "无法确认输入框是否为空，未写入；已保留复制。",
      diagnostic: "\(baseDiag),geo=1,pre=unreadable")
  }
  guard clickAt(geo.point, pid: running.processIdentifier) else {
    return FillResult(
      status: "unsafe", message: "未能点击微信输入框，未填入；已保留复制。",
      diagnostic: "\(baseDiag),geo=1,click=failed")
  }
  try? await Task.sleep(nanoseconds: 180_000_000)
  guard NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
    WeChatWindow.current()?.id == target.id
  else {
    return FillResult(
      status: "unsafe", message: "点击后微信失去前台或窗口已切换，未填入；已保留复制。",
      diagnostic: "\(baseDiag),geo=1,clicked=frontChanged")
  }
  guard let baselineImage = await captureTarget(target),
    let baseline = regionSignature(baselineImage, geo.rect, target.frame.size)
  else {
    return FillResult(
      status: "unsafe", message: "点击后无法截取输入区域，未填入；已保留复制。",
      diagnostic: "\(baseDiag),geo=1,captureAfterClick=fail")
  }
  if let afterClick = await ocrRegion(target, geo.rect).0, case .content = afterClick {
    return FillResult(
      status: "occupied", message: "微信输入框已有内容，未覆盖；已保留复制。",
      diagnostic: "\(baseDiag),geo=1,afterClick=occupied")
  }
  guard postPaste(text, pid: running.processIdentifier) else {
    return FillResult(
      status: "unsafe", message: "未能向微信输入框发送粘贴，未填入；已保留复制。",
      diagnostic: "\(baseDiag),geo=1,paste=postFailed")
  }
  try? await Task.sleep(nanoseconds: 350_000_000)
  var readback = await ocrRegion(target, geo.rect)
  if case .empty = readback.0 {
    try? await Task.sleep(nanoseconds: 180_000_000)
    readback = await ocrRegion(target, geo.rect)
  }
  switch readback.0 {
  case .content(let seen):
    if fillOCRMatches(seen, text) {
      return FillResult(
        status: "filled", message: "已填入微信输入框，请核对后由您本人发送。",
        diagnostic: "\(baseDiag),geo=1,paste=ok,readback=OCR:match,pt=\(pointDiag)")
    }
    return FillResult(
      status: "unsafe",
      message: "填入后内容校验不一致，请核对微信输入框；未发送，已保留复制。",
      diagnostic: "\(baseDiag),geo=1,paste=ok,readback=OCR:other")
  case .empty:
    let afterImage = await captureTarget(target)
    let changed = afterImage.flatMap {
      regionSignature($0, geo.rect, target.frame.size)
    }.map { changedFraction(baseline, $0) }
    if let changed, changed > 0.003 {
      return FillResult(
        status: "unsafe",
        message: "已尝试填入，但无法校验输入内容，请核对微信输入框；未发送，已保留复制。",
        diagnostic: "\(baseDiag),geo=1,paste=changed,readback=OCR:empty,pt=\(pointDiag)")
    }
    return await typeGeometrically(
      running, text, target, geo, baseline: baseline,
      diagnostic: "\(baseDiag),geo=1,paste=noChange,pt=\(pointDiag)")
  case nil:
    return FillResult(
      status: "unsafe", message: "无法读取输入框内容，未继续输入；已保留复制。",
      diagnostic: "\(baseDiag),geo=1,paste=unknown,\(readback.1)")
  }
}

private func typeGeometrically(
  _ running: NSRunningApplication, _ text: String, _ target: Target,
  _ geo: GeometricInput, baseline: [UInt8], diagnostic: String
) async -> FillResult {
  guard canDirectType(text) else {
    return FillResult(
      status: "unsafe",
      message: "粘贴未生效；内容含换行或特殊控制字符，未直接输入；已保留复制，请手动粘贴。",
      diagnostic: "\(diagnostic),type=controlChars")
  }
  guard
    let source = CGEventSource(stateID: .combinedSessionState)
  else {
    return FillResult(
      status: "unsafe", message: "无法创建输入事件；已保留复制，请手动粘贴。",
      diagnostic: "\(diagnostic),type=noEventSource")
  }
  if let pre = await ocrRegion(target, geo.rect).0, case .content = pre {
    return FillResult(
      status: "unsafe", message: "输入区域已出现内容，未继续输入；请核对微信输入框；已保留复制。",
      diagnostic: "\(diagnostic),type=preOccupied")
  }
  for character in text {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
      WeChatWindow.current()?.id == target.id
    else {
      return FillResult(
        status: "unsafe",
        message: "输入过程中窗口或焦点发生变化，已立即停止；请核对输入框；未发送，已保留复制。",
        diagnostic: "\(diagnostic),type=abortedFocusChanged")
    }
    guard postUnicodeChar(character, source: source, pid: running.processIdentifier) else {
      return FillResult(
        status: "unsafe", message: "直接输入事件发送失败；未发送，已保留复制，请手动粘贴。",
        diagnostic: "\(diagnostic),type=postFailed")
    }
    try? await Task.sleep(nanoseconds: 10_000_000)
  }
  try? await Task.sleep(nanoseconds: 300_000_000)
  let readback = await ocrRegion(target, geo.rect)
  switch readback.0 {
  case .content(let seen) where fillOCRMatches(seen, text):
    return FillResult(
      status: "filled", message: "已填入微信输入框，请核对后由您本人发送。",
      diagnostic: "\(diagnostic),type=unicode,readback=OCR:match")
  case .empty:
    return FillResult(
      status: "unsafe",
      message: "已尝试直接输入，但无法确认内容已写入，请核对输入框；未发送，已保留复制。",
      diagnostic: "\(diagnostic),type=unicode,readback=OCR:empty")
  case .content, nil:
    return FillResult(
      status: "unsafe",
      message: "直接输入后内容校验不一致，请核对微信输入框；未发送，已保留复制。",
      diagnostic: "\(diagnostic),type=unicode,readback=OCR:other")
  }
}

private func performFill(
  _ running: NSRunningApplication, _ text: String, _ target: Target
) async -> FillResult {
  guard let front = NSWorkspace.shared.frontmostApplication,
    front.processIdentifier == running.processIdentifier
  else {
    return FillResult(
      status: "unsafe", message: "未能切换到微信窗口，未填入；已保留复制。",
      diagnostic: "front=notWeChat")
  }
  guard let liveTarget = WeChatWindow.current(), liveTarget.id == target.id else {
    return FillResult(
      status: "unsafe", message: "微信窗口已切换或被弹窗遮挡，未填入；已保留复制。",
      diagnostic: "window=changed")
  }
  let app = AXUIElementCreateApplication(running.processIdentifier)
  _ = AXUIElementSetMessagingTimeout(app, 0.25)
  let located = locateWindow(app, target)
  guard let window = located.window, let windowAX = axFrame(window) else {
    return FillResult(
      status: "unsafe",
      message: "无法确认微信当前窗口，未填入；已保留复制。可点击微信窗口后重试。",
      diagnostic: "window=none,\(located.diagnostic)")
  }
  let focus = axFetch(app, kAXFocusedUIElementAttribute)
  let focused = focus.code == .success ? axElement(focus.value) : nil
  let focusDiag =
    focus.code == .success
    ? (axText(focused ?? window, kAXRoleAttribute) ?? "unknown") : axErrorName(focus.code)

  var field: AXUIElement?
  var placeheld = ""
  var candidateDiag = "候选=0"
  if let focused, axParentWindow(focused).map({ CFEqual($0, window) }) ?? false,
    let frame = axFrame(focused), isPlausibleInputFrame(frame, windowAX)
  {
    let role = axText(focused, kAXRoleAttribute) ?? ""
    let subrole = axText(focused, kAXSubroleAttribute) ?? ""
    let placeholder = axText(focused, kAXPlaceholderValueAttribute) ?? ""
    let title = axText(focused, kAXTitleAttribute) ?? ""
    if (role == "AXTextArea" || role == "AXTextField"),
      !isSearchLike(subrole, placeholder, title)
    {
      field = focused
      placeheld = placeholder
      candidateDiag = "焦点输入框=\(role) \(Int(frame.width))x\(Int(frame.height))"
    }
  }
  if field == nil {
    let candidates = collectInputs(root: window, windowFrame: windowAX, focused: focused)
    candidateDiag = "候选=\(candidates.count)"
    if let best = candidates.first {
      field = best.element
      placeheld = axText(best.element, kAXPlaceholderValueAttribute) ?? ""
      candidateDiag += ":\(best.role) \(Int(best.frame.width))x\(Int(best.frame.height))"
    }
  }
  guard let field, let fieldFrame = axFrame(field) else {
    return await performGeometricFill(
      running, text, target, windowAX,
      baseDiag: "\(located.diagnostic),focus=\(focusDiag),\(candidateDiag)")
  }
  if let parent = axParentWindow(field), !CFEqual(parent, window) {
    return FillResult(
      status: "unsafe", message: "无法确认输入框属于当前微信窗口，未填入；已保留复制。",
      diagnostic: "\(located.diagnostic),focus=\(focusDiag),field=otherWindow")
  }

  var emptyConfirmed = false
  var valueDiag = ""
  let before = axFetch(field, kAXValueAttribute)
  if before.code == .success, let existing = before.value as? String {
    if !existing.isEmpty {
      return FillResult(
        status: "occupied", message: "微信输入框已有内容，未覆盖；已保留复制。",
        diagnostic: "\(candidateDiag),AXValue=other")
    }
    emptyConfirmed = true
    valueDiag = "AXValue=empty"
  } else if before.code == .success {
    return FillResult(
      status: "unsafe", message: "无法确认输入框是否为空，未写入；已保留复制。",
      diagnostic: "\(candidateDiag),AXValue=nonString")
  } else if before.code.rawValue == -25205 || before.code.rawValue == -25212 {
    valueDiag = "AXValue=\(axErrorName(before.code))"
  } else {
    return FillResult(
      status: "unsafe", message: "无法读取输入框状态，未写入；已保留复制。",
      diagnostic: "\(candidateDiag),AXValue=\(axErrorName(before.code))")
  }

  _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
  guard clickAt(CGPoint(x: fieldFrame.midX, y: fieldFrame.midY), pid: running.processIdentifier) else {
    return FillResult(
      status: "unsafe", message: "未能点击微信输入框，未填入；已保留复制。",
      diagnostic: "\(candidateDiag),click=failed")
  }
  try? await Task.sleep(nanoseconds: 180_000_000)
  guard NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
    WeChatWindow.current()?.id == target.id
  else {
    return FillResult(
      status: "unsafe", message: "点击后微信失去前台或窗口已切换，未填入；已保留复制。",
      diagnostic: "\(candidateDiag),focusAfter=frontChanged")
  }
  guard currentInput(app, field, fieldFrame) != nil else {
    let after = axFetch(app, kAXFocusedUIElementAttribute)
    return FillResult(
      status: "unsafe",
      message: "点击后未能确认聊天输入框已获得焦点，未填入；已保留复制。请手动点击输入框后重试。",
      diagnostic:
        "\(candidateDiag),focusAfter=\(after.code == .success ? (axElement(after.value).flatMap { axText($0, kAXRoleAttribute) } ?? "nil") : axErrorName(after.code))")
  }

  if !emptyConfirmed {
    let ocr = await ocrInput(target, windowAX, fieldFrame, placeheld)
    switch ocr.classification {
    case .empty:
      emptyConfirmed = true
      valueDiag += ",\(ocr.diagnostic)"
    case .content:
      return FillResult(
        status: "occupied", message: "微信输入框已有内容，未覆盖；已保留复制。",
        diagnostic: "\(candidateDiag),\(valueDiag),\(ocr.diagnostic)")
    case nil:
      return FillResult(
        status: "unsafe", message: "无法确认输入框是否为空，未写入；已保留复制。",
        diagnostic: "\(candidateDiag),\(valueDiag),\(ocr.diagnostic)")
    }
  }
  guard emptyConfirmed else {
    return FillResult(
      status: "unsafe", message: "无法确认输入框是否为空，未写入；已保留复制。",
      diagnostic: "\(candidateDiag),\(valueDiag)")
  }

  // Re-check immediately before paste to catch any typing done while we checked.
  let recheck = axFetch(field, kAXValueAttribute)
  if recheck.code == .success, let now = recheck.value as? String, !now.isEmpty {
    return FillResult(
      status: "occupied", message: "微信输入框已有内容，未覆盖；已保留复制。",
      diagnostic: "\(candidateDiag),prePaste=occupied")
  }
  guard NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
    WeChatWindow.current()?.id == target.id,
    currentInput(app, field, fieldFrame) != nil
  else {
    return FillResult(
      status: "unsafe", message: "填入前焦点或窗口发生变化，未填入；已保留复制。",
      diagnostic: "\(candidateDiag),prePaste=focusChanged")
  }
  guard postPaste(text, pid: running.processIdentifier) else {
    return FillResult(
      status: "unsafe", message: "未能向微信输入框发送粘贴，未填入；已保留复制。",
      diagnostic: "\(candidateDiag),paste=postFailed")
  }
  try? await Task.sleep(nanoseconds: 350_000_000)
  var verified = await verifyInput(
    target, windowAX, field, fieldFrame, placeheld, text)
  if case .empty = verified.0 {
    // A slow renderer may accept paste slightly later; wait once before fallback.
    try? await Task.sleep(nanoseconds: 180_000_000)
    verified = await verifyInput(
      target, windowAX, field, fieldFrame, placeheld, text)
  }
  let baseDiag = "\(located.diagnostic),focus=\(focusDiag),\(candidateDiag),\(valueDiag)"
  switch verified.0 {
  case .matched:
    return FillResult(
      status: "filled", message: "已填入微信输入框，请核对后由您本人发送。",
      diagnostic: "\(baseDiag),paste=ok,readback=\(verified.1)")
  case .mismatch:
    return FillResult(
      status: "unsafe",
      message: "填入后内容校验不一致，请核对微信输入框；未发送，已保留复制。",
      diagnostic: "\(baseDiag),paste=ok,readback=\(verified.1)")
  case .unknown:
    return FillResult(
      status: "unsafe",
      message: "已尝试填入，但无法校验输入内容，请核对微信输入框；未发送，已保留复制。",
      diagnostic: "\(baseDiag),paste=ok,readback=\(verified.1)")
  case .empty:
    guard
      NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
      WeChatWindow.current()?.id == target.id,
      currentInput(app, field, fieldFrame) != nil
    else {
      return FillResult(
        status: "unsafe", message: "粘贴未生效且焦点或窗口已变化，未继续输入；已保留复制。",
        diagnostic: "\(baseDiag),paste=empty,focusChanged")
    }
    let typed = await typeDirectly(
      running, target, app, field, fieldFrame, windowAX, placeheld, text)
    return FillResult(
      status: typed.status, message: typed.message,
      diagnostic: "\(baseDiag),paste=empty,\(typed.diagnostic)")
  }
}


private func postReturnKey(pid: pid_t) -> Bool {
  guard
    let source = CGEventSource(stateID: .combinedSessionState),
    let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
    let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)
  else { return false }
  down.flags = []
  up.flags = []
  if CGPreflightPostEventAccess() {
    down.post(tap: .cghidEventTap)
    usleep(50_000)
    up.post(tap: .cghidEventTap)
  } else {
    down.postToPid(pid)
    usleep(50_000)
    up.postToPid(pid)
  }
  return true
}

private func performSend(
  _ running: NSRunningApplication, _ text: String, _ target: Target
) async -> FillResult {
  guard let front = NSWorkspace.shared.frontmostApplication,
    front.processIdentifier == running.processIdentifier
  else {
    return FillResult(status: "unsafe", message: "微信不在前台，未发送。", diagnostic: "front=notWeChat")
  }
  guard let liveTarget = WeChatWindow.current(), liveTarget.id == target.id else {
    return FillResult(
      status: "unsafe", message: "微信窗口已切换或被遮挡，未发送。", diagnostic: "window=changed")
  }
  let app = AXUIElementCreateApplication(running.processIdentifier)
  _ = AXUIElementSetMessagingTimeout(app, 0.25)
  let located = locateWindow(app, target)
  guard let window = located.window, let windowAX = axFrame(window) else {
    return FillResult(
      status: "unsafe", message: "无法确认微信当前窗口，未发送。", diagnostic: "window=none")
  }
  let focus = axFetch(app, kAXFocusedUIElementAttribute)
  let focused = focus.code == .success ? axElement(focus.value) : nil
  var field: AXUIElement?
  var placeholder = ""
  if let focused, axParentWindow(focused).map({ CFEqual($0, window) }) ?? false,
    let frame = axFrame(focused), isPlausibleInputFrame(frame, windowAX)
  {
    let role = axText(focused, kAXRoleAttribute) ?? ""
    let subrole = axText(focused, kAXSubroleAttribute) ?? ""
    placeholder = axText(focused, kAXPlaceholderValueAttribute) ?? ""
    let title = axText(focused, kAXTitleAttribute) ?? ""
    if (role == "AXTextArea" || role == "AXTextField"),
      !isSearchLike(subrole, placeholder, title)
    {
      field = focused
    }
  }
  if field == nil {
    let candidates = collectInputs(root: window, windowFrame: windowAX, focused: focused)
    if let best = candidates.first {
      field = best.element
      placeholder = axText(best.element, kAXPlaceholderValueAttribute) ?? ""
    }
  }
  guard let field, let fieldFrame = axFrame(field) else {
    return FillResult(
      status: "unsafe", message: "找不到可校验的聊天输入框，未发送；请勿重复尝试。",
      diagnostic: "field=notFound")
  }
  if let parent = axParentWindow(field), !CFEqual(parent, window) {
    return FillResult(status: "unsafe", message: "输入框不属于当前微信窗口，未发送。", diagnostic: "field=otherWindow")
  }
  if currentInput(app, field, fieldFrame) == nil {
    guard clickAt(CGPoint(x: fieldFrame.midX, y: fieldFrame.midY), pid: running.processIdentifier) else {
      return FillResult(status: "unsafe", message: "无法聚焦聊天输入框，未发送。", diagnostic: "focus=clickFailed")
    }
    try? await Task.sleep(nanoseconds: 180_000_000)
  }
  guard NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
    WeChatWindow.current()?.id == target.id,
    currentInput(app, field, fieldFrame) != nil
  else {
    return FillResult(status: "unsafe", message: "发送前焦点或窗口已变化，未发送。", diagnostic: "focus=changed")
  }
  var check = await verifyInput(target, windowAX, field, fieldFrame, placeholder, text)
  if case .unknown = check.0 {
    try? await Task.sleep(nanoseconds: 150_000_000)
    check = await verifyInput(target, windowAX, field, fieldFrame, placeholder, text)
  }
  guard case .matched = check.0 else {
    return FillResult(
      status: "unsafe",
      message: "输入框内容与待发送回复不一致或无法确认，未发送。",
      diagnostic: "readback=\(check.1)")
  }
  guard NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
    WeChatWindow.current()?.id == target.id,
    currentInput(app, field, fieldFrame) != nil
  else {
    return FillResult(status: "unsafe", message: "发送前焦点或窗口已变化，未发送。", diagnostic: "preSend=changed")
  }
  guard postReturnKey(pid: running.processIdentifier) else {
    return FillResult(status: "unsafe", message: "无法向微信发送回车事件，未发送。", diagnostic: "return=postFailed")
  }
  var last = check
  for _ in 0..<4 {
    try? await Task.sleep(nanoseconds: 400_000_000)
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
      WeChatWindow.current()?.id == target.id
    else {
      return FillResult(
        status: "sent_unverified",
        message: "已按回车，但微信窗口或焦点发生变化，无法确认是否发送；请立即核对微信，不会自动重试。",
        diagnostic: "send=return,postSend=focusChanged")
    }
    last = await verifyInput(target, windowAX, field, fieldFrame, placeholder, text)
    if case .empty = last.0 {
      return FillResult(
        status: "sent", message: "已按回车发送给当前客户，请核对微信。",
        diagnostic: "send=return,postSend=\(last.1)")
    }
  }
  switch last.0 {
  case .matched:
    return FillResult(
      status: "unsafe",
      message: "已按回车，但内容仍在输入框，未确认发送；请手动核对，不会自动重试。",
      diagnostic: "send=return,postSend=\(last.1)")
  case .mismatch:
    return FillResult(
      status: "unsafe",
      message: "已按回车，但输入框未清空或内容有变化，可能未发送；请手动核对，不会自动重试。",
      diagnostic: "send=return,postSend=\(last.1)")
  case .unknown, .empty:
    return FillResult(
      status: "sent_unverified",
      message: "已按回车，但无法确认是否发送成功，请立即核对微信；不会自动重试。",
      diagnostic: "send=return,postSend=\(last.1)")
  }
}

/// Confirms a fresh frame still shows the expected customer, activates WeChat,
/// finds and clicks the chat input, fills only when empty, verifies the result,
/// and never presses Return or sends.
@_cdecl("sidecar_fill")
public func sidecarFill(
  _ expectedPtr: UnsafePointer<CChar>, _ textPtr: UnsafePointer<CChar>,
  _ callback: @escaping @convention(c) (UnsafePointer<CChar>) -> Void
) {
  dispatchPrecondition(condition: .onQueue(.main))
  let expected = normalizedTitle(String(cString: expectedPtr))
  let text = String(cString: textPtr)
  if expected.isEmpty || text.isEmpty {
    fillCallback("unsafe", "内容或客户为空，已保留复制。", "input=empty", callback)
    return
  }
  let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
  guard AXIsProcessTrustedWithOptions(options) else {
    fillCallback(
      "denied",
      "请在系统设置 → 隐私与安全性 → 辅助功能 中允许会话助手（授权后需重新打开应用）；已保留复制，可手动粘贴。",
      "permission=denied", callback)
    return
  }
  guard
    let running = NSRunningApplication.runningApplications(
      withBundleIdentifier: WeChatWindow.bundle
    ).first(where: { !$0.isHidden })
  else {
    fillCallback("unsafe", "未找到微信窗口，已保留复制。", "wechat=notRunning", callback)
    return
  }
  Task { @MainActor in
    guard let liveTitle = await capTitle() else {
      fillCallback(
        "unsafe", "无法确认微信当前会话（请确认微信窗口未最小化），未填入；已保留复制。",
        "title=unreadable", callback)
      return
    }
    guard !liveTitle.isEmpty, liveTitle == expected else {
      fillCallback(
        "mismatch", "微信当前会话已切换或无法确认是待填入客户，未填入；已保留复制。",
        "title=mismatch", callback)
      return
    }
    guard let target = WeChatWindow.current() else {
      fillCallback("unsafe", "未找到可见微信窗口，未填入；已保留复制。", "window=none", callback)
      return
    }
    _ = running.activate(options: [.activateAllWindows])
    guard await waitFrontmost(running) else {
      fillCallback(
        "unsafe", "未能将微信切到前台，未填入；已保留复制。请先手动点击微信窗口后重试。",
        "front=timeout", callback)
      return
    }
    guard let afterTarget = WeChatWindow.current(), afterTarget.id == target.id else {
      fillCallback(
        "unsafe", "激活微信后窗口已切换，未填入；已保留复制。", "window=changed", callback)
      return
    }
    guard let titleAfter = await capTitle(), titleAfter == expected else {
      fillCallback(
        "mismatch", "微信当前会话已切换或无法确认是待填入客户，未填入；已保留复制。",
        "title=changedAfterActivate", callback)
      return
    }
    let result = await performFill(running, text, target)
    fillCallback(result.status, result.message, result.diagnostic, callback)
  }
}


/// Sends only after the user explicitly confirms in the app. Rechecks the
/// expected customer, WeChat frontmost window, input focus and that the input
/// still matches the confirmed reply before posting a single Return key.
/// Never retries and never called automatically by filling.
@_cdecl("sidecar_send")
public func sidecarSend(
  _ expectedPtr: UnsafePointer<CChar>, _ textPtr: UnsafePointer<CChar>,
  _ callback: @escaping @convention(c) (UnsafePointer<CChar>) -> Void
) {
  dispatchPrecondition(condition: .onQueue(.main))
  let expected = normalizedTitle(String(cString: expectedPtr))
  let text = String(cString: textPtr)
  if expected.isEmpty || text.isEmpty {
    fillCallback("unsafe", "内容或客户为空，未发送。", "input=empty", callback)
    return
  }
  let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
  guard AXIsProcessTrustedWithOptions(options) else {
    fillCallback("denied", "请在系统设置 → 隐私与安全性 → 辅助功能 中允许会话助手；未发送。", "permission=denied", callback)
    return
  }
  guard
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: WeChatWindow.bundle)
      .first(where: { !$0.isHidden })
  else {
    fillCallback("unsafe", "未找到微信窗口，未发送。", "wechat=notRunning", callback)
    return
  }
  Task { @MainActor in
    guard let liveTitle = await capTitle() else {
      fillCallback("unsafe", "无法确认微信当前会话，未发送。", "title=unreadable", callback)
      return
    }
    guard !liveTitle.isEmpty, liveTitle == expected else {
      fillCallback("mismatch", "微信当前会话已切换或不是待发送客户，未发送。", "title=mismatch", callback)
      return
    }
    guard let target = WeChatWindow.current() else {
      fillCallback("unsafe", "未找到可见微信窗口，未发送。", "window=none", callback)
      return
    }
    _ = running.activate(options: [.activateAllWindows])
    guard await waitFrontmost(running) else {
      fillCallback("unsafe", "未能将微信切到前台，未发送。", "front=timeout", callback)
      return
    }
    guard let afterTarget = WeChatWindow.current(), afterTarget.id == target.id else {
      fillCallback("unsafe", "激活微信后窗口已切换，未发送。", "window=changed", callback)
      return
    }
    guard let titleAfter = await capTitle(), titleAfter == expected else {
      fillCallback("mismatch", "微信当前会话已切换或不是待发送客户，未发送。", "title=changedAfterActivate", callback)
      return
    }
    let result = await performSend(running, text, target)
    fillCallback(result.status, result.message, result.diagnostic, callback)
  }
}

/// Automatic-send entry used only by the app's user-enabled automation queue.
/// Rechecks the expected customer, fills only an empty input, verifies the
/// written text, posts one Return, and never retries. Called synchronously from
/// Rust worker after its 5 second cancellable countdown and policy checks.
@_cdecl("sidecar_auto_send")
public func sidecarAutoSend(
  _ expectedPtr: UnsafePointer<CChar>, _ textPtr: UnsafePointer<CChar>,
  _ callback: @escaping @convention(c) (UnsafePointer<CChar>) -> Void
) {
  dispatchPrecondition(condition: .onQueue(.main))
  let expected = normalizedTitle(String(cString: expectedPtr))
  let text = String(cString: textPtr)
  if expected.isEmpty || text.isEmpty {
    fillCallback("unsafe", "自动发送暂停：内容或客户为空。", "input=empty", callback)
    return
  }
  let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
  guard AXIsProcessTrustedWithOptions(options) else {
    fillCallback(
      "denied",
      "自动发送暂停：请在系统设置 → 隐私与安全性 → 辅助功能 中允许会话助手（授权后需重新打开应用）。",
      "permission=denied", callback)
    return
  }
  guard
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: WeChatWindow.bundle)
      .first(where: { !$0.isHidden })
  else {
    fillCallback("unsafe", "自动发送暂停：未找到微信窗口。", "wechat=notRunning", callback)
    return
  }
  Task { @MainActor in
    guard let liveTitle = await capTitle() else {
      fillCallback(
        "unsafe", "自动发送暂停：无法确认微信当前会话。",
        "title=unreadable", callback)
      return
    }
    guard !liveTitle.isEmpty, liveTitle == expected else {
      fillCallback(
        "mismatch", "自动发送暂停：微信当前会话已切换或不是待发送客户。",
        "title=mismatch", callback)
      return
    }
    guard let target = WeChatWindow.current() else {
      fillCallback("unsafe", "自动发送暂停：未找到可见微信窗口。", "window=none", callback)
      return
    }
    _ = running.activate(options: [.activateAllWindows])
    guard await waitFrontmost(running) else {
      fillCallback("unsafe", "自动发送暂停：未能将微信切到前台。", "front=timeout", callback)
      return
    }
    guard let afterTarget = WeChatWindow.current(), afterTarget.id == target.id else {
      fillCallback("unsafe", "自动发送暂停：激活微信后窗口已切换。", "window=changed", callback)
      return
    }
    guard let titleAfter = await capTitle(), titleAfter == expected else {
      fillCallback(
        "mismatch", "自动发送暂停：微信当前会话已切换或不是待发送客户。",
        "title=changedAfterActivate", callback)
      return
    }
    let fill = await performFill(running, text, target)
    guard fill.status == "filled" else {
      fillCallback(fill.status, "自动发送暂停：" + fill.message, fill.diagnostic, callback)
      return
    }
    let sent = await performSend(running, text, target)
    switch sent.status {
    case "sent":
      fillCallback(
        "sent", "已自动发送给当前客户，请核对微信。",
        sent.diagnostic, callback)
    case "sent_unverified":
      fillCallback(
        "sent_unverified",
        "自动发送结果待核对：" + sent.message,
        sent.diagnostic, callback)
    default:
      fillCallback(
        sent.status, "自动发送暂停：" + sent.message,
        sent.diagnostic, callback)
    }
  }
}
