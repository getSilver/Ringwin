# 交易决策内核架构改进

Status: closed

## Destination

Zig 决策内核在单进程内运行，每个 DecisionDomain 由唯一 decision Writer 按 ShardSequence 推进。规范 Book、原生策略候选、风控与 OMS 按域连续执行。不同 DecisionDomain 可以并行，Linux 的 MarketFeedAdapter 和 Execution Gateway 沿用独立 role。

## Definition of done

规格中的四个候选均有完成记录。StrategyHost 的等待与 Writer 分离，实时和重放都服从各自提交点上的 Book 结果。Execution Gateway 以收窄的提交证据完成复核、发送及恢复。Linux 生产入口、Windows 验证入口和 Demo 复用同一 Writer 事务实现。实际选定的静态 Zig StrategyDefinition 通过共同准入产生候选意图。涉及性能的结论带可比较的量测证据。

## Rules

- 沿用 ADR 0001、0003、0004、0007、0010、0011、0013、0017 和 0020。保留按域唯一写入、提交屏障、历史承接、独立执行权限和平台资格范围。
- 每次认领一个 Frontier 条目，结论回写规格和地图。使用现有运行、持久恢复及验收接缝记录可观察行为。

## Route

实施依据见[原规格](issues/01-decision-kernel-architecture.md)。

| 工单 | 直接阻塞 |
|---|---|
| [01 StrategyHost 消费已提交盘口观察](issues/01-committed-book-observations.md) | 无 |
| [02 建立目标平台热路径基线](issues/02-measure-hot-path-baseline.md) | 无 |
| [03 把 Python pipe 等待移出 Writer](issues/03-isolate-strategy-host-pipe-waits.md) | [01 StrategyHost 消费已提交盘口观察](issues/01-committed-book-observations.md) |
| [04 Linux 入口使用共享 Writer 事务模块](issues/04-linux-shared-decision-writer.md) | 无 |
| [05 Windows 验证与 Demo 完成 Writer 迁移](issues/05-finish-shared-decision-writer.md) | [04 Linux 入口使用共享 Writer 事务模块](issues/04-linux-shared-decision-writer.md) |
| [06 Execution Gateway 使用收窄证据派发](issues/06-dispatch-from-committed-evidence.md) | [02 建立目标平台热路径基线](issues/02-measure-hot-path-baseline.md) |
| [07 通过已提交视图查询并收口 Unknown](issues/07-reconcile-unknown-from-committed-view.md) | [06 Execution Gateway 使用收窄证据派发](issues/06-dispatch-from-committed-evidence.md) |
| [08 静态 Zig 策略从 Book 出单并可恢复](issues/08-static-zig-strategy-orders.md) | [01 StrategyHost 消费已提交盘口观察](issues/01-committed-book-observations.md) |
| [09 复测完整热路径并记录部署结论](issues/09-remeasure-hot-path.md) | [03 把 Python pipe 等待移出 Writer](issues/03-isolate-strategy-host-pipe-waits.md)、[05 Windows 验证与 Demo 完成 Writer 迁移](issues/05-finish-shared-decision-writer.md)、[07 通过已提交视图查询并收口 Unknown](issues/07-reconcile-unknown-from-committed-view.md)、[08 静态 Zig 策略从 Book 出单并可恢复](issues/08-static-zig-strategy-orders.md) |

## Frontier

九张实施工单均已完成。

## Decisions so far

- [09 复测完整热路径并记录部署结论](issues/09-remeasure-hot-path.md)已完成。02 同一目标节点的 Python 同负载复跑和静态 Zig 规范 Book 夹具均覆盖双腿模拟派发与原 Writer 回报提交。保留 ADR 0003，持续量测的重点是共同准入和逐条回报提交。见[复测报告](hot-path-remeasurement.md)。

- [08 静态 Zig 策略从 Book 出单并可恢复](issues/08-static-zig-strategy-orders.md)已完成 Windows 离线及正式 Linux 模拟验收。首个交易定义为 `native_book_pair`，正式 Web relay 贯通签名绑定、显式启用、模拟回报、重启恢复和重新激活。

- [07 通过已提交视图查询并收口 Unknown](issues/07-reconcile-unknown-from-committed-view.md)已完成。查询与确认使用各自的 Writer 投影。恢复验收覆盖证据不足时保留 Unknown，以及原 Writer 提交规范终态对账结果后持久收口。

- [06 Execution Gateway 使用收窄证据派发](issues/06-dispatch-from-committed-evidence.md)已完成。Linux 模拟链路按组交付已提交派发证据，Gateway 逐条复核，回报回到原 Writer。双腿组的 Gateway 接收正文从 7,607,742 字节降为 7,046 字节。见[量测记录](dispatch-evidence-measurement.md)。

- [05 Windows 验证与 Demo 完成 Writer 迁移](issues/05-finish-shared-decision-writer.md)已完成。Windows 验证和 Demo 直接使用共享 Writer。Windows 离线进程链和定向恢复验收核对了同一屏障的 CanonicalStateDigest，Demo 证据限于编译和离线验收。

- [03 把 Python pipe 等待移出 Writer](issues/03-isolate-strategy-host-pipe-waits.md)已完成。Linux 定向进程验收覆盖真实 pipe 等待期间继续提交、故障撤权、按序恢复和重新激活。

- [04 Linux 入口使用共享 Writer 事务模块](issues/04-linux-shared-decision-writer.md)已完成。Linux Engine 和 StrategyHost 使用共享 Writer，定向恢复验收验证同一已提交前缀与 CanonicalStateDigest。

- [02 建立目标平台热路径基线](issues/02-measure-hot-path-baseline.md)已完成。归档行情贯通回放记录已提交 Book 至意图、模拟派发和回报，并固定了原速及突发负载。
- [01 已完成](issues/01-committed-book-observations.md)。StrategyHost 从对应的 Writer 提交点取得盘口，实时与重放交付同一失效事实。

- 已确认九张工单及直接阻塞关系。按现有入口和持久恢复接缝验收，使用原始基线复测。
- Writer 首先解决 Host 等待和盘口失效语义的分叉。派发交付与 Writer 归属收拢复用已提交事实和现有 DurableStore。
- 原生交易沿用 `native_static`。原生回调产出候选 OrderIntent 或 IntentGroup，决策权仍归 TradingShard。
- 先在现有 role 部署形态内定位尾延迟，再依据目标平台证据决定是否另行讨论 ADR 0003。

## Not yet specified

09 记录两档归档回放的吞吐与尾延迟。生产吞吐、尾延迟预算和饱和容量须结合正式负载资格确定。

## Out of scope

动态策略库与热切换、合并 Linux role、跨 shard 共同提交、生产资格变更、在线交易及 GitHub Issues 同步。
