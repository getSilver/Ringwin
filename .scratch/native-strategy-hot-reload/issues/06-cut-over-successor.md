# 06 在同一 Engine 中由 A 切换到 B

Type: task
Status: resolved
Assignee:
Blocked by: [03 显式启用并提交双腿模拟回报](03-trade-book-pair.md)
Parent: [模块地图](../map.md) · [父规格](01-native-strategy-hot-reload.md)

## Question

如何让候选无权预热，并在旧实例责任闭合后交接同一投资组合？

## What to build

通过 Web 选择独立构建并安装的 B。用单独的候选进程 Rebuild，沿用 DecisionDomain 排空与责任闭合，在 CutoverBarrier 由 Writer 持久提交 VersionActivationEvent。

## 完成条件

- [x] 同一 Linux Engine 进程和 generation 内，从运行中的 A 安装并切向 B。排空开始前候选无权预热，未闭合的挂单或对账责任阻止激活提交。
- [x] 旧责任闭合后出现一次有效换代。B 使用新的 StrategyInstanceIdentity 和意图身份空间，沿用原 VirtualPortfolio 及其订单、成交、持仓和账本。A 的旧授权失效。
- [x] B 到达 Ready 后由操作员显式启用。使用能区分 A 与 B 的已提交盘口输入，观察 B 约定的双腿行为与模拟回报，记录两个包摘要及同一 Engine 身份。

## 实现

Web 从已安装包列表选择后继包。Engine 启动独立候选进程，按已提交观察 Rebuild，预热与追赶期间抑制候选。Writer 先检查旧责任，再提交 DecisionDomain 的 TradingPause 和撤权事实。排空后重查 OMS、已入账成交量、未闭合的经济对账及旧实例的运行周期与残余责任。双腿周期的闭合以既有的逐账户对账窗口和归档证明为准，终态回报本身不足以交接。

Writer 在排空后发布 checkpoint，保留已提交历史并释放旧日志段的准入空间。候选追过 checkpoint 后，Writer 持久提交 VersionActivationEvent。后继实例确认消费该事实才发布 Ready。原 VirtualPortfolio 继续承载经济状态，旧实例失权并退出，后继实例使用新的意图身份空间。操作员显式启用后继实例时，Writer 为继承的已启用品种记录后继授权，配对批准和 Host 交易授权仍使用后继实例自己的身份。

## 验收

在 WSL1 定向构建 `x86_64-linux-gnu.2.31` ReleaseSafe Engine，经现有 Web 驱动正式 Engine、Market Feed 和模拟 Execution Gateway。三轮验收使用相同的 Engine 映像 `182c3405a8b4de5fef30352ed4465556fdaf18753d1068d3b01e789fd6bfef57`，每轮保持各自的 PID、启动时刻及 generation 1。复用已独立构建的签名制品。

| 制品 | 包摘要 | 库摘要 |
| --- | --- | --- |
| `native-book-pair-a` | `342da46bcc3d7c08398767b15a17d05daeda4db10a23361b2a7701a14f1d3bc1` | `b417872a71c0d49046955e9ef7cba64f2ae1823e4e33df3476fafe3c97a92f28` |
| `native-book-pair-b` | `642eeecfed537ef0ea449601e480f516973ea6b0013b2e9db6c07ee851f0a136` | `a9baef83615ec06a68b3fdfa553f75b416029a5612d4bcecb5baddb6bffa8e86` |

- **旧责任门槛。** Engine PID 35，A 在 Trading 时安装 B。两腿仍有在途订单时，屏障 105 后的切换被拒绝。原 Writer 在 147 提交两腿 Filled 后，对账和周期责任仍未闭合，切换再次被拒绝。两次都未追加暂停或激活事实，A 保持原进程及交易授权。[日志](../../build/native-strategy-06/guard-final.log)
- **历史承接。** Engine PID 25，使用已有的闭合模拟双腿周期作为起始历史。B 预热时重放了屏障 156 的触发行情，抑制一组候选；A 在 164 撤权，Writer 在 167 发布 checkpoint，在 168 提交唯一换代事实。B 停在无权 Ready。屏障 161 与 168 的快照都保有 VirtualPortfolio `0000000000000000000000000000000a`、原 4 笔 Filled 订单、两账户各 2 笔成交和各 8 条账本记录，持仓均为 0，逐账户经济摘要相同。历史场景中的 B 在 191 成功提交命令 5、6。该场景使用新建的模拟 Gateway，缺少命令 1–4 的派发前缀，因而未给出这两笔命令的回报。[切换与准入日志](../../build/native-strategy-06/history-trade-final.log) · [快照对照](../../build/native-strategy-06/history-snapshots-final.log)
- **B 的双腿回报。** Engine PID 22，A 策略进程 PID 35，B 策略进程 PID 106。A 从实例 `00000000000000000000000000000009` 交接到 `22df359c336dd7f7fb304df19dbcb7ff`。Writer 在 100 提交唯一换代事实，同一操作身份重试复用已完成结果。B 在 Ready 时抑制 102 的候选，显式启用事实提交于 110。买腿卖一价等于 94 时，A 的旧算法触发而 B 保持无输出；低于 94 时，B 由 112 的盘口形成序号 3、4 的双腿候选，Writer 在 122 提交命令，Gateway 的两腿 Filled 分别在 146、164 由原 Writer 提交。两笔订单均归属 B 和原 VirtualPortfolio。[日志](../../build/native-strategy-06/success-final.log) · [快照对照](../../build/native-strategy-06/success-snapshots-final.log)
