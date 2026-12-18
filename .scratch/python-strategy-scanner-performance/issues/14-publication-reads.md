# 14 减少未变模型与费率发布的文件读取

Type: task
Status: resolved
Assignee:
Blocked by: [09 固定 Linux 基线并定位 Shadow Trial 的 CPU 消耗](09-linux-trial-cpu.md)
Parent: [模块地图](../map.md) · [整体验收](08-verify-performance.md)
Labels: ready-for-agent

## Question

Linux 上能否在每次决策可靠识别当前发布，同时减少整文件读取？

## What to build

核对 EvaluationInputs 与 FeeSchedules 的发布者、原子替换及外部写入路径。只有能验证发布身份时才复用读取结果。身份不可靠时继续读取并校验完整内容，记录限制。

## Acceptance criteria

- [x] 分别量化小模型、大模型和长费率历史的打开次数、读取字节、解析成本、首次加载、稳态和替换耗时。说明同版异内容、时间戳相同及原地改写如何识别。
- [x] 逐次检查时钟、来源和有效期，核对回退、缺失、损坏、替换及恢复后的首个决定。无效输入按原语义处理。
- [x] 策略准入和 Host 输出前独立复核费率。对照变更期间的拒绝、下一组序号和扫描版本证据。若无法安全减少读取，记录实测和结论，保留原读取路径。

## Answer

[Linux 发布读取验收](../publication-reads-report.md)记录了五轮合格计时、独立读取和解析计数、失效与恢复，以及策略准入、Host 和扫描证据。现有发布合同允许普通文件及外部写入，保留按完整字节验证的读取路径。
