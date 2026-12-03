# 07 通过已提交视图查询并收口 Unknown

Type: task
Status: resolved
Assignee:
Blocked by: [06 Execution Gateway 使用收窄证据派发](06-dispatch-from-committed-evidence.md)
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

回执丢失或重启后，如何用原身份完成查证并收口 Unknown？

## What to build

将 06 的 Writer 至 Execution Gateway 提交证据用于原单查询和确认收口。沿既有对账流程将规范回报提交到 Writer，再以该提交点上的事实完成 Gateway 侧收口。

## 验收条件

- [x] 查询和确认各自使用适用的已提交视图，校验原命令或订单身份、ClientOrderId、账户、部署及提交屏障。常规查询交付使用收窄的投影。
- [x] 丢回执或重启后原命令的 Unknown 与身份仍可查证。查询和回放不会触发原命令重发或授予新发送权限。
- [x] 经现有对账入口取得的规范回报回到原 Writer 且去重。缺少足够提交证据时保留 Unknown，证据满足既有条件时完成收口。

## 实现记录

- Linux Writer 针对同一张原单导出查询与确认投影。查询由 Host 的已提交周期定位原始下单命令，携带账户、Venue、会话和规范入口游标。确认携带 Writer 已应用的 OMS 对账事实，也可从保留的命令历史定位已关闭周期内的原单。
- Gateway 核对部署摘要、Writer 的提交屏障以及持久尝试中的原命令、账户和 ClientOrderId。查询调用既有 VenueAdapter 对账入口。规范回报从原 Writer 的 canonical ingress 提交并沿用其去重。
- Gateway 以发送时记录的对账 ID、命令 revision 和提交屏障核对确认。满足现有收口条件才追加持久结果，原尝试仍用于阻止重发。确认不依赖当前适配器会话。

## 验收记录

- 固定 Zig 版本定向构建 Linux 正式入口和现有 StrategyHost 恢复入口。WSL1 上 `--formal-ioc-query-only` 通过，Host 重启后查询原周期的订单 2，SimulatedVenue 回报证据不足，Writer 保留 Unknown 和原有两个订单。
- `--routed-ioc-query-only` 在 WSL 的 Linux 文件系统上通过。独立 Gateway role 经 Unix socket 接收查询投影，返回同样的未决结果。
- `--ioc-recovery-only` 通过。恢复 Gateway 后，以同一 ClientOrderId 查询，原订单发送次数为零。现有验收适配器回送带范围证据的规范终态结果，原 Writer 应用该结果，Gateway 持久确认并完成后续恢复。
