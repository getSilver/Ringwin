# 07 用策略发现并在独立仿真账户跨标的试单

Type: task
Status: ready-for-agent
Assignee:
Blocked by: [05 完成所选策略的交易周期并在中断后恢复](05-close-and-recover-shadow-cycle.md)
Parent: [模块地图](../map.md)

## Question

怎样让策略在实时市场里找出可试交易的标的，并用同一套模拟成交和账本向 SystemOwner 提供选线依据？

## What to build

- 复用 ScannerRuntime 的公共目录、资产投影、规范盘口、配对和覆盖统计。发现范围覆盖已接入市场中已登记且经济单位可比的品种。向现有跨所策略提供双腿盘口、品种规则和生效费率。策略配置声明通用入场条件和试单规模，由策略判断可试单及拒绝原因。
- 复用跨所策略已有的深度、手数、费率计算及双腿 IOC 生命周期。扫描与试单共用入场判断。策略在已提交的最新双腿盘口上重新判断，结合当前仿真资金和风险预算生成 OrderIntent。
- 复用 ShadowSimulation 的 RunManifest、仿真账户、VirtualPortfolio、StrategyHost、Writer、OMS、Gateway 和 SimulatedVenue。沿用当前 RunManifest 的双腿边界，为通过判断且执行支持的配对启动独立运行。试单范围统一启用，逐对的 Writer 授权从该范围派生并提交，绑定策略、账本归属及品种规则。SystemOwner 的常驻批准留在试单之后。
- 复用 ScannerConsole 的历史窗口、Writer 的 `shadow_order` 查询及现有 Web 批准流程。扫描记录保留策略判断和盘口来源，试单结果读取正式订单、Fill、持仓和账本，按配对、策略版本和试单运行身份关联。常驻审批回执引用试单证据。

## 验收条件

- [ ] 从正常扫描入口发现至少两个未逐一预配的不同标的。没有逐配对评估包时，策略仍依据同一套入场条件判断路线。Web 可以区分缺少资产或费用证据、盘口不足、策略未触发及执行不支持。
- [ ] 启用一个独立试单范围后，策略能够在常驻名单为空时对多个标的提交双腿 IOC。已提交的配对和品种权限、资金、敞口与下单速率约束仍在正式链路生效，实际执行仅访问 SimulatedVenue。
- [ ] 认证 Web 能从发现记录追溯同一次试单的两个订单、成交量、费用、仓位和账本。试单部分成交或失败如实显示，收益与余额依实际账本，重启可从 Writer 按原身份恢复。
- [ ] SystemOwner 在既有 Web 机制下根据试单结果批准指定的常驻 StrategyInstance，核心回执可查询和撤销。常驻启用独立生效，试单订单、资金和持仓保留原归属。

## 实现进度

- 扫描状态目录可用 `scanner-trial.json` 配置统一的 `max_quote`（买腿报价币整单位）
  和 `minimum_edge_bp`。认证扫描视图在已有逐路线覆盖下返回试单判断，扫描复算材料保留
  当时的判断。判断使用当前可见深度、共同手数和两腿入场费用，结果是试单入场价差，
  成交和完整周期收益仍由 Writer 的事实核对。
- 签名 LiveIOC 可用 `trial` 下的 `max_quote_atoms`、`minimum_edge_bp` 和既有
  `hold_ns` 配置试单。策略复用扫描的入场计算，在已提交盘口上增加已授权路线和
  仿真账户资金约束，发出既有 `FeeCheckedIntentGroup`。原评估包配置继续走原入口。
- Python 导入、语法和现有盘口夹具的正反向入场检查已完成。现有认证扫描验收脚本在
  改动前版本与工作树均于批准步骤报告 `fees_version_changed`。
- 尚需把发现结果接到正式角色的逐配对运行组装与授权，并把 Writer 的试单回执接入 Web
  选线审批。现场跨标的、自然成交及恢复未验收。
- 目标节点已使用实际扫描范围内的 PAXG 路线组装单次正式试单运行。两腿的试单
  PairTradingAuthorization 先于常驻白名单审批提交，签名启用后 LiveIOC 读取已提交的
  公共双腿盘口。逐配对自动组装、跨标的成交证据和 Web 试单回执关联仍待完成。

## 现场仿真试单白名单

- 2026-12-14，SOL、XRP、BCH、ZEC、HYPE、UNI、LTC、SUI、TRX、ADA、LINK 分别启用正式 LiveIOC。
  批次共用 5,000 USDT 仿真拨款，按配对分入隔离账本。试单配置省略 `max_quote_atoms`，由正式策略依据
  Writer 提供的可用资金、仓位、盘口和费率决定数量。HYPE 使用 OKX HYPE-USDC 和 Hyperliquid HYPE。
- 11 个运行均提交仿真配对授权，完成约 75 秒双腿盘口观察，共收到 1,911 条盘口。11 个运行都没有派发订单，
  重启读回的订单也均为 0。策略报告 `trial_insufficient_depth_or_funds`，部分运行还报告 `data_skew`，
  LTC 另报告 `trial_entry_edge`。远端批次证据在 `/var/lib/ringwin-shadow06-trial/watchlist-20261214/result.json`。
  06 的自然双腿成交与成交入账验收仍待完成。

- 取消固定观察时长，11 个标的通过 `ringwin-shadow06-trial@.service` 持续运行并随服务器启动。
  启动和恢复均复用既有 Writer、StrategyHost、OMS 和仿真 Gateway。恢复保留原 RunManifest
  和账本，先回放到 Writer 屏障，再接入新盘口并重新提交仿真启用。现场 11 个运行均确认恢复
  后启用。LiveIOC 配置 `repeat_cycles` 时，仅在 Writer 确认上一周期闭合后允许判断下一次入场。
