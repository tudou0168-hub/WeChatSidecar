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

private func fillCallback(_ status: String, _ message: String, _ sink: Sink) {
  let payload: [String: String] = ["status": status, "message": message]
  guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
  String(decoding: data, as: UTF8.self).withCString { sink($0) }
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

private func axString(_ element: AXUIElement, _ attribute: String) -> (ok: Bool, value: String?) {
  var raw: CFTypeRef?
  let code = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
  guard code == .success else { return (false, nil) }
  if let text = raw as? String { return (true, text) }
  return raw == nil ? (true, nil) : (false, nil)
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

private func pasteIntoWeChat(_ running: NSRunningApplication, _ text: String) -> Bool {
  guard let front = NSWorkspace.shared.frontmostApplication,
    front.processIdentifier == running.processIdentifier
  else { return false }
  let pasteboard = NSPasteboard.general
  if pasteboard.string(forType: .string) != text {
    pasteboard.clearContents()
    guard pasteboard.setString(text, forType: .string) else { return false }
  }
  let source = CGEventSource(stateID: .combinedSessionState)
  guard
    let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
    let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
  else { return false }
  down.flags = .maskCommand
  up.flags = .maskCommand
  down.post(tap: .cghidEventTap)
  usleep(50_000)
  up.post(tap: .cghidEventTap)
  return true
}

private func performFill(
  _ running: NSRunningApplication, _ text: String,
  _ callback: @escaping @convention(c) (UnsafePointer<CChar>) -> Void
) {
  guard let front = NSWorkspace.shared.frontmostApplication,
    front.processIdentifier == running.processIdentifier
  else {
    fillCallback("unsafe", "未能切换到微信窗口，未填入；已保留复制。", callback)
    return
  }
  let app = AXUIElementCreateApplication(running.processIdentifier)
  guard
    let window = axElement(axValue(app, kAXFocusedWindowAttribute))
      ?? axElement(axValue(app, kAXMainWindowAttribute))
  else {
    fillCallback("unsafe", "无法确认微信当前窗口，未填入；已保留复制。", callback)
    return
  }
  guard let focused = axElement(axValue(app, kAXFocusedUIElementAttribute)) else {
    fillCallback("unsafe", "请先在微信聊天输入框点一下，再点填入；已保留复制。", callback)
    return
  }
  let role = axText(focused, kAXRoleAttribute) ?? ""
  let placeholder = axText(focused, kAXPlaceholderValueAttribute) ?? ""
  let isInput =
    role == "AXTextArea"
    || (role == "AXTextField" && !placeholder.contains("搜") && !placeholder.contains("查找"))
  guard isInput else {
    fillCallback("unsafe", "当前焦点不是微信聊天输入框，未填入；已保留复制。", callback)
    return
  }
  guard let focusedWindow = axParentWindow(focused),
    CFEqual(focusedWindow, window)
  else {
    fillCallback("unsafe", "无法确认输入框属于当前微信窗口，未填入；已保留复制。", callback)
    return
  }
  guard let windowFrame = axFrame(window), let fieldFrame = axFrame(focused),
    fieldFrame.midY > windowFrame.minY + windowFrame.height * 0.45
  else {
    fillCallback("unsafe", "当前焦点不在聊天输入区，未填入；已保留复制。", callback)
    return
  }
  let before = axString(focused, kAXValueAttribute)
  guard before.ok else {
    fillCallback("unsafe", "无法确认输入框是否为空，未写入；已保留复制。", callback)
    return
  }
  if let existing = before.value, !existing.isEmpty {
    fillCallback("occupied", "微信输入框已有内容，未覆盖；已保留复制。", callback)
    return
  }
  // AXValue writes are rejected by WeChat's custom editor; paste only after
  // confirming WeChat is frontmost and the field is empty, then read it back.
  guard pasteIntoWeChat(running, text) else {
    fillCallback("unsafe", "未能向微信输入框发送粘贴，未填入；已保留复制。", callback)
    return
  }
  usleep(350_000)
  let afterFocused =
    axElement(axValue(app, kAXFocusedUIElementAttribute)) ?? focused
  let after = axString(afterFocused, kAXValueAttribute)
  guard after.ok else {
    fillCallback("unsafe", "已尝试填入，但无法校验输入内容，请核对；未发送，已保留复制。", callback)
    return
  }
  let value = after.value ?? ""
  if value == text {
    fillCallback("filled", "已填入微信输入框，请核对后由您本人发送。", callback)
  } else if value.isEmpty {
    fillCallback("unsafe", "微信输入框未接受粘贴，请手动粘贴；已保留复制。", callback)
  } else {
    fillCallback("unsafe", "填入后内容校验不一致，请核对微信输入框；未发送，已保留复制。", callback)
  }
}

/// Confirms a fresh frame still shows the expected customer, focuses WeChat,
/// pastes only into a confirmed empty chat input, verifies it, and never sends.
@_cdecl("sidecar_fill")
public func sidecarFill(
  _ expectedPtr: UnsafePointer<CChar>, _ textPtr: UnsafePointer<CChar>,
  _ callback: @escaping @convention(c) (UnsafePointer<CChar>) -> Void
) {
  dispatchPrecondition(condition: .onQueue(.main))
  let expected = normalizedTitle(String(cString: expectedPtr))
  let text = String(cString: textPtr)
  if expected.isEmpty || text.isEmpty {
    fillCallback("unsafe", "内容或客户为空，已保留复制。", callback)
    return
  }
  let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
  guard AXIsProcessTrustedWithOptions(options) else {
    fillCallback(
      "denied",
      "请在系统设置 → 隐私与安全性 → 辅助功能 中允许会话助手（授权后需重新打开应用）；已保留复制，可手动粘贴。",
      callback)
    return
  }
  guard
    let running = NSRunningApplication.runningApplications(
      withBundleIdentifier: WeChatWindow.bundle
    ).first(where: { !$0.isHidden })
  else {
    fillCallback("unsafe", "未找到微信窗口，已保留复制。", callback)
    return
  }
  freshCustomerTitle { liveTitle in
    guard let liveTitle else {
      fillCallback("unsafe", "无法确认微信当前会话（请确认微信窗口未最小化），未填入；已保留复制。", callback)
      return
    }
    guard !liveTitle.isEmpty, liveTitle == expected else {
      fillCallback("mismatch", "微信当前会话已切换或无法确认是待填入客户，未填入；已保留复制。", callback)
      return
    }
    _ = running.activate(options: [.activateIgnoringOtherApps])
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
      performFill(running, text, callback)
    }
  }
}
