#!/usr/bin/env node
/**
 * wechat-clawbot bridge — 微信官方 ClawBot (iLink 协议) 桥接守护进程
 *
 * 协议实现参考官方 @tencent-weixin/openclaw-weixin@2.4.9（MIT）的公开源码，
 * 用原生 fetch 重写，零运行时依赖（除二维码生成用的 qrcode 包）。
 *
 * 职责：
 *  - 扫码绑定（bind 模式）→ credentials.json
 *  - 长轮询 getupdates 收消息 → state/inbox.jsonl（seq 递增）
 *  - 扫描 state/outbox.jsonl（worker/Muse 写入的回复）→ sendmessage 发回微信
 *  - 维护 replied_watermark.txt / history.jsonl / status.json
 *
 * 与 Muse 的协作契约见同目录 README.md。
 */
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import QRCode from "qrcode";

const HOME = os.homedir();
// 状态目录：默认 ~/workspace/wechat-clawbot/state；
// 换个位置部署时设 WECHAT_BRIDGE_STATE 即可，不用改代码。
const BASE = process.env.WECHAT_BRIDGE_STATE || path.join(HOME, "workspace/wechat-clawbot/state");
fs.mkdirSync(BASE, { recursive: true });

// ---------------- 协议常量（对齐官方 2.4.9） ----------------
const FIXED_BASE = "https://ilinkai.weixin.qq.com";
const CHANNEL_VERSION = "2.4.9";
const APP_ID = "bot";
const APP_CLIENT_VERSION = (2 << 16) | (4 << 8) | 9; // 0x00MMNNPP → 132105
const BOT_AGENT = "Muse/1.0";
const LONGPOLL_TIMEOUT_MS = 40_000;
const API_TIMEOUT_MS = 15_000;

// ---------------- 小工具 ----------------
const log = (...a) => console.log(new Date().toISOString(), "[bridge]", ...a);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const uuid = () => crypto.randomUUID();

function randUin() {
  const n = crypto.randomBytes(4).readUInt32BE(0);
  return Buffer.from(String(n), "utf8").toString("base64");
}
function baseInfo() {
  return { channel_version: CHANNEL_VERSION, bot_agent: BOT_AGENT };
}
function headers(token) {
  const h = {
    "Content-Type": "application/json",
    AuthorizationType: "ilink_bot_token",
    "X-WECHAT-UIN": randUin(),
    "iLink-App-Id": APP_ID,
    "iLink-App-ClientVersion": String(APP_CLIENT_VERSION),
  };
  if (token) h.Authorization = `Bearer ${token}`;
  return h;
}
async function apiGet(base, endpoint, { token, timeoutMs } = {}) {
  const c = new AbortController();
  const t = setTimeout(() => c.abort(), timeoutMs ?? API_TIMEOUT_MS);
  try {
    const r = await fetch(base.replace(/\/$/, "") + "/" + endpoint, {
      method: "GET",
      headers: headers(token),
      signal: c.signal,
    });
    const txt = await r.text();
    if (!r.ok) throw new Error(`GET ${endpoint} http=${r.status} ${txt.slice(0, 200)}`);
    return txt;
  } finally {
    clearTimeout(t);
  }
}
async function apiPost(base, endpoint, body, { token, timeoutMs } = {}) {
  const c = new AbortController();
  const t = setTimeout(() => c.abort(), timeoutMs ?? API_TIMEOUT_MS);
  try {
    const r = await fetch(base.replace(/\/$/, "") + "/" + endpoint, {
      method: "POST",
      headers: headers(token),
      body: JSON.stringify(body),
      signal: c.signal,
    });
    const txt = await r.text();
    if (!r.ok) throw new Error(`POST ${endpoint} http=${r.status} ${txt.slice(0, 200)}`);
    return txt;
  } finally {
    clearTimeout(t);
  }
}

