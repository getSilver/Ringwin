# 02 小组市场双 Venue 深度旁路采集

Type: task
Status: resolved
Assignee:
Blocked by: 无
Parent: [模块地图](../map.md)

## Question

所选产品能以什么订阅条件持续提供可重建的双腿深度？

## What to build

选定一小组 OKX 现货与 Hyperliquid 标准永续市场，通过公共行情接缝只读采集。

## 完成条件

- [x] 采集前按产品记录官方依据、核对日期、频道、订阅容量与限频、首次快照、更新方式、序号和重连语义，标明待实测项。
- [x] 保存实际公共行情原文、会话、市场、规则版本及接收时刻。从捕获记录重建一条路线的双腿深度，与旁路采集结果逐腿核对。

## 采集前协议核对（2026-11-23）

首组路线选 BTC 与 ETH。每个 Venue 一条公共主网 WebSocket，每条连接两个市场。

| 产品与市场 | 频道及首帧 | 更新及序号 | 重连 |
| --- | --- | --- | --- |
| OKX 现货 BTC-USDT、ETH-USDT | `wss://ws.okx.com/ws/v5/public` 的 `books5`，首帧每侧最多 5 档 | 盘口变化时每 100 ms 可推送新快照。使用 Venue `seqId`，无 `prevSeqId` 增量链，序号跳跃不能单独证明丢帧。 | 重新订阅并等待新完整快照。无变化时可能约 60 秒重发快照，约 30 秒无流量时按官方指引执行 ping/pong。 |
| Hyperliquid 标准永续 BTC、ETH | `wss://api.hyperliquid.xyz/ws` 的 `l2Book`，使用默认价格精度，首个盘口消息提供双侧覆盖 | 每帧提供双侧价位列表及 Venue 时间。官方类型说明按区块推送，注明 0.5 秒门槛。该描述未给出固定间隔保证。接缝按会话捕获序号标记，无 Venue 增量前驱。 | 重连后重新订阅并等待完整快照。官方提示服务可能主动关闭连接，60 秒无服务端消息时可用 JSON ping 保活。 |

- OKX 公共 WebSocket 每 IP 每秒最多 3 次连接请求，每连接每小时最多 480 次 subscribe/unsubscribe/login 请求，单次多频道参数总长最多 64 KB。文档对 50/400 档频道建议每连接少于 30 个，未在该条款中公布 `books5` 专用频道数。Global 公共端口按 2026-10-31 变更使用 443。[OKX API 文档](https://www.okx.com/docs-v5/en/#order-book-trading-market-data-ws-order-book-channel) · [端口变更](https://www.okx.com/docs-v5/log_en/)
- Hyperliquid 每 IP 最多 10 条 WebSocket、每分钟 30 个新连接、最多 1000 个订阅、所有连接合计每分钟最多发送 2000 条消息。[限频](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/rate-limits-and-user-limits) · [订阅](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/subscriptions) · [连接](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket)
- 采集待验证项包括两市场订阅确认、首帧等候、实际档数与更新间隔，以及双腿接收时差。上限压测及长时间覆盖留给后续票。选择 `books5` 以匹配现有规范深度合同；`books` 的 400 档快照在当前接缝截断后无法连续应用增量，因此本次样本仅覆盖全量快照频道。

### 续测前协议核对（2026-11-23）

Hyperliquid 默认 `l2Book` 在本机 4 秒双市场窗口内仅收到初始快照，两市首帧源时间均早于会话订阅屏障。续测使用同一频道、默认价格精度与 `fast: true`，记录服务端订阅确认中的 `fast` 标记、实际档数与间隔。官方订阅文档列出 `l2Book` 的快照结构，但参数表未列出 `fast`，其档数与频度由本次采集核实。另有官方 `l2` 增量频道，留待后续增量验证选型。[订阅文档](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/subscriptions) · [心跳文档](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/timeouts-and-heartbeats)

## Answer

2026-11-23 14:39:24 UTC 开始，双 Venue 各用一条公共主网 WebSocket 订阅两市，接收窗口 7 秒。OKX `books5` 与 Hyperliquid `l2Book` 的 `fast: true` 均取得持续双侧五档。以下延迟从发出订阅起算，帧间隔为本机接收中位数。

| 市场 | 首帧 / 首个健康快照 | 帧间隔 | 盘口帧 / 健康快照 | 会话 | 规则版本 |
| --- | --- | --- | --- | --- | --- |
| OKX BTC-USDT | 485 / 485 ms | 94 ms | 66 / 66 | 899706776759904 | 1543440294052217 |
| OKX ETH-USDT | 485 / 485 ms | 94 ms | 66 / 66 | 7122074139031414 | 7628386169047157 |
| Hyperliquid BTC | 438 / 4156 ms | 500 ms | 14 / 6 | 2845347550090141 | 228986983641770 |
| Hyperliquid ETH | 578 / 4750 ms | 500 ms | 14 / 5 | 421959854918122 | 3042012184769715 |

Hyperliquid 确认了两条 `fast: true` 订阅。BTC 有 8 帧、ETH 有 9 帧因来源时间早于订阅屏障而保持 `AwaitingFreshSnapshot`。这些帧保留在 RawIngress。
BTC、ETH 各选一对健康快照，均落在同一个本机单调时钟刻度内，满足 1 秒双腿门槛。两条路线的 OKX / Hyperliquid 捕获记录末序号均为 106 / 27，按各腿的不同会话定位。
旁路采集复用扫描器的市场身份及规则绑定。从持久化 RawIngress 审计原始字节、哈希与时间，再用新进程经相同 MarketFeedAdapter 从元数据和订阅开始逐帧重建。四腿的规范盘口字节、健康状态及 RawIngress 哈希均与旁路输出一致。回放只在两腿同时健康时取样。

[采集证据包](../02-shadow-depth-capture.zip)包含 WebSocket 订阅参数和发送时刻、原始元数据和服务端帧、每腿旁路输出及回放报告。解压到独立目录后可只回放。实时采集使用 `websockets` 15.x 读取系统代理设置。

```powershell
python tools/zig-entry.py build-exe src/runtime/scanner_market_node.zig -O ReleaseSafe --stack 536870912 "-femit-bin=.scratch/build/scanner-shadow-worker.exe"
Expand-Archive .scratch/scanner-streaming-depth/02-shadow-depth-capture.zip .scratch/build/scanner-shadow-02-evidence
python python/verify_scanner_shadow_depth.py .scratch/build/scanner-shadow-02-evidence --worker .scratch/build/scanner-shadow-worker.exe --replay
```

实际重连、增量缺口与机会撤回交由 03 验证。订阅上限和持续覆盖尚待测量。
