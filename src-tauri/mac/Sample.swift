import AppKit

// Rendered as pixels, then passed through the same Vision pipeline as a live frame.
enum Sample {
  static let names = ["林晓晴", "陈明远", "周小雨"]
  static let lines = [
    ["你好，上次的方案还有吗？", "有的，您现在方便看吗？", "我想确认一下价格", "安装时间可以安排吗？", "我先核实一下排期", "周五之前能到吗？"],
    ["想了解一下售后服务", "您比较关心哪方面？", "保修期有多久？", "我查一下产品资料", "好的，谢谢"],
    ["上次的报价还有效吗？", "您这次需要多少台？", "我们准备订三台", "还是上次的地址吗？", "这次送到上海"],
  ]
  static func image(
    _ index: Int, split: Int = 248, width: Int = 824, height: Int = 606, dark: Bool = false
  ) -> CGImage {
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSGraphicsContext.current!.cgContext.scaleBy(x: 2, y: 2)
    let w = CGFloat(width)
    let h = CGFloat(height)
    let x = CGFloat(split)
    let ink = dark ? NSColor.white : NSColor.black
    func rect(
      _ a: CGFloat, _ y: CGFloat, _ bw: CGFloat, _ bh: CGFloat, _ color: NSColor,
      _ radius: CGFloat = 0
    ) {
      color.setFill()
      NSBezierPath(
        roundedRect: CGRect(x: a, y: h - y - bh, width: bw, height: bh), xRadius: radius,
        yRadius: radius
      ).fill()
    }
    func text(_ str: String, _ a: CGFloat, _ y: CGFloat, _ font: CGFloat, _ color: NSColor? = nil) {
      (str as NSString).draw(
        at: NSPoint(x: a, y: h - y - font * 1.35),
        withAttributes: [
          .font: NSFont.systemFont(ofSize: font, weight: font >= 17 ? .medium : .regular),
          .foregroundColor: color ?? ink,
        ])
    }
    rect(0, 0, w, h, NSColor(white: dark ? 0.13 : 0.96, alpha: 1))
    if split > 0 {
      rect(0, 0, x, h, NSColor(white: dark ? 0.23 : 0.89, alpha: 1))
      rect(x - 1, 0, 1, h, .gray)
      text("模拟会话", 22, 15, 17)
      for (i, name) in names.enumerated() {
        let y = 60 + CGFloat(i) * 64
        if i == index { rect(10, y, x - 20, 56, NSColor(white: dark ? 0.35 : 1, alpha: 0.95), 10) }
        rect(22, y + 11, 34, 34, [NSColor.systemTeal, .systemBlue, .systemOrange][i], 10)
        text(name, 68, y + 17, 15)
      }
    }
    text(names[index], x + 22, 15, 18)
    rect(x, 54, w - x, 1, .lightGray)
    text("10:26", x + (w - x) / 2 - 17, 66, 12, .gray)
    for (i, str) in lines[index].enumerated() {
      let me = [1, 4].contains(i) && index == 0 || (index != 0 && i % 2 == 1)
      let y = 97 + CGFloat(i) * 54
      let tw =
        (str as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 16)]).width + 25
      let a = me ? w - 60 - tw : x + 60
      rect(me ? w - 50 : x + 16, y, 34, 34, me ? .systemGreen : .systemTeal, 8)
      rect(
        a, y, tw, 37,
        me
          ? NSColor(srgbRed: 0.64, green: 0.92, blue: 0.39, alpha: 1) : (dark ? .darkGray : .white),
        7)
      text(str, a + 12, y + 7, 16, me ? .black : ink)
    }
    rect(x, h - 155, w - x, 1, .lightGray)
    text("输入区不参与识别", x + 20, h - 95, 15, .gray)
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.cgImage!
  }
}
