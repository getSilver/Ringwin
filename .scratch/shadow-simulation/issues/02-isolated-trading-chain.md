# 02 让正式交易链在隔离虚拟账户提交模拟成交

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md)

## Question

如何启动可独立恢复的仿真运行，让正式交易链承接虚拟订单与经济状态？

## What to build

使用正式 Linux role 启动隔离的 ShadowSimulation。复用现有 StrategyInstance、Writer、风控、OMS、Execution Gateway 和 SimulatedVenue 接缝。先用既有确定性验收输入验证可执行入口和账本归属，再由后续工单接入实时撮合。

## 验收条件

- [x] 可按 RunManifest 启动独立运行，明确绑定只用于仿真的账户和 VirtualPortfolio、初始余额、风险预算、规则及唯一的运行和日志身份。仿真事实标明 FactOrigin，真实账本无法接收或用其恢复。
- [x] 一个通过正式授权的策略意图由原 Writer 提交，经过风控、资金预留、OMS 和 Gateway 派发到 SimulatedVenue。规范 ExecutionReport 与 Fill 回到原 Writer，现有只读查询可按同一订单追踪成交、持仓、余额及账本变动。
- [x] 未启用策略、白名单或品种授权缺失，以及超预算时，正式准入拒绝新增派发。模拟 Gateway 使用隔离账户路由，服务配置无私有下单、资金接口或 Venue 凭证访问路径。
- [x] 以既有验证输入和实际独立进程验收隔离、派发及回报；产出同一条链路的提交屏障与查询证据。此工单无需等待线上历史出现合格选线机会。

## 运行入口

Engine 和 Execution Gateway 各用独立的 `--state-dir`、Unix socket 和同一份原样保存的
`run-manifest.json`。同一仿真运行使用同一 SimulationRunIdentity，另一次运行分配新的
SimulationRunIdentity 和状态目录。决策流和派发流分别为
`(0x5344 << 48) | simulation_run_identity` 和 `(0x5347 << 48) | simulation_run_identity`。
Engine 的已提交 DeploymentAllocation 用清单原始字节 SHA-256 的前 16 字节（小端）作身份。
两个 role 的配置使用该部署的 `deployment_digest`。

现有 `production_engine_fixture --shadow-simulation` 使用已存在的双腿 IOC 验收输入准备
Writer。清单使用 `run_mode="shadow_simulation"`、`execution_model="deterministic_ioc_at_limit_v1"`、
`portfolio=10`、`strategy_instance=9` 和 `input_dataset="formal_dual_ioc_fixture_v1"`。
把现有 Host 请求的 `strategy_manifest` 写入清单的 `strategy_manifest_sha256`，以绑定
StrategyInstance、策略包和配置摘要。02 使用正式 Python StrategyHost。
在 `accounts` 中依次配置以下账户，并通过 `ioc_fee_atoms` 及 `reducing_ioc_rebate_atoms`
声明模拟费用。该固定输入使用进程时钟，撮合无随机抽样。

| identity | venue | settlement_asset | opening_balance_atoms | portfolio_opening_atoms | risk_budget_atoms | rules（instrument/version） |
|---|---|---|---|---|---|---|
| 20 | 1 | 1 | 1000 | 400 | 60 | 101/2、103/1 |
| 30 | 21 | 3 | 2000 | 600 | 40 | 102/2、104/1 |

Gateway 使用 `gateway.json`，其中设置 `environment="simulation"`、`deployment_digest`、
`dispatch_stream` 及首次初始化用的 `initialize_dispatch=true`。Gateway 路由校验同一份清单中的
StrategyInstance、VirtualPortfolio、账户、Venue 和规则版本。

在现有正式 Engine 只读控制流中，通过 `P` 请求
`{"operation":"shadow_order","identity":1}` 查询 Writer 当前已提交的 Order、Fill、
LedgerTransaction、PortfolioPosition、结算资产及余额。该视图读取驻留的订单及成交。

## 验收证据

在 Linux ELF 的独立 Engine、Python StrategyHost 及 Execution Gateway 进程上重放既有双腿 IOC
规范输入。原有动态评估回调在本机触发正式的 Host 输出超时拒绝。成交复核沿用同一双腿输入和
Writer 路由资金投影，由确定性策略回调发出有费用版本的双腿 IOC 意图组。

- SimulationRunIdentity 为 `188688855617086`，决策流为 `6000109292419960382`。
  认证 Web 提交白名单 `98765`，Writer 屏障为 `81`。StrategyHost 应用激活屏障 `83`。
- 第五条输入提交到 `87`，Writer 在 `93–96` 提交两腿风险接受及资金预留，
  在 `97` 发布 OMS 意图组。Gateway 产生并回传 12 条规范事实，Writer 在 `139` 提交完毕。
- 只读查询返回订单 `1`、`2`，各成交 `10000` lots，均有两条 Fill 和对应的持仓、费用账本分录。
  账户 `20` 的 VirtualPortfolio 持仓 `+10000` lots，余额由 `400` 变为 `395` atoms。
  账户 `30` 的持仓 `-10000` lots，余额由 `600` 变为 `595` atoms。
  Engine 关闭时提交屏障 `141`，第三代进程恢复后的两笔业务查询内容一致。
- Gateway 在第三代进程从同一派发存储恢复已受理记录。恢复及退出前后，派发日志段的
  SHA-256 一致。
- 独立普通 Writer 拒绝带仿真来源的 ExecutionReport，进程重启后提交屏障仍为 `68`。
  同一个影子存储用普通决策流身份启动时，恢复返回 `DecisionLogUnavailable`。
- 在未激活 Host、白名单撤销、品种授权关闭及 100 万 lots 超预算四种独立进程中，
  Writer 均未提交新订单或派发。
  超预算在 Host 正式准入记录为 `route_funds_insufficient`。现有品种授权、RiskLease 拒绝及
  白名单恢复定向检查通过。
