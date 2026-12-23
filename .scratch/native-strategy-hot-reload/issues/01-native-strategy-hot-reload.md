# 01 Linux 动态原生策略独立发布、切换与恢复

Type: spec
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md)
Labels: ready-for-agent

## Question

操作员如何在 TradingEngine 持续接收行情与执行回报时，独立发布、切换和恢复一个签名原生策略，并从持久事实确定哪个版本可以重新启用？

## Problem Statement

现有原生发布把策略与 Engine 二进制绑定，节点安装器会激活节点版本并重启 role。操作员希望首次部署就使用动态策略，此后只构建发生变更的策略。策略升级可以短暂停止受影响 DecisionDomain 的交易，但策略库崩溃或等待 IPC 时，Engine 仍须处理已提交订单的回报与对账。

## Solution

Linux Engine 随首版交付动态策略运行能力。操作员通过现有 Web 安装签名 StrategyPackage，选择版本、绑定实例并显式启用。每个动态原生 StrategyInstance 在独立 Zig 进程内加载一个 Linux 共享库。更新时，候选在独立进程无权预热，Writer 在 CutoverBarrier 提交换代。操作员可以从同一个 Web 入口判断当前版本、恢复实例和再次启用交易。

## User Stories

1. 作为策略开发者，我希望用项目锁定的 Zig 工具链单独构建策略库，以便交付一次算法变更时只发布对应的包。
2. 作为发布维护者，我希望签名覆盖实际加载的库与合同，以便节点能确认策略身份、版本和兼容范围。
3. 作为操作员，我希望通过现有 Web 安装多个不可变版本，以便为目标实例选择明确的内容。
4. 作为操作员，我希望首次部署直接绑定动态包，以便从第一天起使用同一套运行流程。
5. 作为操作员，我希望区分包已安装、实例 Ready 与交易已启用，以便控制策略从何时开始产生有效候选。
6. 作为策略开发者，我希望实时运行和重放按相同顺序消费已提交盘口及其健康状态，以便在同一游标重建私有状态。
7. 作为交易操作员，我希望双腿候选完整进入共同风控、预留和 OMS，以便两腿保留既有配对与执行规则。
8. 作为运行维护者，我希望单个策略进程失效时 Engine 继续处理行情、回报及对账，以便已发订单可以走完生命周期。
9. 作为操作员，我希望手动恢复同一实例与签名版本，以便恢复后延续 IntentSequence，并决定何时重新启用。
10. 作为操作员，我希望候选预热失败时旧实例仍可运行，以便无效的包不会中断正在执行的策略。
11. 作为风控维护者，我希望旧订单和对账责任闭合后才提交换代，以便同一 VirtualPortfolio 的交易权限有唯一归属。
12. 作为操作员，我希望新版本接续旧投资组合并取得新的实例身份，以便保留经济历史并区分两个版本的订单意图。
13. 作为值班人员，我希望切换回执丢失后可按 Writer 已提交事实查明版本，以便恢复和重试均有确定结果。
14. 作为操作员，我希望把已使用过的签名旧代码作为新的 StrategySuccessor 切入，以便回退算法时保留最新成交、持仓及账本。

## Implementation Decisions

以下步骤按交付依赖排序。每一步给下一步留下一个可观察结果。

