# 机会扫描器批量报价与流式深度

Status: closed

## Destination

落实[机会扫描器优化方向三](../机会扫描器优化.md)，用批量报价选择重点路线，用流式双腿深度扩大持续可评估范围。

## Definition of done

小组公共行情与三档离线覆盖已有验收证据。后续以真实公共行情确定快照订阅预算或记录未达标原因，并按 Venue 给出有证据的频道选择。

## Rules

- 仅使用公共行情。粗筛结果待深度确认。盘口时效 5 秒，双腿时差最多 1 秒，行情不健康时撤回机会，批准时重查有效期。
- 遵循[公共行情接缝](../../docs/adr/0001-separate-venue-execution-and-market-feed-seams.md)与[深度快照合同](../../docs/depth-snapshot-contract.md)。

## Route

| 工单 | 直接阻塞票 |
| --- | --- |
| [01 用批量报价更新重点路线](issues/01-batch-quote-priority.md) | 无 |
| [02 小组市场双 Venue 深度旁路采集](issues/02-shadow-depth-capture.md) | 无 |
| [03 验证失同步撤回、恢复与重放](issues/03-recover-and-replay.md) | [02 小组市场双 Venue 深度旁路采集](issues/02-shadow-depth-capture.md) |
| [04 按优先级持续订阅双腿深度](issues/04-stream-priority-routes.md) | [01 用批量报价更新重点路线](issues/01-batch-quote-priority.md)、[03 验证失同步撤回、恢复与重放](issues/03-recover-and-replay.md) |
| [05 用有上限的轮询补足订阅容量](issues/05-bounded-polling.md) | [04 按优先级持续订阅双腿深度](issues/04-stream-priority-routes.md) |
| [06 对照测量三档持续覆盖](issues/06-measure-sustained-coverage.md) | [05 用有上限的轮询补足订阅容量](issues/05-bounded-polling.md) |
| [07 实测快照订阅预算](issues/07-live-snapshot-budget.md) | [06](issues/06-measure-sustained-coverage.md) |
| [08 验证增量盘口并选择频道](issues/08-incremental-feed-selection.md) | [03](issues/03-recover-and-replay.md)；运行档对照取决于 [07](issues/07-live-snapshot-budget.md) 的结论 |

## Frontier

无未完成工单。

## Decisions so far

首组选用 OKX 现货与 Hyperliquid 标准永续。方向一、二均不作为前置依赖。沿用[容量报告](../../docs/research/2026-11-22-scanner-capacity.md)的三档盘口规模，以相同条件下的轮询作对照。

[01 用批量报价更新重点路线](issues/01-batch-quote-priority.md) 已完成。每 2 秒刷新批量报价，有效期为 5 秒，按正价差取前 8 条并记录优先级变化。仅有报价证据的候选待深度确认。

[02 小组市场双 Venue 深度旁路采集](issues/02-shadow-depth-capture.md) 已完成。BTC 与 ETH 两条路线使用 OKX `books5` 和 Hyperliquid `l2Book` 快速快照，两边各在一条连接上订阅两个市场，RawIngress 重建结果与旁路采集逐腿一致。

[03 验证失同步撤回、恢复与重放](issues/03-recover-and-replay.md) 已完成。Hyperliquid 受控断开撤回 BTC 与 ETH 两条路线，经新会话完整快照和双腿时效校验恢复评估资格。OKX `books` 主动跳过一帧后检测到前驱缺口，转回 `books5` 完整快照恢复。RawIngress 重放复现双腿状态变更。

[04 按优先级持续订阅双腿深度](issues/04-stream-priority-routes.md) 已完成。重点路线按公共市场共享订阅和规范盘口。离线协议验收覆盖退订后的共享盘口更新、流式机会评估、断线撤回，以及已展示盘口过期后拒绝批准。

[05 用有上限的轮询补足订阅容量](issues/05-bounded-polling.md) 已完成。每个公共深度连接按重点路线排名分配名额，剩余腿由有并发和速率上限的轮询补采。离线协议验收在每来源 1 个名额下验证流式、混合、轮询和 429 后缺深度的路线，以及退避后恢复。

[06 对照测量三档持续覆盖](issues/06-measure-sustained-coverage.md) 已完成。16、64、256 盘口离线对照共记录 720 个采样点。64 和 256 盘口的覆盖增量集中于重点集合，16 盘口的轮询组在该窗口覆盖更高。公共行情旁路证据适用于 BTC、ETH 两条实测路线。

[07 实测快照订阅预算](issues/07-live-snapshot-budget.md) 已按用户确认的实测结论完成。OKX 按品种并行处理后，4 档正式复测为 1,186/1,200（98.83%），距 99% 门槛差 2 点。重点名单切换和 Hyperliquid 单侧断连均取得撤回和恢复证据。订阅预算待定。

[08 验证增量盘口并选择频道](issues/08-incremental-feed-selection.md) 已完成。OKX 增量恢复通过离线验收，BTC、ETH 旁路未显示切换收益，保留 `books5`。Hyperliquid 公共帧确认了 `l2` 的初始快照和压缩增量，连续性证据不足，保留快速 `l2Book`。

## Not yet specified

可持续订阅预算待定，暂无合格运行档可用于频道复测。

## Out of scope

私有账户接入、交易执行和生产资格。
