# 11 在单次经济评估内复用场景盘口

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [整体验收](08-verify-performance.md)
Labels:

## Question

同一盘口在校验、平仓和条件场景计算中重复解码了多少次？

## What to build

从 arbitrage_evaluation 的市场校验、_close_leg、_condition 和 _scaled_book 入手，在同次评估内复用相同原始字节的只读解码结果。变换后的盘口按自身内容处理，参考路径和实际路径分别演进。

## Acceptance criteria

- [x] 按入口报告解码调用、不同盘口数、CPU 时间和临时内存，覆盖单档、多档、参考及实际路径。经济评估内部解码量建议下降 60% 以上。
- [x] 逐项核对深度消耗、精确价格、规则、时点、场景摘要、建议和拒绝。相同序号但内容不同的盘口独立处理。
- [x] 确认评估结束后可释放临时数据，跨帧及恢复后重新判断资格。复测完整 IOC、准入、Shadow 和扫描发布。

## Answer

单档和双档直接评估均有 21 个不同盘口，解码从 70 次减为 21 次。两种内容共用同一序号时分别参与扫单。评估返回后缓存实例全部释放。冻结 Linux 五路径逐游标对照一致，98 项现有定向检查通过。[验收报告](../scenario-book-reuse-report.md)
