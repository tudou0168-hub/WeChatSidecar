import CoreGraphics
import Foundation
import Vision

struct Bubble: Codable, Equatable {
  var side: String
  var text: String
  var score: Float
}
struct Readout: Codable {
  var title = ""
  var confidence: Float = 0
  var messages: [Bubble] = []
  var inset: Int = 0
}
struct Mark {
  let box: CGRect
  let text: String
  let score: Float
}

// A small, top-down local raster for separator detection and change checks.
// Pixels are never returned by the bridge.
struct Raster {
  let width: Int
  let height: Int
  let data: [UInt8]
  init(_ image: CGImage, size: CGSize) {
    let w = max(1, Int(size.width))
    let h = max(1, Int(size.height))
    width = w
    height = h
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    bytes.withUnsafeMutableBytes { raw in
      let ctx = CGContext(
        data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
        bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      ctx.interpolationQuality = .low
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    data = bytes
  }
  func diff(_ a: Int, _ b: Int) -> Int {
    max(
      abs(Int(data[a]) - Int(data[b])), abs(Int(data[a + 1]) - Int(data[b + 1])),
      abs(Int(data[a + 2]) - Int(data[b + 2])))
  }
  func split(_ inset: Int) -> Int {
    if inset >= 0 { return min(inset, max(0, width - 255)) }
    guard width >= 660, height >= 300 else { return 0 }
    var best = 0
    var high = 0
    // A divider must run through most of the window, not just the selected row.
    for x in 185...min(490, width - 320) {
      var sum = 0
      var hits = 0
      for y in stride(from: 12, to: height - 12, by: 6) {
        let i = (y * width + x) * 4
        let d = max(diff(i, i - 4), diff(i, i + 4))
        if d >= 4 { hits += 1 }
        sum += min(28, d)
      }
      if hits * 10 > (height - 24) && sum > high {
        best = x
        high = sum
      }
    }
    return best
  }
  func headerEnd(inset: Int) -> Int {
    // Some standalone windows keep the macOS title bar above the chat header.
    // Find a continuous horizontal divider rather than assuming the same offset.
    var best = 0
    var high = 0
    for y in 45...min(100, height - 2) {
      var hits = 0
      var score = 0
      for x in stride(from: inset + 8, to: width - 8, by: 6) {
        let i = (y * width + x) * 4
        let d = diff(i, i + 4 * width)
        if d >= 4 { hits += 1 }
        score += min(35, d)
      }
      if hits * 10 > (width - inset) && score > high {
        best = y + 1
        high = score
      }
    }
    return best == 0 ? 55 : best
  }
  func fingerprint(x: Int, y: Int, end: Int) -> Int {
    var h = Hasher()
    for row in stride(from: y, to: min(height, end), by: 3) {
      for col in stride(from: x, to: width - 16, by: 4) {
        h.combine(data[4 * (row * width + col) + 1] >> 3)
      }
    }
    return h.finalize()
  }
  func greenAt(_ x: Int, _ y: Int) -> Bool {
    guard x >= 0, x < width, y >= 0, y < height else { return false }
    let i = 4 * (y * width + x)
    return Int(data[i + 1]) - Int(data[i]) > 24 && Int(data[i + 1]) - Int(data[i + 2]) > 14
  }
  func green(_ box: CGRect) -> Bool {
    let y = Int(box.midY)
    let points = [
      Int(box.minX) - 6, Int(box.minX) - 2, Int(box.maxX) + 4,
    ]
    // Sample a few pixels around the text box so antialiasing or a short line
    // does not hide WeChat's green outgoing bubble.
    for x in points {
      for dy in [-2, 0, 2] {
        if greenAt(x, y + dy) { return true }
      }
    }
    return greenAt(Int(box.minX) - 6, Int(box.minY) - 3)
  }
}

enum VisionReader {
  static func marks(_ image: CGImage, in rect: CGRect, size: CGSize) throws -> [Mark] {
    let sx = CGFloat(image.width) / size.width
    let sy = CGFloat(image.height) / size.height
    let crop = rect.applying(CGAffineTransform(scaleX: sx, y: sy)).integral
    guard let roi = image.cropping(to: crop) else { return [] }
    let req = VNRecognizeTextRequest()
    req.recognitionLanguages = ["zh-Hans", "en-US", "zh-Hant"]
    req.usesLanguageCorrection = false
    req.recognitionLevel = .accurate
    req.minimumTextHeight = 0.009
    try VNImageRequestHandler(cgImage: roi, options: [:]).perform([req])
    return (req.results ?? []).compactMap { result -> Mark? in
      guard let top = result.topCandidates(1).first else { return nil }
      let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, top.confidence >= 0.22 else { return nil }
      let b = result.boundingBox
      return Mark(
        box: CGRect(
          x: rect.minX + b.minX * rect.width, y: rect.minY + (1 - b.maxY) * rect.height,
          width: b.width * rect.width, height: b.height * rect.height),
        text: text, score: top.confidence)
    }.sorted { $0.box.midY < $1.box.midY }
  }
  static func read(_ image: CGImage, raster: Raster, inset: Int, bottom: Int) throws -> Readout {
    let size = CGSize(width: raster.width, height: raster.height)
    let x = CGFloat(inset)
    let w = size.width - x
    let h = size.height
    var output = Readout(inset: inset)
    guard w > 245, h > 245 else { return output }
    let end = CGFloat(raster.headerEnd(inset: inset))
    let head = CGRect(x: x + 9, y: max(4, end - 53), width: w - 58, height: min(end - 4, 52))
    let candidates = try marks(image, in: head, size: size).filter {
      $0.box.height >= 10 && $0.box.minY < end - 7
        && $0.text.rangeOfCharacter(from: .alphanumerics) != nil
    }
    // Keep the strongest line in the title bar. Never derive a name from message text.
    guard let title = candidates.max(by: { rank($0, end) < rank($1, end) }),
      !["微信", "WeChat", "搜索", "通讯录", "聊天记录", "收藏", "设置", "Search"].contains(title.text)
    else { return output }
    output.title = title.text
    output.confidence = title.score
    // Keep nearly the full chat width so long bubbles near either edge are not clipped.
    let body = CGRect(
      x: x + 4, y: end + 3, width: max(40, w - 8),
      height: max(12, h - end - 3 - CGFloat(bottom)))
    let lines = try marks(image, in: body, size: size)
    output.messages = bubbles(lines, raster: raster, inset: x, width: w)
    return output
  }
  static func rank(_ mark: Mark, _ end: CGFloat) -> Double {
    min(24, mark.box.height) + Double(mark.score) * 4 + min(6, Double(mark.text.count)) - abs(
      mark.box.midY - (end - 27)) * 0.3
  }
  static func bubbles(_ lines: [Mark], raster: Raster, inset: CGFloat, width: CGFloat) -> [Bubble] {
    var result: [Bubble] = []
    var last: CGRect?
    for line in lines {
      let b = line.box
      let l = b.minX - inset
      let r = inset + width - b.maxX
      let center = abs(l - r) < 38
      if center && (b.width < width * 0.45 || line.text.contains("撤回")) {
        last = nil
        continue
      }
      if b.height < 8 || b.height > 44
        || line.text.rangeOfCharacter(from: .alphanumerics) == nil
      { continue }
      // Green bubble on the right is always the user's own message. Otherwise
      // text bubbles sit beside an avatar column: left-starting bubbles are the
      // peer, right-only short bubbles are mine, and ambiguous ones stay unknown
      // rather than polluting the other speaker.
      let edge = max(78, width * 0.15)
      let side: String
      if raster.green(b) {
        side = "me"
      } else if l <= edge {
        side = "peer"
      } else if r <= edge && l > r + 24 {
        side = "me"
      } else if l < r - 24 {
        side = "peer"
      } else if r < l - 24 {
        side = "me"
      } else {
        side = "unknown"
      }
      if let prev = last, abs(b.minY - prev.minY) < 4,
        let old = result.last, old.side == side, old.text == line.text
      {
        // Duplicate OCR line from the same bubble.
        last = b
        continue
      }
      if let prev = last, b.minY - prev.maxY < 11, b.minY - prev.maxY > -4,
        abs(prev.minX - b.minX) < 16, let old = result.last, old.side == side
      {
        result[result.count - 1].text += "\n" + line.text
        result[result.count - 1].score = min(line.score, old.score)
      } else {
        result.append(Bubble(side: side, text: line.text, score: line.score))
      }
      last = b
    }
    return result
  }
}

struct Dock {
  static func frame(for target: CGRect, work: CGRect, preferLeft: Bool) -> CGRect {
    let gap: CGFloat = 7
    let right = work.maxX - target.maxX - gap
    let left = target.minX - work.minX - gap
    let useLeft = preferLeft ? (left >= 288 || left > right) : right < 288 && left > right
    let room = useLeft ? left : right
    let width = min(356, max(288, room))
    let height = min(work.height, max(382, target.height))
    let ideal = useLeft ? target.minX - width - gap : target.maxX + gap
    return CGRect(
      x: min(work.maxX - width, max(work.minX, ideal)),
      y: min(work.maxY - height, max(work.minY, target.maxY - height)),
      width: width, height: height
    ).integral
  }
}
