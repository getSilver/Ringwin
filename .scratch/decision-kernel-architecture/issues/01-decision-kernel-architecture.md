# 01 交易决策内核架构改进

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md)

## Question

如何在保留单进程、多线程 Zig 决策内核和每域唯一 decision Writer 的前提下，收敛 Gateway → Book → Strategy → Execution 链路的等待、重复投影和模块职责，并补齐静态 Zig 策略的出单路径？

## Problem Statement

SystemOwner 和维护者需要让内核按确定顺序处理盘口、订单与风险，同时控制延迟并保留恢复能力。当前 Writer 提交规范输入后仍在同一次调用中等待 Python StrategyHost 的 ACK 和输出。Host 还从决策日志的原始输入重建策略 Book 投影。Writer 可因深度可见时间与接收时间不匹配而持久记录失效，Host 的重放路径未消费该失效语义。

现有 Linux 模拟执行链按命令传递完整的已提交 TradingShard 快照，Execution Gateway 逐次恢复状态再提取账户视图。生产入口复用 Demo 模块中的 Writer，一些外部调用者读取其日志或提交状态字段，事务与恢复职责难以从模块位置定位。静态 Zig registry 目前只登记观察型 `native_observer`，已经具备静态发布与实例语义，Book 驱动的原生订单候选仍需接入。

## Solution

保留单进程、多线程的 Zig 决策内核及现有 Linux role 进程隔离。每个 DecisionDomain 由一个 TradingShard 和唯一 decision Writer 按 ShardSequence 处理规范 Book、策略候选、风险、OMS 与持久提交。不同 DecisionDomain 可并行，Execution Gateway 以已提交证据为依据复核和发送，回报返回原 Writer。

先让 StrategyHost 消费权威的已提交观察，并独立等待 pipe。随后收窄 Writer 向 Execution Gateway 交付的已提交证据，将共享 Writer 的事务和恢复职责集中到通用运行模块。在选定实际原生策略后，沿静态发布合同接入其 Book 观察和候选输出。以可比较的端到端量测决定优化投入。

## User Stories

1. 作为 SystemOwner，我希望同一 DecisionDomain 内的 Book、风险、OMS 与账务有唯一提交顺序，以便核对跨账户组的准入和恢复。
2. 作为运行维护者，我希望独立 DecisionDomain 可以并行，以便增加吞吐，同时控制同一账户品种的竞争归属。
3. 作为运行维护者，我希望 Python 等待期间 Writer 继续处理可提交的输入与安全事实，以便一个 StrategyHost 的停顿不会拖住交易核心。
4. 作为策略开发者，我希望读取与 ShardSequence 一致的盘口和健康状态，以便决策与 Writer 同一提交点上的观察相符。
5. 作为策略开发者，我希望重放使用当时的观察结果，以便重建策略状态并核对原决策。
6. 作为运行维护者，我希望 Host 超时、落后或断开时可观察到其 session 和 cursor 状态，以便判定何时撤权及从哪里恢复。
7. 作为 SystemOwner，我希望 Host 重启后只有完成重放和激活屏障的新会话可提交候选，以便迟到输出无法恢复交易权限。
8. 作为策略开发者，我希望 StrategyInputBatch 的分批不改变策略语义，以便交付调度调整后仍按既有顺序处理观察。
9. 作为执行维护者，我希望 Gateway 取得命令及所需的已提交证据，以便常规派发无需逐命令恢复整份 TradingShard。
10. 作为执行维护者，我希望 Gateway 独立检验来源、当前权限和 DispatchDeadline，以便拒绝过期命令或已失效的权威。
11. 作为执行维护者，我希望发送尝试先落盘，结果不明时保留 Unknown，以便断线或重启后按原身份查询与对账。
12. 作为执行维护者，我希望命令派发与订单查询各自使用正确的 Writer 提交点，以便查询或结算回执无法授予发送权限。
13. 作为账务维护者，我希望 ExecutionReport 和 Fill 回到原 Writer，以便订单状态、经济归属及去重保持一致。
14. 作为内核维护者，我希望 Linux、Windows 验证和 Demo 共用 Writer 事务模块，以便持久提交与恢复行为集中维护。
15. 作为内核维护者，我希望通过 Writer 读取已提交事实与快照，以便调用者只依赖公开的提交行为。
16. 作为运行维护者，我希望恢复后能在同一分片屏障核对 CanonicalStateDigest，以便识别历史、经济状态或游标分歧。
17. 作为原生策略开发者，我希望静态 Zig StrategyInstance 按已提交 Book 观察产生候选意图，以便在 Writer 内执行对延迟敏感的决策。
18. 作为 SystemOwner，我希望原生策略沿用签名发布、绑定与显式启用，以便发布、运行和交易授权可以独立审计。
19. 作为风控维护者，我希望原生 OrderIntent 和 IntentGroup 进入现有风险、预留和 OMS 流程，以便策略来源不改变交易准入。
20. 作为策略开发者，我希望恢复重建私有状态和 IntentSequence，以便策略继续使用确定性的业务身份。
21. 作为性能维护者，我希望看到 CoreDecisionLatency、PythonDecisionLatency 和 InternalOrderLatency 的分布及积压，以便定位尾延迟的来源。
22. 作为 SystemOwner，我希望量测注明源码、目标平台、文件系统和执行环境，以便准确理解模拟执行、目标机性能与生产资格各自的证据范围。

