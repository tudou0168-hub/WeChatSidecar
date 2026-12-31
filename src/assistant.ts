import type { Frame } from "./reader";

export type ReplyKind = "recommend" | "empathize" | "advance";
export const REPLY_KINDS: ReplyKind[] = ["recommend", "empathize", "advance"];
export const REPLY_LABELS: Record<ReplyKind, string> = {
  recommend: "推荐",
  empathize: "共情",
  advance: "推进",
};
export type Reply = { text: string; basis: string };
export type Analysis = {
  needs: string[];
  emotion: { label: string; evidence: string };
  budget: { clue: string; evidence: string };
  missing: string[];
  risk: string;
  replies: Record<ReplyKind, Reply>;
};
export type ChatReply = { analysis: Analysis; memory_used: number };
export type FillOutcome = { status: string; message: string };
export type SettingsView = {
  endpoint: string;
  model: string;
  enabled: boolean;
  style_learning: boolean;
  has_key: boolean;
};
export type MemoryItem = {
  customer: string;
  kind: string;
  side: string;
  text: string;
  status: string;
  ts: string;
};
export type ImportResult = { customers: number; messages: number; notes: number };

/** Identity of the customer currently shown; changed on window, source or OCR title change. */
export function frameCustomerKey(frame: Frame): string {
  const title = (frame.result?.title ?? "").trim();
  return title ? `${frame.source}|${frame.window}|${title}` : "";
}

/** True only when the current customer and its messages are safe to attribute. */
export function customerLocked(frame: Frame): boolean {
  const r = frame.result;
  return (
    frame.status === "reading" &&
    !!r &&
    r.confidence >= 0.55 &&
    r.title.trim().length > 0
  );
}

export function canAnalyze(frame: Frame): boolean {
  return (
    customerLocked(frame) &&
    !!frame.result?.messages.some((m) => m.text.trim().length > 0)
  );
}

/** Discard an in-flight result if the customer changed or a newer request started. */
export function shouldAcceptResult(
  requestSeq: number,
  currentSeq: number,
  requestKey: string,
  currentKey: string,
): boolean {
  return (
    requestSeq === currentSeq &&
    requestKey.length > 0 &&
    requestKey === currentKey
  );
}

/** Fill is allowed only for the exact customer whose replies are shown. */
export function canFill(frame: Frame, analysisCustomer: string): boolean {
  const r = frame.result;
  return (
    customerLocked(frame) &&
    !!r &&
    r.title.trim() === analysisCustomer.trim() &&
    analysisCustomer.trim().length > 0 &&
    frameCustomerKey(frame).length > 0
  );
}

export function updateReply(
  analysis: Analysis,
  kind: ReplyKind,
  text: string,
): Analysis {
  return {
    ...analysis,
    replies: {
      ...analysis.replies,
      [kind]: { ...analysis.replies[kind], text },
    },
  };
}

/** Never loses the copied fallback when fill is refused or fails. */
export function fillOutcomeMessage(
  status: string,
  message: string,
  copiedOk: boolean,
): string {
  if (status === "filled") return `${message}（未发送）`;
  const fallback = copiedOk
    ? "已复制到剪贴板，可手动粘贴。"
    : "请手动选中文字复制。";
  return `${message} ${fallback}`;
}
