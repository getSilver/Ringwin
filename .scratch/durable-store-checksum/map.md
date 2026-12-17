# DurableStore 开发期物理校验优化

Status: closed

## Destination

降低日志写入与冷恢复的校验 CPU 开销，保持提交边界和恢复后的交易语义可核对。

## Definition of done

新目录写入、封段、快照、重启、跨段回放贯通。核验损坏处理、实际校验字节数、业务输出和 Linux 恢复开销，按[执行票](issues/01-xxh3.md)留证。

## Rules

开发期允许放弃旧格式。复用已有离线入口与固定 Zig 工具链。按 [ADR 0004](../../docs/adr/0004-durable-store-persistence-contract.md) 保留持久化与恢复合同。

## Route

1. [将物理校验切换到 XXH3-64，并消除重复扫描](issues/01-xxh3.md)

## Frontier

已完成。

## Decisions so far

- [Linux Trial 采样](../python-strategy-scanner-performance/linux-trial-events-report.md)记录了部署版恢复时 SHA-256 占用户态样本的 23.1%。本任务单独跟踪持久化，不依赖五条 Python 路径计时窗口，也不代替其验收。

五轮端到端计时差异处于样本波动范围内。实测字节数、恢复证据和回退方法已记录在 [Linux 验收记录](linux-acceptance.md)。

## Not yet specified

无。

## Out of scope

历史迁移、生产部署、交易权限变更、业务摘要替换和恢复资格认定。
