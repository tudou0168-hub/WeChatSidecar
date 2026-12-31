import { HistoryCache } from "./upstream/agent/src/history-cache.ts";
export type Message = {
  text: string;
  side: "me" | "peer" | "unknown";
  score: number;
};
export type Readout = {
  title: string;
  confidence: number;
  inset: number;
  messages: Message[];
};
export type Frame = {
  revision: number;
  window: number;
  status: string;
  source: string;
  dock: string;
  result?: Readout | null;
};
const same = (a: Message, b: Message) => a.side === b.side && a.text === b.text;

// Merge only when an ordered, unambiguous overlap proves continuity.
// A single "好的" or repeated run is not a reliable join.
export function join(before: Message[], next: Message[]): Message[] {
  if (!before.length || !next.length) return next;
  const matches = (a: Message[], b: Message[]) =>
    a.every((m, n) => same(m, b[n]));
  if (before.length === next.length && matches(before, next)) return next;
  const unique = (v: Message[]) =>
    new Set(v.map((m) => m.side + "|" + m.text)).size >= 2;
  if (!unique(next)) return next;
  const occurrences = before.filter(
    (_, i) =>
      i + next.length <= before.length && matches(next, before.slice(i)),
  ).length;
  if (occurrences === 1) return before;
  for (let n = Math.min(before.length, next.length); n >= 2; n--) {
    const a = before.slice(-n),
      b = next.slice(-n);
    const after = unique(a) && matches(a, next),
      prior = unique(b) && matches(b, before);
    if (after && prior) return next;
    if (after) return [...before, ...next.slice(n)].slice(-300);
    if (prior) return [...next, ...before.slice(n)].slice(0, 300);
  }
  return next;
}
export class ViewHistory {
  cache = new HistoryCache(1, 300);
  last = "";
  apply(frame: Frame) {
    const result = frame.result;
    if (!result || frame.status !== "reading" || result.confidence < 0.55) {
      this.last = "";
      this.cache.clear();
      return frame;
    }
    const scope = frame.source + "-" + frame.window;
    const key = JSON.stringify([scope, result.title]);
    if (this.last !== key) this.cache.clear();
    this.last = key;
    const messages = join(
      this.cache.get(scope, result.title)?.messages ?? [],
      result.messages,
    );
    this.cache.set(scope, result.title, {
      messages,
      nextMessages: null,
      sourceGeneration: String(frame.revision),
      group: null,
    });
    return { ...frame, result: { ...result, messages } };
  }
}
