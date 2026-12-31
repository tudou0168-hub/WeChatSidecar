import test from "node:test";
import assert from "node:assert/strict";
import {
  ANALYSIS_CACHE_LIMIT,
  cacheAnalysis,
  canAnalyze,
  canFill,
  conversationFingerprint,
  customerLocked,
  fillOutcomeMessage,
  frameCustomerKey,
  isCacheStale,
  shouldAcceptResult,
  shouldAutoGenerate,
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

test("analysis cache remembers same customer and marks updated chat stale", () => {
  const lines = [
    { side: "peer", text: "先看一台，含税报价" },
    { side: "me", text: "方便说下型号吗" },
  ];
  const entry = {
    analysis: { replies: { recommend: { text: "推荐" }, empathize: { text: "共情" }, advance: { text: "推进" } } },
    instruction: "先别报价",
    memoryUsed: 2,
    fingerprint: conversationFingerprint(lines),
  };
  const cache = new Map();
  const keyA = frameCustomerKey(frame("客户甲"));
  const keyB = frameCustomerKey(frame("客户乙"));
  cacheAnalysis(cache, keyA, entry);
  cacheAnalysis(cache, keyB, { ...entry, instruction: "乙的补充" });
  assert.equal(cache.get(keyA).instruction, "先别报价");
  assert.equal(cache.get(keyB).instruction, "乙的补充");
  assert.equal(isCacheStale(cache.get(keyA), lines), false);
  assert.equal(
    isCacheStale(cache.get(keyA), [...lines, { side: "peer", text: "交期多久" }]),
    true,
  );
  for (let i = 0; i < ANALYSIS_CACHE_LIMIT + 2; i++) {
    cacheAnalysis(cache, `k${i}`, { ...entry, fingerprint: keyA });
  }
  assert.equal(cache.size, ANALYSIS_CACHE_LIMIT);
  assert.equal(cache.has(keyA), false);
  assert.equal(cache.has(keyB), false);
});

test("auto generation triggers only for new peer messages in the same confirmed customer", () => {
  const base = frame("客户甲", "reading", 1, ["在吗"]);
  const fp = conversationFingerprint(base.result.messages);
  assert.equal(shouldAutoGenerate(true, true, false, base, "客户甲", "old"), true);
  assert.equal(shouldAutoGenerate(true, true, false, base, "客户甲", fp), false);
  assert.equal(shouldAutoGenerate(true, true, true, base, "客户甲", "old"), false);
  assert.equal(shouldAutoGenerate(false, true, false, base, "客户甲", "old"), false);
  assert.equal(shouldAutoGenerate(true, false, false, base, "客户甲", "old"), false);
  assert.equal(shouldAutoGenerate(true, true, false, base, "客户乙", "old"), false);
  const meLast = frame("客户甲", "reading", 1, ["在吗", "我晚点回复"]);
  meLast.result.messages[1].side = "me";
  assert.equal(shouldAutoGenerate(true, true, false, meLast, "客户甲", "old"), false);
  const newPeer = frame("客户甲", "reading", 1, ["在吗", "我晚点回复", "今天能发货吗"]);
  newPeer.result.messages[1].side = "me";
  assert.equal(shouldAutoGenerate(true, true, false, newPeer, "客户甲", fp), true);
});
