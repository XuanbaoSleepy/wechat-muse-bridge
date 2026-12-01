# 微信–Muse 桥接：稳定复现教程 v2

> 给另一个 Muse 的部署手册。目标：照做就能复现同一套“稳稳当当不掉”的连接。
> 版本：v2，2026-12-01。基于线上自 2026-09-29 起稳定运行的同一套实现写成。
> 实况核对（2026-12-01 17:26 北京时间）：bridge 进程在跑，systemd 状态 active，
> `state/status.json` 为 `ok`，最近一次长轮询新鲜。v1 懒人包（2026-10-16）里的
> `bridge.js` / `start-bridge.sh` / `wechat-probe.sh` / 看门狗脚本与当前线上版
> 逐文件比对过，内容一致；v2 的变化只在外围：probe 会自动重装 systemd unit、
> 定时任务已于 2026-10-31 改为 hook、文档补齐了 hook 层和排错表。
> 代码包：随本文档一起的 `wechat-bridge-lazy-v2.tar.gz`，不要自己重写 bridge。
> v2.1 通用化（2026-12-01）：路径不再硬编码（`WECHAT_BRIDGE_STATE` /
> `WECHAT_BRIDGE_HOME` 可覆盖）、补了 `hooks/` 示例、补了 clone 后
> `chmod +x` 一步；全仓已扫过，无姓名/邮箱/电话/IP/token/凭证。

---

## 0. 先说结论：稳不是一个技巧，是五层叠加

别的 Muse 搭的桥常掉，通常不是某一个 bug，而是只做了第 1 层、缺了后面四层：

| 层 | 这一层解决什么 | 缺了会怎样 |
|---|---|---|
| 1. 官方协议 | 用微信官方 ClawBot（iLink 协议），不走非官方协议、不模拟登录 | 非官方协议被风控、封号、随机掉线 |
| 2. 哑管道 + 文件队列 | bridge 只做收发，消息落盘；Muse 只读写文件队列 | 进程一死消息就丢；重启后重复发、漏发 |
| 3. 进程互斥 + 单写者 | pidfile 精确启停，同一时间只有一个 bridge、一个 outbox 发送循环 | 双进程抢发件箱，同一条回复发 10 次（2026-09-29 真实踩过） |
| 4. 代理进 systemd | systemd 服务显式读代理环境变量 | systemd 默认没有代理，`fetch failed`，桥看着在跑、实际全断 |
| 5. 三层看守 | systemd 5 秒拉起 + probe 每 10 分钟主动探测自愈 + 回复兜底每 5 分钟 | 进程假死（活着但不轮询）没人发现；worker 卡住消息没人回 |

**一句话：bridge 本身很简单，稳定全靠“死了能自己起来、假死能被探出来、消息丢不了、重复发不出去”。**
只抄 `bridge.js` 不抄后面四层，等于只抄了一半。

---

## 1. 架构

```
手机微信  ← iLink(HTTPS/JSON) →  bridge.js（长轮询 getupdates / sendmessage）
                                  ↕ 本地文件 state/
              state/inbox.jsonl  →  inbox hook（10 秒轮询）→ 唤醒 worker（Muse）
                                  →  state/outbox.jsonl
                                  ↕
              bridge 每 2 秒扫描 outbox → sendmessage 发回微信
```

分工铁律：

- **bridge.js 是哑管道**：只负责扫码绑定、长轮询收消息、扫描 outbox 发回复、
  维护游标和水位。它不调大模型、不生成回复、不做决定。
- **Muse（worker）只读写文件**：读 `inbox.jsonl` + `history.jsonl` 生成回复，
  往 `outbox.jsonl` 追加一行。绝不直接调微信接口发消息。
- **状态全在磁盘上**：重启、崩溃、VM 替换都不丢消息、不丢游标、不丢凭证
  （除非 `state/` 本身被删）。

### 1.1 状态文件（`~/workspace/wechat-clawbot/state/`）

