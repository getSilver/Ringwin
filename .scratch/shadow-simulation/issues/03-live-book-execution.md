# 03 用实时规范盘口撮合已获授权的影子订单

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md)

## Question

如何让真实生产公共盘口驱动策略和 SimulatedVenue，并把逐档成交写回正式核心？

## What to build

把部署支持范围内的两腿公共市场事实接入正式 Linux 行情及恢复链。StrategyInstance 消费 Writer 已提交的规范行情。SimulatedVenue 按订单模拟到达时健康的 L2 和生效规则逐档匹配，将回报送回同一 Writer。

## 验收条件

- [x] 两个来源使用同一可核对的接收顺序，实时规则、盘口、健康变化与原始捕获引用能经正式入口提交。环境、Venue、Instrument、规则版本与仿真账户路由可追溯，范围可以配置，恢复保持来源边界和顺序。证据为双源实采、RawIngress 重放和远端会话轮换。
- [x] 在受控盘口下，由正式策略生成双腿 IOC，经过 Writer 准入与 Gateway 派发，核对策略盘口、撮合到达时盘口、数量、限价和逐档消耗。相关探针覆盖双腿全成、两档部分成交、零成交和余量撤销。
- [x] 盘口过期、断线、序号缺口或规则变化后撤销失效深度。以新的合格双腿盘口恢复准入。现有定向检查覆盖规则变化及无法证明的深度失效。远端隔离探针对比正式 Writer 的两次派发证据，核对已成交量从同档可用深度扣除。
- [x] 在已配置的兼容运行范围内，成交回报进入隔离 OMS、持仓和账本。按 OrderCommand 关联各 Fill、费用、行情引用及 Writer 屏障，重启后可核对原订单。Host 日志记录等待或拒绝原因。最终远程验收路线由统计与白名单确定。

真实双腿公共盘口自然触发已启用的正式策略，以及由此产生的双腿订单、模拟成交和策略／撮合盘口对照，移交 [06 远程部署验收](06-deploy-and-verify.md)。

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

Python 策略包在 `code/` 放入 `python/strategies/cross_venue/live_ioc.py`，入口为
`live_ioc:create`。订阅 schema 1 的 `depth_snapshot`（7）、`cycle_projection`（9）及
`book_health`（10），声明 `intent_group` 和 `opening_receipts=true`，保持每事件最多一组输出。
初始 checkpoint 为 `{"next":7}` 时，Host 的 checkpoint 元数据也使用 next intent 7。
签名配置包含 `route`、`direction`、`base_scale`、`max_book_age_ns`、`max_leg_skew_ns`、
`evaluation_inputs`、`manual_fees` 和两个按 Venue、账户、品种排序的 `legs`。
`route`、每腿 `account` 及 `rules.instrument` 使用 32 位十六进制身份。
每腿的 `venue`、`product` 和 `rules` 来自隔离运行清单及账户单位。
`rules.base_atoms_per_lot` 与 `rules.tick_quote_atoms_per_base_atom` 用精确分数字符串表达。
费率表使用 Engine 的 `strategy_host.manual_fees` 所指文件。BTC 本地绑定示例见
`.scratch/build/shadow-03/btc-5000-opening/live-ioc-config.json`。

Host 用 Writer 同一提交截面的双腿盘口、白名单和资金视图重算历史案例，并在发出成组 IOC 前核对
当前费率版本、两腿可用资金和价格单位。健康事件会清除失效盘口，规则版本变化需重新绑定。
影子 Host 的盘口评估使用原始接收单调时间，规范市场事实和捕获回查保留 UTC。
运行案例使用 [Scanner 评估输入约定](../../../docs/research/2026-11-17-scanner-runtime-evaluation.md)，
绑定当前 Linux 单调时钟。开仓等待原因见 Host 日志的 `shadow_live_ioc`。
该入口用于一次已获认可的开仓，回报后的闭环和修复由 [05](05-close-and-recover-shadow-cycle.md) 跟踪。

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
- 正式 Python Host 已绑定 `live_ioc`。本地初始化先激活已拨款的策略，再登记两腿能力，
  使 Writer 能投影该策略的品种级交易权限。新的 WSL 运行在屏障 `54` 激活 Host，
  屏障 `72` 两腿实盘盘口就绪，屏障 `75` 签名启用。资金视图在签名启用前关闭开仓。
  对公网完整快照限速取样后，Host 返回 `evaluation_inputs_missing`，屏障 `132` 仍有可用双腿盘口，
  派发列表为空。Engine 重启到屏障 `136` 后等待新盘口。
  日志为 `.scratch/build/shadow-03/live-ioc-host.log`。
  评估器、档案格式、概率和策略评估的 42 项现有 Python 定向检查通过。
