# 03 把 Python pipe 等待移出 Writer

Type: task
Status: resolved
Assignee:
Blocked by: [01 StrategyHost 消费已提交盘口观察](01-committed-book-observations.md)
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

Python StrategyHost 等待 ACK 或输出时，Writer 如何继续提交其他可处理的输入与安全事实？

## What to build

沿现有已提交观察与 StrategyHostFramedBridge，将有界交付和 pipe 等待归到 HostSupervisor 管理。Writer 继续按 ShardSequence 提交，通过现有准入消费候选意图及撤权事实。

## 验收条件

- [x] 真实 StrategyHost pipe 存在等待时，正常入口仍可提交该 Writer 独立可处理的规范输入与安全事实。候选输出回到原 Writer，进入现有准入。
- [x] 队列背压、超时、断开与序列缺口沿既有撤权和恢复合同可观察。已提交输入可按序追赶，分批策略不改变观察顺序和语义。
- [x] 恢复后凭当前 HostSessionIdentity、StrategyCursor 和 HostActivationBarrier 重新取得资格。旧会话输出及未追平候选无法进入风控。

## 实现与验收记录

- Linux Engine 的规范输入回执返回该输入的已提交屏障。HostSupervisor 的任务负责握手、恢复、pipe 发送、ACK 与输出等候。Writer 保留 DurableStore、已提交投影和候选准入的所有权。
- 每个会话同一时刻交付一个有界批次。Writer 使用已提交日志承接待交付范围，按事务末尾重建观察。会话超过 1024 条待追赶的 ShardSequence 时，进入与 pipe 超时、断开和连续性错误相同的故障撤权路径。Writer 仍处理独立可提交输入。
- 入站输出只关联当前 ACK 对应的批次和会话。Writer 已推进时，通过已有准入记录滞后意图拒绝。只读恢复查询保留来源投影，并在取出时比对当前订单状态。
- 恢复及补追使用相同的无权重放规则。会话追到当前屏障后提交 HostActivated，Host 确认应用该屏障后进入 Ready。Host 故障后由既有 Linux role generation 重启流程重新恢复。
- 09 基准将规范输入回执与候选提交分开计时。驱动使用新状态夹具的固定命令身份，在 Writer 提交意图组后请求两腿派发。Host 待交付 ShardSequence 和包含日志段重读的交付耗时见[09 补测](../hot-path-remeasurement.md#提交日志重放与基线快照补测)。

- WSL1 正式进程链通过。真实 Python 子进程暂停时，Writer 从激活屏障 69 将规范输入提交至 71，并在 ACK 返回前将 drain 撤权提交至 72。另一次暂停使等待超时，Writer 在 72 持久撤权并保持在线。空闲子进程断开后，Writer 在 70 持久撤权并保持在线。
- 现有进程验收从 checkpoint 65 重放至 68，在 69 激活。generation 3 的错误游标 ACK 触发持久撤权，Writer 持续服务。generation 4 保留同一已提交前缀并在 73 激活，实时观察 74 的候选回到 Writer，提交尾部推进至 76。
- 既有 `--formal-maker-only` 定向验收通过。账户 20 和 30 均经过 Maker 候选准入、迟到成交、替换及对冲，周期成功关闭。检查点 122 重放至 124，重启后的会话在 125 完成激活确认。
- 定向编译覆盖 Linux 正式入口和现有 Host 恢复验收入口。1024 条待交付上限与序列缺口分支按源码复核，进程验收未强制填满队列或破坏持久日志。未做全量构建或全量测试。
