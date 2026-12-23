# 02 首次绑定动态实例并重建至 Ready

Type: task
Status: resolved
Assignee:
Blocked by: [01 Web 独立安装签名策略库](01-install-signed-library.md)
Parent: [模块地图](../map.md) · [父规格](01-native-strategy-hot-reload.md)

## Question

首次部署如何从安装目录中选定库，启动实例并确认它已追赶？

## What to build

从 Web 将包 A 绑定到目标 VirtualPortfolio、DecisionDomain 和 ConfigVersion。由独立 Zig 子进程加载实际库，通过有界 C ABI 初始化私有状态，并按 ShardSequence 消费 Writer 已提交的盘口与健康状态。

## 完成条件

- [x] 首次部署直接绑定动态包，每个实例拥有独立于 Engine 的策略进程。Web 显示已绑定包、实例身份、StrategyCursor 和 Ready。
- [x] 指定屏障之前的观察按序参与 Rebuild。实例在预热及 Ready 阶段均无交易授权。
- [x] 实际库字节与已签名内容不符、ABI 不兼容或缺少重建历史时，实例无法达到 Ready。

## 实现与验收

`24cb51e4` 将已安装的签名包接入现有 Web 首次绑定流程。Engine 校验封存放置与 ConfigVersion，
固定 Writer 提交屏障后在独立线程回放，策略子进程校验实际加载字节和 ABI，并用固定大小 IPC
确认观察覆盖至屏障。Web 从 Engine 获取实例阶段与 StrategyCursor。

正式 Linux Engine、Market Feed 和模拟 Execution Gateway 通过现有 Web 鉴权入口运行。
包 A 绑定实例 `00000000000000000000000000000009`，DecisionDomain 为 1，VirtualPortfolio 为 10，
ConfigVersion 为 1。Engine PID 125、generation 1，策略进程 PID 138。盘口与缺口健康事件
纳入 10 条观察，StrategyCursor 与屏障同为 89。回放抑制 1 个候选，Ready 时交易授权关闭，
Writer 接着推进至 90，增量中无订单命令。

| 条件 | Web 结果 |
| --- | --- |
| 已安装库字节改变 | Stopped，`NativeLibraryDigestMismatch` |
| 签名清单声明 ABI 1，实际库报告 ABI 2 | Stopped，`NativeLibraryAbiMismatch` |
| 重建所需已归档日志段缺失 | Stopped，`NativeRecoveryLogUnavailable` |

三个拒绝场景均无交易授权。ABI 失败后，通过 Web 为同一首次绑定目标改选兼容包，
新策略进程在屏障 89 达到 Ready。
[Linux 验收输出](../../build/native-strategy-02/acceptance.log)
