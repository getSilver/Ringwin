# 04 Linux 入口使用共享 Writer 事务模块

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

Linux 运行入口如何在共享模块中完成既有 Writer 提交和恢复？

## What to build

将已有 decision Writer 的事务和恢复实现归入共享 runtime，先迁移 Linux 正常入口和其 StrategyHost 交付依赖。迁移期间由各入口复用同一实现。

## 验收条件

- [x] Linux 正常入口经共享 Writer 完成规范输入、候选应用、DurableStore 提交、屏障发布和快照恢复。调用者通过已提交事实、屏障或快照取得结果。
- [x] 同一输入在连续运行和持久恢复中于同一屏障取得相同 CanonicalStateDigest。未提交结果不能作为命令或策略观察证据，既有历史承接与失败语义继续适用。
- [x] 其余入口在迁移期间仍调用同一 Writer 事务实现，既有可支持的日志及快照可按原合同恢复。

## 实现与验收记录

- `src/runtime/decision_writer.zig` 持有候选事务、DurableStore 提交、屏障发布、快照恢复和历史承接。Linux Engine 与 StrategyHost 通过 Writer 读取已提交事实、激活证据和快照。Venue 恢复失败沿用 `RecoveryOnly` 响应。
- Windows 验证与 Demo 通过原 `Owner` 导出使用同一类型和事务实现。Demo 授权与发送检查留在 Demo 模块。逐段对比确认事务、恢复和私有检查点编码沿用原实现。
- Windows 定向检查验证了连续运行、持久恢复和快照往返的同一屏障摘要，覆盖提交故障、物理未提交尾部隔离和私有检查点恢复。
- WSL1 用 Linux 正常入口运行 `verify_production_venue_recovery.py`。已提交屏障从 65 推进到 68，重启重放得到相同记录前缀。空回放和缺采集记录均回复 `RecoveryOnly`。改动前已有的 provisioning 二进制生成的持久状态也通过了同一流程。
- WSL1 用 Python 3.11 运行 `verify_production_strategy_chain.py`。从 checkpoint 65 恢复，首次在 69 激活，新会话在 73 激活，实时输入推进到 76。过期 ACK 被拒绝，重启后的 Writer 前缀保持一致。