// ---------------- 状态文件 ----------------
const P = {
  cred: path.join(BASE, "credentials.json"),
  buf: path.join(BASE, "sync_buf.txt"),
  seq: path.join(BASE, "seq.txt"),
  inbox: path.join(BASE, "inbox.jsonl"),
  outbox: path.join(BASE, "outbox.jsonl"),
  outboxSent: path.join(BASE, "outbox_sent.txt"),
  history: path.join(BASE, "history.jsonl"),
  watermark: path.join(BASE, "replied_watermark.txt"),
  status: path.join(BASE, "status.json"),
  qrJson: path.join(BASE, "qr.json"),
  verifyCode: path.join(BASE, "verify_code.txt"),
};
const readJson = (p, dflt) => {
  try {
    return JSON.parse(fs.readFileSync(p, "utf8"));
  } catch {
    return dflt;
  }
};
const writeJson = (p, obj, mode) => {
  fs.writeFileSync(p, JSON.stringify(obj, null, 2));
  if (mode) fs.chmodSync(p, mode);
};
const appendLine = (p, obj) => fs.appendFileSync(p, JSON.stringify(obj) + "\n");
const readNum = (p, dflt = 0) => {
  try {
    const n = parseInt(fs.readFileSync(p, "utf8").trim(), 10);
    return Number.isFinite(n) ? n : dflt;
  } catch {
    return dflt;
  }
};
function setStatus(s) {
  writeJson(P.status, { ...s, updated_at: new Date().toISOString() });
}
function nextSeq() {
  const n = readNum(P.seq, 0) + 1;
  fs.writeFileSync(P.seq, String(n));
  return n;
}

// ---------------- 绑定流程 ----------------
async function fetchQr() {
  const txt = await apiPost(FIXED_BASE, "ilink/bot/get_bot_qrcode?bot_type=3", {
    local_token_list: [],
  });
  const j = JSON.parse(txt);
  if (!j.qrcode || !j.qrcode_img_content) throw new Error("bad qrcode resp: " + txt.slice(0, 200));
  return j; // {qrcode, qrcode_img_content(url)}
}
async function pollQrStatus(base, qrcode, verifyCode) {
  let ep = `ilink/bot/get_qrcode_status?qrcode=${encodeURIComponent(qrcode)}`;
  if (verifyCode) ep += `&verify_code=${encodeURIComponent(verifyCode)}`;
  try {
    const txt = await apiGet(base, ep, { timeoutMs: 35_000 });
    return JSON.parse(txt);
  } catch (e) {
    if (e.name === "AbortError") return { status: "wait" };
    log("qr status poll error, treat as wait:", e.message);
    return { status: "wait" };
  }
}
async function bindFlow() {
  log("no valid credentials → bind mode");
  let apiBase = FIXED_BASE;
  for (let round = 1; round <= 30; round++) {
    const { qrcode, qrcode_img_content } = await fetchQr();
    const fname = `qrcode-${Date.now()}.png`; // 唯一文件名，避免客户端缓存旧码
    const fpath = path.join(BASE, fname);
    await QRCode.toFile(fpath, qrcode_img_content, { width: 480, margin: 2 });
    writeJson(P.qrJson, { path: fpath, url: qrcode_img_content, created_at: Date.now() });
    setStatus({ status: "bind_waiting", qr_path: fpath, round });
    log(`QR #${round} ready: ${fpath} — waiting for scan (also: ${qrcode_img_content})`);

    const deadline = Date.now() + 8 * 60_000;
    let verifyRequested = false;
    while (Date.now() < deadline) {
      let verifyCode;
      try {
        verifyCode = fs.readFileSync(P.verifyCode, "utf8").trim() || undefined;
      } catch {}
      const st = await pollQrStatus(apiBase, qrcode, verifyCode);
      log("qr status:", st.status);
      if (st.status === "confirmed") {
        if (!st.ilink_bot_id || !st.bot_token) throw new Error("confirmed but missing token/bot_id");
        const cred = {
          bot_token: st.bot_token,
          base_url: st.baseurl || apiBase,
          ilink_bot_id: st.ilink_bot_id,
          ilink_user_id: st.ilink_user_id || "",
          allowed_from: "", // TOFU：第一条用户消息锁定
          saved_at: new Date().toISOString(),
        };
        writeJson(P.cred, cred, 0o600);
        try {
          fs.unlinkSync(P.verifyCode);
        } catch {}
        try {
          fs.unlinkSync(P.qrJson);
        } catch {}
        log("bind confirmed, bot_id =", st.ilink_bot_id);
        return cred;
      }
      if (st.status === "expired") break; // 刷新二维码
      if (st.status === "scaned_but_redirect" && st.redirect_host) {
        apiBase = `https://${st.redirect_host}`;
        log("redirect to", apiBase);
      }
      if (st.status === "need_verifycode" && !verifyRequested) {
        verifyRequested = true;
        setStatus({ status: "need_verifycode", qr_path: fpath });
        log("need_verifycode: waiting for verify_code.txt (user reads number on phone)");
      }
      if (st.status === "binded_redirect") {
        log("already bound to this instance, reusing stored credentials");
        const old = readJson(P.cred, null);
        if (old?.bot_token) return old;
        throw new Error("binded_redirect but no stored credentials");
      }
      await sleep(1500);
    }
    log(`QR #${round} expired/unresolved, refreshing`);
  }
  throw new Error("bind failed after 30 QR rounds");
}

