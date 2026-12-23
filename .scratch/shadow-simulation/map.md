# 实时行情驱动的 ShadowSimulation

Status: open

## Destination

扫描器遍历已接入公共行情的市场，依据资产和品种登记发现跨所配对，无需预先指定币种。策略使用实时双腿盘口判断是否试单，经正式风控、OMS 与 Execution Gateway 由 SimulatedVenue 撮合，由 Writer 提交独立仿真账户的成交、持仓和账本。SystemOwner 在现有 Web 查看试单结果后，确认是否加入常驻影子 StrategyInstance 的白名单。目标节点为 `204.57.42.158`。

## Definition of done

- 目标节点从已接入的市场发现配置未逐一指定的配对。策略用当前盘口、规则、费用及试单预算判断适用性，无需逐配对 `scanner-evaluation.json`。覆盖记录区分未观察、缺少市场或规则输入、策略未触发及执行不支持。
- 在配置已启用的独立 ShadowSimulation 中，实时公共盘口可在常驻白名单审批前触发不同标的的试单。可观察到 OrderIntent、风控与预留、OMS OrderCommand、Gateway 派发、SimulatedVenue 撮合、ExecutionReport、Fill 及 Writer 的持仓和账本提交。
- SystemOwner 从试单结果选线，批准后取得常驻 StrategyInstance 的 PairTradingAuthorization 回执。回执关联试单运行、策略版本和成交账本证据。常驻实例显式启用后用新盘口重新判断。首个验收配对避开旧试运行组合。
- 在目标节点从认证 Web 或现有只读投影查到同一笔业务的订单、成交、持仓及账本变动。重启后可按原身份查询，重放或重试不会重复成交及入账。
- 运行只连接外部公共行情，交易执行、资金与账户事实均归属隔离的仿真运行。目标机证据能核对无私有下单和资金接口调用。

## Rules

- 使用现有控制面、正式 Linux role、统一 Writer 与 VenueAdapter 接缝。遵循 [ADR 0003](../../docs/adr/0003-linux-production-process-chain.md)、[ADR 0012](../../docs/adr/0012-bind-observation-and-trading-state-to-instruments.md) 及[仿真语义](../quant-trading-system/issues/17-backtest-simulation-fidelity.md)。
- 允许在独立、显式启用且有版本化风险预算的仿真范围内跨标的试单。品种观察与试单资格分开，试单的新周期仍受 Writer 的配对、品种、账户和风险授权约束。常驻影子白名单由 SystemOwner 单独批准。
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
| [07 用策略发现并在独立仿真账户跨标的试单](issues/07-discover-and-trial-before-approval.md) | [05](issues/05-close-and-recover-shadow-cycle.md) |
| [06 在远程 Linux 部署并验收完整影子交易](issues/06-deploy-and-verify.md) | [07](issues/07-discover-and-trial-before-approval.md) |

## Frontier

- [07 用策略发现并在独立仿真账户跨标的试单](issues/07-discover-and-trial-before-approval.md)

## Decisions so far

- [01](issues/01-evaluable-scanner-history.md) 的评估输入和 SQLite 历史保留给现有用法。[07](issues/07-discover-and-trial-before-approval.md) 的发现链路由策略判断配对适用性，并以试单的 Writer 结果为常驻选线证据。
- 试单使用独立仿真资金和账本。进入常驻白名单时引用试单证据，常驻实例的资金、持仓和订单身份独立归属。
- 04 已通过隔离 Engine、Host 与认证 Web 验收。批准回执绑定逐路线统计、双腿证据与 RunManifest，按原身份查询和撤销。目标节点真实选线仍在 06 核对。
- 05 已在受控 Linux ShadowSimulation 完成经批准配对的持有、恢复、重新启用及退出。Writer 屏障 `247` 关闭周期，双腿持仓归零，资金费和重复回报余额核对通过。
- 不预设首个验收 Venue、产品和币种。从部署后观察到的统计选择，并记录为什么选它及实际运行所用的风险、撮合、费用、延迟和必要市场输入版本。
- 使用独立的 RunMode、SimulationRunIdentity、StreamIdentity、虚拟账户及 VirtualPortfolio。外部生产公共行情可以作为输入，仿真账户事实不进入真实账户账本，运行不使用交易所私有下单或资金接口。
- 02 的正式 Linux Engine 和 Gateway 已用确定性输入在隔离 Writer 提交双腿成交。订单 `1`、`2` 的回报提交到屏障 `139`，重启后可按原订单身份查询。后续实时撮合和统计选线分别见 03 与 04。
- 03 已关闭。BTC 隔离运行验证了双源行情接入、正式策略受控触发、IOC 撮合、成交入账、重启恢复、
  过期盘口准入及已成交深度扣减。实时双腿行情自然触发由 [06](issues/06-deploy-and-verify.md) 现场验收。
- [06](issues/06-deploy-and-verify.md) 已在目标机安装版本化制品并运行隔离扫描服务。
  现场约 4 小时覆盖均无法评估，达标事件为 0。扫描历史通过服务重启读回，影子交易验收仍开放。

## Not yet specified

试单的策略配置、虚拟初始余额及风险预算在运行前固化。实际首选配对由目标节点的试单结果决定。没有合格路线、缺少费率或必要市场事实时，在对应工单记录原因并继续采集。

## Out of scope

实盘、Demo/Testnet 下单或资金操作、自动批准常驻白名单、对全部 Venue 和订单类型的覆盖承诺，以及仅凭本次部署授予生产资格或 ComparableRun 资格。
