# 08 验证增量盘口并选择频道

Type: task
Status: resolved
Assignee:
Blocked by: [03 验证失同步撤回、恢复与重放](03-recover-and-replay.md)
Parent: [模块地图](../map.md)

## Question

在扫描器采用的规范深度上，各 Venue 的公开增量频道能否正确恢复盘口，并在同等负载下带来可复现的收益？

## 完成条件

- [x] 离线验证可立即开始。OKX 先评估公开 books，复用 03 录制帧。Hyperliquid 先列出候选 l2 的官方订阅格式、快照、更新及重连语义，并以公共原帧确认；无法确认时记录证据缺口，保留 l2Book 快速快照，OKX 独立继续。
- [x] OKX 在 MarketFeedAdapter 的 Venue 实现内维护完整 400 档初始簿及后续更新，然后投影为扫描器规范深度。用已知价量核对正常回放，至少覆盖前五档价位删除、原第六档进入投影。按官方 prevSeqId/seqId 连续性规则处理，弃用的 checksum 不作为判据。
- [x] 在录制帧上注入协议可检测的缺帧、重复、乱序和断线。核对重复帧不改变正确盘口，失同步即撤回；从候选频道自身的新快照重新同步后，双腿合格才恢复评估，随后继续接纳增量。RawIngress 重放复现盘口与撤回、恢复顺序。
- [x] 正确性通过后先对 BTC、ETH 做真实只读旁路，并行采基线快照与候选频道；再按 [07 的建议运行档](07-live-snapshot-budget.md) 复测。若 07 尚无合格运行档，记录复测缺口并保留快照。固定市场、窗口、配额和轮询条件；预先记录时点匹配规则，仅对可匹配点比较规范盘口，列出未匹配数量。覆盖仍按全部计划点计算。
- [x] 比较有效双腿覆盖、恢复耗时、带宽、CPU 和 RawIngress 写入字节。并采时分流计量；CPU 仅有进程总数时，用同一 worker 分别单跑等长窗口。记录窗口间波动。按 Venue 写明改善指标、幅度及其余指标是否达标；正确性和恢复通过且覆盖或开销有可复现收益，才建议切换，否则保留快照并写明原因。
- [x] 留存公共原帧、故障注入位置、逐点对照数据、采集配置与可重跑的采集、回放命令。仅作定向验收与频道选择，本票以选型结论交付。

## Answer

**OKX 保留 `books5`，Hyperliquid 保留快速 `l2Book`。** OKX `books` 的 400 档重建和故障恢复通过离线验收。两轮 BTC、ETH 公共旁路均未显示覆盖或开销收益。07 未建立合格运行档，跳过运行档复测。Hyperliquid 候选的公开帧形态已确认，缺少可用的连续性证据。

### OKX 盘口与回放

