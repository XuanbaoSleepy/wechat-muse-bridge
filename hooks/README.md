# hooks/（示例）

Muse 平台 hook 用的轮询脚本示例，三个文件对应三层看守的唤醒层：

| 文件 | 轮询 | 作用 |
|---|---|---|
| `wechat-inbox-watch.sh` | 10 秒 | 有新消息、token 过期、需验证码、绑定成功时唤醒 worker |
| `wechat-link-selfcheck-hook.sh` | 10 分钟 | 跑 `wechat-probe.sh`，只有自动修不好（`NEEDS_USER`）才唤醒 |
| `wechat-reply-fallback-hook.sh` | 5 分钟 | 跑 `wechat-reply-watchdog.sh`，只有消息超 4 分钟无人回才唤醒 |

注意：

- 这些脚本依赖 Muse 平台的 hook 运行时（`HATCH_HOOK_RUNTIME` 提供的
  `wake` / `silent` / `log`），**不是通用 shell 脚本**，在别的环境里
  直接跑会失败。没有 hook 系统时，用 cron 降级（见
  `docs/stable-guide-v2.md` §6.4）：probe 每 10 分钟、回复兜底每 5 分钟，
  inbox 唤醒最密 1 分钟。
- hook 的 worker 提示词（中继 worker 怎么读 inbox、怎么写 outbox）
  不在脚本里，在 `docs/stable-guide-v2.md` §6.4，照抄那一段即可。
- 路径可用环境变量改：`WECHAT_BRIDGE_STATE`（状态目录）、
  `WECHAT_BRIDGE_HOME`（项目根目录，默认 `~/workspace/wechat-clawbot`）。
