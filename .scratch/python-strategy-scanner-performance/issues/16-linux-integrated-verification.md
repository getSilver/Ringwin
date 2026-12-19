# 16 在 Linux 复测五条路径并回填 08

Type: task
Status: ready-for-agent
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [整体验收](08-verify-performance.md)

## Question

组合优化在相同资源和输入下能否稳定缩短决策尾延迟，所测业务结果是否一致？

## What to build

按 09 冻结的 Linux 环境交替串行复测优化前后版本。将相同资源下的代码收益与 10 的资源隔离效果分列，逐条回填 [08](08-verify-performance.md)。

## Acceptance criteria

- [ ] 五条路径分列每轮样本量、冷启动、更新、稳态 p50/p95/p99、吞吐、CPU、调度等待、峰值 RSS 和重复工作量。对照长时常驻 Host 和扫描器的内存、积压及输入新鲜度。
- [ ] 沿用[原判据](../baseline-method.md)，目标路径 p95 中位数降幅超过基线极差且至少四轮低于基线中位数，p99 和扫描时效无超出波动的退化，覆盖不缩减。逐项报告建议目标达成情况。
- [ ] 逐游标核对意图组、顺序、精确限价、有效期、资金、批准、拒绝、扫描历史与 Shadow 建议。通过既有正式离线链路核对 StrategyHostFramedBridge、Writer 授权和进程恢复后首个决定，单列 PythonDecisionLatency。
- [ ] 归档可复核的运行指纹、输入输出和原始指标。缺失路径、未解释差异、样本不足或目标未达时记录原因及剩余热点，08 保持开放。
