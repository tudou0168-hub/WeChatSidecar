import AppKit

@main struct Tests {
  static func main() throws {
    var count = 0
    for i in 0..<3 {
      for split in [0, 248, 302] {
        for dark in [true, false] {
          let width = split == 0 ? 592 : 824
          let img = Sample.image(i, split: split, width: width, dark: dark)
          let raster = Raster(img, size: CGSize(width: width, height: 606))
          let x = raster.split(-1)
          let output = try VisionReader.read(img, raster: raster, inset: x, bottom: 150)
          if abs(x - split) > 3 || output.title != Sample.names[i]
            || output.messages.count != Sample.lines[i].count
          {
            print("FAIL", split, dark, output)
            exit(1)
          }
          for (n, b) in output.messages.enumerated() {
            let me = i == 0 ? [1, 4].contains(n) : n % 2 == 1
            if b.side != (me ? "me" : "peer") || b.text.contains("输入区")
              || !b.text.contains(String(Sample.lines[i][n].prefix(2)))
            {
              print("FAIL", b)
              exit(1)
            }
            count += 1
          }
        }
      }
    }
    let area = CGRect(x: -1500, y: 35, width: 1500, height: 900)
    for x in stride(from: -1500, through: 0, by: 5) {
      let target = CGRect(x: x, y: 140, width: 850, height: 615)
      let dock = Dock.frame(for: target, work: area, preferLeft: false)
      precondition(area.contains(dock))
      precondition(!dock.intersects(target))
      precondition(dock.height == target.height)
    }
    print(
      "PASS: 18 Vision frames /", count,
      "message directions and text starts / 301 docking positions")
  }
}
