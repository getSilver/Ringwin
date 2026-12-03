# 09 复测完整热路径并记录部署结论

Type: task
Status: resolved
Assignee:
Blocked by: [03 把 Python pipe 等待移出 Writer](03-isolate-strategy-host-pipe-waits.md)、[05 Windows 验证与 Demo 完成 Writer 迁移](05-finish-shared-decision-writer.md)、[07 通过已提交视图查询并收口 Unknown](07-reconcile-unknown-from-committed-view.md)、[08 静态 Zig 策略从 Book 出单并可恢复](08-static-zig-strategy-orders.md)
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

四个候选收口后，完整热路径的吞吐、延迟分布与积压如何变化？

## What to build

以 02 的目标平台基线和持久化合同复测现有 role 进程链，记录完整订单路径以及 Python 与静态 Zig 各自的可比区间，给出仍需优化的阶段和是否值得另行讨论 ADR 0003 的证据。

## 验收条件

- [x] 基线和改动后报告使用可核对的相同负载、数据、平台、构建口径、执行环境及持久化合同。单独标明原生策略与 Python 业务负载的可比范围。
- [x] 记录端到端及各阶段的 p50、p99、p99.9、吞吐和积压，结合派发证据大小、Writer 提交和 Gateway 持久化解释尾延迟。微基准只用于解释相应分片开销。
- [x] 由量测支持是否另行讨论 ADR 0003 的结论。现有 role 隔离继续适用，模拟和目标机量测证据按实际范围归档。

## Answer

在 02 的 Ubuntu/ext4 节点上，以原速和 8 倍速各五轮复跑两版 Python 链。
当前模拟订单请求就绪的 p50 分别为 232.795 ms 和 237.951 ms，同轮基线为
442.680 ms 和 457.341 ms。静态 Zig 使用同一当前 role 制品及 08 的单独双 Book
负载，五轮全部经签名绑定、显式启用、共同准入和模拟回报提交。

保留 ADR 0003。当前每组派发证据为 7,046 字节，完成两腿的主要等待集中在
Gateway accepted 之后的逐条 Writer 回报提交。分段分布、积压、可比区间、复跑命令
和原始证据见[复测报告](../hot-path-remeasurement.md)。
