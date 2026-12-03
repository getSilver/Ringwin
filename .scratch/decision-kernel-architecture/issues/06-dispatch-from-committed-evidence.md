# 06 Execution Gateway 使用收窄证据派发

Type: task
Status: resolved
Assignee:
Blocked by: [02 建立目标平台热路径基线](02-measure-hot-path-baseline.md)
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

Execution Gateway 如何凭已提交命令证据完成发送复核并返回回报？

## What to build

基于快照基线确定派发所需的提交投影，贯通 Writer 持久确认、受信 role 交付、Execution Gateway 复核、模拟发送及回报提交。完整 TradingShard 快照继续用于持久恢复。

## 验收条件

- [x] 常规派发经受信 role 交接取得已提交命令和来源事实。组内命令分别复核，避免逐命令传输并恢复整份快照。
- [x] 执行复核与现有语义等效，覆盖决策流及部署归属、账户、提交屏障、FencingToken、适配器会话、风险预留、权限和 DispatchDeadline。无效或过期证据无法触发发送。
- [x] 发送尝试先持久提交，随后由 VenueAdapter 发送并提交结果。ExecutionReport 和 Fill 回到原 Writer。结果不明时保留 Unknown 以及原命令身份和 ClientOrderId，沿现有查询路径查证。
- [x] 记录新交付的实际字节量、编解码与恢复开销，以 02 的同口径基线说明变化。

## 实现记录

- Linux Engine 通过共享 Writer 在同一已持久提交的 ShardSequence 上导出命令组。派发帧绑定 DecisionDomain、决策流、部署摘要和屏障，成员保留账户、命令、订单及来源事实的引用。原 Writer 负责全部回报的持久提交。
- Execution Gateway 对组内成员逐条使用现有派发校验和持久路径。发送尝试提交后再次检查 DispatchDeadline，然后交给 SimulatedVenue。回报齐备后按序把 ExecutionReport 和 Fill 交回原 Writer。
- 已确认的派发尝试保留原命令和 ClientOrderId。回报缺失时可在同一待送命令的再次交付中报告 Unknown，无需重发。发送尝试的提交结果尚未确认时，Gateway 先等待持久恢复判定。完整快照继续用于 TradingShard 恢复和既有查询及确认入口。

## 验收记录

- Zig Linux 入口、复跑 provision 入口定向构建通过。目标机沿用 02 的归档行情，原速和 8 倍速各五轮。原 Writer 持久提交 20 条派发结果和 40 条 Fill，每轮两腿均成交。
- Gateway 每个双腿组接收 7,046 字节，02 为 7,607,742 字节。证据解码与提交点校验的 p50 分别为 0.278 ms 和 0.277 ms。样本、基线口径、制品和复跑命令见[量测记录](../dispatch-evidence-measurement.md)。
- 规范和规格审查后校正了整组回报顺序、部署所有权和权限引用屏障，区分了未确认提交和已确认尝试的回报缺失。若持久提交期间跨越 DispatchDeadline，Gateway 拒绝发送并对已落盘的尝试保留 Unknown。故障恢复与原单查询收口由 [07](07-reconcile-unknown-from-committed-view.md) 接续。