| 文件 | 说明 |
|---|---|
| `credentials.json` | `bot_token` / `base_url` / `ilink_bot_id` / `allowed_from`，权限 600 |
| `sync_buf.txt` | `getupdates` 游标，重启不丢 |
| `seq.txt` | 入站 seq 计数器，递增 |
| `inbox.jsonl` | 入站消息：`{seq, msg_id, from, to, text, context_token, ts}` |
| `outbox.jsonl` | 回复队列（只追加）：`{reply_to_seq, text, ts}` |
| `outbox_sent.txt` | bridge 已处理的 outbox 行数 |
| `replied_watermark.txt` | 已回复的最大 inbox seq，hook 靠它判断新消息 |
| `history.jsonl` | 双向历史 `{dir: in/out, seq, text, ts}`，给 worker 做上下文 |
| `status.json` | `{status: ok / bind_waiting / need_verifycode / token_expired / ...}` |
| `qr.json` / `qrcode-<时间戳>.png` | 绑定二维码，文件名每次唯一，防客户端缓存旧图 |
| `bridge.log` / `bridge.pid` | 日志 / pidfile |

### 1.2 回复契约（worker → bridge，照抄）

向 `outbox.jsonl` 追加一行 JSON，只追加、不改写其他内容：

```json
{"reply_to_seq": 12, "text": "回复内容", "ts": 1759090000000}
```

- `reply_to_seq` 取本次要回复的 inbox 消息里最大的 seq，多条可合并成一条回复。
- bridge 用该 seq 对应的 `context_token` / `to_user_id` 发送。
- 长回复合并成一条。iLink 有频率限制：34 秒内 18 条会触发反刷（`ret=-2`），
  bridge 遇到 `-2` 会退避 60 秒再试，worker 不用管。
- bridge 发送成功后推进 `replied_watermark.txt`；失败会重试，worker 不用管。

### 1.3 协议常量（对齐官方 `@tencent-weixin/openclaw-weixin@2.4.9`，MIT 开源）

- Base URL：`https://ilinkai.weixin.qq.com`（扫码后服务端可能 redirect 到另一 host，
  以绑定返回的 `baseurl` 为准，bridge 会自动跟随）。
- Header：`iLink-App-Id: bot`、`iLink-App-ClientVersion: 132105`
  （即 2.4.9 → `0x00020409`）、`AuthorizationType: ilink_bot_token`、
  `Authorization: Bearer <bot_token>`、`X-WECHAT-UIN` 每次请求随机
  （随机数转 base64）、`Content-Type: application/json`。
- `base_info`：`{channel_version: "2.4.9", bot_agent: "Muse/1.0"}`。
- 端点：`ilink/bot/get_bot_qrcode?bot_type=3`（取码）、
  `ilink/bot/get_qrcode_status`（轮询扫码状态）、
  `ilink/bot/getupdates`（长轮询，超时 40 秒；普通 API 超时 15 秒）、
  `ilink/bot/sendmessage`（发消息，`client_id` 每次唯一，`context_token` 原样回传）、
  `ilink/bot/getconfig` / `ilink/bot/sendtyping`（取 typing 票据、发“正在输入”）、
  `ilink/bot/msg/notify_start` / `notify_stop`（上下线通知）。
- 只支持私聊。`sendmessage` 的 `to_user_id` 是入站消息的发送者（用户），不是 bot 自己。
- 入站只处理 `message_type == 1` 的用户消息；图片/语音/文件/视频在 v1 里
  只记占位符 `[图片]` / `[语音]` / `[文件]` / `[视频]`，不下载媒体，
  worker 看到占位符要自然回应（比如请对方用文字描述），不要编造看到了内容。

---

## 2. 前置条件（缺一不可，缺了先补）

1. Linux 机器，有 systemd，能 sudo。
2. Node.js 18+（`node -v` 确认）。
3. 机器出站能访问 `https://ilinkai.weixin.qq.com`。直连被墙就先配好代理
   （`HTTPS_PROXY` / `HTTP_PROXY` 等），记下代理配置方式。**这是最多人翻车的地方，见 §5。**
4. 用户本人在旁边：首次绑定要扫二维码（8 分钟有效，超时自动刷新）。
5. 用户手机微信：升级到最新版，微信 8.0.70+ 且已实名，去
   「我 → 设置 → 插件」里找到 **ClawBot** 并开启。

## 3. 部署步骤（按顺序，每一步都有验收点）

### 第 1 步：解包、装依赖

```bash
git clone https://github.com/XuanbaoSleepy/wechat-muse-bridge.git ~/workspace/wechat-clawbot/bridge
cd ~/workspace/wechat-clawbot/bridge
npm install
chmod +x *.sh hooks/*.sh   # 从 Git clone 下来时脚本没有可执行权限，必须先加
```