// ---------------- 消息处理 ----------------
const seenIds = new Set();
function extractText(msg) {
  const parts = [];
  for (const it of msg.item_list || []) {
    if (it.type === 1 && it.text_item?.text) parts.push(it.text_item.text);
    else if (it.type === 2) parts.push("[图片]");
    else if (it.type === 3) parts.push("[语音]");
    else if (it.type === 4) parts.push("[文件]");
    else if (it.type === 5) parts.push("[视频]");
  }
  return parts.join("\n").trim();
}
function handleInbound(msg, cred) {
  if (msg.message_type !== 1) return; // 只处理用户消息
  const mid = String(msg.message_id ?? msg.msg_id ?? uuid());
  if (seenIds.has(mid)) return;
  seenIds.add(mid);
  const from = msg.from_user_id || "";
  if (cred.allowed_from && from !== cred.allowed_from) {
    log("ignore message from non-whitelisted", from);
    return;
  }
  if (!cred.allowed_from && from) {
    cred.allowed_from = from; // TOFU 锁定
    writeJson(P.cred, cred, 0o600);
    log("whitelist locked to", from);
  }
  const text = extractText(msg);
  if (!text) {
    log("empty message, skip");
    return;
  }
  const seq = nextSeq();
  const rec = {
    seq,
    msg_id: mid,
    from,
    to: msg.to_user_id || "",
    text,
    context_token: msg.context_token || "",
    ts: Date.now(),
  };
  appendLine(P.inbox, rec);
  appendLine(P.history, { dir: "in", seq, text, ts: rec.ts });
  log(`inbox #${seq} from=${from} len=${text.length}`);
  sendTyping(cred, rec).catch((e) => log("typing failed:", e.message));
}
async function sendTyping(cred, rec, cancel = false) {
  try {
    const userId = (cred.ilink_user_id || "").trim();
    if (!userId || !rec.context_token) return;
    const cfgTxt = await apiPost(cred.base_url, "ilink/bot/getconfig", {
      ilink_user_id: userId,
      context_token: rec.context_token,
      base_info: baseInfo(),
    });
    const ticket = JSON.parse(cfgTxt).typing_ticket;
    if (!ticket) return;
    await apiPost(cred.base_url, "ilink/bot/sendtyping", {
      ilink_user_id: userId,
      typing_ticket: ticket,
      status: cancel ? 2 : 1,
      base_info: baseInfo(),
    });
  } catch (e) {
    log("sendTyping error:", e.message);
  }
}
function loadInboxBySeq(seq) {
  try {
    const lines = fs.readFileSync(P.inbox, "utf8").split("\n").filter(Boolean);
    for (const ln of lines) {
      try {
        const o = JSON.parse(ln);
        if (o.seq === seq) return o;
      } catch {}
    }
  } catch {}
  return null;
}
let outboxBusy = false;
async function processOutbox(cred) {
  if (outboxBusy) return; // 防重入：同一时间只允许一个发送循环
  outboxBusy = true;
  try {
  let lines = [];
  try {
    lines = fs.readFileSync(P.outbox, "utf8").split("\n").filter(Boolean);
  } catch {
    return;
  }
  let sent = readNum(P.outboxSent, 0);
  for (let i = sent; i < lines.length; i++) {
    let entry;
    try {
      entry = JSON.parse(lines[i]);
    } catch {
      sent = i + 1;
      continue;
    }
    const text = (entry.text || "").trim();
    if (!text || !entry.reply_to_seq) {
      sent = i + 1;
      continue;
    }
    const inb = loadInboxBySeq(entry.reply_to_seq);
    if (!inb || !inb.context_token) {
      log("outbox entry without matching inbox, skip", entry.reply_to_seq);
      sent = i + 1;
      continue;
    }
    const body = {
      msg: {
        from_user_id: "",
        to_user_id: inb.from, // 回复目标 = 入站消息的发送者（用户），不是 bot 自己
        client_id: uuid(),
        message_type: 2,
        message_state: 2,
        context_token: inb.context_token,
        item_list: [{ type: 1, text_item: { text } }],
      },
      base_info: baseInfo(),
    };
    try {
      const txt = await apiPost(cred.base_url, "ilink/bot/sendmessage", body, {
        token: cred.bot_token,
      });
      const r = JSON.parse(txt);
      if (r.ret !== 0 && r.ret !== undefined) throw new Error(`ret=${r.ret} ${r.errmsg || ""}`);
      sent = i + 1;
      fs.writeFileSync(P.outboxSent, String(sent));
      const wm = Math.max(readNum(P.watermark, 0), entry.reply_to_seq);
      fs.writeFileSync(P.watermark, String(wm));
      appendLine(P.history, { dir: "out", seq: entry.reply_to_seq, text, ts: Date.now() });
      await sendTyping(cred, inb, true).catch(() => {});
      log(`sent reply for #${entry.reply_to_seq} len=${text.length}`);
    } catch (e) {
      if (/ret=-2/.test(e.message)) {
        log("rate limited (-2), backoff 60s");
        await sleep(60_000);
      } else {
        log("sendmessage failed:", e.message);
        await sleep(5000);
      }
      break; // 下一轮重试，不推进 sent
    }
  }
  fs.writeFileSync(P.outboxSent, String(sent));
  } finally {
    outboxBusy = false;
  }
}
async function notify(base, token, what) {
  try {
    await apiPost(base, `ilink/bot/msg/notify${what}`, { base_info: baseInfo() }, { token });
  } catch (e) {
    log(`notify${what} failed (non-fatal):`, e.message);
  }
}

