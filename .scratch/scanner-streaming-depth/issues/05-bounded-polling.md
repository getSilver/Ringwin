# 05 用有上限的轮询补足订阅容量

Type: task
Status: resolved
Assignee:
Blocked by: [04 按优先级持续订阅双腿深度](04-stream-priority-routes.md)
Parent: [模块地图](../map.md)

## Question

重点市场超过订阅配额时，哪些路线仍可评估？

## What to build

对未取得流式容量的重点腿使用现有轮询，保留实际采样时间和证据。

## 完成条件

- [x] 以低于重点市场数的配额运行，核对每来源订阅数、请求预算、并发和 429 退避。
- [x] 列出流式、混合、轮询和仍缺深度的路线。补采沿用同一健康、时效和双腿时差条件。

## Answer

ScannerRuntime 按重点路线顺序为各公共深度连接分配市场，默认每来源 4 个名额，共用市场只占一个名额。未取得名额的腿继续走现有轮询调度。HTTP 并发上限和请求间隔覆盖补采、报价及流式 worker 的元数据请求。两种盘口保留各自的采样时间和 RawIngress 证据。覆盖明细按当前双腿证据标注模式，沿用健康、5 秒有效期和最多 1 秒的双腿时差条件。

离线协议验收使用现有 native MarketFeedAdapter，每来源配额设为 1，四条路线均进入重点集合。OKX 与 Hyperliquid 各实际发出一条订阅。OKX 和 Hyperliquid 分别发出 17、8 次深度 HTTP 请求，HTTP 并发峰值均为 2，最短实测请求间隔分别为 109、125 ms。对 `TOKEN2-USDT` 补采注入 HTTP 429 和 `Retry-After: 2` 后，OKX 在 2.016 秒恢复发请求，随后缺深度路线恢复。已有定向集成测试验证时差超限会撤回并拒绝批准，重复协议快照不刷新采样时间。

| 路线（OKX / Hyperliquid） | 正常时 | 注入 429 后 |
| --- | --- | --- |
| `TOKEN0-USDT` / `TOKEN0` | 流式 | 流式 |
| `TOKEN0-USDT-SWAP` / `TOKEN0` | 混合 | 混合 |
| `TOKEN1-USDT` / `TOKEN1` | 轮询 | 轮询 |
| `TOKEN2-USDT` / `TOKEN2` | 轮询 | 缺深度 |
