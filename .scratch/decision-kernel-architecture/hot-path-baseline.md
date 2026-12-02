# 02 Linux 热路径量测记录

## 归档行情贯通回放（2026-12-02）

在 `163.47.135.143` 的同一 Ubuntu 24.04 / ext4 目标机运行，由公开行情 scanner worker、独立 Linux Engine、真实 Python StrategyHost 和独立 Linux Execution Gateway 构成。快照与订阅前缀完成 Engine 恢复后，按采集间隔或 8 倍速送入相同的前 20 帧 OKX BTC-USDT 增量。每档五轮，每轮从新的文件 DurableStore 开始。策略在第一条增量产生一个双腿 IOC 意图组，随后其余 19 条只更新 Book。首个增量原文 SHA-256 始终为 `9dbb1da76dd07b6bfdc2649383a5056874608b196b2f90c84eb38279c5dccb83`。

十轮共提交 200 条增量，形成 10 个意图组、20 条模拟订单命令。每轮两腿由 SimulatedVenue 出具回报并交回同一 Writer 提交。Gateway 提交发送尝试后，OKX 腿经正式 place 正文编码器，以本地夹具凭据和固定有效格式时间生成签名头，进入本地捕获。基准使用归档现货 Book 作为确定性触发输入，交易使用隔离环境内的两条模拟 IOC 腿，OKX 请求样本是 `BTC-USDT-SWAP`。正文长度为 198 字节。请求编码和签名有同一次运行的时间戳。网络发送、交易所验签和真实成交均在模拟边界之外。

| 区间 | 每档样本数 | 原速 p50 / p99 / p99.9（ms） | 8 倍速 p50 / p99 / p99.9（ms） |
| --- | ---: | ---: | ---: |
| 回放队列等待 | 100 | 1224.341 / 1747.530 / 1802.660 | 2145.132 / 2610.751 / 2650.432 |
| 原始帧至规范记录（含 RawIngress 同步） | 100 | 17.234 / 30.458 / 32.942 | 17.782 / 22.859 / 32.309 |
| CoreDecisionLatency · 无候选，至 Engine 处理完成 | 95 | 33.482 / 42.046 / 42.046 | 33.495 / 46.627 / 46.627 |
| CoreDecisionLatency · 有候选，至 Zig 验证 | 5 | 32.305 / 34.816 / 34.816 | 30.626 / 45.746 / 45.746 |
| PythonDecisionLatency · pipe 发布至候选验证 | 5 | 4.912 / 8.600 / 8.600 | 4.678 / 8.594 / 8.594 |
| Writer 候选复制 | 225 | 6.175 / 7.908 / 9.903 | 6.154 / 8.988 / 10.130 |
| Writer 日志扫描与追加 | 225 | 4.765 / 27.255 / 30.685 | 4.754 / 25.767 / 40.216 |
| Writer 同步提交 | 225 | 3.651 / 7.598 / 63.198 | 3.719 / 8.177 / 9.044 |
| Gateway 接收快照正文 | 10 | 1.488 / 2.569 / 2.569 | 1.764 / 2.890 / 2.890 |
| Gateway 快照解码与恢复检查 | 10 | 67.116 / 84.705 / 84.705 | 70.711 / 83.176 / 83.176 |
| Gateway 发送前提交 | 10 | 7.972 / 11.579 / 11.579 | 8.478 / 14.832 / 14.832 |
| OKX 订单正文编码 | 5 | 0.033 / 0.036 / 0.036 | 0.037 / 0.039 / 0.039 |
| OKX 夹具签名头 | 5 | 0.096 / 0.126 / 0.126 | 0.115 / 0.130 / 0.130 |
| 模拟 InternalOrderLatency · 回放入队至 OKX 请求就绪 | 5 | 431.893 / 472.661 / 472.661 | 423.827 / 502.169 / 502.169 |
| 回放入队至两腿模拟回报提交 | 5 | 1792.282 / 1902.616 / 1902.616 | 1889.307 / 1932.477 / 1932.477 |

20 次 Gateway 快照正文接收均为 3,803,871 字节。Writer 快照编码耗时见下节的 Debian 串行基线。本轮独立 Engine 记录了规范事件提交和 Host 处理，快照阶段记录了 Gateway 接收、解码与恢复。

原速与 8 倍速的回放队列最高水位均为 **19 帧**（每轮投放 20 帧），五轮累计窗口分别为 13.869 和 14.021 s，吞吐分别为 7.210 和 7.132 帧/s。队列从回放投放到消费开始计时，回报提交期间消费者串行等待。Host pipe 与 Gateway 控制请求每次只有一个在途。生产网卡、内核及 WebSocket 库内部队列没有量测。候选、编码和签名每档只有 5 个样本，p99 和 p99.9 均为样本最大值。