## Implementation Decisions

### 共同约束

- 保留 MarketFeedAdapter 与按 ExchangeAccount 路由的 VenueAdapter 两个接缝。Venue 源序列和规范接入证据由各自来源维护。TradingShard 拥有决策所用的规范 Book、健康状态及自己的 ShardSequence。行情网络、执行凭证和 NodeFence 沿用各自归属。
- 决策域按实际状态竞争划分。争用相同账户品种的入口必须共置或拒绝，跨账户 IntentGroup 的联合准入、预留及周期占用在该域同一持久事务中生效。多个 VirtualPortfolio 保留独立经济所有权。
- Writer 先持久提交，再发布权威结果及允许的外部效果。保留连续 ShardSequence、DurableStore、历史承接与 CanonicalStateDigest。涉及格式变更时由实施工作按现有合同明确版本和兼容性。

### 候选 1 · 加深 StrategyHost 观察交付模块

- 让实时交付和恢复重放消费对应 ShardSequence 的已提交观察结果，包括 Book 健康、失效和恢复。历史交付使用该历史提交点的视图。Venue 原始输入继续支持审计和确定性重放。
- 把有界交付、pipe 发送及 ACK 和输出等待归到 HostSupervisor 管理的交付模块。Writer 交付已提交数据并继续推进可处理的事实，由 Writer 按序接收和应用候选或撤权。跨线程传递的是有明确提交点的观察和候选，TradingShard 的可变状态由原 Writer 独占。
- StrategyHostFramedBridge 继续由 Zig 校验。保留 HostSessionIdentity、StrategyCursor、来源批次覆盖、当前 StrategyActivationIdentity 和 HostActivationBarrier 的语义。背压、超时或连续性缺失使受影响的 Host 进入既有撤权和恢复流程。已提交输入可按序追赶，旧会话输出和未追平的策略不得进入风控。

- [01](01-committed-book-observations.md)和 [03](03-isolate-strategy-host-pipe-waits.md)已完成。Linux 正式入口的规范输入回执对应该输入的提交屏障，Host 输出后续由原 Writer 提交。真实进程验收记录了等待期间的规范输入和安全事实、错误 ACK 撤权以及新会话重放激活。

### 候选 2 · 加深 Writer 到 Execution Gateway 的已提交交付模块