// ---------------- 主循环 ----------------
let running = true;
process.on("SIGTERM", () => {
  running = false;
});
process.on("SIGINT", () => {
  running = false;
});

async function pollLoop(cred) {
  await notify(cred.base_url, cred.bot_token, "start");
  let buf = "";
  try {
    buf = fs.readFileSync(P.buf, "utf8").trim();
  } catch {}
  log("poll loop start, base =", cred.base_url);
  const boundAt = readJson(P.status, {}).bound_at;
  while (running) {
    try {
      const txt = await apiPost(
        cred.base_url,
        "ilink/bot/getupdates",
        { get_updates_buf: buf, base_info: baseInfo() },
        { token: cred.bot_token, timeoutMs: LONGPOLL_TIMEOUT_MS },
      );
      const r = JSON.parse(txt);
      if ((r.ret === -14 || r.errcode === -14) && !r.msgs?.length) {
        log("token stale (-14)");
        setStatus({ status: "token_expired", since: new Date().toISOString() });
        return "token_expired";
      }
      if (r.ret !== 0 && r.ret !== undefined) {
        log("getupdates ret =", r.ret, r.errmsg || "");
        await sleep(5000);
        continue;
      }
      if (r.get_updates_buf && r.get_updates_buf !== buf) {
        buf = r.get_updates_buf;
        fs.writeFileSync(P.buf, buf);
      }
      for (const m of r.msgs || []) handleInbound(m, cred);
      setStatus({ status: "ok", bound_at: boundAt, last_poll: new Date().toISOString() });
    } catch (e) {
      if (e.name === "AbortError") continue; // 长轮询超时，重试
      log("poll error:", e.message);
      await sleep(5000);
    }
    // 注意：outbox 发送由独立的 outboxLoop 负责，这里不再调用（避免双写）
  }
  return "stopped";
}

// outbox 发送循环：顺序执行，绝不重叠（替代 setInterval，避免 -2 退避期间堆积并发请求）
async function outboxLoop(cred) {
  while (running) {
    try {
      await processOutbox(cred);
    } catch (e) {
      log("outbox loop error:", e.message);
    }
    await sleep(2000);
  }
}

async function main() {
  setStatus({ status: "starting" });
  let cred = readJson(P.cred, null);
  const st = readJson(P.status, {});
  if (!cred?.bot_token || st.status === "token_expired") {
    try {
      cred = await bindFlow();
      setStatus({ status: "ok", bound_at: new Date().toISOString() });
    } catch (e) {
      setStatus({ status: "bind_failed", error: e.message });
      log("bind failed:", e.message);
      process.exit(1);
    }
  }
  // 后台 outbox 发送循环（与轮询并行，顺序执行永不重叠）
  const outboxPromise = outboxLoop(cred);
  const reason = await pollLoop(cred);
  await outboxPromise;
  await notify(cred.base_url, cred.bot_token, "stop");
  log("exit:", reason);
  // token 过期则保持进程存活（等重扫），由外部 restart 重新绑定
  if (reason === "token_expired") {
    log("keeping alive in token_expired state; restart bridge to rebind");
    setInterval(() => {}, 60_000);
    await new Promise(() => {});
  }
}
main().catch((e) => {
  log("fatal:", e);
  process.exit(1);
});