回放源码固定在 `e700ffa1b4051b06388b8090b6307c0cb17f4ab3`。Zig `0.17.0-dev.315+5b647b792`，`x86_64-linux-gnu / ReleaseSafe`，链接栈 64 MiB，运行栈上限 512 MiB，Python 3.12.3。Engine/Gateway 共用 ELF SHA-256 `82456dadd5624a05b6371026b75ddbadfc43bc45a9ec66195104ab367877df17`。scanner 和 provision 使用本次此前定向构建，SHA-256 分别为 `3378b9a516e72ff1747ff591b4a95964a9f5df46118e855d1948a44894041850` 和 `48a0732ab2a5e7eef3f0cdab4f6af73c325521bea8bffd753bb776651f19b72b`。输入使用下节固定的原始归档。逐帧记录和两侧 role 日志保存至本地 `.scratch/build/hot-path/book-wire-evidence.tar.gz`，SHA-256 为 `dd7f4d6e21170c242335f16ed1b0c5dc2dcbd6c34291503a9f46759621212a4b`，目标目录为 `/tmp/rwb.QDHuFu`。

复跑从解压后的 `evidence-live` 读取归档，三个 ELF 采用以下定向构建。每个运行输出目录需使用新路径。Linux role 控制进程使用 root，工作目录应足够短以放置 Unix socket。

```sh
zig build-exe src/main.zig -target x86_64-linux-gnu -O ReleaseSafe --stack 67108864 '-femit-bin=.scratch/build/engine'
python tools/zig-entry.py build-exe src/runtime/scanner_market_node.zig -target x86_64-linux-gnu -O ReleaseSafe --stack 67108864 '-femit-bin=.scratch/build/scanner'
python tools/zig-entry.py build-exe src/testing/acceptance/platform/production_engine_fixture.zig -target x86_64-linux-gnu -O ReleaseSafe --stack 67108864 '-femit-bin=.scratch/build/provision'
ulimit -s 524288
python3 tools/measure-book-role.py .scratch/build/engine .scratch/build/provision .scratch/build/scanner evidence-live .scratch/build/book-normal --dispatch
python3 tools/measure-book-role.py .scratch/build/engine .scratch/build/provision .scratch/build/scanner evidence-live .scratch/build/book-burst --dispatch --speed 8
```

## OKX 原始行情目标机验收（2026-12-02）

在 `163.47.135.143` 的 Ubuntu 24.04 / Linux 6.8.0-31-generic / x86_64 上执行。状态与制品位于 `/dev/vda1` 的 ext4，6 个逻辑 CPU（Xeon E5-2697 v3），3914 MiB 内存。Python 3.12.3 和隔离目录中的 websockets 15.0.1 运行单订阅、单 scanner worker，使用公开接口。

从 OKX 公开 REST 接口取得 BTC-USDT SPOT 品种规则，经现有 Zig scanner discovery 生成绑定。随后订阅 `wss://ws.okx.com/ws/v5/public` 的 `books`，在 09:47:52.860–09:48:02.759 UTC 处理 **1 帧快照和 99 帧增量**。逐帧核对原文 SHA-256 与 worker 的 RawIngress 摘要，100 帧均返回健康且有规范深度。关闭 worker 后重新打开文件 DurableStore，审计读到 102 条完整捕获（含元数据和订阅确认）、205 条持久记录，且末帧原文与摘要一致。无不完整尾部。

| 量测区间 | 样本数 | p50（ms） | p99（ms） | p99.9（ms） |
| --- | ---: | ---: | ---: | ---: |
| 用户态 WebSocket 收到完整帧至规范 Book 响应 | 100 | 20.132 | 26.920 | 41.397 |
| WebSocket recv 阻塞等待 | 100 | 79.512 | 85.129 | 85.563 |

窗口 9.919 s，吞吐 10.08 行情帧/s。第一行包含 Python 分类、worker pipe、RawIngress 文件同步提交、规范化、Book 投影与响应编码。第二行含上游推送节奏。100 帧的 p99.9 为样本最大值。此次串行采集没有量测队列水位，量测止于 scanner 的规范 Book 响应。先前 Debian 上的模拟订单基线使用独立负载，两次结果各自保留端点与机器身份。

Zig `0.17.0-dev.315+5b647b792`，目标 `x86_64-linux-gnu`、`ReleaseSafe`，64 MiB 链接栈，目标进程栈上限 512 MiB。部署归档对应 `7aae4e43f74f3c1da0c3c90a0e10e191ace45234`，SHA-256 为 `7733336c30d06dea7e1d86b9de921d118da08cc4f36f1abe17119e73ed00b8b9`。scanner ELF SHA-256 为 `a6651a8d53a85b5321b9cdd62467d32527f7cf77c6cd9e982023e259491bd4cf`。