- BTC 新采集 15 秒公开盘口并通过 RawIngress 重放核对。OKX 69 条、Hyperliquid 26 条健康盘口，
  得到 13 个可用秒级配对点和 12 对相邻点。量价单位与影子配置一致，覆盖报告保留来源规则版本和
  本地运行规则版本。产物在 `.scratch/build/shadow-03/btc-5000-opening/` 的
  `calibration-basis-grid.json` 和 `calibration-coverage.json`，后者含探索性 AR(1) 拟合及输入摘要。
  同目录的 `calibration-btc-funding-history.json` 保存 Hyperliquid 过去 24 小时的 24 条公开资金费率，
  两腿盘口共同覆盖的短窗内有 0 次资金费结算。
  单笔离线计费取档案中的 BTC 费率 `-0.0000161573`，用固定空仓 `0.02 BTC` 和 oracle
  `50,000 USD` 计算应付 `0.0161573 USDC`。项目评估器以保守取整的 `16,158` 原子
  验证了结算前不计费、结算时计费、已结算金额对齐及同一结算身份拒绝重复计费。
  结果见同目录的 `funding-offline-check.json`，本次验证范围为估值和计费逻辑。
  本次数据有 0 个独立校准块，仍缺覆盖足量资金费结算的双腿历史回放、开仓及持仓标签和模拟误差证据，
  可加载的历史运行案例为 0。待补齐案例后，用自然触发的双腿订单核对策略与撮合盘口、IOC 余量撤销和账本重启恢复。
- 远端扫描器归档已提取 2026-12-11 07:33 至 08:23 UTC 的 BTC 双腿捕获。
  共 10,298 条 OKX 现货盘口及 9,523 条 Hyperliquid 永续盘口，导出保留捕获目录、序号和原始报文摘要。
  用 0.01 BTC 的永续腿及覆盖现货买入手续费的现货腿，按实际深度和入门档费率逐档诊断回放，
  2,831 个开仓截面双腿全成。以 300 秒为固定退出时点，2,131 个截面双腿均可退出，
  样本净收益为 −2.016860 至 −0.704437 USDT 等值。跨资金费结算的 288 个截面因归档没有
  结算 oracle 证据而保留未决。同窗的实际历史费率已补齐并保存为
  `remote-btc-replay-funding-history.json`。相邻回放窗口重叠，独立校准块和可发布案例仍为 0。
  同一归档已拟合探索性 AR(1) 基差模型。后半段 1,045 个可核对的 300 秒基差预测高度重叠，
  平均绝对误差为 1.147 bps，保存于 `remote-btc-basis-model.json`。
  远端产物位于 `/var/tmp/ringwin-shadow03`，本地有 `remote-archive-coverage.json`、
  `remote-btc-ioc-replay-summary.json` 及带捕获引用的 `remote-btc-ioc-replay-labels.jsonl.gz`。
- 同一远端已在独立状态目录启动正式 Engine、Gateway 和双 MarketFeed，继续运行既有扫描服务。
  时钟修正后的正式 Python 策略在屏障 `70` 签名启用后收到双腿盘口和资金视图，仍报告
  `evaluation_inputs_missing`，派发为空。Engine 重启到屏障 `133` 等待新盘口。
  本地回收日志为 `.scratch/build/shadow-03/remote-live-ioc-host.log`。
- 远端可控 IOC 探针发现盘口 UTC 可见时间与评估单调时钟混用。修正后，正式 Host 能用新鲜的
  Writer 双腿盘口提交受控订单。公网原样盘口场景中，OKX 成交 1,000,000 lots，Hyperliquid
  的保护限价不可成交，零成交撤销。Writer 到达屏障 `115`，重启至 `119` 后原订单和账本一致。
- 另一轮隔离探针将测试输入的 OKX 前两档卖量设为 200,000 和 300,000 lots。正式 SimulatedVenue
  对 501,000 lots 的 IOC 分两档成交 500,000 lots，余 1,000 lots 撤销。两档分别扣
  200 和 300 BTC 原子。Hyperliquid 保护限价一腿零成交撤销。Writer 在屏障 `127`
  可按订单查询策略盘口、撮合原始引用、回报、成交、持仓及账本，重启至 `131` 后订单和账本一致。
  本地证据见 `.scratch/build/shadow-03/remote-partial-ioc-before.json`、
  `remote-partial-ioc-after.json` 和 `remote-partial-live-ioc.log`。这两轮均为受控订单探针。
- 按实际策略启动独立远端试运行 `194628286401317`，使用 `shadow_simulation` 和
  `live_book_ioc_v1`。双腿公共盘口在屏障 `69` 就绪，策略在屏障 `72` 签名启用。
  观察 12.27 秒，Host 返回 `evaluation_inputs_missing`，派发 0 个订单命令。
  试运行排空后重启至屏障 `163` 等待新盘口，既有扫描服务仍为 active。
  远端日志为 `/var/tmp/ringwin-shadow03/natural-trial.log`，本地回收为
  `.scratch/build/shadow-03/remote-natural-trial.log`。
