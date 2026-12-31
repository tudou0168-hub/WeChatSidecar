import test from "node:test";
import assert from "node:assert/strict";
import {
  canAnalyze,
  canFill,
  customerLocked,
  fillOutcomeMessage,
  frameCustomerKey,
  shouldAcceptResult,
  updateReply,
} from "../src/assistant.ts";

const frame = (title, status = "reading", confidence = 1, texts = ["你好"]) => ({
  source: "live",
  window: 1,
  status,
  result: {
    title,
    confidence,
    inset: 0,
    messages: texts.map((text) => ({ text, side: "peer", score: 1 })),
  },
});

test("customer switch invalidates old analysis and in-flight results", () => {
  const a = frame("客户甲");
  const b = frame("客户乙");
  const keyA = frameCustomerKey(a);
  assert.notEqual(keyA, frameCustomerKey(b));
  assert.equal(shouldAcceptResult(1, 1, keyA, frameCustomerKey(a)), true);
  // Result for 甲 arrives after switching to 乙.
  assert.equal(shouldAcceptResult(1, 1, keyA, frameCustomerKey(b)), false);
  // A newer request was started while the old one was in flight.
  assert.equal(shouldAcceptResult(1, 2, keyA, keyA), false);
  // Uncertain identity is never accepted.
  assert.equal(customerLocked(frame("客户甲", "reading", 0.4)), false);
  assert.equal(customerLocked(frame("客户甲", "scanning", 1)), false);
  assert.equal(customerLocked(frame("", "reading", 1)), false);
  assert.equal(canAnalyze(frame("客户甲", "reading", 1, ["  "])), false);
});

test("fill requires the same confirmed customer still on screen", () => {
  assert.equal(canFill(frame("客户甲"), "客户甲"), true);
  assert.equal(canFill(frame("客户甲"), "客户乙"), false);
  assert.equal(canFill(frame("客户甲", "scanning"), "客户甲"), false);
  assert.equal(canFill(frame("客户甲", "reading", 0.5), "客户甲"), false);
  assert.equal(canFill(frame(""), ""), false);
});

test("editing one reply keeps the other two types intact", () => {
  const analysis = {
    needs: ["需要三台"],
    emotion: { label: "着急", evidence: "周五前能到吗" },
    budget: { clue: "", evidence: "" },
    missing: ["地址"],
    risk: "",
    replies: {
      recommend: { text: "推荐A", basis: "需求" },
      empathize: { text: "共情B", basis: "原话" },
      advance: { text: "推进C", basis: "缺信息" },
    },
  };
  const edited = updateReply(analysis, "empathize", "改过的共情");
  assert.equal(edited.replies.empathize.text, "改过的共情");
  assert.equal(edited.replies.recommend.text, "推荐A");
  assert.equal(edited.replies.advance.text, "推进C");
  assert.equal(analysis.replies.empathize.text, "共情B");
});

test("fill failures keep the copied fallback and never report sent", () => {
  const filled = fillOutcomeMessage("filled", "已填入微信输入框，请核对。", true);
  assert.match(filled, /未发送/);
  for (const status of ["mismatch", "occupied", "unsafe", "denied", "error"]) {
    const msg = fillOutcomeMessage(status, "未覆盖；", true);
    assert.match(msg, /已复制到剪贴板/);
    assert.doesNotMatch(msg, /已发送/);
    assert.match(fillOutcomeMessage(status, "未覆盖；", false), /手动选中/);
  }
});
