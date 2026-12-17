# 09 固定 Linux 基线并定位 Shadow Trial 的 CPU 消耗

Type: task
Status: ready-for-agent
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [整体验收](08-verify-performance.md)
Labels: ready-for-agent

## Question

哪些进程、线程和调用占用了 CPU，完整 IOC 慢帧中有多少时间在等待调度？

## What to build

沿用[远程归因](../full-ioc-tail-report.md)和[比较方法](../baseline-method.md)，在优化前冻结 Linux 工作负载。按服务实例分别采集 Zig Engine、Python StrategyHost 的 CPU、唤醒和处理事件数，查明空转、重复行情处理或序列化的实际占比。

## Acceptance criteria

- [x] 记录 Linux 主机、内核、CPU 拓扑、亲和性、配额、并发实例、解释器与源码指纹，保存输入顺序、模型规模、数量档位、费率历史与业务时钟。
- [x] 完整 IOC、Trial IOC、通用准入、离线 Shadow 和扫描发布各留五轮新进程基线，分列冷启动、更新、稳态、吞吐和峰值 RSS。每轮稳态 100 样本，IOC 另预热 32 帧。提前固定各路径 p95、p99 波动及扫描时效口径。
- [x] 计时与跟踪分开。按帧关联墙钟、线程 CPU、可运行等待、阻塞和未归因时间，报告最慢 5% 帧及同核竞争者。区分空闲和有行情时的 CPU 成本，给出有证据的优化顺序。
- [ ] 归档逐游标业务输出、扫描历史及复跑命令。若基线极差已使收益判据不可达，先查明环境波动并重新固定可判定的 Linux 窗口，保留全部无效轮次。

## 已取得的证据

[Linux CPU 归因报告](../linux-trial-cpu-report.md)保存了四组各五轮离线计时、校准尝试、逐游标输出和慢帧归因。Trial 运行时最慢 5% 帧有 18.24% 墙钟在等 CPU，停止 11 个模拟实例后为 0.12%。绑定 CPU 0 后，固定计算量的校准仍出现多档执行时间，两个按校准准入的窗口均未取得五条路径各五轮。

[逐事件计数与 Zig 采样报告](../linux-trial-events-report.md)补齐了恢复和行情活动窗口的 Engine 日志与 Host 心跳逐游标对账，以及无行情对照。部署版采样显示恢复热点集中在内存填充和 SHA-256，行情活动时集中在内存复制。CPU 3 的复跑仍未获得可判定的五路径基线，第四条验收条件保留开放。
