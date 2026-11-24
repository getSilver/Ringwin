# 07 实测快照订阅预算

Type: task
Status: resolved
Assignee:
Blocked by: [06 对照测量三档持续覆盖](06-measure-sustained-coverage.md)
Parent: [模块地图](../map.md)

## Question

现有 OKX books5、Hyperliquid l2Book 快速快照加限额轮询，在真实公共行情下能持续支撑哪些重点路线？

## 完成条件

- [x] 从 BTC、ETH 每来源 2 个市场开始，再测默认 4 个。核对公开频道、连接及订退限制后，逐档测 8、16、32。逐档列出目标配额、实际确认的不同市场、重点名单及双腿均被流式订阅的路线数。实际订阅不足时按实测数报告，注明重点集合或调度上限。
- [x] 每档固定市场集合、非空重点名单、配额和轮询参数，事先划定稳态窗口，先筛选 10 分钟。重点集合切换、单侧断连各在独立恢复窗口观测，记录触发、撤回、重订阅确认、首帧和首个合格双腿快照的时间；核对断连腿影响的路线均撤回。遇协议硬限制或当前档失败即停止升档。
- [x] 每 500 ms 记录计划与实际采样时刻。沿用 06 的有效报价、重点路线和全路线分子分母、缺口原因和盘口来源；记录确认数、首帧延迟、过期、双腿时差、限频、积压与最长连续未覆盖时长。健康、5 秒有效期和最多 1 秒双腿接收时差沿用现行口径。
- [ ] 至少 99% 的全部计划稳态点上，固定名单的每条路线双腿均有效。10 分钟至少 1,188/1,200 点通过。漏采算未通过，跨拍迟到不能回填，恢复窗口单列。
- [x] 最高通过档及相邻更高档各复跑至少 60 分钟；相邻档触及协议硬限制或已到 32 时注明边界。短筛无通过档则记录缺口，预算待定。配对升档先给配对结论；若失败指向单侧，只补一次该侧升档、另一侧保持已通过档的对照，固定共同受评路线。逐 Venue 列实测通过范围、建议运行档与下一档失败或未测原因，单侧上限无法归因时注明。
- [x] 留存只读公共行情原帧、逐点数据、窗口与市场配置、worker 版本、可重跑的采集和离线复核命令。仅做定向验收。

## Answer

**按用户确认，以实测结论完成本工单。** OKX 按品种并行处理后的 4 档正式复测通过 **1,186/1,200（98.83%）**，距 99% 的 1,188 点门槛差 2 点。12 点因双腿时差超限未通过，另有 2 点漏采。两项恢复均取得证据。两侧可持续运行的订阅预算待定。

| 每来源目标配额 | 固定重点路线 | 实际确认市场 | 双腿同时确认的路线峰值 | 稳态通过 |
| ---: | --- | --- | ---: | ---: |
| 4 | BTC、ETH、SOL、XRP | OKX 与 Hyperliquid 各 4 个市场 | 4 | 1,186/1,200 |

同一远程 Linux 主机上的上一版 4 档结果为 339/1,200。并行版峰值同时处理 4 个品种，同一品种的 worker 调用零重叠。OKX 收帧至开始解码的等待 P95 为 603 ms，稳态无队列满或过期。用户明确要求追加 4 档实测。本次收尾范围到 4 档，暂无通过档供 60 分钟复跑。

| 独立恢复窗口 | 首次观测到撤回 | 重订阅确认及首帧 | 首次观测到合格双腿 |
| --- | --- | --- | --- |
| 名单切换为 ETH、SOL、XRP、DOGE | BTC，265.7 ms | 逐市场确认和首帧见诊断摘要 | DOGE，2.547 s，双腿流式 |
| Hyperliquid 单侧断连 | BTC、ETH、SOL、XRP，611.6 ms | 新连接的逐市场确认和首帧见诊断摘要 | BTC、ETH，3.551 s，SOL、XRP，4.054 s，均为双腿流式 |

[4 档正式诊断包](../07-live-snapshot-parallel-tier4.tar.gz)包含配置、被测源码哈希、逐点采样、队列及 worker 时间线和恢复摘要。完整原帧及 Native RawIngress 位于验收主机的 `/root/ringwin-scanner07-ea49a557/parallel-tier4-formal-evidence.tar.gz`，SHA-256 为 `4088393fb178e2d403ce71dc3dd97e5b5521f7626a41459806bb3fa53becc4a9`。完整归档解压后，在仓库根目录执行 `python python/verify_scanner_snapshot_budget.py <parallel-tier4-formal 目录>` 可重算摘要。已在验收主机离线复核，重算结果与正式摘要一致。

