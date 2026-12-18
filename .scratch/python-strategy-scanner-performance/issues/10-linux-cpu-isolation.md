# 10 降低 Trial 竞争并测定单机实例容量

Type: task
Status: blocked
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [整体验收](08-verify-performance.md)
Labels: blocked

## Question

怎样减少完整 IOC 的调度等待，同时保证 Trial 能及时处理同一批行情？

## What to build

在隔离的 Linux 环境中，根据 09 的剖析优先消除已确认的空转或重复工作。分别对照共享 CPU、关键进程独占 CPU、限制后台 Trial CPU 三种配置。独占组同时约束竞争进程的 CPU 范围。

## Acceptance criteria

- [ ] 按相同输入速率和实例数逐组复测，分别报告代码变化和资源分配的效果，记录每组 CPU 集合、配额及恢复配置的方法。
- [ ] 分档增加 Trial 实例数，列出每档 IOC 与 Trial 的吞吐、积压、行情年龄、过期拒绝、p95/p99 和调度等待，给出满足时效约束的最大已验证实例数及首个失效档。
- [x] 报告最慢 5% 帧中可运行等待总时长占墙钟总时长的比例，建议目标低于 5%。核对游标、意图、拒绝和扫描覆盖，记录其他进程承担的代价。

## Answer

[09 的冻结基线](09-linux-trial-cpu.md)已完成。[本轮报告](../linux-cpu-isolation-report.md)与[逐帧归档](../linux-cpu-isolation-evidence.tar.gz)包含三种 CPU 配置、共享核的代码对照、诊断容量档和独立调度跟踪。盘口解码按侧一次性验证未用槽位全零，冻结参考的逐游标策略输出和扫描历史保持一致。

在 168–182 ms 诊断窗口，25 帧/s/实例的独占配置最大通过档为 16 个 Python Trial，首个失效档 24 个，最慢实例回放年龄 p99 为 121.37 ms。50 帧/s/实例下，2 个实例通过，1、4、8 个实例未通过完整时效条件。8 Trial 独占组的完整 IOC 慢帧等待占比为 0.14%。限额组的完整 IOC 等待占比为 4.84%，Trial 吞吐下降并累积更大的延迟。

[运行态补测](../linux-cpu-isolation-runtime-report.md)在部署版 Zig Engine 上重放同一份 BCH 双腿公开行情。独占把两条链的最差 p99 从 886.09 ms 降至 374.98 ms。关闭模拟交易时，1 条观测链加 3 条后台 Trial 达到 600 ms 诊断上限，4 条后台是首个失效档。启用模拟交易的补测中，最大已通过档为 3 条后台，首个已测失效档为 4 条后台。实际时钟超过盘口年龄上限后，Engine 清空两腿盘口并阻断模拟派发入口。

追加交错复测后，正式 90–105 ms 校准窗口仍只有共享组取得合格轮次。完整 IOC、扫描器及 Trial 三路径同窗对照保持开放。
