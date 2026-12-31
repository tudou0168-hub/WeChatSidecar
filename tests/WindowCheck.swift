import AppKit
import ScreenCaptureKit

// Run with --live only to evaluate the already selected WeChat conversation.
// Emit sizes and counters only, with no text, images, handles, or identifiers.
@main struct WindowCheck {
  @MainActor static func main() async throws {
    let app = NSApplication.shared
    let live = CommandLine.arguments.contains("--live")
    var fixture: NSWindow?
    if !live {
      let w = NSWindow(
        contentRect: NSRect(x: 100, y: 200, width: 824, height: 606), styleMask: [.titled],
        backing: .buffered, defer: false)
      w.title = "侧栏窗口测试 · 虚构消息"
      w.contentView = DemoView(frame: CGRect(x: 0, y: 0, width: 824, height: 606))
      w.orderFrontRegardless()
      fixture = w
    } else {
      guard
        let wechat = NSRunningApplication.runningApplications(
          withBundleIdentifier: WeChatWindow.bundle
        ).first
      else {
        print("WeChat not running")
        return
      }
      _ = wechat.activate(options: [])
    }
    try await Task.sleep(nanoseconds: 700_000_000)
    let target =
      live
      ? WeChatWindow.current() : Target(id: UInt32(fixture!.windowNumber), frame: fixture!.frame)
    guard let target else {
      print("No visible target")
      return
    }
    guard !live || CGPreflightScreenCaptureAccess() else {
      print("Screen capture unavailable")
      return
    }
    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    guard
      let w = content.windows.first(where: {
        $0.windowID == target.id
          && (!live || $0.owningApplication?.bundleIdentifier == WeChatWindow.bundle)
      })
    else {
      print("Not shareable")
      return
    }
    let frame = target.frame
    let work = NSScreen.screens.max(by: { $0.frame.overlap(frame) < $1.frame.overlap(frame) })!
      .visibleFrame
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 356, height: 480), styleMask: .titled,
      backing: .buffered, defer: false)
    panel.title = "会话助手 · 定位测试"
    let expected = Dock.frame(for: frame, work: work, preferLeft: false)
    panel.setFrame(expected, display: true)
    panel.orderFrontRegardless()
    defer {
      panel.orderOut(nil)
      fixture?.orderOut(nil)
    }
    let start = Date()
    guard
      let img = await withCheckedContinuation({ cc in
        WeChatWindow.capture(w, size: frame.size) { cc.resume(returning: $0) }
      })
    else {
      print("No frame")
      return
    }
    let raster = Raster(img, size: frame.size)
    let inset = raster.split(-1)
    let read = try VisionReader.read(img, raster: raster, inset: inset, bottom: 148)
    print(
      "size", Int(frame.width), Int(frame.height), "alignment", panel.frame == expected, "overlap",
      frame.intersects(panel.frame), "inset", inset, "title", !read.title.isEmpty, "lines",
      read.messages.count, "peer", read.messages.filter { $0.side == "peer" }.count, "me",
      read.messages.filter { $0.side == "me" }.count, "ms", Int(-start.timeIntervalSinceNow * 1000))
    if !live {
      guard read.title == Sample.names[0], read.messages.count == 6 else {
        print("FAIL: sample window")
        exit(1)
      }
      print("PASS: ScreenCaptureKit → Vision")
    }
    _ = app
  }
}
