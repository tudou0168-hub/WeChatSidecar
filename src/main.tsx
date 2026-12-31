import { useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import { invoke } from "@tauri-apps/api/core";
import {
  ArrowRight,
  ScanText,
  MessagesSquare,
  PanelRight,
  PanelLeft,
  Settings2,
  RefreshCw,
  Pause,
  Play,
  Search,
  Check,
  Copy,
  X,
  ShieldCheck,
  Monitor,
  MessageSquareText,
  AlertCircle,
  KeyRound,
  Sparkles,
  Database,
} from "lucide-react";
import { ViewHistory, type Frame, type Message } from "./reader";
import { textIncludes } from "./upstream/wxhelper/tools";
import {
  REPLY_KINDS,
  REPLY_LABELS,
  cacheAnalysis,
  canAnalyze,
  canFill,
  conversationFingerprint,
  customerLocked,
  fillOutcomeMessage,
  frameCustomerKey,
  isCacheStale,
  shouldAutoGenerate,
  updateReply,
  type Analysis,
  type AnalysisCacheEntry,
  type ChatReply,
  type FillOutcome,
  type ImportResult,
  type MemoryItem,
  type ReplyKind,
  type SettingsView,
} from "./assistant";

const analysisCache = new Map<string, AnalysisCacheEntry>();
import "./style.css";

const initial: Frame = {
  status: "idle",
  source: "idle",
  window: 0,
  revision: 0,
  dock: "free",
};
const states: Record<string, [string, string]> = {
  idle: [
    "连接微信窗口",
    "切换聊天，侧栏自动跟随。识别当前客户和屏幕里的文字消息。",
  ],
  permission: [
    "需要屏幕录制权限",
    "请在系统设置中允许「会话助手」录制屏幕，退出并重新打开助手。",
  ],
  waiting: [
    "等待微信窗口",
    "请把微信的聊天窗口切到前台。窗口最小化时会暂停读取。",
  ],
  paused: ["读取已暂停", "切回微信继续识别。"],
  locked: ["已停止读取", "屏幕锁定后，请重新连接微信。"],
  scanning: ["正在识别会话", "切换客户时，上一位客户的内容会立即清除。"],
  uncertain: [
    "未识别出聊天标题",
    "请确认已打开对话。可以点右上角调整识别区域，独立聊天窗口请将左侧宽度设为零。",
  ],
  failed: ["窗口读取失败", "请检查屏幕录制权限和当前窗口，或尝试重新连接。"],
};

function App() {
  const [frame, setFrame] = useState(initial),
    [query, setQuery] = useState(""),
    [prefs, setPrefs] = useState(false),
    [showModel, setShowModel] = useState(false),
    [tab, setTab] = useState<"chat" | "assistant" | "memory">("chat");
  const [settings, setSettings] = useState<SettingsView | null>(null);
  const [error, setError] = useState(""),
    [copied, setCopied] = useState(-1),
    [filter, setFilter] = useState(false);
  const [left, setLeft] = useState(-1),
    [bottom, setBottom] = useState(148);
  const list = useRef<HTMLDivElement>(null);
  const { source, status, result: r, dock } = frame;
  const sample = source === "sample",
    active = source !== "idle",
    title = r?.title || "";
  const contextKey = customerLocked(frame) ? frameCustomerKey(frame) : "";

  const loadSettings = async () => {
    try {
      setSettings(await invoke<SettingsView>("get_settings"));
    } catch {
      /* settings errors surface inside the settings panel */
    }
  };
  useEffect(() => {
    void loadSettings();
  }, []);

  const run = async (op: number, a = 0, b = 0) => {
    setError("");
    try {
      await invoke("control", { op, a, b });
    } catch (e) {
      setError(String(e));
    }
  };
  useEffect(() => {
    const history = new ViewHistory();
    let after = 0,
      done = false,
      timer = 0;
    async function poll() {
      try {
        const data = await invoke<Frame | null>("latest", { after });
        if (!done && data && data.revision > after) {
          after = data.revision;
          setFrame(history.apply(data));
        }
      } catch {
        if (!done) setError("本机识别服务未连接，请重新打开应用。");
      }
      if (!done) timer = window.setTimeout(poll, 160);
    }
    void poll();
    return () => {
      done = true;
      clearTimeout(timer);
    };
  }, []);
  useEffect(() => {
    setQuery("");
    setCopied(-1);
    setFilter(false);
  }, [title, frame.window]);
  useEffect(() => {
    if (list.current && !filter)
      list.current.scrollTop = list.current.scrollHeight;
  }, [r, filter]);
  const [heading, desc] = states[status] ?? states.idle;
  const messages =
    r?.messages.filter(
      (m) => (!filter || m.side === "peer") && textIncludes(m.text, query),
    ) ?? [];
  const copy = async (text: string, n: number) => {
    try {
      await navigator.clipboard.writeText(text);
      setCopied(n);
      setTimeout(() => setCopied(-1), 1300);
    } catch {
      setError("复制失败，请选中文字后按 ⌘C。");
    }
  };
  const recognition = prefs ? (
    <section className="prefs">
      <h2>识别区域</h2>
      <p>按微信窗口的实际布局调整，单位为屏幕点。设置在本次运行期间有效。</p>
      <label>
        左侧列表宽度 <b>{left === -1 ? "自动检测" : left}</b>
      </label>
      <div className="group">
        {[-1, 0, 280, 320].map((n, i) => (
          <button
            className={left === n ? "sel" : ""}
            key={n}
            onClick={() => setLeft(n)}
          >
            {["自动", "独立窗口", "280", "320"][i]}
          </button>
        ))}
      </div>
      <input
        type="range"
        min="0"
        max="620"
        value={Math.max(0, left)}
        onChange={(e) => setLeft(+e.target.value)}
        aria-label="左侧列表宽度"
      />
      <label>
        底部输入区高度 <b>{bottom}</b>
      </label>
      <input
        type="range"
        min="50"
        max="440"
        value={bottom}
        onChange={(e) => setBottom(+e.target.value)}
        aria-label="底部输入区高度"
      />
      <p>
        聊天标题不对时调整左侧宽度。若识别到草稿或漏掉末条消息，请调整底部高度。
      </p>
      <button
        className="primary"
        onClick={() => {
          run(5, left, bottom);
          setPrefs(false);
        }}
      >
        应用并重新识别
      </button>
      <button
        className="secondary"
        onClick={() => {
          setLeft(-1);
          setBottom(148);
          run(5, -1, 148);
          setPrefs(false);
        }}
      >
        恢复默认
      </button>
    </section>
  ) : null;

  return (
    <main>
      <header>
        <div className="brand">
          <MessagesSquare size={19} strokeWidth={2.15} />
        </div>
        <strong>会话助手</strong>
        <span className={"chip " + (sample ? "sample" : active ? "on" : "")}>
          <i />
          {sample ? "模拟" : active ? "本机读取" : "未连接"}
        </span>
        <span className="spacer" />
        {active && !showModel && !prefs && (
          <button title="立即重新识别" onClick={() => run(7)}>
            <RefreshCw size={16} />
          </button>
        )}
        <button
          title={showModel ? "关闭模型设置" : "模型设置"}
          className={showModel ? "selected" : ""}
          onClick={() => {
            setShowModel(!showModel);
            setPrefs(false);
          }}
        >
          {showModel ? <X /> : <KeyRound size={16} />}
        </button>
        <button
          title={prefs ? "关闭设置" : "调整识别区域"}
          className={prefs ? "selected" : ""}
          onClick={() => {
            setPrefs(!prefs);
            setShowModel(false);
          }}
        >
          {prefs ? <X /> : <Settings2 size={16} />}
        </button>
      </header>
      {error && (
        <button className="error" onClick={() => setError("")}>
          {error} <X size={13} />
        </button>
      )}
      {showModel ? (
        settings ? (
          <ModelSettings
            settings={settings}
            onSaved={(s) => {
              setSettings(s);
            }}
          />
        ) : (
          <section className="prefs">
            <h2>模型设置</h2>
            <p>正在读取本机设置…</p>
          </section>
        )
      ) : prefs ? (
        recognition
      ) : !r ? (
        <section className="start">
          <div className="picture">
            <div className="paper">
              <div className="bar" />
              <div className="line" />
              <div className="line short" />
              <div className="speech" />
            </div>
            <div className="mini">
              <ScanText size={24} />
              <div />
              <div />
            </div>
          </div>
          <h2>{heading}</h2>
          <p>{desc}</p>
          {status === "permission" && (
            <button className="secondary" onClick={() => run(6)}>
              打开系统设置 <ArrowRight size={15} />
            </button>
          )}
          {!active && (
            <>
              <button className="primary" onClick={() => run(1)}>
                <Monitor size={17} />
                {status === "permission" ? "重新连接" : "连接微信"}
              </button>
              <button className="secondary" onClick={() => run(2)}>
                <Play size={15} />
                体验模拟聊天
              </button>
            </>
          )}
          {active && status === "uncertain" && (
            <button className="secondary" onClick={() => setPrefs(true)}>
              调整识别区域
            </button>
          )}
        </section>
      ) : (
        <>
          <section className="profile">
            <div className="avatar">{Array.from(title)[0]}</div>
            <div className="name">
              <h2 title={title}>{title}</h2>
              <small>
                {r.confidence < 0.55 ? "标题待核对" : "窗口标题"} ·{" "}
                {r.messages.length} 条文字
              </small>
            </div>
            <button
              title="搜索当前记录"
              className={query ? "selected" : ""}
              onClick={() => {
                setTab("chat");
                document.getElementById("search")?.focus();
              }}
            >
              <Search size={17} />
            </button>
          </section>
          {sample && (
            <div className="group demos">
              {["林晓晴", "陈明远", "周小雨"].map((n, i) => (
                <button
                  className={n === title ? "sel" : ""}
                  key={i}
                  onClick={() => run(3, i)}
                >
                  {n}
                </button>
              ))}
            </div>
          )}
          <div className="tabs">
            <button
              className={tab === "chat" ? "sel" : ""}
              onClick={() => setTab("chat")}
            >
              对话
            </button>
            <button
              className={tab === "assistant" ? "sel" : ""}
              onClick={() => setTab("assistant")}
            >
              AI 助手
            </button>
            <button
              className={tab === "memory" ? "sel" : ""}
              onClick={() => setTab("memory")}
            >
              记忆
            </button>
          </div>
          {tab === "chat" && (
            <>
              <div className="tools">
                <input
                  id="search"
                  placeholder="搜索本次对话"
                  value={query}
                  onChange={(e) => setQuery(e.target.value)}
                />
                <button
                  className={filter ? "selected" : ""}
                  aria-pressed={filter}
                  onClick={() => setFilter(!filter)}
                >
                  只看对方
                </button>
              </div>
              <div className="items" ref={list}>
                {messages.length === 0 && (
                  <div className="empty">
                    <MessageSquareText size={22} />
                    {query || filter
                      ? "没有匹配的消息"
                      : "未读到文字，试试调整识别区域"}
                  </div>
                )}
                {messages.map((m, n) => (
                  <article key={n} className={m.side}>
                    <div className="who">
                      <i />
                      {m.side === "me"
                        ? "我"
                        : m.side === "peer"
                          ? "对方"
                          : "方向待核对"}
                      {m.score < 0.55 && (
                        <span>
                          <AlertCircle size={11} /> 请核对
                        </span>
                      )}
                      <button
                        title="复制这条消息"
                        onClick={() => copy(m.text, n)}
                      >
                        {copied === n ? (
                          <Check size={13} />
                        ) : (
                          <Copy size={13} />
                        )}
                      </button>
                    </div>
                    <div className="text">{m.text}</div>
                  </article>
                ))}
              </div>
            </>
          )}
          {customerLocked(frame) ? (
            <AssistantPanel
              key={contextKey}
              visible={tab === "assistant"}
              frame={frame}
              settings={settings}
              onOpenModel={() => {
                setShowModel(true);
                setPrefs(false);
              }}
              onOpenAccessibility={() => run(8)}
            />
          ) : tab === "assistant" ? (
            <section className="panel">
              <div className="notice">
                当前客户身份未确认，已清空旧结果，不会混用上一位客户的历史。
              </div>
              <p className="hint">
                请确认聊天标题清晰并重新识别（可点右上角调整识别区域）后再分析。
              </p>
            </section>
          ) : null}
          {tab === "memory" && (
            <MemoryPanel customer={title} onOpenModel={() => setShowModel(true)} />
          )}
        </>
      )}
      <footer>
        {active ? (
          <>
            <button onClick={() => run(4)} title="切换吸附方向">
              {dock === "left" ? (
                <PanelLeft size={15} />
              ) : (
                <PanelRight size={15} />
              )}
              {
                (
                  {
                    right: "右侧吸附",
                    left: "左侧吸附",
                    free: "等待窗口",
                    overlay: "空间不足 · 浮窗",
                  } as Record<string, string>
                )[dock]
              }
            </button>
            <span className="spacer" />
            <button
              onClick={() => {
                setPrefs(false);
                setShowModel(false);
                run(0);
              }}
            >
              <Pause size={14} />
              停止读取
            </button>
          </>
        ) : (
          <>
            <ShieldCheck size={15} />
            本地识别 · 仅启用模型时发送脱敏上下文 · 填入/发送均由我确认
          </>
        )}
      </footer>
    </main>
  );
}

function ModelSettings({
  settings,
  onSaved,
}: {
  settings: SettingsView;
  onSaved: (s: SettingsView) => void;
}) {
  const [endpoint, setEndpoint] = useState(settings.endpoint);
  const [model, setModel] = useState(settings.model);
  const [enabled, setEnabled] = useState(settings.enabled);
  const [styleLearning, setStyleLearning] = useState(settings.style_learning);
  const [hermesEnabled, setHermesEnabled] = useState(settings.hermes_enabled);
  const [hermesSkill, setHermesSkill] = useState(settings.hermes_skill || "wechat-sales-reply");
  const [autoGenerate, setAutoGenerate] = useState(settings.auto_generate);
  const [apiKey, setApiKey] = useState("");
  const [hasKey, setHasKey] = useState(settings.has_key);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");
  const [err, setErr] = useState("");

  const edit = (extra: Record<string, unknown> = {}) => ({
    endpoint: endpoint.trim(),
    model: model.trim(),
    enabled,
    styleLearning,
    hermesEnabled,
    hermesSkill: hermesSkill.trim(),
    autoGenerate: enabled && autoGenerate,
    apiKey: apiKey.trim() || null,
    clearKey: false,
    ...extra,
  });
  const save = async () => {
    setBusy(true);
    setErr("");
    setMessage("");
    try {
      const saved = await invoke<SettingsView>("save_settings", {
        edit: edit(),
      });
      setHasKey(saved.has_key);
      setApiKey("");
      onSaved(saved);
      setMessage("已保存。");
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };
  const test = async () => {
    setBusy(true);
    setErr("");
    setMessage("");
    try {
      setMessage(
        await invoke<string>("test_model", {
          edit: edit({ enabled: false }),
        }),
      );
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };
  const clearKey = async () => {
    setBusy(true);
    setErr("");
    setMessage("");
    try {
      const saved = await invoke<SettingsView>("save_settings", {
        edit: edit({ apiKey: null, clearKey: true }),
      });
      setHasKey(false);
      onSaved(saved);
      setMessage("已清除系统凭据库中的密钥。");
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };
  const presets: [string, string][] = [
    ["OpenAI", "https://api.openai.com/v1"],
    ["DeepSeek", "https://api.deepseek.com/v1"],
    ["Hermes", "http://127.0.0.1:8645/v1"],
  ];
  return (
    <section className="prefs scroll">
      <h2>模型设置</h2>
      <p>
        可使用本机 Hermes Agent（调用技能、禁用工具），或云端 OpenAI 兼容 Chat Completions 接口。云端密钥存入系统凭据库，不写入设置文件，也不显示在界面上。
      </p>
      <label className="check">
        <input
          type="checkbox"
          checked={hermesEnabled}
          onChange={(e) => {
            const on = e.target.checked;
            setHermesEnabled(on);
            if (on) {
              setEnabled(true);
              setAutoGenerate(true);
            }
          }}
        />
        <span>
          使用本机 Hermes Agent 生成（通过 CLI 调用指定技能；不启用工具，不读取微信数据库）
        </span>
      </label>
      {hermesEnabled ? (
        <>
          <label>Hermes 技能名称</label>
          <input
            value={hermesSkill}
            placeholder="wechat-sales-reply"
            onChange={(e) => setHermesSkill(e.target.value)}
          />
          <p className="hint">
            默认技能 <code>wechat-sales-reply</code> 随应用源码提供，需安装到本机 Hermes 技能目录。分析时会把当前对话、当前客户记忆与脱敏样例交给本机 Hermes Agent（其使用的模型由你的 Hermes 配置决定），不会直接请求上方云端接口。
          </p>
        </>
      ) : (
        <>
          <label>服务地址（Base URL）</label>
          <input
            value={endpoint}
            placeholder="https://api.example.com/v1"
            onChange={(e) => setEndpoint(e.target.value)}
          />
          <div className="group">
            {presets.map(([name, url]) => (
              <button key={name} onClick={() => setEndpoint(url)}>
                {name}
              </button>
            ))}
          </div>
          <label>模型名称</label>
          <input
            value={model}
            placeholder="例如 gpt-4o-mini / deepseek-chat"
            onChange={(e) => setModel(e.target.value)}
          />
          <label>
            API Key <b>{hasKey ? "已保存" : "未保存"}</b>
          </label>
          <input
            type="password"
            autoComplete="off"
            value={apiKey}
            placeholder={hasKey ? "已存于系统凭据库；留空保持不变" : "输入密钥（本地服务可留空）"}
            onChange={(e) => setApiKey(e.target.value)}
          />
        </>
      )}
      <label className="check">
        <input
          type="checkbox"
          checked={enabled}
          onChange={(e) => setEnabled(e.target.checked)}
        />
        <span>
          {hermesEnabled
            ? "启用 Hermes 分析（点击“分析”或开启下方自动生成时，调用本机 Hermes）"
            : "启用此模型（点击“分析”时，将当前对话和当前客户记忆脱敏后发送到上述地址）"}
        </span>
      </label>
      <label className="check">
        <input
          type="checkbox"
          checked={enabled && autoGenerate}
          disabled={!enabled}
          onChange={(e) => setAutoGenerate(e.target.checked)}
        />
        <span>
          新消息到达时自动生成并填入微信输入框（只填入推荐回复；不自动发送，仍需我点“确认发送”）
        </span>
      </label>
      <label className="check">
        <input
          type="checkbox"
          checked={styleLearning}
          onChange={(e) => setStyleLearning(e.target.checked)}
        />
        <span>
          允许风格学习（仅在我主动保存回复样例后，才把脱敏样例用于生成）
        </span>
      </label>
      {message && <div className="notice ok">{message}</div>}
      {err && <div className="notice err">{err}</div>}
      <div className="row">
        <button className="primary" disabled={busy} onClick={save}>
          {busy ? "处理中…" : "保存设置"}
        </button>
        <button className="secondary" disabled={busy} onClick={test}>
          测试连接
        </button>
      </div>
      {hasKey && !hermesEnabled && (
        <button className="secondary danger" disabled={busy} onClick={clearKey}>
          清除已保存的密钥
        </button>
      )}
      <p className="hint">
        云端模式选择 OpenAI / DeepSeek 预设或填写其他兼容地址，并填入对应 API Key；本机服务可留空密钥。Hermes 模式需要本机可用的 <code>hermes</code> 命令（或设置环境变量 <code>SIDECAR_HERMES_BIN</code>）。不勾选启用则不会发起任何模型请求。<b>“放进微信”后还需你本人点击“确认发送”，应用不会自动发送。</b>
      </p>
    </section>
  );
}

function InternalAnalysis({ analysis }: { analysis: Analysis }) {
  const list = (items: string[], empty: string) =>
    items.length ? items.join("；") : empty;
  return (
    <section className="insight">
      <div className="insight-head">
        <b>内部判断</b>
        <small>仅你可见 · 不发送</small>
      </div>
      <dl>
        <dt>明确需求</dt>
        <dd>{list(analysis.needs, "暂无明确需求")}</dd>
        <dt>情绪依据</dt>
        <dd>
          {analysis.emotion.label || analysis.emotion.evidence
            ? `${analysis.emotion.label || "情绪待核对"}${
                analysis.emotion.evidence
                  ? `（依据：${analysis.emotion.evidence}）`
                  : "（暂无原话依据）"
              }`
            : "暂无明确情绪线索"}
        </dd>
        <dt>预算线索</dt>
        <dd>
          {analysis.budget.clue || analysis.budget.evidence
            ? `${analysis.budget.clue || "线索待核对"}${
                analysis.budget.evidence
                  ? `（依据：${analysis.budget.evidence}）`
                  : ""
              }`
            : "暂无预算线索"}
        </dd>
        <dt>还缺的信息</dt>
        <dd>{list(analysis.missing, "暂无")}</dd>
        {analysis.risk && (
          <>
            <dt>需核实 / 风险</dt>
            <dd>{analysis.risk}</dd>
          </>
        )}
      </dl>
    </section>
  );
}

function ReplyCard({
  kind,
  text,
  basis,
  copied,
  canFillNow,
  styleSaved,
  styleLearning,
  onChange,
  onCopy,
  onFill,
  onStyle,
}: {
  kind: ReplyKind;
  text: string;
  basis: string;
  copied: boolean;
  canFillNow: boolean;
  styleSaved: boolean;
  styleLearning: boolean;
  onChange: (v: string) => void;
  onCopy: () => void;
  onFill: () => void;
  onStyle: () => void;
}) {
  return (
    <article className="reply-card">
      <div className="reply-head">
        <span className={`kind ${kind}`}>{REPLY_LABELS[kind]}</span>
        {basis && <small>依据：{basis}</small>}
      </div>
      <textarea
        className="reply-text"
        value={text}
        rows={3}
        onChange={(e) => onChange(e.target.value)}
        aria-label={`${REPLY_LABELS[kind]}回复`}
      />
      <div className="reply-actions">
        <div className="reply-main-actions">
          <button className="secondary" onClick={onCopy}>
            {copied ? <Check size={14} /> : <Copy size={14} />}
            {copied ? "已复制" : "复制"}
          </button>
          <button
            className="primary small"
            disabled={!canFillNow || !text.trim()}
            onClick={onFill}
            title={
              canFillNow
                ? "只填入微信输入框，不按回车、不发送"
                : "客户或识别状态已变化，请重新分析"
            }
          >
            放进微信
          </button>
        </div>
        {styleLearning && (
          <button
            className="secondary"
            onClick={onStyle}
            title="保存为本人表达样例，仅保存编辑后的文本"
          >
            {styleSaved ? "已存风格" : "存为我的语气"}
          </button>
        )}
      </div>
    </article>
  );
}

function AssistantPanel({
  visible,
  frame,
  settings,
  onOpenModel,
  onOpenAccessibility,
}: {
  visible: boolean;
  frame: Frame;
  settings: SettingsView | null;
  onOpenModel: () => void;
  onOpenAccessibility: () => void;
}) {
  const r = frame.result;
  const customer = (r?.title ?? "").trim();
  const cacheKey = frameCustomerKey(frame);
  const cached = analysisCache.get(cacheKey);
  const [instruction, setInstruction] = useState(cached?.instruction ?? "");
  const [analysis, setAnalysis] = useState<Analysis | null>(cached?.analysis ?? null);
  const [memoryUsed, setMemoryUsed] = useState(cached?.memoryUsed ?? 0);
  const [analyzedFingerprint, setAnalyzedFingerprint] = useState(cached?.fingerprint ?? "");
  const [restored, setRestored] = useState(!!cached?.analysis);
  const [analyzing, setAnalyzing] = useState(false);
  const [error, setError] = useState("");
  const [msg, setMsg] = useState("");
  const [fillDiag, setFillDiag] = useState("");
  const [copiedKind, setCopiedKind] = useState<ReplyKind | "">("");
  const [styleSaved, setStyleSaved] = useState<ReplyKind[]>([]);
  const [accessDenied, setAccessDenied] = useState(false);
  const [filled, setFilled] = useState<{
    customer: string;
    kind: ReplyKind;
    text: string;
  } | null>(null);
  const [sending, setSending] = useState(false);
  const seq = useRef(0);
  const alive = useRef(true);
  const frameRef = useRef(frame);
  frameRef.current = frame;
  const settingsRef = useRef(settings);
  settingsRef.current = settings;
  const visibleLines = (r?.messages ?? [])
    .filter((m) => m.text.trim())
    .map(({ side, text }) => ({ side, text }));
  const stale = !!analysis && isCacheStale({ fingerprint: analyzedFingerprint }, visibleLines);
  const currentFingerprint = conversationFingerprint(visibleLines);
  const lastSide =
    [...visibleLines].reverse().find((m) => m.text.trim())?.side ?? "";
  const autoHandled = useRef(cached?.fingerprint ?? currentFingerprint);
  const analyzeRef = useRef<(auto?: boolean) => Promise<void>>(async () => {});
  useEffect(
    () => () => {
      alive.current = false;
      seq.current += 1;
    },
    [],
  );
  useEffect(() => {
    if (!analysis || !cacheKey) return;
    cacheAnalysis(analysisCache, cacheKey, {
      analysis,
      instruction: instruction.slice(0, 300),
      memoryUsed,
      fingerprint: analyzedFingerprint,
    });
  }, [analysis, instruction, memoryUsed, analyzedFingerprint, cacheKey]);

  const copyText = async (text: string): Promise<boolean> => {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
      return false;
    }
  };

  const tryFill = async (
    kind: ReplyKind,
    text: string,
    fingerprint: string,
    copiedOk: boolean,
  ) => {
    const currentFrame = frameRef.current;
    const currentCustomer = (currentFrame.result?.title ?? "").trim();
    const currentLines = (currentFrame.result?.messages ?? [])
      .filter((m) => m.text.trim())
      .map(({ side, text }) => ({ side, text }));
    setAccessDenied(false);
    setFillDiag("");
    if (
      !alive.current ||
      !canFill(currentFrame, customer) ||
      currentCustomer !== customer ||
      isCacheStale({ fingerprint }, currentLines)
    ) {
      setFilled(null);
      setMsg(
        fillOutcomeMessage(
          "stale",
          isCacheStale({ fingerprint }, currentLines)
            ? "当前对话已更新，请先重新生成再填入；"
            : "客户或识别状态已变化，未填入；",
          copiedOk,
        ),
      );
      return;
    }
    try {
      const outcome = await invoke<FillOutcome>("fill_reply", {
        customer,
        text,
      });
      if (!alive.current) return;
      setMsg(fillOutcomeMessage(outcome.status, outcome.message, copiedOk));
      setFillDiag(outcome.diagnostic ?? "");
      if (outcome.status === "filled") {
        setFilled({ customer, kind, text });
      } else {
        setFilled(null);
      }
      if (outcome.status === "denied") setAccessDenied(true);
    } catch (e) {
      if (!alive.current) return;
      setFilled(null);
      setMsg(fillOutcomeMessage("error", String(e), copiedOk));
      if (String(e).includes("辅助功能")) setAccessDenied(true);
    }
  };

  const analyze = async (auto = false) => {
    const currentFrame = frameRef.current;
    if (!canAnalyze(currentFrame)) {
      setError("当前对话还没有可分析的文字，或客户身份尚未确认。");
      return;
    }
    if (!settingsRef.current?.enabled) {
      setError("请先在模型设置中配置并启用模型。");
      return;
    }
    const mySeq = ++seq.current;
    setAnalyzing(true);
    setError("");
    setMsg("");
    setFillDiag("");
    setStyleSaved([]);
    setFilled(null);
    const messages: Pick<Message, "side" | "text">[] = (currentFrame.result?.messages ?? [])
      .filter((m) => m.text.trim())
      .map(({ side, text }) => ({ side, text }));
    const requestFingerprint = conversationFingerprint(messages);
    try {
      const reply = await invoke<ChatReply>("analyze_chat", {
        req: {
          customer,
          messages,
          instruction: instruction.trim(),
        },
      });
      if (!alive.current || mySeq !== seq.current) return;
      setAnalysis(reply.analysis);
      setMemoryUsed(reply.memory_used);
      setAnalyzedFingerprint(requestFingerprint);
      setRestored(false);
      if (auto && settingsRef.current?.auto_generate) {
        const liveFrame = frameRef.current;
        const liveLines = (liveFrame.result?.messages ?? [])
          .filter((m) => m.text.trim())
          .map(({ side, text }) => ({ side, text }));
        if (
          canFill(liveFrame, customer) &&
          conversationFingerprint(liveLines) === requestFingerprint
        ) {
          const text = reply.analysis.replies.recommend.text.trim();
          if (text) {
            const copiedOk = await copyText(text);
            if (!alive.current || mySeq !== seq.current) return;
            await tryFill("recommend", text, requestFingerprint, copiedOk);
          }
        }
      }
    } catch (e) {
      if (!alive.current || mySeq !== seq.current) return;
      setError(String(e));
    } finally {
      if (alive.current && mySeq === seq.current) setAnalyzing(false);
    }
  };
  analyzeRef.current = analyze;

  const copyKind = async (kind: ReplyKind) => {
    if (!analysis) return;
    const ok = await copyText(analysis.replies[kind].text);
    if (ok) {
      setCopiedKind(kind);
      setTimeout(() => setCopiedKind(""), 1300);
    } else {
      setMsg("复制失败，请选中文字后按 ⌘C。");
    }
  };

  const fill = async (kind: ReplyKind) => {
    if (!analysis) return;
    const text = analysis.replies[kind].text.trim();
    if (!text) return;
    const copiedOk = await copyText(text);
    await tryFill(kind, text, analyzedFingerprint, copiedOk);
  };

  const confirmSend = async () => {
    if (!filled || !analysis) return;
    const currentFrame = frameRef.current;
    if (!canFill(currentFrame, filled.customer) || stale) {
      setMsg("客户或对话已变化，未发送；请重新生成并填入后再确认。");
      return;
    }
    const text = filled.text.trim();
    if (!text) return;
    if (
      !window.confirm(
        `确认发送给「${filled.customer}」？\n\n${text}\n\n将把微信输入框中已核对的内容按回车发送。`,
      )
    ) {
      return;
    }
    setSending(true);
    setAccessDenied(false);
    setFillDiag("");
    try {
      const outcome = await invoke<FillOutcome>("send_reply", {
        customer: filled.customer,
        text,
      });
      if (outcome.status === "sent" || outcome.status === "sent_unverified") {
        setFilled(null);
      }
      setMsg(outcome.message);
      setFillDiag(outcome.diagnostic ?? "");
      if (outcome.status === "denied") setAccessDenied(true);
    } catch (e) {
      setMsg(String(e));
      if (String(e).includes("辅助功能")) setAccessDenied(true);
    } finally {
      setSending(false);
    }
  };

  useEffect(() => {
    if (!currentFingerprint) return;
    if (!lastSide || lastSide !== "peer") {
      if (autoHandled.current !== currentFingerprint) {
        autoHandled.current = currentFingerprint;
      }
      return;
    }
    if (
      !shouldAutoGenerate(
        !!settings?.enabled,
        !!settings?.auto_generate,
        analyzing,
        frameRef.current,
        customer,
        autoHandled.current,
      )
    ) {
      return;
    }
    autoHandled.current = currentFingerprint;
    const timer = window.setTimeout(() => {
      void analyzeRef.current(true);
    }, 1000);
    return () => window.clearTimeout(timer);
  }, [
    currentFingerprint,
    lastSide,
    settings?.enabled,
    settings?.auto_generate,
    analyzing,
    customer,
    frame.status,
    frame.result?.confidence,
  ]);

  const saveStyle = async (kind: ReplyKind) => {
    if (!analysis) return;
    const text = analysis.replies[kind].text.trim();
    if (!text) return;
    try {
      await invoke("memory_style_save", { text });
      setStyleSaved((s) => [...s, kind]);
      setMsg("已保存为本人表达样例；仅在开启风格学习时使用。");
    } catch (e) {
      setMsg(String(e));
    }
  };

  return (
    <section className="panel scroll assistant" hidden={!visible}>
      <div className="panel-head">
        <div>
          <b>AI 销售助手</b>
          <small>本人自然表达 · 专业判断 · 高情商共情</small>
        </div>
        {analysis && (
          <button
            className="secondary"
            disabled={analyzing || !settings?.enabled}
            onClick={() => analyze()}
            title="按当前对话和补充要求重新生成"
          >
            <RefreshCw size={14} /> 重新生成
          </button>
        )}
      </div>
      {!settings ? (
        <div className="notice">正在读取模型设置…</div>
      ) : !settings.enabled ? (
        <div className="notice">
          模型未启用。配置并显式启用后才会发送脱敏上下文。
          <button className="secondary" onClick={onOpenModel}>
            打开模型设置
          </button>
        </div>
      ) : (
        <>
          <div className="instruction">
            <label>
              临时补充要求 <small>{instruction.length}/300</small>
            </label>
            <textarea
              maxLength={300}
              rows={2}
              value={instruction}
              placeholder="本次临时要求，例如：先别报价格 / 对方不想电话就收口"
              onChange={(e) => setInstruction(e.target.value)}
            />
          </div>
          <button
            className="primary wide"
            disabled={analyzing || !canAnalyze(frame)}
            onClick={() => analyze()}
          >
            <Sparkles size={16} />
            {analyzing
              ? settings?.hermes_enabled
                ? "Hermes 正在生成回复…"
                : "正在分析当前对话…"
              : analysis
                ? "按新要求重新生成"
                : "分析当前对话"}
          </button>
          {!canAnalyze(frame) && (
            <p className="hint">当前对话没有可分析的文字。</p>
          )}
          {error && <div className="notice err">{error}</div>}
          {analysis && restored && !stale && (
            <div className="notice ok">
              已恢复该客户上次分析结果，对话未变化，可直接编辑、复制或放进微信。
            </div>
          )}
          {analysis && stale && (
            <div className="notice">
              已恢复该客户上次分析结果，但当前对话已有更新；仅供查看或复制，重新生成后才能放进微信。
            </div>
          )}
          {analysis && (
            <>
              <InternalAnalysis analysis={analysis} />
              <div className="replies">
                {REPLY_KINDS.map((kind) => (
                  <ReplyCard
                    key={kind}
                    kind={kind}
                    text={analysis.replies[kind].text}
                    basis={analysis.replies[kind].basis}
                    copied={copiedKind === kind}
                    canFillNow={canFill(frame, customer) && !stale}
                    styleSaved={styleSaved.includes(kind)}
                    styleLearning={settings.style_learning}
                    onChange={(v) => {
                      setAnalysis((a) => (a ? updateReply(a, kind, v) : a));
                      if (filled?.kind === kind) setFilled(null);
                    }}
                    onCopy={() => copyKind(kind)}
                    onFill={() => fill(kind)}
                    onStyle={() => saveStyle(kind)}
                  />
                ))}
              </div>
              {filled && (
                <div className="confirm-send">
                  <div>
                    <b>已填入微信输入框（{REPLY_LABELS[filled.kind]}）</b>
                    <small>
                      请核对客户「{filled.customer}」和输入内容；确认后才会按回车发送，不会自动发送或重试。
                    </small>
                  </div>
                  <button
                    className="primary"
                    disabled={sending || stale || !canFill(frame, customer)}
                    onClick={confirmSend}
                  >
                    <Check size={15} />
                    {sending ? "正在确认…" : "确认发送"}
                  </button>
                </div>
              )}
              <p className="hint">
                放进微信只写入输入框，不会按回车或发送；点击“确认发送”后才会复核客户、焦点和输入内容并按回车一次，发送前请再次核对。已有输入不覆盖；无法安全填入时会保留复制。首次使用若提示无辅助功能权限，请在“系统设置 → 隐私与安全性 → 辅助功能”中勾选会话助手，授权后重新打开应用。
                {memoryUsed > 0 && ` 本次参考了 ${memoryUsed} 条当前客户记忆。`}
              </p>
            </>
          )}
          {msg && <div className="notice ok">{msg}</div>}
          {fillDiag && (
            <div className="fill-diag">
              <code>{fillDiag}</code>
              <button
                className="secondary"
                onClick={() => {
                  void navigator.clipboard
                    .writeText(fillDiag)
                    .catch(() => setMsg("复制诊断失败，请手动选中诊断信息。"));
                }}
              >
                复制诊断
              </button>
            </div>
          )}
          {accessDenied && (
            <button className="secondary" onClick={onOpenAccessibility}>
              打开辅助功能设置
            </button>
          )}
        </>
      )}
    </section>
  );
}

function MemoryPanel({
  customer,
  onOpenModel,
}: {
  customer: string;
  onOpenModel: () => void;
}) {
  const [customers, setCustomers] = useState<string[]>([]);
  const [results, setResults] = useState<MemoryItem[]>([]);
  const [promises, setPromises] = useState<MemoryItem[]>([]);
  const [style, setStyle] = useState<string[]>([]);
  const [filter, setFilter] = useState("");
  const [query, setQuery] = useState("");
  const [noteCustomer, setNoteCustomer] = useState(customer);
  const [noteKind, setNoteKind] = useState("fact");
  const [noteText, setNoteText] = useState("");
  const [message, setMessage] = useState("");
  const [err, setErr] = useState("");
  const fileRef = useRef<HTMLInputElement>(null);

  const search = async (c: string, q: string) => {
    try {
      const res = await invoke<MemoryItem[]>("memory_search", {
        query: q,
        customer: c || null,
      });
      setResults(res);
      setErr("");
    } catch (e) {
      setErr(String(e));
    }
  };
  const refresh = async () => {
    try {
      const [cs, ps, st] = await Promise.all([
        invoke<string[]>("memory_list_customers"),
        invoke<MemoryItem[]>("memory_open_promises", { customer: null }),
        invoke<string[]>("memory_style_list"),
      ]);
      setCustomers(cs);
      setPromises(ps);
      setStyle(st);
    } catch (e) {
      setErr(String(e));
    }
  };
  useEffect(() => {
    void refresh();
    void search("", "");
  }, []);
  useEffect(() => {
    if (customer) setNoteCustomer(customer);
  }, [customer]);

  const pickCustomer = (c: string) => {
    setFilter(c);
    void search(c, query);
  };
  const importFile = async (file: File | null) => {
    if (!file) return;
    setErr("");
    setMessage("正在导入…");
    const format = file.name.split(".").pop()?.toLowerCase() ?? "";
    try {
      const text = await file.text();
      const res = await invoke<ImportResult>("memory_import", {
        format,
        text,
      });
      setMessage(
        `已导入：${res.customers} 位客户，${res.messages} 条消息，${res.notes} 条事实/承诺。`,
      );
      await refresh();
      await search(filter, query);
    } catch (e) {
      setMessage("");
      setErr(String(e));
    }
    if (fileRef.current) fileRef.current.value = "";
  };
  const addNote = async () => {
    setErr("");
    setMessage("");
    try {
      await invoke("memory_add_note", {
        customer: noteCustomer.trim(),
        kind: noteKind,
        text: noteText.trim(),
        status: noteKind === "promise" ? "open" : "",
      });
      setNoteText("");
      setMessage("已保存到本机客户记忆。");
      await refresh();
      await search(filter, query);
    } catch (e) {
      setErr(String(e));
    }
  };
  return (
    <section className="panel scroll memory">
      <div className="panel-head">
        <div>
          <b>客户记忆</b>
          <small>独立本机 SQLite · 不读取微信数据库</small>
        </div>
        <Database size={17} />
      </div>
      <p className="hint">
        导入的历史只保存在本机；分析时仅带当前同名客户的事实和未兑现承诺（脱敏后），不会把其他客户历史混入。聊天内容无法触发工具调用。
      </p>
      <div className="row">
        <input
          ref={fileRef}
          type="file"
          accept=".json,.csv,.md,.markdown"
          style={{ display: "none" }}
          onChange={(e) => void importFile(e.target.files?.[0] ?? null)}
        />
        <button className="secondary" onClick={() => fileRef.current?.click()}>
          导入 JSON / CSV / Markdown
        </button>
      </div>
      {message && <div className="notice ok">{message}</div>}
      {err && <div className="notice err">{err}</div>}
      <div className="group wrap">
        <button
          className={filter === "" ? "sel" : ""}
          onClick={() => pickCustomer("")}
        >
          全部客户
        </button>
        {customers.map((c) => (
          <button
            key={c}
            className={filter === c ? "sel" : ""}
            onClick={() => pickCustomer(c)}
          >
            {c}
          </button>
        ))}
      </div>
      <div className="tools">
        <input
          placeholder="按客户检索事实/承诺，留空显示全部"
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter") void search(filter, query);
          }}
        />
        <button onClick={() => void search(filter, query)}>检索</button>
      </div>
      <div className="memory-list">
        {results.length === 0 && <p className="hint">暂无记忆条目。</p>}
        {results.map((m, i) => (
          <article key={i} className="memory-item">
            <div className="memory-meta">
              <b>{m.customer || "未命名客户"}</b>
              <span>
                {m.kind === "promise"
                  ? "承诺"
                  : m.kind === "message"
                    ? "历史消息"
                    : "事实"}
                {m.status === "open" ? " · 未兑现" : m.status === "done" ? " · 已兑现" : ""}
              </span>
            </div>
            <div>{m.text}</div>
          </article>
        ))}
      </div>
      <h3>未兑现承诺</h3>
      {promises.length === 0 ? (
        <p className="hint">暂无未兑现承诺。</p>
      ) : (
        <div className="memory-list">
          {promises.map((m, i) => (
            <article key={i} className="memory-item promise">
              <div className="memory-meta">
                <b>{m.customer}</b>
                <span>{m.ts}</span>
              </div>
              <div>{m.text}</div>
            </article>
          ))}
        </div>
      )}
      <h3>补充一条记忆</h3>
      <div className="tools">
        <input
          placeholder="客户名称"
          value={noteCustomer}
          onChange={(e) => setNoteCustomer(e.target.value)}
        />
        <select
          value={noteKind}
          onChange={(e) => setNoteKind(e.target.value)}
          aria-label="记忆类型"
        >
          <option value="fact">事实</option>
          <option value="promise">未兑现承诺</option>
        </select>
      </div>
      <textarea
        rows={2}
        placeholder="例如：承诺周五前回复交期"
        value={noteText}
        onChange={(e) => setNoteText(e.target.value)}
      />
      <button
        className="secondary"
        disabled={!noteCustomer.trim() || !noteText.trim()}
        onClick={addNote}
      >
        保存到客户记忆
      </button>
      <h3>我的表达样例（风格学习）</h3>
      <p className="hint">
        只有在“模型设置”中开启风格学习，且你主动保存了回复样例，才会把脱敏样例用于生成。
        <button className="link" onClick={onOpenModel}>
          查看开关
        </button>
      </p>
      {style.length === 0 ? (
        <p className="hint">暂无样例。可在 AI 助手的回复卡片上点击“存为我的语气”。</p>
      ) : (
        <ul className="style-list">
          {style.map((s, i) => (
            <li key={i}>{s}</li>
          ))}
        </ul>
      )}
    </section>
  );
}

createRoot(document.getElementById("root")!).render(<App />);
