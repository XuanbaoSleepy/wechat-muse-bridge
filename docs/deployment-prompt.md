# 微信–Muse 桥接：部署提示词（直接粘贴给你的 Muse）

目标：在这台机器上部署"微信–Muse 桥接"——用微信官方 ClawBot（iLink 协议）做壳，让 Muse 成为用户微信里的实时对话大脑。随附文件包（lazy-v2）是线上稳定跑过的实现，**不要自己重新发明，直接部署这套**，按下面步骤走，每一步都有验收点。先通读同包的 `wechat-bridge-stable-guide-v2.md`（为什么稳、五层架构、hook 配置、排错表都在里面），部署提示词是它的精简执行版。

## 前置条件（缺一不可，缺了先补）

1. Linux 机器，有 systemd，能 sudo。
2. Node.js 18+（`node -v` 确认）。
3. 机器出站能访问 `https://ilinkai.weixin.qq.com`；直连被墙就先配好代理（`HTTPS_PROXY`/`HTTP_PROXY` 等），记下你的代理配置方式。
4. 用户本人在旁边：首次绑定要扫二维码（8 分钟有效，超时自动刷新）。

## 部署步骤

1. 解包到 `$HOME/workspace/wechat-clawbot/bridge/`，进目录跑 `npm install`。
2. 处理 `wechat-bridge.service`：把里面的 `__HOME__` 全部替换成用户实际家目录（`echo $HOME`）。
3. 代理（最多人翻车的地方）：本机直连能出海，就删掉 `EnvironmentFile=/etc/environment` 这一行；需要代理，就改成你自己的 env 文件路径，或直接写 `Environment=HTTPS_PROXY=...`。**systemd 默认没有代理环境变量，不配就全是 fetch failed。**
4. 首次启动：`./start-bridge.sh start`，bridge 进入绑定模式生成二维码（文件名带时间戳，每次唯一，防客户端缓存旧图）。把最新的一张发给用户扫码。
5. 扫码成功后 bridge 上线：`./start-bridge.sh status` 确认，`tail -f ../state/bridge.log` 看长轮询正常收发。
6. 装 systemd 服务：`sudo cp wechat-bridge.service /etc/systemd/system/ && sudo systemctl daemon-reload && sudo systemctl enable --now wechat-bridge`。**同时在用户 $HOME 下留一份 unit 备份**（机器重装/VM 替换会删 /etc/systemd 下的文件）。
7. 验收：跑 `./wechat-probe.sh`，看 `VERDICT=` 行——`OK` 才算成。`token_expired`/`bind_waiting` 说明还没扫码或 token 过了，回第 4 步。
8. 端到端测试：用户从微信发一条消息，确认 Muse 的回复能收到；再连发一条，确认连续对话正常。

## 部署后的维护（照做，不要发挥）

1. 加一个每 10 分钟的定时任务跑 `wechat-probe.sh`：`OK`/`RECOVERED` 保持静默，只有 `NEEDS_USER` 才通知用户（probe 自己会重启恢复，能自愈的不打扰）。
2. 加一个每 5 分钟的定时任务跑 `wechat-reply-watchdog.sh`：入站消息超 4 分钟无人回复就上报，由主 agent 接管生成回复。
3. 铁律（都是真实故障换来的）：
   - 启停互斥：stop 必须 kill → 轮询确认进程真死（超时 kill -9）→ 再删 pidfile；start 前先清理残留进程。否则双进程抢 outbox，同一条回复会被重复发出。
   - outbox 坚持单写者。
   - 首次绑定的微信号会自动成为白名单，陌生人消息直接丢弃。
   - token 约 24 小时过期（报 -14），过期后重跑第 4 步扫码即可，排队消息不会丢。
   - 主动推送只能在用户消息打开的回复窗口内，长时间闲置后不要承诺微信必达。

## 排错速查

- probe 报进程/轮询异常 → 先看 `../state/bridge.log`，再 `./start-bridge.sh restart`。
- 二维码"已过期" → 确认发的是最新文件名的那张（旧图会被客户端缓存）。
- 微信收不到回复 → 查 `../state/outbox.jsonl` 是否堆积；看 probe 的 DIAG 行。
- 机器重装/重启后服务没起来 → 检查 /etc/systemd/system/wechat-bridge.service 还在不在，不在就从 $HOME 备份拷回去重装（第 6 步）。
