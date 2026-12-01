# 微信–Muse 桥接：稳定版

用微信官方 ClawBot（iLink 协议）做壳，让 Muse 成为微信里的实时对话大脑。
这套实现自 2026-09-29 起在线上稳定运行，稳不是一个技巧，是五层叠加。

## 为什么稳

| 层 | 解决什么 |
|---|---|
| 1. 官方协议 | 微信官方 ClawBot（iLink），不走非官方协议、不模拟登录 |
| 2. 哑管道 + 文件队列 | bridge 只收发，消息落盘；Muse 只读写 `inbox.jsonl` / `outbox.jsonl`，重启不丢不重发 |
| 3. 进程互斥 + 单写者 | pidfile 精确启停，同一时间只有一个 bridge、一个 outbox 发送循环 |
| 4. 代理进 systemd | systemd 服务显式读代理环境变量，否则满屏 `fetch failed` |
| 5. 三层看守 | systemd 5 秒拉起 + probe 每 10 分钟主动探测自愈 + 回复兜底每 5 分钟 |

只抄 `bridge.js` 不抄后面四层，等于只抄了一半。完整原理见
[docs/stable-guide-v2.md](docs/stable-guide-v2.md)。

## 快速开始

前置：Linux + systemd + Node.js 18+，手机微信 8.0.70+、已实名、
「我 → 设置 → 插件」里开启 ClawBot，用户本人在旁边扫码。

```bash
npm install
chmod +x *.sh hooks/*.sh   # 从 Git clone 下来时脚本没有可执行权限，必须先加
./start-bridge.sh start   # 扫码绑定，8 分钟有效，超时自动刷新
# 把 wechat-bridge.service 里的 __HOME__ 换成实际家目录后：
sudo cp wechat-bridge.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now wechat-bridge
./wechat-probe.sh          # VERDICT=OK 才算成
```

再配三个看守（hook 或 cron）：inbox 10 秒、probe 10 分钟、回复兜底 5 分钟。
hook 脚本示例在 `hooks/` 里（需 Muse 平台 hook 运行时；没有就用 cron 降级，见教程 §6.4）。

部署位置：推荐 clone 到 `~/workspace/wechat-clawbot/bridge`，零配置即用；
换位置也行，设 `WECHAT_BRIDGE_STATE`（状态目录）和 `WECHAT_BRIDGE_HOME`
（项目根目录）即可，不用改代码。
部署细节、hook 配置、排错表、验收清单都在
[docs/stable-guide-v2.md](docs/stable-guide-v2.md)；
给另一个 Muse 的精简执行版在 [docs/deployment-prompt.md](docs/deployment-prompt.md)。

## 文件

| 文件 | 说明 |
|---|---|
| `bridge.js` | 桥接本体：iLink 长轮询收消息、outbox 发回复、扫码绑定、token 过期处理 |
| `start-bridge.sh` | 启停脚本，含进程互斥 |
| `wechat-probe.sh` | 收发链路自检，异常自动重启；unit 丢失自动重装 |
| `wechat-reply-watchdog.sh` | 入站兜底：消息长时间无人回复时上报 |
| `wechat-stall-watchdog.sh` | 可选：更激进的停滞看守 |
| `wechat-bridge.service` | systemd 服务模板（`__HOME__` 替换成实际家目录） |
| `package.json` | 依赖（只有 `qrcode`） |
| `hooks/` | hook 轮询脚本示例（inbox / 自检 / 回复兜底），见 `hooks/README.md` |

## 诚实说明

- v1 只支持私聊文字；图片 / 语音 / 文件 / 视频只有占位符。
- token 约 24 小时过期，要重扫码，这是正常流程，不是掉线。
- iLink 只能在用户消息打开的回复窗口内回消息，长时间闲置后主动推送可能不到。
- 凭证（`state/credentials.json`）运行时生成，600 权限，绝不进仓库；
  `.gitignore` 已把 `state/`、`node_modules/`、二维码都排除在外。

## License

MIT