- 由当前 Writer 经既有受信 role 接缝提供支持派发或订单查询的已提交投影，绑定决策流、命令或订单身份、账户、部署和提交屏障。保留来源权威各自的身份和版本，由 Execution Gateway 核对这些引用与发送时的有效权限。派发视图只承担交付职责，完整快照继续用于持久恢复。
- 保留 Gateway 对当前 FencingToken、适配器会话、能力、风险预留、仓位、权限及 DispatchDeadline 的核对。缺失或过期证据按既有准入规则拒绝。订单查询及其确认收口分别以相应的 Writer 提交点为依据。
- 延续发送尝试提交、VenueAdapter 发送、结果提交的顺序。丢回执或结果提交失败时保留 Unknown、原命令及 ClientOrderId，使用既有查询与对账路径完成查证。将规范 ExecutionReport 和 Fill 回送到同一 Writer。
- 先量测完整快照的大小、编解码、传输、账户视图恢复和提交耗时。以基线决定交付的最小投影范围，实施后比较重复传输、恢复工作和 InternalOrderLatency。

- [06](06-dispatch-from-committed-evidence.md)已完成 Linux 模拟派发的按组交付。目标机以 02 的归档行情复跑，Gateway 每个双腿组接收 7,046 字节。发送尝试先持久提交，ExecutionReport 和 Fill 回到原 Writer。见[量测记录](../dispatch-evidence-measurement.md)。
- [07](07-reconcile-unknown-from-committed-view.md)已完成原单查询和持久收口。Gateway 从原 Writer 取得查询及确认投影，使用已经提交的 OMS 对账事实验证 Unknown 是否可收口。

### 候选 3 · 收拢 Writer 的事务与恢复归属

- 将现有生产入口已经使用的 Owner 归入共享 runtime 模块，集中 apply、候选状态、日志追加、持久提交、屏障发布、快照恢复和历史承接。Linux、Windows 验证及 Demo 各自保留运行组装和环境特有流程。
- 让外围通过已提交事实、屏障或快照读取 Writer 状态。减少调用者对候选内存、日志遍历和内部提交标志的直接依赖。延续现有 Writer 与 TradingShard、DurableStore 的分工。
- 先区分候选复制、日志扫描和同步提交的成本，再选择有证据支持的内部优化。保持发布次序、持久化故障语义及已支持格式的恢复行为。
- [04 Linux 入口使用共享 Writer 事务模块](04-linux-shared-decision-writer.md)已迁移 Linux Engine 与 StrategyHost 交付。[05 Windows 验证与 Demo 完成 Writer 迁移](05-finish-shared-decision-writer.md)已将其余调用者迁到共享 Writer，收口已提交快照、私有恢复和 Host 激活证据的读取。

### 候选 4 · 沿静态注册补齐原生出单

- 先选定一个有明确 Book 输入和出单需求的实际策略。沿 `native_static` registry、构建清单、签名 ReleaseArtifact 与部署绑定扩展原生输入、输出和状态合同。原生策略只拥有有界私有状态，按 Writer 提供的规范观察和 StrategyCursor 运行。
- 在同一 Writer 内将输出作为候选 OrderIntent 或完整 IntentGroup 进入共同准入、预留与 OMS。策略回调只产生候选。下单授权来自现有的绑定、激活、显式启用和 SafetyGate。
- 原生恢复沿已提交观察重建私有状态和 IntentSequence，使用明确的 schema 和当前支持的发布、恢复及 StrategySuccessor 规则。恢复阶段抑制发单，复权先满足当前屏障及权限。
- 首个交易定义沿静态 Zig 制品发布。代码更新走节点发布与重启。共享库 ABI、在线装载与无重启换代属于另行设计。
- [08](08-static-zig-strategy-orders.md)选择 `native_book_pair`，在 Windows 离线 Authority 节点贯通签名绑定、双腿模拟成交与同屏障恢复。正式 Linux role 的 Web relay 已贯通签名绑定、模拟成交、重启恢复与重新激活。[09](09-remeasure-hot-path.md)记录目标平台的量测。

## Testing Decisions

