# 02 Linux 热路径量测记录

## 版本与构建

- 源码基点 `6a27940e2801ff34a4eaed76b2d7b8eda6ba5fe5`。被测插桩源码 `338824deb5d5bbf9c508b624f75c52c365c607f2`。两个入口的 Zig 源码来自同一版本，Python 运行目录使用该版本的干净 checkout。
- Windows Zig `0.17.0-dev.315+5b647b792` 交叉构建，目标 `x86_64-linux-gnu`，`ReleaseSafe`，链接栈设置 64 MiB。只构建下列两个入口。
- ELF SHA-256：`ringwin` 为 `d13f614903bc6f621aa37e58406018f74f091e82ed4ea88e7ea4147939bb4774`，`scenario` 为 `6aec7bee105d9c0c6dd2dcb25d37b39d54831a96baa41b7695df7fb577d43e06`。
- 2026-12-02 本地运行环境为 WSL1，Ubuntu 20.04.3，Linux `4.4.0-17763-Microsoft`，x86_64，i5-4200U（2 核、4 线程），约 8 GiB 内存。场景状态目录位于 WSL `lxfs`，ELF 从 Windows D 盘 `drvfs` 启动。尝试默认 8 MiB 栈及 WSL root 下的 512 MiB 栈。隔离 CPython 3.11.11 使用 SQLite 3.45.3、OpenSSL 3.5.9、cryptography 44.0.3。
- 历史开发验证目标 Debian 11 / ext4 拒绝本次 SSH 公钥登录（`Permission denied (publickey,password)`），本次无该目标的运行证据。

## 固定输入和取样口径

现有 `--routed-dual-ioc-only` 场景使用单 DecisionDomain、一个文件 Writer、一个真实 Python StrategyHost、两个模拟账户和一个独立 Linux Execution Gateway 进程。每次从新文件状态启动，预先写入两侧 Book，然后串行提交六条规范 trade。前四条覆盖现有准入条件，第五和第六条分别触发开仓及平仓。每组两个命令逐一通过 Unix socket 发送完整快照，并等待 SimulatedVenue 回报及 Writer 提交。场景调用正式 Writer 与 Host 实现。独立进程是 Gateway，Writer 和 Host 管理代码运行在场景协调器中，独立 MarketFeed role 未接入这条负载。

单场景、单输入驱动的设计上限为零条待投放 trade、每组两个命令、一个正在派发的命令。队列水位和过载积压没有样本。有效窗口从两个组件就绪后、输入前的费用配置切换开始，到四条命令的回报及账户观测提交为止，包含中间的 Writer checkpoint。脚本另外记录总墙钟时间。吞吐按窗口内六条 trade、四条命令除以实测窗口时间计算。

Writer 使用 Linux 文件 DurableStore 决策流，Gateway 使用自己的文件 DurableStore 控制流。Writer 同步提交后才取得可发布状态。Gateway 先追加并同步提交 send attempt，调用 SimulatedVenue，随后提交 accepted 记录。文件适配器执行 segment 和 manifest 同步，manifest 通过 rename 发布并同步目录。WSL1 的目录同步可能沿用文件适配器现有的 `sync()` 兼容分支。节点断电耐久性未量测。

## 采样范围与本次结果

| 区间 | 有效场景的样本口径 | 本次 |
| --- | --- | --- |
| CoreDecisionLatency | 第 5/6 条从 Writer 取得规范 trade 到最后一个验证后的候选；前四条单列，到 Writer 与 Host 处理完毕 | 0 |
| PythonDecisionLatency | 第 5/6 条从开始写入 pipe 到该批最后一个候选完成 Zig 验证与载荷构造；ACK 等待另计 | 0 |
| InternalOrderLatency | 需要用户态原始 ingress 与真实 Venue 报文序列化完成两个时间戳。本场景从规范 trade 开始，截止到 Gateway send attempt 持久化只能作为模拟代理区间 | 0 |
| 接收、规范化、实时 Book 到候选 | 原始接收和规范化未接入，Book 预先写入，策略消费已提交交易及周期投影 | 0 |
| Writer | 候选 shard 和 journal 复制；日志扫描及追加；同步 commit；回报入库 | 0 |
| 快照与传输 | 已提交快照大小；Writer 复制/封存与编码；发送端开始写入至接收端完整读回；Gateway 解码与权威检查 | 0 |
| Gateway | 快照恢复、账户视图及路由准备、发送前 attempt 追加与同步提交、accepted 提交 | 0 |

WSL1 执行同版本场景在 `__zig_probe_stack` 处触发 SIGSEGV。隔离 Python 环境投入后，另一条诊断运行用旧场景制品走到 Web 审批（barrier 80），随后报告 `unexpected errno: 38`。该次使用不同版本制品，只用于定位 WSL 环境问题。有效样本数为零，p50、p99、p99.9、实测吞吐与积压均不可用。当前证据无法归因尾延迟。

## 复跑

从同一版本构建两个 ELF。将 Windows PowerShell 中的 `-femit-bin=...` 作为一个带引号的参数。先创建 `.scratch/build`。

```sh
zig version
zig build-exe src/main.zig -target x86_64-linux-gnu -O ReleaseSafe --stack 67108864 '-femit-bin=.scratch/build/ringwin'
python tools/zig-entry.py build-exe src/testing/integration/strategy_host_recovery_integration.zig -target x86_64-linux-gnu -O ReleaseSafe --stack 67108864 '-femit-bin=.scratch/build/scenario'
```

在目标 Linux 的短绝对路径 checkout 中运行。场景在 `.scratch/build` 创建私有状态及 Unix socket。当前 role 校验要求本地控制器 UID 0，Python 环境需满足现有签名策略夹具的依赖。

```sh
mkdir -p .scratch/build
ulimit -s 524288
python3 tools/measure-hot-path.py .scratch/build/scenario .scratch/build/ringwin .scratch/build/baseline-02 --runs 20
```

复跑脚本记录源码状态、二进制哈希、机器与文件系统、原始区间、样本数、字节数、窗口和 nearest-rank 百分位。快照写入和读取区间重叠，使用脚本配对的传输区间用于端到端 IPC 对比。20 次预设最多提供 40 个有候选的批次及 80 条命令。该样本量下 p99.9 是样本最大值。完成目标机量测后保存原始结果和运行环境，再以同负载复测。
