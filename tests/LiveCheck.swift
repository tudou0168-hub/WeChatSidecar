import AppKit

// Optional manual test. Use an already visible test chat. Do not log any personal data.
@main struct LiveCheck {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    guard CGPreflightScreenCaptureAccess(), WeChatWindow.current() != nil else {
      print("No visible window or no screen capture access")
      return
    }
    let c = Controller.shared
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 356, height: 550), styleMask: .titled,
      backing: .buffered, defer: false)
    panel.title = "会话助手 · 窗口检查"
    c.panel = panel
    c.start("live")
    defer {
      c.stop()
      panel.orderOut(nil)
    }
    let start = Date()
    while -start.timeIntervalSinceNow < 25 {
      if let r = c.result {
        print(
          "status", c.state, "side", c.dock, "inset", r.inset, "title", !r.title.isEmpty,
          "messages", r.messages.count, "peer", r.messages.filter { $0.side == "peer" }.count, "me",
          r.messages.filter { $0.side == "me" }.count, "ms", Int(-start.timeIntervalSinceNow * 1000)
        )
        return
      }
      if ["failed", "paused", "waiting"].contains(c.state) { break }
      try await Task.sleep(nanoseconds: 80_000_000)
    }
    print("status", c.state)
  }
}
