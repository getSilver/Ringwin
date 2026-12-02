# 05 Windows 验证与 Demo 完成 Writer 迁移

Type: task
Status: resolved
Assignee:
Blocked by: [04 Linux 入口使用共享 Writer 事务模块](04-linux-shared-decision-writer.md)
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

Windows 验证与 Demo 如何共享 Writer 的提交和恢复，同时保留各自运行归属？

## What to build

迁移剩余的 Writer 调用者，移除迁移用的旧入口并收口直接读取日志或内部提交标志的路径。Windows 验证和 Demo 各自保留已有组装、凭证和运行权限合同。

## 验收条件

- [x] Windows 验证与 Demo 的现有可执行入口使用与 Linux 相同的 Writer 事务及恢复实现，保留各自的环境规则和授权。
- [x] 持续运行、快照恢复和历史重放在同一分片屏障上的 CanonicalStateDigest 收敛。外围消费者读取已提交事实、屏障或快照。
- [x] 原 Writer 导出及迁移入口在全部引用转移后收口。平台与 Demo 证据仍按实际验收范围记录。

## 实现记录

- Windows VerificationRole 和 OKX Demo 直接使用 `decision_writer.Owner` 启动、提交和恢复。移除 Demo 的 Writer 转发导出和未使用的按值启动、恢复入口。Windows role IPC、Demo 凭证和显式发送授权沿既有入口执行。
- Windows 在 Host 激活前通过 Writer 导出已持久提交的启动快照。运行快照同时携带同一次提交的屏障和摘要。OKX 私有恢复通过 Writer 取得 checkpoint 与已提交尾部，策略消费者通过 Writer 取得激活及恢复时钟所需的事实。

## 验收记录

- Windows 上定向执行 `zig build windows-chain`，模拟成交、离线 OKX 五角色链、文件存储重新打开、快照传递和进程重启恢复均通过。该次运行的 OKX CanonicalStateDigest 为 `4464d1203040218610897306a317925ee3a89e4f469f61491b534223a4518a8c`，私有原始日志屏障为 27。
- 既有离线 Demo 验收通过未授权发送拒绝、重放禁止发送、Windows 文件存储重开及成交恢复。既有 OKX 私有成交验收核对连续状态、持久历史重放、快照恢复的 CanonicalStateDigest，并覆盖持久提交失败后的准入关闭。私有检查点验收覆盖 8 个 epoch、1152 条原始更新和 2304 条规范账户输入，恢复后的摘要与持续运行一致。
- `zig build windows-demo-bin -Doptimize=ReleaseSafe` 通过。独立 Demo 入口的 Linux 目标类型检查和策略权威验收探针的类型检查通过。
- 验证范围限于定向构建、离线验收和入口类型检查。Demo 联网只读与订单写入均未运行，Windows 进程链输出的生产资格为 `false`。
