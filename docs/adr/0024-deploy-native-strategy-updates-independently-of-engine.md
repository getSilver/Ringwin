---
status: accepted
date: 2026-12-04
---

# 原生策略代码可独立于 TradingEngine 发布

Linux 首版随 TradingEngine 交付动态加载能力，首个原生策略部署直接使用动态 StrategyPackage。之后更新单个策略只需构建并安装目标 StrategyPackage，TradingEngine 持续运行。

每个动态原生 StrategyInstance 在独立的 Zig 进程中加载策略库，库崩溃由该进程承受。Writer 持续处理已提交事实及执行回报，策略 IPC 的等待在 Writer 之外。策略进程消费 Writer 已提交的观察，只返回候选 OrderIntent 或 IntentGroup；TradingShard 保有交易准入和授权。策略进程失效时，Engine 撤销其交易授权，拒绝失效会话的后续输出，并继续处理已提交订单的回报与对账。操作员通过现有 Web 发起恢复，以同一签名版本和 StrategyInstanceIdentity 重建该实例，追赶至 Ready 后显式启用交易。

策略库由 RingWin 锁定的 Zig 工具链构建为 Linux `.so`，通过版本化 C ABI 连接策略进程。现有 Web 控制面以签名 ReleaseArtifact 安装不可变的 StrategyPackage，随后通过实例代码替换选择已安装的包。策略包安装与节点版本激活各自独立。

代码切换沿用 CutoverDrain、CutoverBarrier 和 StrategySuccessor。受影响的 DecisionDomain 可以暂停交易，待旧实例责任闭合后，在原 VirtualPortfolio 上切换到新的 StrategyInstance。新实例达到 Ready 后，由操作员显式执行 EnableTrading。

切换恢复以 Writer 持久提交的 VersionActivationEvent 为准。候选在排空开始前失败时，旧实例继续运行。排空开始后、激活事实提交前失败时，旧实例保有当前版本身份并维持停权，操作员在对账后恢复旧实例。激活事实提交后，恢复目标为新实例，即使 Web 尚未收到切换结果。回到旧代码使用 ForwardRollback 创建新的 StrategySuccessor。

新实例使用 Rebuild 从已提交观察重建 StrategyPrivateState，保留原 VirtualPortfolio 的经济历史。恢复所需的历史不完整时，候选无法达到 Ready。

首个接入的定义为 `native_book_pair`，沿用其已提交盘口输入与双腿 IntentGroup 合同。
