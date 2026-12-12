# 03 用实时规范盘口撮合已获授权的影子订单

Type: task
Status: in-progress
Assignee:
Blocked by: [02 让正式交易链在隔离虚拟账户提交模拟成交](02-isolated-trading-chain.md)
Parent: [模块地图](../map.md)

## Question

如何让真实生产公共盘口驱动策略和 SimulatedVenue，并把逐档成交写回正式核心？

## What to build

把部署支持范围内的两腿公共市场事实接入正式 Linux 行情及恢复链。StrategyInstance 消费 Writer 已提交的规范行情。SimulatedVenue 按订单模拟到达时健康的 L2 和生效规则逐档匹配，将回报送回同一 Writer。

## 验收条件

- [ ] 两个来源使用同一可核对的接收顺序，实时规则、盘口、健康变化与原始捕获引用能经正式入口提交。环境、Venue、Instrument、规则版本与仿真账户路由可追溯，范围可以配置，恢复保持来源边界和顺序。
- [ ] 用实时双腿实际盘口驱动已启用策略。核对订单的策略输入与模拟到达时用于撮合的盘口，以及数量、限价和逐档消耗。IOC 部分成交、无成交和余量撤销可反映在规范订单终态，无法证明的深度不产生成交。
- [ ] 盘口过期、断线、序号缺口或规则变化时阻止依赖失效行情的新撮合。恢复后以有效的新证据重新准入，同一份流动性预算不能在同一撮合范围重复分配。
- [ ] 成交回报进入隔离 OMS、持仓和账本，能够按 OrderCommand 关联各 Fill、费用、行情引用和 Writer 屏障。没有可用输入时可查询等待或拒绝原因。此切片可使用已配置的兼容运行范围验证，最终远程验收路线由统计与白名单确定。

## 运行入口

本地验收候选为 BTC、ETH、SOL、DOGE、XRP、TRX。预算按 5,000 USDT 总额、1:1
虚拟折算配置，首轮将 2,500 USDT 分给 OKX 现货账户、2,500 USDC 分给 Hyperliquid
永续账户。单个运行清单绑定一个配对。

在已配置的隔离 Engine 和 Gateway 状态目录放置相同的 `run-manifest.json`，选用
`execution_model="live_book_ioc_v1"`。设置 `max_book_age_ns`，并在 `public_books` 配置两条生产公共行情，
每条包含 `venue`、`symbol`、`instrument`、`version`、`stream`、`tick`、`lot`、`minimum_lots`
及适用的 `minimum_notional_atoms`。Engine 启动时核对正式账本使用的价格和数量单位。
现有策略 Host 和白名单继续生效。此模式从提交日志恢复，`engine.json` 无需配置历史单源
`recovery_sources`。重启后的可撮合盘口来自新会话。

本地隔离状态使用已有入口 `production_engine_fixture <绝对状态目录> --shadow-simulation`
初始化。实时模式额外读取 `shadow-opening.json` 的 `base_asset`、三个
`asset_definitions`（基础资产、USDT、USDC）及 `strategy_config_version`，按清单提交品种单位、
账户余额、组合拨款及风险额度。先准备策略包绑定，使清单里的 Host manifest 摘要与实际绑定一致。
运行期间 OKX 以提交盘口中点作为现货风险参考价，Hyperliquid 使用实际 `activeAssetCtx` Mark。
白名单获批且 Host 就绪后，用现有签名控制信封提交 `enable_trading`。