```sh
python tools/zig-entry.py build-exe src/runtime/scanner_market_node.zig -target x86_64-linux-gnu -O ReleaseSafe --stack 67108864 '-femit-bin=.scratch/build/scanner-market'
ulimit -s 524288
python3 tools/measure-raw-market.py .scratch/build/scanner-market .scratch/build/okx-raw-evidence --frames 100
.scratch/build/scanner-market "$PWD/.scratch/build/okx-raw-evidence/raw" 2
```

完整归档与逐帧数据保存在本地 `.scratch/build/hot-path/raw-evidence.tar.gz` 和 `.scratch/build/hot-path/raw-samples.jsonl`。归档 SHA-256 为 `37776ad357bea15a007656704116037c191a5abc5193d2c149c2bd6d6061d102`。目标机保留 `/tmp/rwraw.25T75f/evidence-live`。

## 目标 Linux 复跑（2026-12-02）

通过 SSH 在 `8.133.180.119` 的私有目录 `/tmp/rw02.zZE5oS` 执行。目标为 Debian 11 / Linux 5.10.0-15-amd64 / x86_64，状态和 ELF 均落在 `/dev/vda1` 的 ext4。机器为 Intel(R) Xeon(R) Platinum，2 个逻辑 CPU，1740 MiB 内存，无 swap。以 root 控制现有 role，栈上限 512 MiB。Python 3.9.2、SQLite 3.34.1、cryptography 44.0.3，Python 依赖仅放在本次目录。

运行包含一次单轮验收和二十轮采样。两个 ELF 的哈希与下方固定版本一致。运行归档包含采样脚本更新 `d9539149d1a75be3fccf17f394f9e39b60a0ab19`，SHA-256 为 `fe843913622fee9ec499a847937a92bcb36e69bd03374329d9b6797e7198651a`。用 `git archive -o source.tar.gz <运行归档提交>` 导出，解压到工作目录，脚本附加 `--source-archive /path/to/source.tar.gz` 即可在无 Git 目标机复跑。

20 轮均验证现有模拟开平仓生命周期及回报提交，采样丢失为零。有效窗口累计 203.632 s，总耗时 486.272 s。120 个规范 trade、80 条命令，分别为 0.59 条 trade/s 和 0.39 条命令/s。快照为 3,802,434–3,812,629 字节，共 80 样本。窗口包含两组串行派发与中间 checkpoint。

| 区间 | 样本数 | p50（ms） | p99（ms） | p99.9（ms） |
| --- | ---: | ---: | ---: | ---: |
| CoreDecisionLatency · 有候选的规范 trade | 40 | 130.503 | 2152.908 | 2152.908 |
| CoreDecisionLatency · 无意图，至 Writer/Host 完成 | 80 | 100.553 | 145.053 | 145.053 |
| PythonDecisionLatency · pipe 发布至末个候选验证 | 40 | 8.350 | 34.690 | 34.690 |
| 规范 trade 至发送前持久屏障 | 80 | 2876.680 | 4462.002 | 4462.002 |
| 规范 trade 提交 | 120 | 61.445 | 71.174 | 71.401 |
| Host pipe 发布至 ACK | 760 | 1.096 | 42.793 | 44.920 |
| Writer 候选复制 | 1220 | 27.444 | 33.043 | 45.134 |
| Writer 日志扫描与追加 | 1220 | 4.166 | 23.653 | 40.552 |
| Writer 同步提交 | 1220 | 3.358 | 4.926 | 23.523 |
| 快照复制、封存与编码 | 80 | 63.081 | 73.819 | 73.819 |
| 完整快照 Unix socket 传输 | 80 | 8.942 | 10.621 | 10.621 |
| 快照 socket 写入 | 80 | 8.918 | 10.547 | 10.547 |
| 快照 socket 读取 | 80 | 4.027 | 4.989 | 4.989 |
| Gateway 快照解码及恢复检查 | 80 | 105.946 | 148.035 | 148.035 |
| Gateway 路由与权威视图准备 | 80 | 42.606 | 76.099 | 76.099 |
| Gateway 发送前追加与同步提交 | 80 | 6.298 | 29.333 | 29.333 |
| Gateway accepted 提交 | 80 | 5.960 | 8.013 | 8.013 |
| 快照开始传输至收到回报 | 80 | 202.498 | 264.621 | 264.621 |
| Writer 回报提交 | 80 | 1112.580 | 1288.308 | 1288.308 |

