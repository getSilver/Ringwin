# 04 按优先级持续订阅双腿深度

Type: task
Status: resolved
Assignee:
Blocked by: [01 用批量报价更新重点路线](01-batch-quote-priority.md)、[03 验证失同步撤回、恢复与重放](03-recover-and-replay.md)
Parent: [模块地图](../map.md)

## Question

重点集合轮换时，怎样保持共享盘口和机会有效性？

## What to build

根据重点路线集合增减订阅，把健康深度送入现有机会评估和批准入口。

## 完成条件

- [x] 两条路线共享一个市场时仅维护一份盘口；移出其中一条后，另一条仍收到该盘口更新。
- [x] 双腿健康、盘口年龄均不超过 5 秒且采样时差不超过 1 秒才进入评估。失效即撤回；在展示后让盘口过期，批准时重新检查并拒绝。

## Answer

批量报价重点集合驱动 OKX `books5` 和 Hyperliquid `l2Book` 快速快照订阅。公共连接按端点复用，盘口按实际公共来源和 Instrument 去重，规则版本匹配的观察共用规范深度和 RawIngress 证据。退订只移除没有剩余重点路线的市场。

离线协议验收经正式 ScannerRuntime、native MarketFeedAdapter 和 Web 批准入口运行。ETH 三条路线的四个观察身份只发出三条订阅，其中 OKX production 与 demo 的现货观察共享一个订阅。移出两条现货路线时只退订 `ETH-USDT`，剩余永续路线继续使用原有 Hyperliquid 盘口，同一 RawIngress 段的序号由 12 增至 68。

HYPE 路线使用双腿流式深度完成评估，已展示评估的盘口有效期为 5 秒。停止推送并推进时钟后，批准返回 HTTP 400 `expired`。受控断开 Hyperliquid 后，无需等待下一次常规扫描，机会即撤回，批准返回 HTTP 400 `data_gap`。现有定向集成测试同时覆盖双腿相差超过 1 秒、规则变化与路由轮转。本票验收使用协议夹具和已有 native worker，02 与 03 保存了实际公共行情采集证据。