MarketFeedAdapter 在 Venue 私有状态里维护每侧最多 400 档，完整应用更新后生成每侧最多 8 档的规范深度。前驱按 `prevSeqId` 与最后接纳的 `seqId` 比对，允许跳号和前驱吻合的维护重置。同序列空心跳及最后一帧的重复不刷新盘口。`checksum` 已弃用。[OKX 订单簿频道](https://www.okx.com/docs-v5/en/#order-book-trading-market-data-ws-order-book-channel) · [OKX 弃用公告](https://www.okx.com/docs-v5/log_en/)

以 03 的 BTC-USDT `books` 原帧做离线验收。初始两侧均为 400 档，补回 03 主动跳过的真实增量，再接纳真实后继。两次更新的规范价量与独立的有理数计算一致。另在同一盘口注入两侧各删除前五档，两侧原第六档均补到首档。故障路径为跳过第一条更新、在后继后重送更早更新、在快照和首条更新之间插入断连。每条路径均核验故障处撤回评估、增量无法单独恢复、同频道新快照与健康 Hyperliquid 腿同时合格后恢复，以及下一条增量继续被接纳。

恢复帧沿用 03 初始盘口和订阅确认。补订阅后重新建立增量投影，断连场景验证新订阅首帧可以沿用旧订阅的快照序号。缺帧和乱序场景使用生成的后续序号。验收把 03 的两个独立采集时段对齐到合成的单调时间线，保留未修改的 OKX 帧字节，注入项可按 `offline.json` 的操作、时间、摘要及 RawIngress 序号定位。逐条从 RawIngress 取回原字节重送 worker，盘口、健康及撤回和恢复顺序逐项一致。

### BTC、ETH 公共旁路

每轮每频道一条主网公共连接，各订阅 BTC、ETH。两个 OKX 通道共用相同的 Hyperliquid 快照腿。每轮固定为 5 秒预热、30 秒稳态、15 秒重连窗，每 500 ms 计划一个采样点，无 REST 轮询补深度。沿用 03 留存的两市场规则，以同一 Zig ReleaseSafe worker 按频道处理录制窗口，按实际接收时间重建规范深度。合格门槛沿用扫描器的健康、5 秒有效期和双腿最多 1 秒接收时差。

采集前冻结匹配规则。只比对同一市场、同一计划点上两组均具备双腿资格、已在该点收到且当前 OKX 深度的 Venue 时间戳精确相等的两侧前五档 ticks/lots。覆盖分母含全部计划点。

| 轮次 | 稳态合格 `books5` / `books` | 重连窗合格 `books5` / `books` | 匹配 / 未匹配 |
| --- | --- | --- | --- |
| 1 | 7/120 · 0/120 | 4/60 · 0/60 | 0 / 180 |
| 2 | 0/120 · 0/120 | 6/60 · 2/60 | 0 / 180 |

| 轮次 | OKX WS 应用负载字节 `books5` / `books` | RawIngress 写入计数 `books5` / `books` | worker CPU 秒 `books5` / `books` |
| --- | ---: | ---: | ---: |
| 1 | 220,483 / 536,431 | 2,028,117 / 3,041,535 | 16.00 / 22.02 |
| 2 | 33,290 / 109,517 | 334,275 / 471,667 | 1.86 / 3.30 |

`books` 的 WS 应用负载增加 143% 和 229%，RawIngress 写入计数增加 50% 和 41%，worker CPU 增加约 38% 和 77%。WS 计数包括收到的确认及应用层压缩数据。RawIngress 计数取 worker 捕获层计数，包含帧封装及元数据。CPU 取同一 worker 二进制独立处理各市场录制窗口的进程 CPU，按频道求和，覆盖解码、规范化与归档。第二轮两个 OKX 首次握手均超时，窗口样本明显减少。首轮 `books` 的 BTC、ETH 分别出现 279、275 次 `StaleSourceTime` 以及 70、61 次 `MarketGap`。来源时间校验失败后，连续增量无法恢复规范投影资格，需重新获得独立快照。

首轮四个连接在稳态结束后由客户端主动断开并重新订阅。断开前一刻没有合格双腿基线，因此无法判定实测恢复耗时。首轮断开后 `books5` 两市场约 8.797 秒首次合格，`books` ETH 约 6.140 秒首次合格，BTC 在窗内无合格点。第二轮两个 OKX 首次握手均失败，原帧中的计划切断标记没有对应的活动连接。`books5` 与 `books` 两市场从各自计划标记到首次合格分别约 10.219 秒和 10.313 秒。共同 Hyperliquid 腿在两轮均重连，这些时间无法归因于单个 OKX 通道。

### Hyperliquid 候选

公共订阅用 `{"method":"subscribe","subscription":{"type":"l2","c":"BTC"}}`，ETH 替换 `c`。可选 `s`、`m` 为价格聚合参数。本次使用默认精度。频道先给 `data.s` 中的快照，每侧最多 20 档。后续 `data.u` 是未压缩差异，或用 `data.c` 封装 base64 和 raw DEFLATE。差异按旧簿索引删除 `r`，再按价格应用 `l`。按官方说明，断开后重连并重新订阅，新的首帧建立快照。已见格式提供时间戳，未见可证明跨帧连续性的前驱、序号或校验值。漏掉一帧后，尚无法证明位置删除仍引用正确旧簿。[Hyperliquid 订阅](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/subscriptions) · [Hyperliquid WebSocket 重连](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket)

两轮的两个连接阶段均收到两市场的订阅确认、初始快照和后续压缩差异，分别解码到 166 和 170 条差异。相对快速 `l2Book` 收到的 79,042 和 81,655 字节，`l2` 收到 62,235 和 82,557 字节，分别减少 21.3% 和增加 1.1%。连续性未通过验证，未建立候选的规范盘口、双腿恢复、CPU 或 Native RawIngress 对照。

### 复跑

[08 验收归档](../08-incremental-feed-selection.zip)包含两轮公共 WS 原帧和配置、逐点对照、Native RawIngress 及汇总。离线故障注入从 [03 验收归档](../03-recover-and-replay.zip)读取原帧。`--live` 需要 `websockets`，处理归档和计量原生 worker 需要 `psutil`。输出目录须为新目录。

```powershell
python tools/zig-entry.py build-exe src/runtime/scanner_market_node.zig -O ReleaseSafe --stack 536870912 "-femit-bin=.scratch/build/scanner-08-worker.exe"
Expand-Archive .scratch/scanner-streaming-depth/03-recover-and-replay.zip .scratch/build/scanner-08-source
Expand-Archive .scratch/scanner-streaming-depth/08-incremental-feed-selection.zip .scratch/build/scanner-08-evidence
python python/verify_scanner_incremental_depth.py .scratch/build/scanner-08-offline --worker .scratch/build/scanner-08-worker.exe --source .scratch/build/scanner-08-source
python python/verify_scanner_incremental_depth.py .scratch/build/scanner-08-replay --worker .scratch/build/scanner-08-worker.exe --source .scratch/build/scanner-08-source --review-live .scratch/build/scanner-08-evidence/live
python python/verify_scanner_incremental_depth.py .scratch/build/scanner-08-repeat --worker .scratch/build/scanner-08-worker.exe --source .scratch/build/scanner-08-source --live
```
