import test from "node:test";
import assert from "node:assert/strict";
import { join, ViewHistory } from "../src/reader.ts";
const msg = (text) => ({ text, side: "peer", score: 1 });
const list = (s) => Array.from(s, msg);
test("overlap is directional and repeated text survives", () => {
  assert.deepEqual(join(list("ABC"), list("BCDD")), list("ABCDD"));
  assert.deepEqual(join(list("BCD"), list("ABC")), list("ABCD"));
  assert.deepEqual(join(list("ABC"), list("CDE")), list("CDE"));
  assert.deepEqual(join(list("AAA"), list("AAB")), list("AAB"));
  assert.deepEqual(join(list("ABC"), list("XYZ")), list("XYZ"));
});
test("different windows, titles and breaks drop history", () => {
  const h = new ViewHistory();
  const read = (window, title, text) =>
    h.apply({
      source: "live",
      window,
      result: { title, confidence: 1, messages: list(text) },
      status: "reading",
    }).result.messages;
  read(1, "陈", "ABC");
  assert.deepEqual(read(1, "陈", "BCD"), list("ABCD"));
  assert.deepEqual(read(2, "陈", "CDE"), list("CDE"));
  assert.deepEqual(read(2, "叶", "DEF"), list("DEF"));
  h.apply({ status: "scanning" });
  assert.deepEqual(read(2, "叶", "EFG"), list("EFG"));
});