### 首次本机 2 档短筛

**2 档配对短筛失败，运行预算待定。** 1,200 个计划稳态点中 0 个满足两条重点路线双腿同时有效，门槛为 1,188 点。177 点跨拍迟到并计为漏采。最长连续未覆盖 600 秒。短筛没有通过档，按停止规则跳过更高档、单侧升档对照和 60 分钟复跑。

| 每来源目标配额 | 固定重点路线 | 稳态实际确认的不同市场 | 采样时双腿同时确认的路线峰值 | 结果 |
| ---: | --- | --- | ---: | --- |
| 2 | BTC、ETH | OKX 1 个 BTC-USDT，Hyperliquid 2 个 BTC、ETH | 1 | 0/1,200 |
| 4 | 未启动 | — | — | 2 档失败后停止 |
| 8 | 未启动 | — | — | 同上 |
| 16 | 未启动 | — | — | 同上。现行调度最多 8 条重点路线 |
| 32 | 未启动 | — | — | 同上。现行调度最多 8 条重点路线 |

1,023 个按时稳态点的有效报价为 1,259/8,184，重点路线双腿覆盖为 0/2,046，全路线双腿覆盖为 0/4,092。全路线缺口包括不健康 3,598、过期 455、缺盘口 39。有效报价缺口包括报价过期 3,821、市场不可用 3,104。没有可汇总的健康双腿接收时差或有效盘口来源样本。待覆盖路线峰值为 4，在途盘口任务峰值为 4，两侧均未记录 HTTP 429。归档状态无存储故障。

整个采集中，OKX BTC-USDT 的 15 次请求均收到订阅确认，发送至确认为 93–391 ms。该市场在收到确认后没有捕获到首帧，ETH-USDT 的 15 次请求也没有捕获到应用读取的确认。OKX 共出现 15 次应用侧确认超时，其中 14 次在稳态窗内。Hyperliquid BTC、ETH 均确认了快速订阅，发送至首帧的已观测范围约为 390–4,094 ms。扫描器多次报告 `AwaitingFreshSnapshot`，表示新订阅收到的初始盘口早于本地订阅屏障。订阅确认只证明应用已读取确认，健康深度仍需通过原有校验。

| Venue | 实测通过范围 | 建议运行档 | 下一档及单侧结论 |
| --- | --- | --- | --- |
| OKX `books5` | 无已验证通过档 | 待定 | 配对 2 档失败，4 档未测。单侧上限未确定 |
| Hyperliquid 快速 `l2Book` | 无已验证通过档 | 待定 | 配对 2 档失败，4 档未测。单侧上限未确定 |

### 恢复窗口

| 恢复操作 | 触发单调时刻（ns） | 按时采样 | 可核验结果 |
| --- | ---: | ---: | --- |
| 重点名单 BTC、ETH → ETH、SOL | 829475953000000 | 40/40 | 名单已改变。触发前无合格双腿，窗口内无新的确认、首帧或合格双腿 |
| 名单复原后请求仅断开 Hyperliquid 深度 | 829514984000000 | 40/40 | 当时没有可触发的活动深度会话。BTC、ETH 从首个恢复点起均不可评估。断连生效、撤回与恢复时序仍待验证 |

原始采集器在上一窗最后一次采样后即可触发下一窗。归档的所有稳态采样均在恢复操作之前。复跑脚本等待上一窗的计划结束时刻后再触发恢复，且逐点记录全路线状态，可直接核对重点移除和深度资格撤回。

## 实测口径

2026-11-24 在 Windows 主机上使用 06 同一 Zig ReleaseSafe 原生 worker。OKX 为主网 USDT 现货，Hyperliquid 为主网标准永续。各来源使用一条公共深度连接。验收程序用显式探针资产关联把同一基础资产的两腿配成路线，并固定重点名单。原始配置将这组探针关联写作 `venue_economic_fields`。关联实际来自验收名单，复跑脚本已改用 `test_fixture` 标记。报价有效性、市场发现、深度订阅、限额轮询、RawIngress 和覆盖计算继续走现有扫描器。

2 档选择 BTC、ETH、SOL、XRP 四条路线用于报价和全路线分母，固定重点为 BTC、ETH。SOL、XRP 留在相同市场范围内供轮询和切换。重点切换用 SOL 替换 BTC。名单复原并经过一个独立等待窗后，仅断开 Hyperliquid 深度连接。稳态计划为预热后 600 秒，每 500 ms 取一次，共 1,200 点。恢复窗口各设 20 秒。每点使用实际持锁采样时刻，同一采样的健康、过期和双腿时差判断使用同一个单调时钟值。达到下一计划时刻的迟到样本记作漏采。

