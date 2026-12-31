import AppKit
import ScreenCaptureKit

// Offline checks for fill input classification, OCR matching, and typing guards.
@main struct FillCheck {
  static func main() {
    precondition(fillNormalize("你好， 世界！\n") == "你好世界")
    precondition(!fillOCRMatches("你好", "你好呀"))
    precondition(fillOCRMatches("好的，我晚点回复您。", "好的我晚点回复您"))

    precondition(fillLooksLikePlaceholder("输入消息", placeholder: "输入消息"))
    precondition(fillLooksLikePlaceholder("输入消息", placeholder: ""))
    precondition(!fillLooksLikePlaceholder("消息收到了", placeholder: "输入消息"))

    precondition(classifyInputOCR([], placeholder: "") == .empty)
    precondition(classifyInputOCR(["输入消息"], placeholder: "") == .empty)
    precondition(
      classifyInputOCR(["客户说：消息收到了"], placeholder: "输入消息")
        == .content("客户说：消息收到了"))

    precondition(canDirectType("你好 hi 😀"))
    precondition(!canDirectType("第一行\n第二行"))
    precondition(!canDirectType(""))
    precondition(Array("😀".utf16).count == 2)

    let geo = geometricInput(CGRect(x: 100, y: 50, width: 880, height: 640))
    precondition(geo.rect.width > 300 && geo.rect.height > 40)
    precondition(geo.point.x > 100 && geo.point.x < 980)
    precondition(geo.point.y > 50 + 640 * 0.78 && geo.point.y < 690)
    precondition(changedFraction([0, 0, 0, 0], [0, 0, 0, 0]) == 0)
    precondition(changedFraction([0, 0, 0, 0], [200, 200, 200, 255]) == 1)

    print("PASS: FillCheck")
  }
}