1. **独立构建与安装。** 将首个定义 `native_book_pair` 构建为 Linux `.so`。策略包记录 StrategyDefinition 身份、库摘要、配置和状态合同、目标平台、工具链及 C ABI 版本。复用 ReleaseArtifact 签名、不可变内容安装和 Web 审批。把仅安装策略包从节点版本激活中拆出。同版本重复安装可复用原内容，同一身份与不同内容发生冲突时拒绝安装。交付结果是 Web 能选择已安装的包，Engine 仍运行原映像。
2. **首次绑定与 Rebuild。** Engine 按不可变包身份启动一个动态原生策略进程，在子进程内检查版本化 C ABI 并加载对应库。定义有界的实例初始化、已提交观察输入和候选输出合同，复用现有盘口与策略算法。父进程保有交易权限，子进程仅持有配置和策略私有状态。通过现有 Web 绑定目标 VirtualPortfolio、DecisionDomain 和 ConfigVersion，按 ShardSequence 无权重放至指定屏障。交付结果是 Web 可见实例 Ready、已绑定版本及 StrategyCursor。
3. **显式启用与双腿出单。** 将策略进程的 IPC 等待移出 Writer，复用已提交观察的顺序交付、会话校验和撤权语义。TradingShard 校验实例、会话、激活身份、配置和来源游标，把有效候选交给共同准入。显式 EnableTrading 生效后，`native_book_pair` 的完整 IntentGroup 进入风险、预留及 OMS，Gateway 按已提交证据派发，回报回到原 Writer。
4. **崩溃与同版本恢复。** 进程失效后撤销该实例授权，失效会话的迟到输出无法形成命令。Writer 继续提交业务事实。操作员从 Web 发起恢复，使用原 StrategyInstanceIdentity、相同签名内容和新会话，重建 StrategyPrivateState、StrategyCursor 与下一 IntentSequence。历史不足时保持无权；追赶完整后停在 Ready，等待显式启用。
5. **版本交接。** 操作员选择已安装的新版本，创建新的 StrategySuccessor。候选在独立进程按 Rebuild 预热。沿用现有 DecisionDomain 排空、旧实例责任闭合和 CutoverBarrier。Writer 持久提交 VersionActivationEvent 后，新实例接续原 VirtualPortfolio，以自己的实例身份和意图序号空间到达 Ready。旧实例失权。操作员显式启用新实例。
6. **中断、重试和回退。** 用已有操作身份关联 Web 请求和 Writer 持久结果。排空前候选失败，保留原实例的运行和授权状态。开始排空后、激活事实提交前失败，旧版本保持停权，待对账后手动恢复。事实已提交则恢复新实例，即使 Web 丢失回执；同一请求重试应收敛到同一换代结果。事实暂时无法确认时保持停权。ForwardRollback 选择该 VirtualPortfolio 曾使用的签名内容，按同一协议创建新的后继身份。

## Testing Decisions

采用已确认的单一端到端入口。操作员从现有 Web 驱动正式 Linux Engine、Market Feed、独立策略进程及 Execution Gateway，使用模拟执行。复用已有正式 Linux 进程链的行情回放、签名发布和回报观察方式。判断依据是 Web 可见状态、Engine 进程身份与 generation、Writer 持久事实及 Gateway 回报。规格只规定外部可观察结果。

### 完成条件

- [x] 用同一 Engine 映像运行全过程。首个实例直接绑定签名动态包 A；独立构建并安装内容不同的策略包 B 后，Engine 的进程身份和 generation 连续。库内容与签名包不符或 ABI 不兼容时，目标版本无法成为 Ready。
- [x] A 在 Ready 时触发行情无订单命令。显式启用后，已批准配对产生一组完整双腿候选，两个模拟回报由原 Writer 提交。记录包摘要、实例身份、屏障和订单身份。
- [x] 策略进程停止响应期间 Writer 仍然推进。该进程崩溃后 Engine 仍可提交在途订单回报与对账。旧会话迟到输出无法增加订单命令数。
- [x] Web 手动恢复同一签名版本时，实例身份延续，会话更新。完整重放在相同屏障得到一致的私有状态摘要、游标和下一意图序号，恢复期间历史命令数不因重放增加；历史不足时无法启用。
- [x] 通过 Web 从 A 切到 B，候选预热期间无交易权限。旧责任闭合后只产生一次有效换代。B 具有新实例身份，保留原 VirtualPortfolio 与经济历史。B 到达 Ready 后显式启用，再以可区分的已提交盘口输入观察 B 的约定输出，确认运行的是新算法。
- [x] 对照排空前失败、排空后提交前失败、提交成功但 Web 丢失回执三种结果，分别观察旧实例继续运行、旧版本停权待对账、新实例待恢复。重复同一请求时，持久激活事实和后继实例数与首次提交一致。
- [x] 从 B 对 A 的历史签名内容执行 ForwardRollback，得到区别于 A、B 的新实例身份。原订单、成交、持仓和账本延续到当前屏障，回退结果到达 Ready 并等待显式启用。