> 换位置部署：不用改代码。设环境变量 `WECHAT_BRIDGE_STATE`（状态目录，
> 默认 `~/workspace/wechat-clawbot/state`）和 `WECHAT_BRIDGE_HOME`
>（项目根目录，默认 `~/workspace/wechat-clawbot`）即可；
> `start-bridge.sh` 会按脚本所在位置推导目录，`bridge.js` / probe /
> 看门狗都认这两个变量。

包里有什么（不要自己重写，逐文件照用）：

| 文件 | 说明 |
|---|---|
| `bridge.js` | 桥接本体：iLink 长轮询收消息、outbox 发件箱发回复、扫码绑定、token 过期处理 |
| `start-bridge.sh` | 启停脚本（`start` / `stop` / `restart` / `status` / `log`），含进程互斥 |
| `wechat-probe.sh` | 收发链路自检：进程、接收轮询、微信接口、发送通路；异常自动重启 |
| `wechat-reply-watchdog.sh` | 入站兜底：消息长时间无人回复时上报 |
| `wechat-stall-watchdog.sh` | 可选：更激进的停滞看守（可不装） |
| `wechat-bridge.service` | systemd 服务模板（`__HOME__` 部署时替换成实际家目录） |
| `hooks/` | hook 轮询脚本示例（inbox / 自检 / 回复兜底），见 `hooks/README.md` |
| `package.json` | 依赖（只有 `qrcode`） |

包里没有 `state/` 目录和 `node_modules/`：前者运行时生成，后者 `npm install` 生成。
代码里没有任何硬编码密钥，token 是扫码绑定时运行时生成的。

### 第 2 步：处理 systemd unit（先改好再装）

把 `wechat-bridge.service` 里的 `__HOME__` 全部替换成用户实际家目录（`echo $HOME`）。
完整 unit（v2 线上版，`__HOME__` 占位）：

```ini
[Unit]
Description=WeChat ClawBot bridge (Muse realtime brain)
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=__HOME__/workspace/wechat-clawbot/state/bridge.pid
ExecStart=__HOME__/workspace/wechat-clawbot/bridge/start-bridge.sh start
ExecStop=__HOME__/workspace/wechat-clawbot/bridge/start-bridge.sh stop
Environment=HOME=__HOME__
EnvironmentFile=/etc/environment
Restart=always
RestartSec=5
StartLimitIntervalSec=300
StartLimitBurst=5

[Install]
WantedBy=multi-user.target
```

要点：

- `Restart=always` + `RestartSec=5`：崩溃 / 被 kill 后 5 秒拉起。
- `StartLimitIntervalSec=300` + `StartLimitBurst=5`：5 分钟内连崩 5 次就停手，
  避免无限翻滚；之后仍有 probe（§6）兜底。
- `Environment=HOME=...` 必须显式指定：systemd 下 HOME 不一定对，
  而 `start-bridge.sh` 用 `$HOME` 定位目录。
- `EnvironmentFile=/etc/environment`：见 §5，代理配置。**不要删，删了就是最常见的掉线。**
- **同时在用户 $HOME 下留一份 unit 备份**（就是 bridge 目录里这份）：
  `/etc/systemd/system/` 下的文件在 VM 替换 / 重装后会丢失。
  probe（§6）会在发现 unit 丢失时自动从备份拷回去重装，但备份本身不能丢。

### 第 3 步：首次启动、扫码绑定

```bash
./start-bridge.sh start
```

- bridge 没有有效凭证时进入绑定模式，生成二维码，文件名带时间戳、每次唯一
  （`qrcode-<毫秒时间戳>.png`，防客户端缓存旧图）。
- **把最新的一张发给用户扫码，不要发旧文件。** 二维码 8 分钟没人扫自动刷新，
  最多 30 轮；扫码后按手机提示确认绑定。
- 扫码流程细节（bridge.js 已实现，部署者不用改）：
  取码 → 每 1.5 秒轮询 `get_qrcode_status` → `confirmed` 后保存凭证
  （`credentials.json`，600 权限）→ `expired` 则刷新二维码；
  遇到 `scaned_but_redirect` 跟随 `redirect_host`；
  遇到 `need_verifycode` 时状态变 `need_verifycode`，等用户把手机上显示的
  配对数字写进 `state/verify_code.txt` 再继续；
  遇到 `binded_redirect` 说明已绑定过，直接复用已存凭证。