第 5 条开仓 trade 的决策 p50 为 126.084 ms，第 6 条平仓 trade 为 2110.386 ms。最慢平仓样本的 2152.908 ms 中，规范 trade 提交耗时 62.334 ms，提交完成到 pipe 写入前耗时 2083.421 ms，pipe 发布到候选验证耗时 7.153 ms。当前插桩把这段尾延迟定位在写入 pipe 前，区间内部仍待细分。

小样本区间的 p99.9 等于样本最大值。快照 socket 写入与读取区间重叠，端到端传输使用配对后的行。积压只有负载提供的界限，单次投放一个输入，每个意图组两个命令，最多一个在途派发。运行队列水位和开环饱和能力仍无样本。Writer 及 Host 管理仍在协调器内，Book 在计时前加载，原始接收、规范化、实时盘口更新到候选和真实 Venue 报文序列化均未覆盖。InternalOrderLatency 无有效样本，表中的发送前持久屏障只供模拟派发复测。

原始记录下载到本地 `.scratch/build/hot-path/target-baseline-trace.log`，SHA-256 为 `b5077dd1153f60fde54cdfc23eecdd92ad5bf154368fbbadb27070e2df4fcf9c`。同目录含 `target-baseline-summary.json` 和 `target-baseline-environment.json`。

## 版本与构建

- 源码基点 `6a27940e2801ff34a4eaed76b2d7b8eda6ba5fe5`。被测插桩源码 `338824deb5d5bbf9c508b624f75c52c365c607f2`。两个入口的 Zig 源码和 Python 运行代码均固定在该版本，目标机的归档加入后续报告和量测脚本更新。
- Windows Zig `0.17.0-dev.315+5b647b792` 交叉构建，目标 `x86_64-linux-gnu`，`ReleaseSafe`，链接栈设置 64 MiB。只构建下列两个入口。
- ELF SHA-256：`ringwin` 为 `d13f614903bc6f621aa37e58406018f74f091e82ed4ea88e7ea4147939bb4774`，`scenario` 为 `6aec7bee105d9c0c6dd2dcb25d37b39d54831a96baa41b7695df7fb577d43e06`。
- 2026-12-02 本地运行环境为 WSL1，Ubuntu 20.04.3，Linux `4.4.0-17763-Microsoft`，x86_64，i5-4200U（2 核、4 线程），约 8 GiB 内存。场景状态目录位于 WSL `lxfs`，ELF 从 Windows D 盘 `drvfs` 启动。尝试默认 8 MiB 栈及 WSL root 下的 512 MiB 栈。隔离 CPython 3.11.11 使用 SQLite 3.45.3、OpenSSL 3.5.9、cryptography 44.0.3。
- 历史开发验证目标 Debian 11 / ext4 拒绝本次 SSH 公钥登录（`Permission denied (publickey,password)`），该次尝试未取得目标机证据，上方密码登录复跑已补齐本负载的目标机样本。

## 固定输入和取样口径

现有 `--routed-dual-ioc-only` 场景使用单 DecisionDomain、一个文件 Writer、一个真实 Python StrategyHost、两个模拟账户和一个独立 Linux Execution Gateway 进程。每次从新文件状态启动，预先写入两侧 Book，然后串行提交六条规范 trade。前四条覆盖现有准入条件，第五和第六条分别触发开仓及平仓。每组两个命令逐一通过 Unix socket 发送完整快照，并等待 SimulatedVenue 回报及 Writer 提交。场景调用正式 Writer 与 Host 实现。独立进程是 Gateway，Writer 和 Host 管理代码运行在场景协调器中，独立 MarketFeed role 未接入这条负载。

单场景、单输入驱动的设计上限为零条待投放 trade、每组两个命令、一个正在派发的命令。队列水位和过载积压没有样本。有效窗口从两个组件就绪后、输入前的费用配置切换开始，到四条命令的回报及账户观测提交为止，包含中间的 Writer checkpoint。脚本另外记录总墙钟时间。吞吐按窗口内六条 trade、四条命令除以实测窗口时间计算。

Writer 使用 Linux 文件 DurableStore 决策流，Gateway 使用自己的文件 DurableStore 控制流。Writer 同步提交后才取得可发布状态。Gateway 先追加并同步提交 send attempt，调用 SimulatedVenue，随后提交 accepted 记录。文件适配器执行 segment 和 manifest 同步，manifest 通过 rename 发布并同步目录。WSL1 的目录同步可能沿用文件适配器现有的 `sync()` 兼容分支。节点断电耐久性未量测。

## WSL1 尝试与覆盖范围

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
