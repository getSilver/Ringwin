# 05 从 Web 手动恢复原实例

Type: task
Status: resolved
Assignee:
Blocked by: [04 策略进程失效后 Writer 继续推进](04-isolate-process-fault.md)
Parent: [模块地图](../map.md) · [父规格](01-native-strategy-hot-reload.md)

## Question

同版本崩溃后如何恢复相同策略进度，并避免重发历史订单？

## What to build

操作员从 Web 指定故障实例恢复。按原签名版本和配置建立新会话，重放已提交观察以重建私有状态与意图序号。

## 完成条件

- [x] 恢复前后 StrategyInstanceIdentity、包摘要与配置相同，会话更新。同一屏障的状态摘要、StrategyCursor 和下一 IntentSequence 与连续运行结果一致。
- [x] 重放期间既有命令数保持原值。恢复到 Ready 后须显式启用，下一次有效触发使用连续的业务意图身份。
- [x] 重建历史不完整时，Web 显示恢复未完成，无法启用交易。

## 实现与验收

Web 按 StrategyInstanceIdentity 发起恢复。Engine 沿用原签名包、ConfigVersion、配置和 VirtualPortfolio，确认原会话失权并完成进程回收后，启动新会话重放 Writer 已提交的观察。重放抑制交易候选，按相同观察顺序推进私有状态和意图序号。Web 展示会话、StrategyCursor、StrategyStateDigest 和下一 IntentSequence。完整重放后停在 Ready，等待 EnableTrading。

定向构建 `x86_64-linux-gnu.2.31` ReleaseSafe Engine，在 WSL1 上经现有 Web HTTP 接口驱动正式 Linux Engine、Market Feed 和模拟 Execution Gateway。两轮使用同一 Engine 映像 `e927d5d2edddc3dc3197842feec41f190692be7f3659ef13395febc595e6f3e2`。实例 `00000000000000000000000000000009` 绑定签名包 `native-book-pair-a`，包摘要 `342da46bcc3d7c08398767b15a17d05daeda4db10a23361b2a7701a14f1d3bc1`，ConfigVersion 为 1，配置摘要 `871e002e76807da0bfe2a142c2c17da72fc1f9ba8065b05b9598ed4c0884044e`。

- 连续运行和恢复均在 StrategyCursor 88 得到状态摘要 `b6249fc9c4c282a2f1bff09e50708434487d860daa17a5707a8e5ee865ca720b`，下一 IntentSequence 均为 3。会话 generation 从 87 更新至 89。移开一个必需归档段时，中间会话 88 显示 `NativeRecoveryLogUnavailable` 与恢复未完成，Web 对 EnableTrading 返回 HTTP 400。恢复归档后重试达到 Ready。
- 原 Writer 在 105 提交两条命令，对账推进至 152。Web 在屏障 152 恢复原实例，下一 IntentSequence 为 5，交易仍失权，完整重放前后的命令数均为 2。此轮重新启用并重新批准配对后，后续触发遇到 `AdmissionCapacity`。
- 独立一轮在原策略暂停时让 Writer 提交触发观察，随后终止策略进程。Web 在屏障 96 恢复到 Ready，历史候选被抑制，下一 IntentSequence 为 5。Web 显式启用生成激活 2，按现有规则为该激活重新批准配对后，下一次有效触发使用 5、6，Writer 在 113 提交双腿命令，下一序号为 7。该轮 Engine PID、启动时间、映像及 generation 1 连续。

[历史、缺段与重试](../../build/native-strategy-05/history.log) · [连续业务身份及命令准入](../../build/native-strategy-05/continuity.log)