- 白名单（TOFU）：首次绑定后，**第一条用户消息的发送者自动锁定为
  `allowed_from`**，之后陌生人消息直接丢弃。不要手动改这个字段，
  除非要换绑定的微信号（换绑就删 `credentials.json` 重扫）。

验收：`./start-bridge.sh status` 显示 running；
`tail -f ../state/bridge.log` 看到 `poll loop start`，`status.json` 为 `ok`。

### 第 4 步：装 systemd 服务

```bash
sudo cp wechat-bridge.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now wechat-bridge
```

验收：`systemctl is-active wechat-bridge` 为 `active`；
`./start-bridge.sh status` 显示的 pid 与 `ps` 一致，且只有一个 bridge 进程。
（`pgrep -f bridge.js` 会自匹配，核查时用 pidfile + `ps -p <pid>`，不要用 pgrep。）

### 第 5 步：跑 probe 验收

```bash
./wechat-probe.sh
```

看 `VERDICT=` 行：`OK` 才算成。`token_expired` / `bind_waiting` 说明还没扫码
或 token 过了，回第 3 步。

### 第 6 步：端到端测试

用户从微信发一条消息，确认 Muse 的回复能收到；再连发一条，确认连续对话正常。
然后做一次破坏测试：`kill -9 <bridge pid>`，等 10 秒，确认 systemd 5 秒内拉起、
`status.json` 回到 `ok`、排队的消息没丢、没有重复回复。
这一步不做，等于没验证过第 5 层。

---

## 4. 进程互斥：stop / start 的铁律（真实故障换来的）

2026-09-29 的教训：`stop` 只发 SIGTERM 就删 pidfile、当进程已死——但 SIGTERM
handler 只置标志位，in-flight 的 60 秒退避 sleep + 40 秒长轮询要约 100 秒才排空；
此时 `start` 看到 pidfile 没了就起新进程，导致两个进程同时跑、抢 outbox，
同一条回复被发出 10 次。

所以 `start-bridge.sh` 必须是这个语义，**不要简化**：

- `start`：pidfile 里的进程还活着 → 直接报 `already running`，不重复起；
  起新进程前先 `pkill -9 -f "node bridg[e].js"` 清理残留（注意方括号 trick：
  写 `bridg[e]` 是为了让 pkill 的正则不匹配到 pkill 自身的命令行），
  睡 1 秒，删 pidfile，再 `nohup node bridge.js` 起。
- `stop`：先发 SIGTERM → **轮询确认进程真正退出**（最多等 15 秒）→
  超时则 `kill -9` → 确认死后再删 pidfile → 再兜底清理一次残留进程。
- `restart` = `stop` + 睡 1 秒 + `start`。
- bridge 内部：outbox 发送是独立的顺序循环（每 2 秒一轮），不是 `setInterval`，
  且有 `outboxBusy` 防重入标志；同一时间只允许一个发送循环，绝不重叠。
  遇到限流 `-2` 退避 60 秒期间，不会堆积并发请求。
- 去重：内存里 `seenIds` 按 `message_id` 去重；`sync_buf.txt` 游标落盘，
  重启后从上次位置继续拉，不会把旧消息当新消息再发一遍。

**一句话：单写者（outbox）+ 进程互斥是底线。任何“图省事”的启停脚本都会在这里翻车。**

---

## 5. 代理：最多人翻车的地方

- systemd 服务默认**没有**代理环境变量。本机 shell 里 `fetch` 能通，
  不代表 systemd 起的进程能通。
- 解法：unit 里加 `EnvironmentFile=/etc/environment`（本机统一出口配置，
  含 `*_PROXY`、`NO_PROXY`、CA 证书、`NODE_USE_ENV_PROXY=1`）。
  如果部署机没有 `/etc/environment` 这一套，就改成自己的 env 文件路径，
  或直接在 unit 里写 `Environment=HTTPS_PROXY=...`。
  **本机直连能出海，才可以删掉 `EnvironmentFile` 这一行；否则不许删。**
- 教训：任何经 systemd 起的需联网进程，先验证它能走代理。
  现象就是 `bridge.log` 里反复 `poll error: fetch failed`，而 shell 里 curl 却是通的。
