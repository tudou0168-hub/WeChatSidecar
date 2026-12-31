import AppKit

@main struct SwitchTests {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    let controller = Controller.shared
    let panel = NSPanel(
      contentRect: NSRect(x: 10, y: 10, width: 320, height: 600), styleMask: .titled,
      backing: .buffered, defer: false)
    controller.panel = panel
    controller.start("sample")
    var times = [TimeInterval]()
    for i in 0..<100 {
      let start = Date()
      let current = (i * 2) % 3
      if i % 5 == 0 {
        controller.select((current + 1) % 3)
        controller.select((current + 2) % 3)
      }
      controller.select(current)
      try expect(controller.result == nil && controller.state == "scanning", "stale after switch")
      while controller.state != "reading" && -start.timeIntervalSinceNow < 30 {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      try expect(controller.result?.title == Sample.names[current], "title mismatch")
      try expect(controller.result?.messages.count == Sample.lines[current].count, "message count")
      guard let demo = controller.demo else { throw Failure(reason: "no demo") }
      var frame = demo.frame
      frame.origin.x += (i % 2 == 0 ? 15 : -15)
      demo.setFrame(frame, display: true)
      controller.update()
      try expect(
        abs(panel.frame.minX - frame.maxX - 7) < 2 || abs(frame.minX - panel.frame.maxX - 7) < 2,
        "dock")
      times.append(-start.timeIntervalSinceNow)
    }
    controller.stop()
    try expect(controller.result == nil && controller.demo == nil, "stop")
    print(
      "PASS 100 fixture switches, 20 bursts, 100 window moves. p95 ms",
      Int(times.sorted()[94] * 1000), "max ms", Int(times.max()! * 1000))
  }
  struct Failure: Error { let reason: String }
  static func expect(_ condition: Bool, _ reason: String) throws {
    if !condition { throw Failure(reason: reason) }
  }
}
