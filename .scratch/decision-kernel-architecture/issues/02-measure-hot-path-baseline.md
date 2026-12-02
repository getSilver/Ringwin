# 02 建立目标平台热路径基线

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [原规格](01-decision-kernel-architecture.md)

## Question

当前分角色部署的热路径中，哪些阶段贡献了尾延迟和积压？

## What to build

用同一版本的现有 Linux role、StrategyHost、文件 DurableStore 和 SimulatedVenue 走通规范行情到策略意图、命令、发送报文与回报。记录可复跑的端到端基线，供派发调整和最终复测使用。

## 验收条件

- [x] 基线记录源码版本、构建、目标平台、机器、文件系统、执行环境、输入负载、并发度、持续时间及持久化合同。
- [x] 报告给出 CoreDecisionLatency、PythonDecisionLatency 和 InternalOrderLatency 各自可用的样本范围，以及 p50、p99、p99.9、吞吐和积压。缺失的量测区间明确记录。
- [x] 分段记录接收与规范化、Book 到意图、Python 等待、Writer 候选复制与日志扫描及同步提交、快照大小与编解码和传输、Gateway 恢复及发送前提交。基线版本固定，可供改动后用同一负载复测。

## 实施记录

已完成目标 Linux 上的两档贯通回放。相同 OKX 归档增量经独立 Engine 和 Python StrategyHost
形成候选，经模拟 Gateway 的发送前持久提交、OKX 请求编码与本地夹具签名，两腿回报回到原 Writer。
已记录行情回放队列水位和等待区间。原始公网接收与先前快照编解码基线各自保留量测边界。
参见[量测记录与复跑命令](../hot-path-baseline.md)。