## Out of Scope

Windows 动态库、既有静态部署迁移、进程内插件、跨版本私有状态迁移、无人值守恢复交易、真实 Venue 交易和生产资格。

## Further Notes

设计依据见 [ADR 0024](../../../docs/adr/0024-deploy-native-strategy-updates-independently-of-engine.md)。正式运行链和双腿观察的参照见[已有 Linux 模拟执行记录](../../decision-kernel-architecture/issues/08-static-zig-strategy-orders.md#正式-linux-进程链验收)。本规格的完成条件待动态策略实际运行后逐项记录证据。

[工单 01 的独立安装证据](01-install-signed-library.md#实现与验收)记录了两个已签名策略包、安装拒绝结果和 Engine 连续性。
[工单 02 的首次绑定证据](02-bind-instance-ready.md#实现与验收)记录了包 A 的独立进程、提交屏障 89、
无权 Ready、库摘要和实际 ABI 拒绝结果，以及缺少已归档历史时的拒绝结果。

[工单 03 的动态交易证据](03-trade-book-pair.md#实现与验收)记录了 Web 激活事实 93、两腿 IntentSequence 3、4、
OMS 提交 105 和原 Writer 的 Filled 回报提交 129、147。撤销配对的独立进程链验收在 101 拒绝整组候选。

[工单 04 的故障隔离证据](04-isolate-process-fault.md#验收)记录了策略暂停期间的提交屏障 106、112，故障撤权 113，
两腿模拟成交 134、149 和注入的模拟终态对账回报 152。迟到候选无法增加命令数。

[工单 05 的同实例恢复证据](05-recover-same-instance.md#实现与验收)记录了屏障 88 的重放收敛和缺段拒绝、
屏障 152 重放期间保留两条历史命令，以及独立运行中重新启用后在 113 提交序号 5、6 的双腿命令。

[工单 06 的换代证据](06-cut-over-successor.md#验收) 覆盖未闭合责任阻拒、原投资组合的订单及经济历史承接、
后继实例的显式启用，以及新算法在价格边界内产生的双腿模拟成交。

[工单 07 的中断恢复证据](07-recover-interrupted-cutover.md#验收) 对照了排空前失败、排空后手动恢复旧实例、激活回执丢失和暂时无法查询事实，并核对原操作重试时的后继身份与激活事实数量。

[工单 08 的回退证据](08-forward-rollback.md#验收) 记录了原签名包校验、持久回退屏障、同一 VirtualPortfolio 的历史承接，以及回退实例无权 Ready 和显式启用后的价格边界行为。

## 模块整体验收

2026-12-07 通过 Windows 任务计划程序独立运行 WSL1 验收。正式 Linux Engine、Market Feed 和模拟 Execution Gateway 使用 SHA-256 为 `73c5b3bb6c3c5b320c7a6b37d42a725ce7b0556dc314d571afdfa8d33070987e` 的 ReleaseSafe 映像。Web 使用 `9b164af2` 的已提交源码。

- **同一进程部署、换代和回退。** Engine PID 20、启动 tick 1341、generation 1 连续。Web 先拒绝实际 ABI 不符和已安装库摘要不符的绑定，再将首个有效实例绑定到签名包 A。原 Engine 安装独立签名包 B，持久切至 B，再于 117 回退到 A 的新实例并停在无权 Ready。显式启用后，Writer 在 139 提交双腿命令，至 181 提交两腿模拟成交。[单进程主链](../../build/native-strategy-module/20261207-134432/single-engine.log)
- **交易、失效和恢复。** 同一映像分别验收 A 的双腿成交、进程退出、响应超时、迟到候选抑制和缺段拒绝。完整重放在屏障 152 保留两条历史命令并返回无权 Ready，独立续跑场景显式启用后在 113 提交 IntentSequence 5、6。带两条历史命令的场景在后续准入时仍触发工单 05 记录的 `AdmissionCapacity`。[A 的成交](../../build/native-strategy-module/20261207-134432/trade-a.log) · [进程退出](../../build/native-strategy-module/20261207-134817/fault-exit.log) · [响应超时](../../build/native-strategy-module/20261207-134432/fault-timeout.log) · [迟到候选](../../build/native-strategy-module/20261207-134432/fault-late.log) · [缺段拒绝](../../build/native-strategy-module/20261207-134432/signed-history-missing.log) · [历史重放](../../build/native-strategy-module/20261207-135202/recover-history.log) · [序号续跑](../../build/native-strategy-module/20261207-134432/recover-continuity.log)
- **切换门槛和中断。** 同一映像复验挂单或对账责任未闭合时拒绝换代、排空前拒绝、排空后恢复原实例、回执丢失后复用原后继，以及事实暂不可确认时停权。已确认 B 在显式启用后提交两腿模拟成交。[责任门槛](../../build/native-strategy-module/20261207-134432/cutover-guard.log) · [排空前](../../build/native-strategy-module/20261207-134432/cutover-pre-drain.log) · [排空后](../../build/native-strategy-module/20261207-134432/cutover-draining.log) · [提交后](../../build/native-strategy-module/20261207-134432/cutover-committed.log) · [事实暂未确认](../../build/native-strategy-module/20261207-134432/cutover-unconfirmed.log)
- **回退历史。** 原四笔 Filled 订单、成交、持仓和账本延续至屏障 185，命令 1–4 无可派发证据。WSL1 的模拟种子生成程序在 `__zig_probe_stack` 发生段错误。2026-12-07 在远程原生 Linux 6.8 上用同一个种子生成二进制重建了闭合模拟周期，并用上述 Engine 映像重新通过快照对照与 Gateway 检查。[WSL1 种子生成](../../build/native-strategy-module/20261207-135202/seed.log) · [远程种子生成](../../build/native-strategy-module/remote-rerun/evidence/results/seed.log) · [远程快照对照](../../build/native-strategy-module/remote-rerun/evidence/results/history-snapshots.log) · [远程旧命令派发检查](../../build/native-strategy-module/remote-rerun/evidence/results/history.log)

修复前，远程同版本恢复在屏障 152 保留两条已提交命令并返回无权 Ready。重新启用后，屏障 159 的两腿候选在 Writer 预检被 `AdmissionCapacity` 拒绝，未新增命令。日志段容量为 196,608 字节，两腿准入和安全预留分别占 25,628 与 93,146 字节，现有日志尾最多可占 77,834 字节。当时活动段实际占 108,453 字节，超出门槛 30,619 字节。[远程恢复](../../build/native-strategy-module/remote-rerun/evidence/results/recovery-full.log) · [日志段长度](../../build/native-strategy-module/remote-rerun/evidence/results/recovery-journal-sizes.log) · [预算计算](../../build/native-strategy-module/remote-rerun/journal-budget.log)

修复后，恢复实例在显式 EnableTrading 提交授权前执行 Writer 的持久 checkpoint。远程闭合历史场景的原日志尾为 106,440 字节，Writer 在 163 提交 checkpoint、167 提交 Host 激活，180 接纳恢复后的双腿 IntentSequence 3、4，生成命令 5、6。原四笔 Filled 订单和经济摘要保持一致，Engine 进程和 generation 连续。原周期仍开放的场景通过容量预检后，候选在 166 被 `instrument_occupied` 拒绝。[远程闭合历史复验](../../build/native-strategy-module/recovery-fix/evidence/results/recovery-closed.log) · [快照对照](../../build/native-strategy-module/recovery-fix/evidence/results/recovery-closed-snapshots.log) · [原周期占用](../../build/native-strategy-module/recovery-fix/rejection.log)
