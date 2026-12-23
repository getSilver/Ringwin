# Linux 原生策略热加载

Status: closed

## Destination

操作员通过现有 Web 更新单个 Linux 原生策略。TradingEngine 持续运行，首个动态定义为 `native_book_pair`。

## Definition of done

在同一正式 Linux Engine 进程中完成两个独立签名策略版本的部署与切换。模拟 Gateway 的订单回报、Writer 的持久记录和 Web 的恢复视图共同满足[规格完成条件](issues/01-native-strategy-hot-reload.md#完成条件)。

## Rules

以 [ADR 0024](../../docs/adr/0024-deploy-native-strategy-updates-independently-of-engine.md) 和[领域词汇](../../GLOSSARY.md)为准。实现证据回写本地规格，按实际完成情况更新 Frontier。

## Route

实施依据见[父规格](issues/01-native-strategy-hot-reload.md)。各票通过现有 Web 在正式 Linux 进程链验收，以模拟执行与 Writer 持久记录核对结果。

| 实施工单 | 直接阻塞 |
|---|---|
| [01 Web 独立安装签名策略库](issues/01-install-signed-library.md) | 无 |
| [02 首次绑定动态实例并重建至 Ready](issues/02-bind-instance-ready.md) | [01 Web 独立安装签名策略库](issues/01-install-signed-library.md) |
| [03 显式启用并提交双腿模拟回报](issues/03-trade-book-pair.md) | [02 首次绑定动态实例并重建至 Ready](issues/02-bind-instance-ready.md) |
| [04 策略进程失效后 Writer 继续推进](issues/04-isolate-process-fault.md) | [03 显式启用并提交双腿模拟回报](issues/03-trade-book-pair.md) |
| [05 从 Web 手动恢复原实例](issues/05-recover-same-instance.md) | [04 策略进程失效后 Writer 继续推进](issues/04-isolate-process-fault.md) |
| [06 在同一 Engine 中由 A 切换到 B](issues/06-cut-over-successor.md) | [03 显式启用并提交双腿模拟回报](issues/03-trade-book-pair.md) |
| [07 按 Writer 事实恢复中断的切换](issues/07-recover-interrupted-cutover.md) | [05 从 Web 手动恢复原实例](issues/05-recover-same-instance.md)、[06 在同一 Engine 中由 A 切换到 B](issues/06-cut-over-successor.md) |
| [08 用历史签名内容完成 ForwardRollback](issues/08-forward-rollback.md) | [06 在同一 Engine 中由 A 切换到 B](issues/06-cut-over-successor.md) |

## Frontier

暂无可执行工单。

## Decisions so far

每个动态实例独占一个 Zig 策略进程。Web 安装不可变策略包，Writer 决定活动版本和交易授权。唯一端到端验收入口为现有 Web、正式 Linux 进程链、模拟执行和 Writer 持久历史。

[工单 01](issues/01-install-signed-library.md#实现与验收) 已交付 `strategy_bundle_v3` 和 C ABI 1。
同一 Engine 运行期间，Web 安装并保留两个独立签名的版本供选择。

[工单 02](issues/02-bind-instance-ready.md#实现与验收) 已验收包 A 的首次无权绑定和 Rebuild。
独立策略进程确认 Writer 已提交观察至屏障后，Web 显示 Ready 和 StrategyCursor。

[工单 03](issues/03-trade-book-pair.md#实现与验收) 已通过 Web 显式启用包 A，并由原 Writer 提交两腿模拟成交回报。
配对撤销后，Writer 拒绝下一组双腿候选，命令数与派发数均为零。

[工单 04](issues/04-isolate-process-fault.md#验收) 已验收策略退出、响应超时和迟到候选。
原 Writer 持续提交行情、两腿执行回报和模拟终态对账，Web 显示失权，Engine 进程与 generation 连续。

[工单 05](issues/05-recover-same-instance.md#实现与验收) 已验收从 Web 恢复原签名包和配置。
同一屏障的状态摘要、游标和下一 IntentSequence 与连续运行一致。缺少已归档历史时拒绝启用，
完整重放保留既有命令，显式重新启用后可继续原意图序号空间。

[工单 06](issues/06-cut-over-successor.md#验收) 已验收同一 Engine 内的无权候选预热、旧责任门槛、
单次持久换代和 VirtualPortfolio 历史承接。B 显式启用后按新的盘口边界提交双腿模拟成交。

[工单 07](issues/07-recover-interrupted-cutover.md#验收) 已验收按 Writer 事实恢复中断切换。
排空前原实例继续交易，排空后可按原身份恢复旧实例，激活回执丢失时原操作收敛到同一无权后继。

[工单 08](issues/08-forward-rollback.md#验收) 已验收同一 VirtualPortfolio 的历史签名内容回退。
原 Engine 排空 B 后持久激活新的无权实例，延续原订单和经济历史，显式启用后按 A 的价格边界出单。

[模块整体验收](issues/01-native-strategy-hot-reload.md#模块整体验收) 将主链和分支证据固定到同一 Engine 映像。
同一 Engine 进程拒绝库摘要和 ABI 不符的绑定，随后完成签名包 A 首次绑定、切向 B、回退及显式启用后的双腿模拟成交。

## Not yet specified

无。

## Out of scope

Windows、既有静态实例迁移、真实 Venue 交易与生产资格。