入门档在清单的两个账户分别配置 `fee_schedule`。OKX 普通现货档为 Maker 800 ppm、
Taker 1,000 ppm，Hyperliquid 永续第 0 档为 Maker 150 ppm、Taker 450 ppm。
此配置将两项旧固定费金额设为零。初始化生成版本 1 的 `manual-fees.json`，用作
`engine.json` 的 `strategy_host.manual_fees`。OKX 现货做多买入时扣基础币，退出卖出时
扣报价币，Hyperliquid 永续扣保证金资产 USDC。模拟 Gateway 按每档成交计费并向上取整到
原生资产原子单位。费率来源为 [OKX 普通档费表](https://www.okx.com/zh-hans/fees)、
[OKX 扣费规则](https://www.okx.com/help/trading-fee-rules-faq) 和
[Hyperliquid 费表](https://hyperliquid.gitbook.io/hyperliquid-docs/trading/fees)。

公共进程使用 `python/shadow_market_relay.py --serve-public --public-socket … --public-books …`。
可信 supervisor 使用同一入口，传入 `--engine`、`--gateway`、两次 `--market-feed`、
`--public-socket` 和 `--public-books`。需要现有 Web 转发时，由 supervisor 传入
`--web-relay-fd`，允许已认证配对变更时加 `--allow-pair-approval`。
公开行情配置是两个现有公共 worker 配置的 JSON 数组，顺序与 `--market-feed` 一致，
支持 OKX 现货与 Hyperliquid 永续。公网进程以一条有界队列建立接收顺序，正式
market-feed role 在各自状态目录按会话持久捕获，规范事件经 Engine 提交。
重启时 Writer 记录旧会话行情失效。已提交的有序前缀从 Writer 恢复，前次未获 Writer
确认的原始捕获保留供审计，交易准入等待新会话的合格快照。

撮合模型使用 Gateway 处理订单时的最新已提交盘口和实际进程时钟。当前模型支持主动限价
IOC，不另加模拟网络延迟。按交易方向和价格累计的已提交成交从当前可见深度中扣除，
即使价格暂时移出覆盖范围或 Gateway 重启也保留扣减。逐档结果通过
原 Gateway 回写 Writer。Engine 的只读 `shadow_market` 返回盘口准入状态，`shadow_order`
返回 OrderCommand、策略游标、撮合盘口原始引用、逐档成交、费用、账本与提交屏障。

## 验收进度

- 5,000 总预算的 BTC 隔离 Writer 已初始化，两个账户各为 25 亿 atoms，初始化屏障
  `48`。正式 Engine 接受白名单 `98765`（屏障 `52`），观察 Host 在屏障 `55` 确认激活。
  两腿健康实盘盘口提交至屏障 `79`，原始捕获序号分别为 `21` 和 `13`。
  签名启用提交到 `82`。Engine 正常排空、停止，重启后在屏障 `86` 等待新盘口，
  派发列表为空。该次运行装入观察 Host，未生成交易命令。
- 六个候选的即时盘口样本中，买 OKX 现货、卖 Hyperliquid 永续的毛价差均为负，
  介于 `-6.68` 和 `-3.27` bps。该样本未达到零费用下的正向开仓条件。
- 入门档 BTC 隔离运行已在 WSL 初始化到 Writer 屏障 `48`，生成的版本 1 费率表与清单一致。
  项目经济模型对新的六候选公开报价样本计算了开仓手续费，样本的即期价差扣开仓费后均为负。
  以实际捕获的 BTC 双腿规范盘口和版本 1 费率复跑项目评估器，6 个候选方向／模式都返回
  `evaluation_inputs_missing`，生成 0 个计划。当前本地缺少与该运行时钟和配对匹配的历史校准案例。

- 在 WSL 上通过现有 `verify_scanner_shadow_depth.py --recover` 对接 OKX、Hyperliquid 生产公共端点，
  核对 BTC 和 ETH 的双腿真实行情、两源重连及 RawIngress 重放。OKX 增量核对捕获到被跳过更新
  `87007873395` 后的缺口，并在原始捕获序号 `13` 恢复健康快照。
- 新的公网接收进程已实采 OKX 的 23 条及 Hyperliquid 的 6 条 BTC 盘口消息。两条来源各有
  元数据及订阅回执，消息的统一接收时间单调递增。
- 最新 Linux 可执行文件构建通过。两个独立的正式 `market_feed` role 分别提交了 OKX 原始
  捕获序号 `25`、Hyperliquid 序号 `13` 的健康 L2，并各导出一条规范盘口事件。
  原始捕获读回的 SHA-256 与 role 回执一致。
- 现有 SimulatedVenue 定向检查通过 4 项，现有 MarketProjection 和规范模型定向检查通过 9 项。
  未增加测试用例或执行全量 Zig 回归。
- 复跑 02 的确定性隔离链路，派发屏障 `97`，12 条回报提交到 `139`，两笔订单重启查询一致。
  该探针之后的普通 Writer 负向检查在基线与本次构建均停在 `InstrumentRulesInactive`，
  未产生新的普通 Writer 拒收证据。
- 待接入项目跨所策略的可执行 Host 入口和该配对有效的历史校准案例，再用自然触发的两腿订单核对策略盘口、
  撮合盘口、部分成交和撤余量、隔离账本以及重启查询。