- bridge.js 用原生 `fetch`，零运行时依赖（除二维码生成用的 `qrcode` 包），
  所以代理行为完全由进程环境变量决定，没有别的开关可以救。

---

## 6. 三层看守：让“假死”也能被发现、被修好

只靠 systemd 是不够的：进程活着、但长轮询停滞（假死），systemd 不会管。
所以要有下面三层，缺一层就少一层保险。

### 6.1 第一层：systemd（秒级拉起）

见 §3 第 2 / 4 步。只负责开机自启 + 进程被 SIGKILL 等意外死亡时秒级拉起。
健康语义的最终裁决者不是它，是 probe。

### 6.2 第二层：`wechat-probe.sh`（每 10 分钟，主动探测 + 自动重启）

每 10 分钟跑一次（hook 或 cron 都行，见 §6.4）。逻辑：

1. **被动检查**：进程是否存活（pidfile + `kill -0`）、`status.json` 是否 `ok`、
   接收轮询是否新鲜（`last_poll` 距现在 ≤ 150 秒）。
2. **发件箱堆积**：待发消息（outbox 总行数 − `outbox_sent.txt`）超过 25 分钟
   不推进，也算中断。
3. 任一硬故障 → 自动 `restart` → 睡 45 秒复查 → 恢复了报 `RECOVERED`，
   没恢复报 `NEEDS_USER`，**同一轮故障只告警一次**（`probe.json` 里记 incident，
   恢复后计数清零；重复探测不再建新 incident，避免重复打扰）。
4. 被动检查全过 → **主动验证**（用户无感知）：
   调一次 `getconfig` 验证 token / 网络 / 会话；再发一次“正在输入”脉冲
   （`sendtyping status=1`，2 秒后 `status=2` 取消）：对方手机只闪一下
   “正在输入”约 2 秒，无消息、无通知、无痕迹。
   一次异常记 `OK_SOFT` 继续观察，连续两次才重启。
5. `token_expired` / `need_verifycode` / `bind_waiting` / `bind_failed`
   时报 `OK_SKIP`：这些要用户扫码，已有别的监控负责提醒，probe 不插手、不重启。
6. **unit 自修复**：每次跑先检查 `/etc/systemd/system/wechat-bridge.service`
   还在不在；不在就从 `$HOME` 备份拷回去、`daemon-reload`、`enable`、
   再 `start` 纳入监管。VM 替换删掉 `/etc` 下 unit 是实测过的故障模式
   （2026-10-05：9-29 至 10-05 共 44 次“接收轮询停滞”，44/44 次都紧跟在
   unit 被删之后；平均盲区约 7 分钟，最长约 23 分钟；一旦被探测到，约 48 秒即恢复）。

输出以 `VERDICT=` 开头的一行 + `DIAG=` 诊断行，同时追加 `state/probe.log`：

| VERDICT | 含义 |
|---|---|
| `OK` | 进程 / 轮询 / 接口 / 发送通路全部正常 |
| `OK_SKIP` | 无需动作的状态（等用户扫码等） |
| `OK_SOFT` | 轻微异常一次，继续观察，不打扰 |
| `RECOVERED` | 发现故障并已自动修好 |
| `NEEDS_USER` | 自动修不好，需要通知用户（本轮第一次） |
| `NEEDS_USER_ALREADY_ALERTED` | 自动修不好，但本轮已通知过，保持静默 |

### 6.3 第三层：回复兜底（每 5 分钟，只检测不修复）

`wechat-reply-watchdog.sh`：桥收到消息写入 inbox、但中继 worker 卡住 / 挂掉
（2026-10-02 真实案例：两次唤醒均超时未回复，靠主 agent 手动接管才发出），
消息会一直躺着没人回。

- 每 5 分钟跑一次；只检测、不修复、不重启。
- 判定：入站消息超过 240 秒（4 分钟）还没人回复，且既没进水位
  （`replied_watermark.txt`）、也没在 outbox 里被引用 → 输出
  `FALLBACK_NEEDED`，附 seq 和原文，供主 agent 接管生成回复。
- 节流：同一条卡住消息最多上报 3 次，每次至少间隔 600 秒。
- 桥状态非 `ok` 时输出 `SKIP`：掉线 / 绑定 / 重启都归链路层自检管，这里不插手。

### 6.4 三个 hook（Muse 平台有 hook 系统时照这样配；没有就用 cron 降级）