从正常运行、已有进程验收和持久恢复接缝核对外部可观察行为。复用现有 Linux StrategyHost 进程链、SimulatedVenue 订单生命周期、Gateway Unknown 恢复、Writer 快照与重放，以及原生策略发布和运行验收。以下为完成条件，作为已有验收和量测的取证口径。

- [x] Writer 通过现有入口提交规范输入。StrategyHost 等待期间，独立可处理的输入与安全事实继续提交。实时及恢复交付的 Book、健康状态与对应 ShardSequence 一致。会话撤权、追赶和再激活可从 Writer 事实及游标观察。
- [x] 常规派发使用收窄的已提交投影，命令保持身份及期限，ExecutionReport 和 Fill 由原 Writer 提交。发送复核及 Unknown 的原单查询、持久确认和恢复证据见 [06](06-dispatch-from-committed-evidence.md) 与 [07](07-reconcile-unknown-from-committed-view.md)。
- [x] 现有 Linux、Windows 验证及 Demo 的 Writer 调用复用同一提交职责。相同输入的连续运行与持久恢复在同一分片屏障上的 CanonicalStateDigest 收敛，未提交结果不进入可发送视图。Windows 和 Demo 的证据范围见 [05 验收记录](05-finish-shared-decision-writer.md#验收记录)。
- [x] 选定的静态原生 StrategyDefinition 经正常发布、绑定与激活后，从规范 Book 产生候选并经过现有准入到达模拟执行。重放收敛到相同策略进度，恢复阶段保留原交易身份并抑制发送。
- [x] 在同一目标平台按相同归档、Python 业务负载和文件 DurableStore 合同复跑两版。复测记录分段 p50、p99、p99.9、吞吐、队列水位与模拟 InternalOrderLatency。静态 Zig 另用 08 的规范 Book 夹具，按各自的计时端点记录。结论是保留 ADR 0003。见[09 复测报告](../hot-path-remeasurement.md)。

## Out of Scope

- Zig 共享库动态加载、策略 ABI、在线编译和无重启热切换。
- 合并 Linux role、把 Venue 私有网络或凭证纳入 Writer、将 Python 移入 Zig 进程。
- 跨 shard 共同提交、替换 DurableStore、新增 Venue 或更改现有交易和风控政策。
- 已有离线或模拟证据升级为生产资格、在线下单以及未经授权的部署。

## Further Notes

- 审查基线为 `9c2a6a92`。已查到的 Linux 执行 role 使用 SimulatedVenue。Windows VerificationRole、四分片微基准和实盘资格各有自己的证据范围。
- 候选 1 优先。候选 2 和 3 可先用当前运行链建立共同基线，各自收口后再比较。候选 4 在选定实际策略且已明确提交观察与共同准入后推进。此处保留上一轮报告的候选强度，原生出单为有实际策略需求时投入的方向。
- 若交付收窄后目标机证据仍显示 role IPC 主导尾延迟，另行讨论是否重开 ADR 0003 及其部署与隔离合同。本规格的交付路径使用现有 role。
- 领域与部署依据见 [GLOSSARY](../../../GLOSSARY.md)、[Linux role 进程链](../../../docs/adr/0003-linux-production-process-chain.md)、[StrategyHost pipe](../../../docs/adr/0007-use-validated-pipes-for-strategy-host-data.md)、[持久化合同](../../../docs/adr/0004-durable-store-persistence-contract.md)、[分片全局屏障](../../../docs/adr/0011-use-global-shard-barriers-and-ordered-history-continuation.md)、[业务历史提交](../../../docs/adr/0013-commit-business-history-before-releasing-order-evidence.md)、[跨账户决策域](../../../docs/adr/0017-own-cross-account-groups-in-one-decision-domain.md)、[多组合决策域](../../../docs/adr/0020-own-multiple-portfolios-in-one-decision-domain.md)和[原生策略合同](../../../docs/native-strategy-contract.md)。
