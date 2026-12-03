# 01 StrategyHost 消费已提交盘口观察

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

StrategyHost 如何在实时交付和恢复重放中取得与 Writer 同一提交点的盘口状态？

## What to build

从现有规范行情入口贯通 TradingShard、持久提交和 StrategyHost 订阅。由 Writer 的已提交结果确定策略可见的 Book 和健康状态。历史交付按原 ShardSequence 提供当时的观察及失效语义。

## 验收条件

- [x] 有效规范盘口通过正常运行入口提交后，StrategyHost 在对应 ShardSequence 收到与 Writer 相符的盘口、规则版本和健康状态。
- [x] Writer 已提交的盘口失效对策略可见。原输入留作审计，策略按 Writer 认定的恢复状态恢复可用盘口。
- [x] 用已提交历史恢复 StrategyHost 时，历史观察与实时交付的对应 ShardSequence 一致。StrategyCursor 连续推进，保留无权重放和现有激活屏障。


## 实现与验收记录

- StrategyHost 从 Writer 当前提交点或经 TradingShard 验证的历史事务末尾读取盘口。日志仍保存规范输入，快照与日志格式沿用原合同。
- Python 策略可订阅 schema 1 的 `book_health`。已可用深度失效时，旧的仅深度订阅会话进入现有撤权或恢复失败流程。协议见 [深度快照合同](../../../docs/depth-snapshot-contract.md)。
- 定向 Linux Writer/Host 进程验收从 checkpoint 65 回放到 68，在 69 完成激活 ACK，随后处理有效实时盘口并将策略输出提交到 72。可见时间错误在另一轮提交到 70，实时与重启重放均交付同一品种、规则版本及 `gap / depth_available=false`。新会话在恢复至 71 后于 72 激活，激活 ACK 前交易输出为零。
- 现有 Python bridge 检查和 Linux 入口定向编译通过。含 Web 的完整脚本受本机 Python 3.8 缺少 `functools.cache` 阻塞，Writer/Host 链路使用同一脚本的进程入口单独取证。目标机延迟和分片复制成本由后续量测工单记录。
- Windows 定向 Zig 检查进程退出码为 253，未取得通过记录。