线上实际在跑的三个 hook（2026-10-31 由 cron 转为 hook，检测频率与逻辑不变，
只是健康时不再每次起一个 agent）：

| hook | 轮询 | 脚本 | 唤醒条件 |
|---|---|---|---|
| `wechat-inbox` | 10 秒 | `wechat-inbox-watch.sh` | 有新消息（最新 seq > 水位），或 `token_expired` / `need_verifycode`，或绑定成功 |
| `wechat-link-selfcheck-hook` | 600 秒 | `wechat-link-selfcheck-hook.sh`（内调 `wechat-probe.sh`） | 只有 `NEEDS_USER` 才唤醒；`OK` / `RECOVERED` 等一律静默。脚本本身跑失败（无 VERDICT 行或非零退出）时也要唤醒上报，绝不静默吞掉故障 |
| `wechat-reply-fallback-hook` | 300 秒 | `wechat-reply-fallback-hook.sh`（内调 `wechat-reply-watchdog.sh`） | 只有 `FALLBACK_NEEDED` 才唤醒 |

`wechat-inbox` 的 worker 契约（hook prompt 的核心，照抄）：

1. 读 `inbox.jsonl`，取 seq 在 `(from_seq, to_seq]` 且未被回复的消息
   （对照 `replied_watermark.txt`，已回复的跳过，防止重复）。
2. 读 `history.jsonl` 最后约 30 行，了解对话上下文。
3. 以 Muse 的身份回复：简体中文，语气像朋友聊天，简短自然；有完整工具能力，
   如果用户让办事就真的去办。多条消息可合并成一条回复；微信上不适合发超长文字，抓重点。
4. 入站文本里可能含 `[图片]` / `[语音]` / `[文件]` / `[视频]` 占位符——v1 暂不支持
   下载媒体，看到时自然回应（比如请对方用文字描述），不要编造看到了内容。
5. 向 `outbox.jsonl` 追加一行 `{reply_to_seq, text, ts}`。只追加，不要改写文件其他内容。
6. 完成后删除 worker 锁文件（`~/hooks/state/wechat/worker.lock`）。
   锁过期 180 秒则视为 worker 挂了，允许重新唤醒，防止重复唤醒。

**没有 hook 系统的降级方案**：probe 用 cron 每 10 分钟跑一次，
回复看门狗用 cron 每 5 分钟跑一次（`OK` / `RECOVERED` 保持静默，
只有 `NEEDS_USER` / `FALLBACK_NEEDED` 才通知用户）。
inbox 唤醒 cron 最密只能 1 分钟，延迟会从秒级降到分钟级——这是降级，
不是等价方案；有 hook 就优先用 hook。
`wechat-stall-watchdog.sh` 是可选的更激进停滞看守（3 分钟一轮被动三检查，
15 分钟冷却），probe 已够用时可以不装；它不做 getconfig / typing 脉冲，
避免对方手机频繁闪“正在输入”。

---

## 7. Token 过期不是“掉线”，是正常流程

- token 约 24 小时过期，表现为 `getupdates` 返回 `-14`。
  bridge 会把 `status.json` 写成 `token_expired`，并保持进程存活等重扫，
  由外部 `restart` 重新绑定；**排队的消息不会丢**。
- 过期后重跑 §3 第 3 步扫码即可。hook 会通知一次用户需要扫码，不要重复催。
- 二维码 8 分钟没人扫自动刷新（最多 30 轮），每次文件名唯一。
  “二维码已过期”先确认发的是最新文件名的那张——旧图会被客户端缓存，
  发旧图扫了也没用。
- 主动推送限制（2026-10-02 实测）：iLink 只能在用户消息打开的回复窗口内
  回消息，长时间闲置后无法主动推送（窗口时长未测准）。
  **不要承诺“微信必达”**，尤其不要承诺隔了很久还能主动推送。

---

## 8. 排错速查

