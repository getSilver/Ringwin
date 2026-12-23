# 04 策略进程失效后 Writer 继续推进

Type: task
Status: resolved
Assignee:
Blocked by: [03 显式启用并提交双腿模拟回报](03-trade-book-pair.md)
Parent: [模块地图](../map.md) · [父规格](01-native-strategy-hot-reload.md)

## Question

有在途订单时，策略进程卡住或退出会怎样影响 Engine？

## What to build

将策略 IPC 等待放在 Writer 之外。监测到策略进程失效时撤销对应激活，使该实例的迟到输出失效，保留 Engine 对已提交订单的处理能力。

## 完成条件

- [x] 策略进程停止响应期间，向同一域送入可提交的行情或执行回报，观察 Writer 屏障继续推进。
- [x] 进程退出后 Web 可见该实例失权；Engine 进程身份与 generation 连续，在途订单回报及对账可持久提交。
- [x] 原会话在撤权后迟到的候选无法增加订单命令数。记录撤权事实、回报提交屏障和命令计数。

## 实现

独立策略线程处理 IPC 等待、断管和子进程回收。进程退出、响应超时或观察队列已满时，
Engine 的 Writer 循环提交 `host_activation_revoked`，用 `strategy_process_fault` 记录原实例失权。
Writer 丢弃失效进程排队的候选，继续处理已提交订单。Web 只读显示 Stopped、故障原因及交易失权。

## 验收

提交 `721ced57`。在 WSL1 的 Linux 文件系统上运行同一正式 Engine 映像、Market Feed、
模拟 Execution Gateway 和现有 Web。三组运行各自核对了 Engine PID、启动时间、映像和 generation 1 的连续性。
Engine 映像 SHA-256 为 `b44db2af5cf77b936b26cfaed7da29c91cc35da80e4231ff993f65cd54e90749`。
实例 `00000000000000000000000000000009` 使用签名包 `native-book-pair-a`，激活事实为 93。

- 退出和超时两组均在 105 提交双腿命令 1、2。`SIGSTOP` 后策略游标保持 95，同域行情提交至 106，派发回执提交至 109、112。
- `SIGKILL` 或 30 秒响应超时后，原 Writer 在 113 提交激活 1 的撤权事实，原因 `strategy_process_fault`。随后 Web 显示 Stopped、对应故障原因和交易失权。两腿模拟成交分别提交于 134、149，注入的模拟终态对账回报在 152 持久提交，命令数保持 2。
- 超时组回收子进程后，向旧回复管道写入迟到回复得到 `BrokenPipe`。独立的迟到候选组在子进程暂停时经 Web 撤权，Writer 于 98 持久记录。恢复原进程后，游标 95 的实发候选被抑制，抑制数由 1 增至 2，提交屏障 100 的命令数保持 0。

[退出日志](../../build/native-strategy-04/exit.log) · [超时日志](../../build/native-strategy-04/timeout.log) · [迟到候选日志](../../build/native-strategy-04/late.log)
