# 07 按 Writer 事实恢复中断的切换

Type: task
Status: resolved
Assignee:
Blocked by: [05 从 Web 手动恢复原实例](05-recover-same-instance.md)、[06 在同一 Engine 中由 A 切换到 B](06-cut-over-successor.md)
Parent: [模块地图](../map.md) · [父规格](01-native-strategy-hot-reload.md)

## Question

切换在不同阶段中断或 Web 丢失回执时，应恢复哪个实例？

## What to build

通过 Web 的原操作身份关联 Writer 持久证据，重建活动版本和授权状态，支持重复请求及手动恢复。

## 完成条件

- [x] 候选在排空前失败，原实例维持原运行与授权状态。已开始排空、尚未提交 VersionActivationEvent 时，旧版本停权，操作员对账后能恢复旧实例。
- [x] 激活事实已提交但 Web 丢失回执时，以新实例为恢复目标并停在 Ready。事实暂不可确认时保持停权。
- [x] 重复相同操作后，Web 与持久结果收敛到同一实例及版本；已提交的激活事实和后继实例数量不增加。

## 实现

Web 在启动候选前持久记录原操作身份、请求摘要和后继绑定。切换回执丢失或 Web 重新加载时，按原操作身份读取 Writer 的已提交投影。排空依据是已应用的 TradingPause；命令归档后按原身份验证归档证明。换代依据是后继绑定引用的 VersionActivationEvent、原实例围栏和 VirtualPortfolio 归属。

排空前拒绝只丢弃候选。排空后的中断保持停权，从 Web 手动恢复旧实例前重新检查责任闭合。已提交换代时发布原后继身份；进程缺失时从原签名包和已提交观察手动重建，追赶后等待显式 EnableTrading。事实暂不可确认时，Web 保持停权并继续查询原操作。


## 验收

在 WSL1 定向构建 ReleaseSafe Linux Engine，仅复用工单 06 的现有 Web、正式 Linux 进程链、两份签名策略包与模拟执行。四轮均使用 Engine 映像 `73c5b3bb6c3c5b320c7a6b37d42a725ce7b0556dc314d571afdfa8d33070987e`，各轮保持同一 Engine 进程和 generation 1。

- 排空前候选库摘要校验失败。A 保持原进程及 Trading 授权；相同操作重试仍返回 A，Writer 屏障保持 93，期间无暂停或激活事实。[日志](../../build/native-strategy-07/pre-drain.log)
- 排空已提交后中断。A 停权，Writer 提交撤权与排空完成至 98，无 VersionActivationEvent。原操作重试仍返回 A；Web 手动恢复后，A 保留原实例身份，使用新会话追至 98，停在无权 Ready。[日志](../../build/native-strategy-07/draining.log)
- 激活提交后丢失回执。Writer 在 100 只提交一次 VersionActivationEvent，Web 返回 B 的原后继身份和无权 Ready。重试同一操作时，Writer 屏障和后继数维持首次结果。B 后续显式启用，模拟两腿成交仍由同一 Writer 在 146 和 164 提交。[日志](../../build/native-strategy-07/committed.log)
- 暂时无法查询事实。Web 显示 unknown 和无交易授权；查询恢复后，原操作收敛到同一 B 与屏障 100，仍只有一次换代。[日志](../../build/native-strategy-07/unconfirmed.log)

归档暂停命令查证、Web 历史记录迁移和 Engine 进程重启后的重新绑定仅核对源码。定向验收未运行全量构建或测试。
