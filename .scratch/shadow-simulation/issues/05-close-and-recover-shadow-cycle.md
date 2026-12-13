# 05 完成所选策略的交易周期并在中断后恢复

Type: task
Status: resolved
Assignee:
Blocked by: [03 用实时规范盘口撮合已获授权的影子订单](03-live-book-execution.md)、[04 从扫描统计确认策略白名单](04-approve-from-scanner-history.md)
Parent: [模块地图](../map.md)

## Question

如何让统计选出的路线跑完真实策略所用的订单生命周期，并在中断后按原事实继续？

## What to build

以白名单路线运行选定策略，沿正式生命周期从入场到持有、撤单、减仓或退出。按该策略实际使用的订单类型及交易产品落实 ShadowSimulation 已定义的成交、费用、延迟和持仓语义。

## 验收条件

- [x] 用 RunManifest 固化策略、规则、FeeSchedule、LatencyProfile 及对应市场输入；撮合按模拟到达时刻取行情，策略按回报可见时刻观察结果。永续持仓在相关结算时点按生效资金费入账，缺少输入时能区分不可评估和可运行的覆盖范围。
- [x] 根据该策略实际使用的订单类型处理部分成交、撤单及退出。若使用被动单，按已有 QueueAhead 语义消耗方向匹配的 MarketTrade；若存在单腿部分成交或拒绝，走策略既有风险及剩余敞口处置路径。
- [x] 实际验证一个交易周期。可从已有查询追溯入场和退出、已实现损益、费用及资金和持仓变动，并按原 Writer 的事实余额核对终态。未完成或处于 Unknown 的订单保留原身份与状态，等待后续事实处理。
- [x] 在有成交或有持仓时中断并恢复。从隔离日志重建策略游标、OMS、持仓与账本，现有身份、成交量及经济汇总一致；重复回报不重复入账，恢复后的新增交易仍受正式启用和风险授权约束。

## 运行配置

- 在签名 LiveIOC 配置声明 `hold_ns` 与 `exit_slippage_ppm`，订阅 `cycle_projection`，
  并声明 `intent_group`、`order_intent` 和 `order_query`。配置的 `route` 绑定已批准的配对身份。
  省略 `hold_ns` 的旧策略包沿用开仓观察行为。已启用周期以双腿开仓回报可见时刻为持有起点。
- Engine 和 Gateway 使用相同的 RunManifest。`latency_profile` 的版本 1 固化
  `venue_arrival_ns` 与 `receipt_visibility_ns`，单位为纳秒。Engine 在到达窗口开放后
  提供当时已提交的可用盘口。Gateway 在逐档匹配时记录成交时刻，回报进入 Writer 前等待可见窗口。
- 可在清单中绑定 `funding_schedule`，指定永续品种、`first_utc_ns`、`period_ns`、
  `slot_count` 及各结算槽的 `slot`、十进制 `rate`、`mark_ticks` 和输入证据摘要
  `evidence_sha256`。Engine 按实际 Fill 的成交时刻确定应计持仓，从同一 Writer 入账。
  初始化时的 OpeningBalance 提交账本基准时间。`shadow_market` 显示结算覆盖、
  输入缺口与签名启用使用的 `trading_control_version`。
- `shadow_order` 以原订单身份读取所属周期、关闭屏障、成交、费用、已实现损益、
  资金费、持仓和账户余额。部分成交继续按已入账仓位决定减仓量，低于最小交易量的
  剩余现货保持占用并等待后续处置。

## 验收进度

- Linux 正式入口完成类型检查和构建。现有 Python 周期、Host、恢复检查共 39 项通过，
  更新后的周期逻辑复跑 23 项通过。现有 Zig 账务定向检查通过。
- WSL 隔离运行通过认证 Web 批准配对 `40123`，签名启用提交至屏障 `66`。
  受控开仓提交订单 `1`、`2`，屏障 `108` 的现货原始成交量为 `1001002` lots，
  扣费用后库存为 `1000000` atoms，永续仓位为 `-1000` lots。
  强制停止 Engine 后，在屏障 `111` 按原身份读取，两笔订单的 OMS、Fill、
  账本、持仓和余额一致，交易授权处于关闭状态。
- 正式评估开仓探针在 Writer 排队期间触发了原有的 Host 输出时效限制。
  上述进程证据使用受控开仓，同时保留正式 Host、授权链、OMS、Gateway 和 Writer。
  本地探针日志为 `.scratch/build/shadow-05/cycle-controlled-retry.log`。
- 当前影子持有策略由签名持有时限和价格保护配置驱动。它复用 IOC 逐档流动性校验
  与剩余敞口裁剪，资金费使用清单绑定的有限输入区间。
- 隔离恢复探针把 Host 的下一 IntentSequence 从 `7` 重建为 `9`。Ready 后，策略仍记录
  `position_waiting_for_authority`，在重新签名启用之前保持持仓。早期退出探针把订单
  `3`、`4` 留在 Unknown，并保留原身份和已有成交账本。检查定位到 Gateway 的减仓复核
  原先读取账户快照，现按隔离 Writer 的净持仓及可卖现货库存出具证据。
- 最终隔离运行 `182085577507046` 在屏障 `108` 提交入场，在屏障 `112` 重启读回
  OMS、Fill、持仓及账本。恢复 Host 在屏障 `113` 就绪，新行情下保持交易权限关闭，
  在屏障 `160` 重新签名启用。退出 IOC `3`、`4` 的成交在屏障 `246` 提交，周期在屏障
  `247` 关闭。两腿持仓与现货库存均归零，四笔成交的 UTC 成交与回报可见时刻相差 `30 ms`。
- 按结算资产原子单位核对，现货余额由 `2500000000` 经已实现损益 `4529060`、
  卖出手续费 `475000` 到 `2504054060`，买入另扣 `1002` BTC atoms。
  永续余额由 `2500000000` 经已实现损益 `4990000`、手续费 `429755` 和
  一笔资金费收入 `48000` 到 `2504608245`。重投开仓回报后终态余额一致。
  逐单证据为 `.scratch/build/shadow-05/cycle.json`，进程日志为
  `.scratch/build/shadow-05/cycle-final.log`。
- IOC 部分成交和余量撤销沿用 [03](03-live-book-execution.md) 的进程证据。
  05 的正式进程复验覆盖双腿完整成交及持仓中断。单腿拒绝后的裁剪和低于最小量的
  剩余敞口按源码核对。目标节点的自然信号和现场费率覆盖进入 [06](06-deploy-and-verify.md)。
