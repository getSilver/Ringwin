# 08 用历史签名内容完成 ForwardRollback

Type: task
Status: resolved
Assignee:
Blocked by: [06 在同一 Engine 中由 A 切换到 B](06-cut-over-successor.md)
Parent: [模块地图](../map.md) · [父规格](01-native-strategy-hot-reload.md)

## Question

如何恢复旧算法并延续当前经济历史？

## What to build

操作员通过现有 Web 从 B 选择该 VirtualPortfolio 曾使用的签名包 A，以相同换代协议创建新的 StrategySuccessor。

## 完成条件

- [x] 选择历史签名内容时核对原包摘要和投资组合归属；该投资组合从未使用过的内容无法作为 ForwardRollback 目标。
- [x] 原 Engine 中经排空和持久激活切入 A 的内容，实例身份与历史 A、B 均不同。当前订单、成交、持仓和账本承接到回退屏障。
- [x] 新实例到达 Ready 并保持停权。显式启用后，新输入呈现 A 的约定行为；历史命令没有因回退而重复派发。

## 实现

Web 从同一 VirtualPortfolio 已完成换代的原生实例中提供历史包。提交时核对原发布身份、StrategyDefinition、包摘要与 VirtualPortfolio 归属，再用已安装的签名包进入现有排空和 Rebuild 流程。Writer 持久激活新的 StrategySuccessor。重试沿用原操作结果，并显示该结果对应实例当前的运行与授权状态。

## 验收

在 WSL1 经现有 Web HTTP 接口驱动正式 Linux Engine、Market Feed、策略进程与模拟 Execution Gateway，复用工单 06 的签名包与闭合模拟周期。Engine PID 25、启动时刻 1003、generation 1 连续，映像 SHA-256 为 `73c5b3bb6c3c5b320c7a6b37d42a725ce7b0556dc314d571afdfa8d33070987e`。

- 已安装的 B 在该组合首次使用前被拒绝作为回退目标。切至 B 后，A 的错误包摘要和错误发布身份均在排空前被拒绝，Writer 屏障保持不变。[Web 与 Writer 日志](../../build/native-strategy-08/history.log)
- VirtualPortfolio `0000000000000000000000000000000a` 从 A `00000000000000000000000000000009` 切至 B `90e4c9238dd3977a9603337a16b6177e`，再由 B 排空后在 185 持久激活 A 的签名内容，包摘要为 `342da46bcc3d7c08398767b15a17d05daeda4db10a23361b2a7701a14f1d3bc1`。回退实例 `e21bfc55b24360deaddb1f0461e034c2` 到达无权 Ready。重试回退复用同一身份，重试 A→B 返回当前已停权的 B，均无新增事实。[Web 与 Writer 日志](../../build/native-strategy-08/history.log)
- 屏障 178 与 185 均保留原四笔 Filled 订单、原客户端订单身份、两账户各两笔成交、各八条账本记录、持仓 0 与相同经济摘要。下一命令仍为 5。买腿卖一价等于 94 时，B 在 178 无输出，回退实例在无权 Ready 的 188 抑制候选，显式启用后于 197 触发。Writer 在 207 仅新增归属回退实例的命令 5、6。[Web 与 Writer 日志](../../build/native-strategy-08/history.log) · [快照对照](../../build/native-strategy-08/history-snapshots.log)
- 重放相同历史场景时，Engine PID 16、generation 1 连续。在回退屏障 185 查询命令 1–4，Writer 未提供可派发证据，模拟 Gateway 对四个身份均返回零条回报。[历史命令派发检查](../../build/native-strategy-08/history-dispatch.log)
- 历史场景验证至 Writer 提交命令。独立的空历史场景使用同一 Engine 映像，PID 18、generation 1 连续。回退实例在屏障 117 到达无权 Ready，在 128 取得显式授权，Writer 在 139 提交新命令 1、2，并在 181 前提交模拟 Gateway 的双腿 Filled 回报。[模拟 Gateway 验收日志](../../build/native-strategy-08/fresh.log)
