# 03 验证失同步撤回、恢复与重放

Type: task
Status: resolved
Assignee:
Blocked by: [02 小组市场双 Venue 深度旁路采集](02-shadow-depth-capture.md)
Parent: [模块地图](../map.md)

## Question

一路失同步后，哪些路线应撤回，何时可以恢复？

## What to build

在固定的小组路线上观测断线、重新同步和预热全过程。

## 完成条件

- [x] 记录受影响机会撤回时刻及恢复所依据的新快照、规则和健康状态。增量频道验证可检测的序号缺口，全量快照频道按已核实的协议判断。
- [x] 从 RawIngress 和必要的会话事件重放，复现故障前后双腿深度、撤回和重新具备评估资格的顺序。区分真实采集和受控中断。

## Answer

2026-11-23 的真实公共行情采集沿用 02 的 BTC、ETH 双路线和频道。客户端主动关闭承载两个 Hyperliquid `l2Book` 快照订阅的 WebSocket，保留 OKX `books5` 连接。两条路线在同一个断开标记下撤回深度观察，原有盘口留在证据中，扫描器将其判为 `data_gap`。第二条实际连接在 capture epoch 2 重新订阅。BTC、ETH 各有 8 帧以 `AwaitingFreshSnapshot` 留在预热阶段，直到新快照与健康的 OKX 腿同时通过 5 秒时效和 1 秒接收时差校验。

| 路线 | 撤回 UTC | 重订阅确认 UTC | 恢复 UTC | 恢复使用的 RawIngress（OKX / Hyperliquid） | 规则版本（OKX / Hyperliquid） |
| --- | --- | --- | --- | --- | --- |
| BTC | 15:12:01.783 | 15:12:04.150 | 15:12:08.445 | 302 / 63 | 1543440294052217 / 228986983641770 |
| ETH | 15:12:01.783 | 15:12:04.202 | 15:12:08.445 | 312 / 63 | 7628386169047157 / 3042012184769715 |

OKX `books5` 提供完整的五档快照，其 `seqId` 跳号无法单独证明漏帧。Hyperliquid `l2Book` 为完整快照，capture epoch 和本地序号记录采集顺序。恢复依据为重订阅屏障后的完整新快照、匹配的 InstrumentRules 和双腿健康状态。[OKX 订单簿频道](https://www.okx.com/docs-v5/en/#order-book-trading-market-data-ws-order-book-channel) · [Hyperliquid 订阅协议](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/subscriptions)

另用一条 OKX 公共连接采集 BTC-USDT `books`。旁路主动跳过一条实际收到的增量 `84802391013`，下一条真实更新 `84802391323` 的 `prevSeqId` 因此与最后已接纳快照 `84802390787` 不连续。15:12:46.040 UTC 发布不健康状态（RawIngress 9），15:12:46.433 UTC 在 `books5` 重订阅后由完整快照恢复（RawIngress 13，规则版本 `1543440294052217`）。`books` 的 400 档初始快照在规范接缝中被截断。本次验证覆盖增量缺口检测和切回完整快照，持续维护 400 档增量簿仍待后续选型。

[证据包](../03-recover-and-replay.zip)保存公开原帧、元数据、会话记录、主动跳过的原帧及采集端和重放报告。采集端从实际 worker 响应生成 `live-recovery.json`。重放从 RawIngress 重新读取原字节，经新的 native worker 核对每个输入的结果，再用现有扫描器重建双腿深度、时序和候选状态，逐项比对采集端报告。市场健康恢复后，候选回到 `missing_evidence`，后续 04 承接流式订阅接入正式评估与批准入口。

```powershell
python tools/zig-entry.py build-exe src/runtime/scanner_market_node.zig -O ReleaseSafe --stack 536870912 "-femit-bin=.scratch/build/scanner-shadow-worker.exe"
Expand-Archive .scratch/scanner-streaming-depth/03-recover-and-replay.zip .scratch/build/scanner-shadow-03-evidence
python python/verify_scanner_shadow_depth.py .scratch/build/scanner-shadow-03-evidence --worker .scratch/build/scanner-shadow-worker.exe --replay --recover
```
