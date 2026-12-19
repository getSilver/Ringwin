# Python 跨 Venue 策略与机会扫描器性能优化

Status: closed

## Destination

缩短 StrategyHost 从收到行情到返回策略决策的时间，让扫描器与策略共享同一套候选评估规则，保留各自的选择范围、证据和权限。

## Definition of done

同一批输入下，策略输出、拒绝原因、有效期和扫描结果保持一致。以可复核的前后对照证明重复工作减少、目标路径稳态延迟改善，且扫描覆盖与时效没有倒退。具体口径见[规格验收条件](issues/01-strategy-scanner-performance.md#acceptance-criteria)。

## Rules

- 09–16 仅在 Linux 建立基线和复测。历史 Windows 数据仅供追溯。所有新票沿用 09 冻结的 Linux 输入、环境与比较窗口。

- 先留基线，分阶段交付，每阶段独立记录行为与性能证据。只认领当前 Frontier。
- 遵守 ADR 0007、0012、0017。扫描结果不授予交易权限，TradingShard 保留权威状态和准入决定。
- 复用现有离线入口，不新增单元测试或测试用例。证据按实际覆盖的分支和运行环境记录。

## Route

[原规格](issues/01-strategy-scanner-performance.md)保留为验收依据。任务独立编号，按各票的直接依赖推进。

1. [01 固定策略决策与扫描发布基线](issues/01-baseline.md)
2. [02 让完整 IOC 和扫描器复用已发布的模型输入](issues/02-model-inputs.md)
3. [03 让开仓评估复用费率并保留提交复核](issues/03-fee-revisions.md)
4. [04 让行情更新与多档采样复用盘口](issues/04-book-sampling.md)
5. [05 通用资金准入直接评估单个计划](issues/05-single-plan.md)
6. [06 统一完整 IOC 与扫描器的合格数量排序](issues/06-ioc-ranking.md)
7. [07 离线 Shadow 同帧复用逐数量评估](issues/07-shadow-frame.md)
8. [08 核对整体决策一致性与尾延迟收益](issues/08-verify-performance.md)

9. [09 固定 Linux 基线并定位 Shadow Trial 的 CPU 消耗](issues/09-linux-trial-cpu.md)
10. [10 降低 Trial 竞争并测定单机实例容量](issues/10-linux-cpu-isolation.md)
11. [11 在单次经济评估内复用场景盘口](issues/11-scenario-book-reuse.md)
12. [12 复用不可变场景摘要与规则换算结果](issues/12-economic-invariants.md)
13. [13 减少多数量深度计算与精确运算开销](issues/13-exact-multitier.md)
14. [14 减少未变模型与费率发布的文件读取](issues/14-publication-reads.md)
15. [15 减少扫描快照和历史发布中的重复序列化](issues/15-scanner-serialization.md)
16. [16 在 Linux 复测五条路径并回填 08](issues/16-linux-integrated-verification.md)

09 固定 Linux 基线后，优先处理 10 的 CPU 竞争和 11 的场景盘口。12、13 依次按剩余热点推进，14 和 15 各自依赖 09。16 汇总四条工作线，将证据交给 08 判定。

## Frontier

无待办任务。

## Decisions so far

- [08](issues/08-verify-performance.md) 已通过[最终 Linux 验收](linux-08-followup-report.md)。Trial IOC 相对 09 的稳态 p95 下降 25.12%，五路径通过预先记录的判据。扫描诊断缓存保持原容量，六分钟窗口最后一分钟 RSS 为 45.33–45.45 MiB。

- [08](issues/08-verify-performance.md) 的[前一轮 Linux 验收](linux-08-current-report.md)补齐独立模拟 Gateway、恢复、扫描历史和原生扫描上游对照。当时 Trial IOC 的 p95 降幅低于基线波动。

- [16](issues/16-linux-integrated-verification.md) 已回填 [Linux 组合复测](linux-integrated-verification-report.md)。五条路径通过同资源波动判据，Trial IOC 未达到 15% 建议降幅。08 继续跟踪目标和持续运行证据。

- [15](issues/15-scanner-serialization.md) 已完成[扫描发布序列化验收](scanner-serialization-report.md)。6、48、192 个候选的已有计划路径编码字节下降 16.4%、30.8%、38.7%，快照、回放和 SQLite 历史读回一致。组合尾延迟等待 16。

- [14](issues/14-publication-reads.md) 已完成 [Linux 发布读取验收](publication-reads-report.md)。外部文件缺少可信发布身份，模型与费率继续完整读取，稳态复用解析结果。

- [13](issues/13-exact-multitier.md) 已完成[多数量深度与精确运算验收](exact-multitier-report.md)。冻结单层和双层计划 CPU 较 12 分别下降 11.21% 和 14.08%，11–13 累计下降 37.42% 和 36.93%。

- [12](issues/12-economic-invariants.md) 已完成[经济评估复用验收](economic-invariants-report.md)。摘要与固定换算随不可变对象复用，冻结业务输出一致。完整 IOC 和扫描发布稳态 p95 较 11 分别下降 3.73% 和 2.92%。

- [11](issues/11-scenario-book-reuse.md) 已完成[盘口复用验收](scenario-book-reuse-report.md)。单档、双档直接评估解码均下降 70%，冻结输入逐游标业务输出一致，缓存随评估释放。

- [10](issues/10-linux-cpu-isolation.md) 已完成[三组正式对照](linux-cpu-isolation-stability-report.md)。统一启用 CPU 2 空闲调度类活动后，六配置各取得五轮正式计时与一轮调度跟踪。独占降低完整 IOC 竞争，试验中的扫描和限额 Trial 仍有时效代价。
- [10](issues/10-linux-cpu-isolation.md) 已完成[容量细分](linux-cpu-isolation-boundary-report.md)。25 帧/s/实例下五轮计时最大通过档为 20，21 超期，17 也曾失效。同时通过计时与跟踪的最高档为 18。正式窗口仍缺独占和限额合格轮次。
- [10](issues/10-linux-cpu-isolation.md) 已补采[部署版运行态](linux-cpu-isolation-runtime-report.md)，验证隔离后的 Trial 容量与真实时钟过期阻断。正式快档三配置对照仍欠独占和限额合格轮次。
- [10](issues/10-linux-cpu-isolation.md) 已归档[Linux CPU 隔离与容量诊断](linux-cpu-isolation-report.md)。正式窗口仅共享组完成五轮，冻结回放容量和服务链容量的证据范围见报告。
- 已保存[离线基线](baseline-report.md)，并固定[复测窗口与波动判据](baseline-method.md)。
- [09](issues/09-linux-trial-cpu.md) 已固定[正式 Linux 基线](linux-baseline-window-report.md)。复测沿用 CPU 2、90–105 ms 校准区间、冻结输入及五轮比较口径。
- [02](issues/02-model-inputs.md) 已完成模型输入复用与逐候选精确数量查重，并记录离线行为对照及冷加载、稳态和替换成本。
- [03](issues/03-fee-revisions.md) 已完成费率历史校验复用，记录了离线加载成本、决策对照，以及 Host 拒绝旧费率后重新使用原意图序号的证据。
- [04](issues/04-book-sampling.md) 已记录盘口复用、网格采样和失效回放。解码量下降，整体延迟目标仍待 [08](issues/08-verify-performance.md) 复测。
- [05](issues/05-single-plan.md) 已让通用资金准入直接使用有类型的经济评估结果，并记录逐帧对照、历史读回和发布成本。
- [06](issues/06-ioc-ranking.md) 已共享单计划经济评估与候选内数量排序，并记录完整 IOC 逐游标输出、有效期、扫描发布及 Trial 的独立路径证据。
- [07](issues/07-shadow-frame.md) 已记录离线 Shadow 同帧逐档复用、逐帧一致性和整帧耗时。资金限制仍可使准入选择较小档位。
- [08](issues/08-verify-performance.md) 保留[首轮复测](verify-performance-report.md)和[Linux 调度归因](full-ioc-tail-report.md)作为历史证据。首轮五条路径 p95 均未达到当时的收益门槛。
- 本轮建议的稳态 p95 降幅为完整 IOC 30%、Trial IOC 15%、通用资金准入 30%、离线 Shadow 25%、扫描发布 20%。验收仍按[既定波动判据](baseline-method.md)逐项核对。
- 完整模型、Trial IOC、通用资金准入和离线 Shadow 分开计量，扫描器单独报告覆盖率与耗时。
- 共享计算逻辑。每个 StrategyInstance 仍按当前行情、资金与授权独立决策。
- 与[扫描历史配对批准](../scanner-history-approval/map.md)和[长日志恢复优化](../shadow-simulation/strategy-host-replay-optimization.md)分别跟踪。

## Not yet specified

常驻 Host、较大模型和多数量负载的整体尾延迟收益仍待确认。尚未承诺固定提速比例。

## Out of scope

修改交易规则、授权、协议或恢复算法，迁移 Zig，部署及运行资格认定。