- 首次延长试运行跨到第二个公共行情会话后暴露了 Writer 的 `TraceFull`，该次试运行已停止。
  同时在远端启动单独的六小时公共行情采集，连续保存 OKX 与 Hyperliquid 双腿盘口、
  Hyperliquid `activeAssetCtx` 的 oracle 价格及已过结算点的历史资金费率。
  归档位于 `/var/tmp/ringwin-shadow03/capture-6h`。
  首批新增数据已进入 300 秒诊断回放，产生 38 个重叠的完整退出样本，净收益均为负。
  独立校准块和可发布案例仍为 0。快照结果为
  `.scratch/build/shadow-03/remote-long-capture-replay-summary.json`。
- 影子行情入口现在在 Writer 驻留事实接近容量前提交检查点，复用已有持久化和归档路径。
  修复后的六小时隔离试运行 `204109179222419` 在屏障 `70` 签名启用，已跨过原失败位置
  及两次公共行情会话轮换，确认 Writer 到达屏障 `424` 且试运行仍在运行。
  仍等待有效评估包，当前派发为 0。系统单元为 `ringwin-shadow03-long.service`，
  远端日志为 `/var/tmp/ringwin-shadow03/long-trial-v2.log`，状态快照为
  `.scratch/build/shadow-03/remote-long-trial-status.txt`。
- 六小时采集结束后，以远端双腿真实盘口生成并原子发布 `scanner-evaluation.json` v1，
  包含一个 0.01 BTC 双腿 IOC 诊断案例。按时间先后分开使用 12 个训练路径、9 个校准窗口和
  8 个留出验证窗口，跨结算的 3 个候选窗口因缺乏对应结算 oracle 证据而未用于此包。
  留出窗口中没有正收益样本。此包的开仓硬门槛保持关闭，生产加载器已读取文件并生成
  1 个计划，归档盘口复跑返回 `unresolved_reference`。本地文件为
  `.scratch/build/shadow-03/btc-5000-opening/scanner-evaluation.json`，
  评估报告为 `.scratch/build/shadow-03/remote-scanner-evaluation-report.json`。
  正式 Host 在实时双腿盘口下完成加载验证，预热后记录 `unresolved_reference` 与
  `reference_profit`，派发 0 个命令。加载验证日志为
  `.scratch/build/shadow-03/remote-evaluation-package-host.log`。
- v2 删除了生成 v1 时加入的固定开仓否决，远端隔离实例由正式策略的开仓逻辑决定是否发单。
  六小时服务 `ringwin-shadow03-strategy-v2.service` 已启动，Writer 在屏障 `70` 签名启用。
  初次观察到 `reference_profit`、`unresolved_reference` 和 `data_skew`，尚无派发。
  状态快照为 `.scratch/build/shadow-03/remote-strategy-v2-status.txt`。
- 远端隔离运行 `163493276139702` 使用显式合成的双腿行情和评估输入，调用正式
  `LiveIOC` 的开仓决策。Writer 在屏障 `72` 签名启用，策略在游标 `78` 自行生成双腿 IOC。
  正式 Gateway 派发命令 `1`、`2`，SimulatedVenue 两腿全成。OKX 买入 1,001,002 lots，
  扣除 1,002 BTC 原子费用后实收 0.01 BTC。Hyperliquid 卖出 1,000 lots，扣 0.216 USDC。
  屏障 `114` 已提交成交和账本，重启至 `118` 后订单、成交、持仓和账本一致。
  证据位于 `.scratch/build/shadow-03/remote-strategy-fixture.log` 和
  `remote-strategy-fixture-before.json`、`remote-strategy-fixture-after.json`。
  同时核对了实时 v2 观察服务，持续运行且当前派发 0。
- 关闭验收复用了远端隔离角色和受控策略探针。暂停双腿输入超过 5 秒后，两个待派发 IOC
  保持 `pending_submit`，Writer 投影为 `awaiting_fresh_depth` 且派发列表为空。
  恢复新盘口后，Gateway 对已越过派发期限的两笔旧命令返回 `not_sent / deadline_expired`，
  屏障 `117` 的成交和账本分录均为空。见 `.scratch/build/shadow-03/remote-stale-fixture.log`。
- 另一轮隔离运行等待旧捕获 `8`、`13` 过期，Writer 在屏障 `81` 接受新捕获 `12`、`21`。
  启用后由正式策略生成双腿 IOC，并在屏障 `139` 提交两腿成交。对比成交前后同一盘口的正式派发
  证据，OKX 卖档的可用量由 5,000,000 降至 3,998,998 lots，Hyperliquid 买档由 5,000 降至
  4,000 lots，分别等于各档原可见量扣除已提交成交。Writer 重启至屏障 `143` 后订单、成交、
  持仓和账本一致。见 `.scratch/build/shadow-03/remote-fresh-liquidity-fixture.log` 及同目录下
  的 `remote-fresh-liquidity-before.bin`、`remote-fresh-liquidity-after.bin`。
- 现有 OKX `unknown quantity` 和 MarketProjection `rules changes revoke` 定向检查通过。
  规范盘口失效后退出 Writer 撮合证据，SimulatedVenue 对缺少证明数量的档位停止撮合。
