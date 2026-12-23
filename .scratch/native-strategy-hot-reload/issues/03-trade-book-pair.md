# 03 显式启用并提交双腿模拟回报

Type: task
Status: resolved
Assignee:
Blocked by: [02 首次绑定动态实例并重建至 Ready](02-bind-instance-ready.md)
Parent: [模块地图](../map.md) · [父规格](01-native-strategy-hot-reload.md)

## Question

操作员如何验证只有已启用的动态实例能触发完整的双腿交易？

## What to build

经现有 Web 启用动态 native_book_pair，使用已批准配对与已提交盘口触发 IntentGroup。TradingShard 校验实例、会话、激活身份、配置及来源游标，经现有风控、预留与 OMS 提交后交给模拟 Gateway。

## 完成条件

- [x] Ready 时输入满足价格条件的盘口，订单命令数保持原值；显式 EnableTrading 并消费激活屏障后，新一次有效入场形成一组两腿候选。
- [x] 两腿按现有顺序和 IntentSequence 进入共同准入。缺少配对批准时没有派发；条件满足时 Gateway 只消费 Writer 已提交的命令。
- [x] 两腿模拟执行回报均由原 Writer 提交。记录实际包摘要、激活屏障、订单身份及回报提交点。

## 实现与验收

Writer 提交后按顺序向独立策略线程交付盘口与健康观察。Ready 候选消耗 IntentSequence。
Web 的签名 EnableTrading 通过 Writer 提交激活事实，子进程确认覆盖该事实后 Web 显示 Trading。
完整双腿候选进入 TradingShard 的现有风控、预留和 OMS 路径。

在本机 WSL1 的 Linux 文件系统运行正式 Engine、Market Feed、Execution Gateway 和现有 Web。
实例为 `00000000000000000000000000000009`，使用已安装制品 `native-book-pair-a`。

- 实际包摘要 `342da46bcc3d7c08398767b15a17d05daeda4db10a23361b2a7701a14f1d3bc1`
- 实际库摘要 `b417872a71c0d49046955e9ef7cba64f2ae1823e4e33df3476fafe3c97a92f28`
- 两次验收使用相同 Engine 映像 `198e85136050209e73b8526d221df23ff5e657bf7858e2a2354af9c80ddd7f42`，各次 Engine 进程与 generation 1 连续。

| 场景 | Ready 盘口提交 | 激活屏障 / 激活事实 | 已提交候选与结果 |
| --- | --- | --- | --- |
| 批准有效 | 88，抑制一组，命令数 0 | 92 / 93，激活身份 1 | 盘口游标 95，两腿 IntentSequence 3、4，风控与预留提交于 101–104，OMS 组提交于 105 |
| Web 撤销配对 | 89，抑制一组，命令数 0 | 93 / 94，激活身份 1 | 盘口游标 96，两腿 IntentSequence 3、4，Writer 在 101 提交 `authorization_closed`，命令数与派发数均为 0 |

批准场景的 Engine PID 为 16，策略进程 PID 为 29。Gateway 消费 Writer 提交的命令 1、2，
派发事实在 108、132 提交。买腿订单 1 的 ClientOrderId 为 `SIM15738E35C7A02370F724C8AA13951`，
卖腿订单 2 的 ClientOrderId 为 `SIM1CCA632909DAFDCF2B9123D2DFE6E`。
同一 Writer 分别在 129、147 提交 Filled 回报。

[批准场景日志](../../build/native-strategy-03/approved.log) · [撤销场景日志](../../build/native-strategy-03/revoked.log)
