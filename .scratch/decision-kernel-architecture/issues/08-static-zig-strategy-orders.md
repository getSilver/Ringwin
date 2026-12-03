# 08 静态 Zig 策略从 Book 出单并可恢复

Type: task
Status: resolved
Assignee:
Blocked by: [01 StrategyHost 消费已提交盘口观察](01-committed-book-observations.md)
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

选定的原生 StrategyDefinition 如何从已提交 Book 形成候选并在故障后承接状态？

## What to build

开工前选定一个有明确 Book 输入和出单需求的实际策略。沿 native_static 的签名发布、部署绑定和显式启用，将该策略的 Book 观察、候选意图、共同准入及模拟执行贯通到回报。以已提交观察恢复原生私有状态与策略游标。

## 验收条件

- [x] 现有原生注册和签名发布路径可绑定、激活选定的 StrategyDefinition。策略私有状态有界，并在 Writer 提供的规范观察及 StrategyCursor 上运行。
- [x] 符合该策略合同的候选 OrderIntent 或完整 IntentGroup 经同一 DecisionDomain 的风险、预留、OMS 和持久提交后进入模拟执行。缺少有效授权的候选无法出单。
- [x] 以已提交观察恢复后，私有状态、StrategyCursor 和 IntentSequence 与连续执行的对应提交点一致。恢复阶段抑制发送，重新取得权限需满足现有激活条件。


## Answer

采用 `native_book_pair`。配置分别约束买腿最优卖价上限、卖腿最优买价下限及两腿数量。两个健康 Book 首次同时进入限价区间时形成一组双腿 IOC 限价意图。Writer 在已提交 Book 对应的 StrategyCursor 执行同一回调，运行态与恢复态都消费两个连续 IntentSequence，只有持有有效激活的运行态能向共同准入提交候选。合约见[原生策略合同](../../../docs/native-strategy-contract.md)。

## 定向验收

- Windows 离线 Authority 节点通过现有签名 ReleaseArtifact、Web 绑定和显式 EnableTrading 运行选定定义。在屏障 81 到 Ready，88 完成激活。启用前满足价格条件时无订单。启用后缺少配对批准的一组在 94 被准入拒绝，OMS 和命令计数均为零。
- 配对批准在 96 提交。下一组到 107 已由相同 Writer 完成风险、预留和 OMS 提交。Gateway 使用 Writer 的已提交证据发送两腿，每腿收到 6 条模拟规范记录，原 Writer 应用后两腿均到 Filled。
- 暂停后从 MemoryAdapter 的已提交归档段和活动段重建 Writer 与原生实例。连续运行与恢复在屏障 153 的状态摘要、私有入场状态和 next IntentSequence 7 完全一致。恢复保持 Ready，无交易权限，命令计数仍为 2。
- 通过原生注册和 Authority 探针的定向构建。该轮证据来自 Windows 离线模拟嵌入端。

## 正式 Linux 进程链验收

- 在用户指定的 Linux x86_64 节点，以独立状态目录安装签名静态制品。Web 从正式启动入口经授权 relay 对接 Engine，从已安装的 `current/ringwin` 启动 Engine、Market Feed 与 Execution Gateway。验证使用临时发布密钥和模拟执行配置。
- Market Feed 重放两条持久捕获，Engine 在完成 Venue 恢复前拒绝原生操作。Web 完成签名包绑定后在屏障 88 到 Ready。启用前盘口触发未生成命令。
- Web 经签名控制命令显式启用后，下一组双腿命令在屏障 106 提交，Gateway 消费原 Writer 的派发证据。两腿成交回报在屏障 148 全部提交。
- Web 暂停后重启 Engine。Generation 2 从持久历史在屏障 153 恢复，私有状态、StrategyCursor、状态摘要和 next IntentSequence 5 完全一致。交易权限仍关闭，历史命令数保持 2。再次显式启用后在屏障 157 完成新的激活，命令数仍为 2。
- 默认只读 Web relay 的 RecoveryOnly、空名单、已批准名单和断连处理均通过。验收范围为指定远程机上的正式 Linux 角色与模拟执行。未运行全量构建或测试，真实 Venue 与 systemd 部署不在本轮证据范围。