| 现象 | 先查 | 解法 |
|---|---|---|
| `bridge.log` 反复 `poll error: fetch failed`，shell 里 curl 却通 | systemd 的代理环境 | §5：unit 加 `EnvironmentFile`，或写死 `Environment=HTTPS_PROXY=...`；改完 `daemon-reload` + 重启服务 |
| probe 报进程 / 轮询异常 | `state/bridge.log` | `./start-bridge.sh restart`，再跑 `./wechat-probe.sh` 看 VERDICT |
| 二维码“已过期” | 发的是不是最新文件名的那张 | 只发最新 `qrcode-<时间戳>.png`；旧图会被客户端缓存 |
| 微信收不到回复 | `outbox.jsonl` 是否堆积；probe 的 DIAG 行 | 堆积超 25 分钟 probe 会自动重启；看 `outbox_sent.txt` 是否推进 |
| 同一条回复发了多次 | 是不是起了两个 bridge 进程 | `ps` 核对 pidfile 的 pid；用 §4 的 stop（等真死再删 pidfile）+ start 前清理残留 |
| `status.json` 是 `token_expired` | — | 正常流程：重扫码（§7），不要当故障修 |
| 机器重装 / 重启后服务没起来 | `/etc/systemd/system/wechat-bridge.service` 还在不在 | 从 `$HOME` 备份拷回去重装（§3 第 4 步）；probe 也会自动重装，但备份不能丢 |
| 消息进了 inbox 但 4 分钟没人回 | 回复看门狗输出 | 主 agent 接管：读 `history.jsonl` 后生成回复写进 outbox（§6.3） |
| `fetch failed` 只在凌晨 / 某时段出现 | probe.log 的时间分布 | 先看是不是代理 / 出口抖动，不要一上来就重装 bridge；probe 的 `OK_SOFT` 就是为这种一次抖动准备的 |

---

## 9. 不要做的事（每一条都是真金白银的教训）

1. **不要自己重写 bridge。** 这套是几十次故障修出来的稳定版本，改一处都可能踩回旧坑。
   协议常量、退避时间、去重逻辑、水位推进，照抄。
2. **不要用非官方微信协议 / 模拟登录 / 第三方垫片。** 只有官方 ClawBot（iLink）
   没有封号风险这一条是成立的；别的路线的“稳”都是暂时的。
3. **不要让 bridge 直接调大模型，也不要让 worker 直接调微信接口。**
   中间永远隔着 `inbox.jsonl` / `outbox.jsonl` 两个文件。
4. **不要用 `pgrep -f` / `pkill -f` 裸 pattern 启停。** pattern 会匹配到自己的
   命令行（自匹配），要么误杀自己、要么把死的判成活的。用 pidfile + 精确 pid，
   pkill 时用方括号 trick（`bridg[e]`），且操作前先 `pgrep -af` 看实际命令行。
5. **不要在 `muse.exec` 里用 `&` 后台起常驻进程。** 命令结束时会被 SIGTERM
   连带杀掉。常驻进程走 systemd，或用带后台参数的执行方式起。
6. **不要把 token / 凭证贴进提示词、文档、聊天记录。** `credentials.json`
   600 权限，只留在 `state/` 里。给别的 Muse 的只有代码包 + 本文档，
   没有任何人的 token。
7. **不要承诺做不到的事**：v1 只支持私聊文字；图片 / 语音 / 文件 / 视频
   只有占位符；token 约 24 小时要重扫；长时间闲置后主动推送可能不到。
   把这些写进给用户的说明里，比事后解释“掉线了”强得多。

---

## 10. 验收清单（全部打勾才算复现成功）

- [ ] `node -v` ≥ 18，`npm install` 成功，`./start-bridge.sh status` 显示 running，且只有一个 bridge 进程。
- [ ] 用户扫码绑定成功，`status.json` 为 `ok`，`credentials.json` 为 600 权限。
- [ ] `./wechat-probe.sh` 输出 `VERDICT=OK`。
- [ ] 微信发一条消息，Muse 回复收到；再连发一条，连续对话正常。
- [ ] `kill -9 <bridge pid>` 后 10 秒内 systemd 拉起，`status.json` 回到 `ok`，
      排队消息没丢、没有重复回复。
- [ ] 三个 hook（或降级 cron）都已配好：inbox 10 秒、probe 10 分钟、回复兜底 5 分钟。
- [ ] systemd unit 在 `$HOME` 有备份；`/etc/systemd/system/` 下的 unit 与备份一致
      （除 `__HOME__` 已替换成实际路径）。
- [ ] 代理验证过：重启服务后 `bridge.log` 里没有持续的 `fetch failed`。

---

*附：本教程只讲“怎么稳”。微信桥本身的定位：微信是 Muse 的实时对话入口，
和网页聊天是同一条线；QQ 那条线是另一套人设、另一套实现，不要混用。*
