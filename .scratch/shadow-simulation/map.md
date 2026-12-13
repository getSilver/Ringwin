# 实时行情驱动的 ShadowSimulation

Status: open

## Destination

SystemOwner 在现有 Web 控制面查看机会统计，从实际观察到的合适品种中选择跨所配对，确认加入指定影子 StrategyInstance 的白名单。策略在当前实时盘口满足条件后走正式风控、OMS 与 Execution Gateway，由 SimulatedVenue 产生规范回报并记入独立虚拟账户。目标节点为 `204.57.42.158`。

## Definition of done

- 目标节点的扫描统计有可追溯的达标机会事件。验收配对来自实际统计，并保存选线证据及 PairTradingAuthorization 回执。首个验收配对避开旧的 OKX 现货与 Hyperliquid 永续试运行组合。
- 当前生产公共行情触发已获授权的真实 StrategyInstance。实际可观察到 OrderIntent、风控与预留、OMS OrderCommand、Gateway 派发、SimulatedVenue 撮合、ExecutionReport 与 Fill，以及原 Writer 对虚拟账户的持仓和账本提交。
- 在目标节点从认证 Web 或现有只读投影查到同一笔业务的订单、成交、持仓及账本变动。重启后可按原身份查询，重放或重试不会重复成交及入账。
- 运行只连接外部公共行情，交易执行、资金与账户事实均归属隔离的仿真运行。目标机证据能核对无私有下单和资金接口调用。

## Rules

- 使用现有控制面、正式 Linux role、统一 Writer 与 VenueAdapter 接缝。遵循 [ADR 0003](../../docs/adr/0003-linux-production-process-chain.md)、[ADR 0012](../../docs/adr/0012-bind-observation-and-trading-state-to-instruments.md) 及[仿真语义](../quant-trading-system/issues/17-backtest-simulation-fidelity.md)。
- 复用[历史排名和批准](../scanner-history-approval/map.md)及[已提交盘口驱动策略和派发](../decision-kernel-architecture/map.md)。此前的离线模拟证据和独立 BTC 回执只用于追溯现状，最终验收读取目标节点实际的实时链路。
- 先执行无未完成直接依赖的工单。验收使用既有定向检查、实际运行和可查询证据。遵循仓库要求，禁止新增单元测试或测试用例。

## Route

| 工单 | 直接依赖 |
|---|---|
| [01 让扫描统计产出可用于选线的机会](issues/01-evaluable-scanner-history.md) | 无 |
| [02 让正式交易链在隔离虚拟账户提交模拟成交](issues/02-isolated-trading-chain.md) | 无 |
| [03 用实时规范盘口撮合已获授权的影子订单](issues/03-live-book-execution.md) | [02](issues/02-isolated-trading-chain.md) |
| [04 从扫描统计确认策略白名单](issues/04-approve-from-scanner-history.md) | [01](issues/01-evaluable-scanner-history.md)、[02](issues/02-isolated-trading-chain.md) |
| [05 完成所选策略的交易周期并在中断后恢复](issues/05-close-and-recover-shadow-cycle.md) | [03](issues/03-live-book-execution.md)、[04](issues/04-approve-from-scanner-history.md) |
| [06 在远程 Linux 部署并验收完整影子交易](issues/06-deploy-and-verify.md) | [05](issues/05-close-and-recover-shadow-cycle.md) |

## Frontier

- [06 在远程 Linux 部署并验收完整影子交易](issues/06-deploy-and-verify.md)

## Decisions so far

- 扫描器使用正式评估结果写入 SQLite。历史窗口保留逐腿证据并区分未观察、缺项及评估后未达标。01 已通过认证入口的协议夹具取证，目标节点实时机会在 06 验收。
- 由 SystemOwner 在现有 Web 根据统计确认路线。历史机会提供选线证据，新的 OrderIntent 取决于最新行情和正式策略条件。保留独立的交易启用及风控授权。
- 04 已通过隔离 Engine、Host 与认证 Web 验收。批准回执绑定逐路线统计、双腿证据与 RunManifest，按原身份查询和撤销。目标节点真实选线仍在 06 核对。
- 05 已在受控 Linux ShadowSimulation 完成经批准配对的持有、恢复、重新启用及退出。Writer 屏障 `247` 关闭周期，双腿持仓归零，资金费和重复回报余额核对通过。
- 不预设首个验收 Venue、产品和币种。从部署后观察到的统计选择，并记录为什么选它及实际运行所用的风险、撮合、费用、延迟和必要市场输入版本。
- 使用独立的 RunMode、SimulationRunIdentity、StreamIdentity、虚拟账户及 VirtualPortfolio。外部生产公共行情可以作为输入，仿真账户事实不进入真实账户账本，运行不使用交易所私有下单或资金接口。
- 02 的正式 Linux Engine 和 Gateway 已用确定性输入在隔离 Writer 提交双腿成交。订单 `1`、`2` 的回报提交到屏障 `139`，重启后可按原订单身份查询。后续实时撮合和统计选线分别见 03 与 04。
- 03 已用 BTC 实采验证隔离资金、双源正式行情、白名单、签名启用提交和重启后等待新盘口。真实策略发单、逐档成交及账本恢复仍待验收。
- [06](issues/06-deploy-and-verify.md) 已在目标机安装版本化制品并运行隔离扫描服务。
  现场约 4 小时覆盖均无法评估，达标事件为 0。扫描历史通过服务重启读回，影子交易验收仍开放。

## Not yet specified

实际首选配对、策略配置、虚拟初始余额及风险预算以合格扫描路线和已配置的策略运行边界为准，在远程验收记录中固化。没有合格路线、缺少费率或必要市场事实时，在对应工单记录实际原因并继续采集，禁止用试运行回执或手工制造的信号凑验收。

## Out of scope

实盘、Demo/Testnet 下单或资金操作、自动加白名单、对全部 Venue 和订单类型的覆盖承诺，以及仅凭本次部署授予生产资格或 ComparableRun 资格。