扫描器有 16 个公共盘口任务名额，每 Venue 最多 2 个 HTTP 请求并发。OKX REST 请求间隔 100 ms，Hyperliquid 轻请求间隔 120 ms，其余 1,200 ms。批量报价目标刷新间隔 2 秒。盘口有效期 5 秒，双腿最大接收时差 1 秒。默认流式配额每来源 4，现行重点调度上限 8 条路线。

### 升档限制

- OKX `books5` 为公共五档快照。盘口变化时约每 100 ms 推送。每 IP 每秒最多建立 3 个 WebSocket 连接，每连接每小时合计 480 次订阅、退订及登录请求，单次订阅参数总大小上限 64 KB。[OKX API 文档](https://www.okx.com/docs-v5/en/#overview-websocket) · [OKX 行情说明](https://www.okx.com/docs-v5/trick_en/#market-data)
- Hyperliquid 公共 `l2Book` 通过订阅和退订消息管理。官方按 IP 限制 10 个连接、每分钟 30 个新连接、1,000 个订阅及每分钟 2,000 个发往服务器的消息。本次使用扫描器的 `fast: true` 请求，并以服务器回显确认该参数。[Hyperliquid 订阅文档](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/subscriptions) · [Hyperliquid 限额](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/rate-limits-and-user-limits)

这些文档限额允许单连接以当前请求体尝试 32 个市场。依照工单，任一档短筛失败即停止升档。

采集将两边 WebSocket 原帧和公共 HTTP 响应同步压缩写入同一日志。写入开销包含在该主机的观测路径中。扫描器收到首个订阅确认后会同步启动 worker 并验证元数据，再继续读该连接。这两处会影响应用收到后续确认及处理盘口的时刻。采集里的确认超时是应用侧现象，Venue 单侧容量需要独立实测。

## 数据与复核

[验收归档](../07-live-snapshot-budget.zip)包含 `config.json`、`samples.jsonl`、`public.jsonl.gz`、`summary.json`、`native-audit.json` 和扫描器归档的 Native RawIngress。配置记录扫描器源码基线 `656a1ed7` 及 worker SHA-256 `6959250de0d1233ea426a772e20ce9d4ad91601931affd7ff6d0e5ac26414a57`。原帧日志保留公共订阅发送、应用收到的确认、盘口、连接事件和 HTTP 响应。逐点数据包含计划与实际时刻、三项覆盖分子分母、缺口、盘口来源、当点确认、限频及积压。离线复核按窗口起点和每一拍的采样时刻重算是否漏采，并从原帧重建订阅确认及首帧时序。

用 06 留存的 worker 复跑。若需重建，只构建扫描器 worker。实测 Python WebSocket 依赖为 `websockets 15.0.1`。定向复查了两侧各两份 Native RawIngress 归档，四份均完整。

```powershell
python tools/zig-entry.py build-exe src/runtime/scanner_market_node.zig -O ReleaseSafe --stack 536870912 "-femit-bin=.scratch/build/scanner-shadow-worker.exe"
$env:PYTHONPATH='.scratch/build/scanner-shadow-deps'
python python/verify_scanner_snapshot_budget.py .scratch/build/scanner-budget-07/repeat-2 --worker .scratch/build/scanner-shadow-worker.exe --tier 2

Expand-Archive .scratch/scanner-streaming-depth/07-live-snapshot-budget.zip .scratch/build/scanner-budget-07/offline
python python/verify_scanner_snapshot_budget.py .scratch/build/scanner-budget-07/offline
```

## 同机对照与恢复触发复测

复测仍用同一 worker 和 BTC、ETH 每来源 2 个订阅。稳态计时与恢复分开。采集器先确认 BTC、ETH 两条路线均满足现有健康、5 秒有效期和 1 秒配对规则，以及 Hyperliquid 会话在线且两市场已经确认，再开恢复窗。单侧断连额外要求两条路线的 Hyperliquid 腿来自流式盘口，并将请求绑定到当时的连接 ID。等待超时会留下「未启动」记录。触发后，名单移除、退订、深度资格撤回、重订阅、首帧和首个合格双腿分别记录。

第一轮对照为 5 秒预热加 45 秒稳态。扫描器同步运行期间，两路旁路各自只读公共 WebSocket，使用与扫描器相同的订阅消息。帧计数按市场和 Venue 时间戳去重，帧延迟比较使用同一市场、同一 Venue 时间戳的盘口。

| 市场 | 旁路盘口数 | 扫描器读到的盘口数 | 匹配帧在扫描器侧晚到的中位数 / P95 |
| --- | ---: | ---: | --- |
| OKX BTC-USDT | 314 | 0 | 无匹配帧 |
| OKX ETH-USDT | 312 | 0 | 无匹配帧 |
| Hyperliquid BTC | 89 | 63 | 672 / 1,641 ms |
| Hyperliquid ETH | 89 | 69 | 844 / 2,140 ms |

旁路四个市场全部收到确认，观测期间两条旁路均未断开。OKX 旁路市场最大帧间隔约 1.16 秒。扫描器只读到 OKX BTC-USDT 的确认，之后在同一读循环同步进行元数据校验。三次校验耗时为 5.44、7.66、11.33 秒，均超过读循环等待后续订阅确认的 5 秒阈值。对应的原生 worker 元数据处理最长 156 ms。采样取锁 P95 为 657 ms，最大 859 ms。首轮 45 秒稳态为 0/90，26 点跨拍。两轮 25 秒恢复前置等待均超时，操作未触发。此轮仍无法验证真实撤回与恢复。

旁路和扫描器使用独立连接。同一时段旁路持续收到盘口，且扫描器记录到明确的同步等待和采样锁等待，因此这次覆盖失败存在可观察的应用侧延迟。随后有一次复跑在公共 REST 发现阶段遇到 TLS 握手超时，证明连接异常也实际出现过。现有对照无法进一步把 TLS 超时归因到本机、网络链路或 Venue。

第二轮为 5 秒预热加 30 秒稳态。60 个计划点全数按时采到，双腿覆盖仍为 0/60。OKX 旁路 BTC、ETH 分别读到 208、225 个盘口，扫描器分别读到 15、17 个。26 个匹配的 OKX 盘口在扫描器侧晚到的中位数为 2.093 秒。原帧显示 OKX 公共目录请求发生 TLS 握手超时，紧接着 BTC、ETH 的独立 worker 元数据请求均因共享来源退避而失败。BTC 的元数据获取调用耗时 2.625 秒，到达 HTTP 请求入口后即被退避。两轮旁路均未中断。第二轮两项 15 秒恢复前置等待也超时，仍未触发切换或单侧断连。

[后续复测归档](../07-live-snapshot-followup.zip)留存旁路原帧、扫描器原帧、逐点时刻、worker 阶段耗时和离线结果。定向复核也确认原 10 分钟归档的离线汇总保持一致。

```powershell
$env:PYTHONPATH='.scratch/build/scanner-shadow-deps'
python python/verify_scanner_snapshot_budget.py .scratch/build/scanner-budget-07/repeat-comparison --worker .scratch/build/scanner-shadow-worker.exe --tier 2 --warmup 5 --seconds 45 --recovery-wait 25 --compare
Expand-Archive .scratch/scanner-streaming-depth/07-live-snapshot-followup.zip .scratch/build/scanner-budget-07/followup-offline
python python/verify_scanner_snapshot_budget.py .scratch/build/scanner-budget-07/followup-offline/45s
python python/verify_scanner_snapshot_budget.py .scratch/build/scanner-budget-07/followup-offline/30s
```

### 读循环修复后的 2 档复测

生产源码 `952b79ce` 将 worker 启动和元数据校验移出读循环。流式订阅发送前已备好捕获 worker。Hyperliquid 返回 `AwaitingFreshSnapshot` 时保留订阅并继续等待合格帧。

同机同网 30 秒预热、600 秒稳态的 [复测归档](../07-live-snapshot-reader-fix.zip) 留有双方原帧、计时、逐点数据、Native RawIngress 与配置。扫描器读到了 OKX BTC、ETH 两个确认及盘口。预热和稳态合计，按市场与来源时间去重，OKX 两个市场分别读到 15、19 帧，旁路分别为 4,736、4,811 帧。Hyperliquid 分别读到 108、107 帧，旁路均为 1,161 帧。稳态没有应用侧确认超时。

稳态通过 0/1,200 点，漏采 10 点。按时点的报价样本中有 9,076/9,520 个记录为市场不可用。公共 HTTP 日志记录 5 次 TLS 握手超时及 2 次共享退避，其中一次退避命中 OKX SWAP 目录刷新。原生盘口处理还记录了 8 次 StaleSourceTime。两次独立的恢复基线等待各 30 秒，均未达到触发条件。运行预算继续待定，按停止规则未升档。

复核时将归档解压到新目录，执行 `python python/verify_scanner_snapshot_budget.py <解压目录>`。原始实测命令在本页的 2 档采集命令上增加 `--compare`。
