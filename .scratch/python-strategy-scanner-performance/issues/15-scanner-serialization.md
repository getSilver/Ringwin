# 15 减少扫描快照和历史发布中的重复序列化

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [整体验收](08-verify-performance.md)

## Question

一次 ScannerConsole.publish 中哪些对象被重复转换或编码？

## What to build

分段计量候选计算、展示构造、JSON 编码、SQLite 提交和历史读回。对同一发布中内容与格式完全相同的部分复用转换结果，保留快照和历史各自的合同。

## Acceptance criteria

- [x] 按候选规模记录编码次数、字节数、各阶段 CPU 与墙钟、峰值 RSS 和发布吞吐。区分已有计划发布与包含上游计划生成的耗时。
- [x] 逐帧对照方向、模式、推荐、拒绝、深度、固定名义金额、汇率、摘要、有效期及新鲜度。断腿和恢复时覆盖一致。
- [x] 核对提交确认、批次、事件生命周期、缺口及重开 SQLite 后的结果。记录持续发布时的积压和内存。

## Answer

移除控制台内部两次全快照 JSON 往返。历史用已归一化批次的一份编码计算重试身份和内存权重，回放摘要继续针对原归档格式计算。Linux 上 6、48、192 个候选的已有计划路径，编码字节分别下降 16.4%、30.8%、38.7%。逐帧快照、回放和历史读回一致。[Linux 分段计量、比较边界和原始证据](../scanner-serialization-report.md)

CPU 2 在 126 次尝试中取得一组符合 09 校准窗口的完整前后比较。各规模逐轮结果已记录，稳定尾延迟与组合收益由 [16](16-linux-integrated-verification.md) 复测。
