# 原生 StrategyDefinition 构建合同 v1

以下静态合同继续用于 `strategy_bundle_v2`。独立发布的 Linux 共享库使用本文末尾的动态合同。

本合同细化[02票](../.scratch/strategy-package-contract/issues/02-native-definition-build.md)，
沿用 [GLOSSARY](../GLOSSARY.md) 与[共同合同](../.scratch/strategy-package-contract/issues/01-package-and-loading-contract.md)。
它交付静态定义及构建清单；09票将其接入共同发布、实例绑定与显式启用。

## 身份与入口

一个非零128位 StrategyDefinition 身份只绑定一份算法、参数/状态合同与兼容元组。
算法、合同或兼容范围改变必须分配新的定义身份；展示名及入口名不能代替身份。
`src/strategy/native_registry.zig` 显式导入实现，登记实际定义；
`native_manifest.zig` 独立声明期望定义。构建必须校验两者完整相等且一一对应，
拒绝缺失/多余注册、任一侧重复身份、零身份和合同不一致。

原生入口是编译期 Zig 模块，按定义身份定位，保留其具体 Config、State 和函数类型；
不是动态符号、Python入口或稳定C ABI。最小定义 `native_observer` 只接收
规范 ReferencePrice 及其 StrategyCursor，更新有界私有计数，不输出 OrderIntent。
它不拥有 TradingShard、账户、投资组合、风险、I/O 或分配器能力。
未来有交易输出的定义必须显式扩展输出合同并经核心现有准入，不得把回调当作授权。

## 参数与状态

Config/State 合同各自绑定非零 schema 身份、正版本与合同文件 SHA-256，
算法文件也绑定 SHA-256。JSON 合同文件是交付字节而非运行时通用schema解释器；
对应 Zig Config/State、create、onReferencePrice 和 validate 是实际执行入口。
输入参数必须显式提供且通过 create 校验；回调拒绝非递增cursor、错误品种/价格及容量溢出，
失败保留原状态。validate 在候选运行前核对状态与配置约束。

本票不序列化原生内存布局，不把原始结构字节当checkpoint；恢复/参数更新的接线须显式
验证定义、配置及状态合同。Keep 仅可在同定义及精确兼容合同下使用；不支持的转换拒绝。
代码替换和 ForwardRollback 使用新 StrategySuccessor + Rebuild，保留经济历史并遵守
责任闭合、持久激活和显式启用规则；没有隐式Migrate。

## 兼容与构建清单

v1只支持固定 Zig 编译器、目标三元组和优化模式下静态编译的 Zig 定义。
兼容元组精确绑定 native API版本、canonical schema、核心 schema registry、journal与state版本；
不声明跨编译器、目标或布局兼容，不在生产节点编译或加载 `.dll`/`.so`。

`zig build` 在 `zig-out/share/ringwin/native-strategies.json` 安装版本1构建清单，
包含定义/入口、算法与schema字节摘要、兼容元组、编译器、目标与优化模式；
其相对二进制路径定位同一安装树的 `bin/ringwin[.exe]`。二进制包含相同的静态注册。
schema的path相对安装树根解析；algorithm_path用于定位构建源码，算法本身静态包含在二进制中。
`zig build native-contract` 或二进制的 `--native-strategy-build-test` 只做显式离线验收，
按身份从 TradingShard 的注册表取得实际入口并执行一次观察，不安装发布或激活实例。
发布组装时二进制与清单必须由同一 ReleaseArtifact 的签名/payload摘要一起覆盖；
该外层覆盖避免二进制哈希自引用。最终制品资格报告外置绑定最终payload摘要，
不能反写构建清单。

Python与原生共用定义/实例/经济归属、不可变交付、精确兼容、失败关闭及核心授权合同。
原生使用静态类型、静态入口与原生构建清单，不复用Python manifest格式、Host API或portable JSON状态编码。
任何构建/离线验收通过都不授予真实交易、部署或平台生产资格。

## 原生发布与运行接线（09）

签名 ReleaseArtifact 使用显式 `payload_format=strategy_bundle_v2`。v1 Python 格式不变；
v2只包含原生二进制、上述构建清单、schema合同和 `strategy-index.json`，不携带解释器、
Python包或动态库。索引 `format_version=2`，每项包含 `definition_identity`、
`manifest_path=share/ringwin/native-strategies.json` 与 `package_manifest_sha256`。
定义按身份升序排列且唯一；索引和构建清单使用现有canonical JSON编码，组装时将构建输出的
排版JSON规范化。每项摘要绑定canonical `{"build":<构建元数据>,"definition":<完整定义>}`；
构建元数据是清单去掉definitions字段后的对象。二进制摘要由签名payload覆盖，避免自引用。
原生二进制单文件上限256 MiB，包总量仍为512 MiB；其余文件维持64 MiB上限。

部署策略须明确提供 `native_build`，与整份构建清单精确相等；发布同时核对编译器和registry。
现有安装器原子安装整树并登记共同目录，安装不授权交易。Web展示runtime，可选择定义预填绑定；
为复用现有role服务的 `current/ringwin` 固定入口，安装视图另从同一签名二进制字节生成
根级 `ringwin` 可执行副本；它与bin入口一同封存并在加载及重新安装时核对，不接受包外启动器。
投资组合、DecisionDomain、配置摘要、账户品种与预算仍由既有绑定合同校验。
节点独立核对实际运行二进制SHA-256、编译器、target、优化模式和全部静态注册，
不调用包内程序来证明身份。节点嵌入方须从实际运行映像取得摘要；缺失即拒绝。

节点执行两种静态合同。`native_observer` 继续读取完整驻留决策日志中的规范 ReferencePrice，并更新观察计数。
`native_book_pair` 绑定同一 DecisionDomain 内两个 Venue 的账户与品种，按固定顺序输出买腿和卖腿的完整 IOC IntentGroup。
Config 为两腿分别提供 `instrument`、`rules_version`、`limit_ticks` 和 `quantity_lots`。买腿使用健康 Book 的最优卖价，
卖腿使用健康 Book 的最优买价。买价至多为买腿上限且卖价至少为卖腿下限时触发一次。两腿都具备健康报价时，任一价格离开入场区间即重新等待入场。
失效 Book 或规则版本不符时暂停判断，保留入场状态。两腿各使用观察到的价格及各自规则版本，提交组不保证同步成交。

Writer 在盘口事务持久提交后调用策略，并在每个自身提交屏障推进 StrategyCursor。回调只持有固定大小的配置和入场状态，
每次触发占用两个连续 IntentSequence。显式 EnableTrading 使用现有签名 ControlCommand、共同激活屏障和 SafetyGate。
新组沿现有规则验证配对方向与执行模式，并进入共同风险、预留和 OMS。未完成激活屏障、撤权或恢复期间只推进策略状态。
静态实例拒绝外部 output 帧。共享屏障的会话字段仅用于现有核心准入。

首次绑定及Successor使用节点持久提交回调记录VersionActivationEvent；回调的磁盘与热备
保证由现有嵌入方负责。切换沿用DecisionDomain排空、责任闭合、旧实例封锁及Rebuild，
候选在切换前无权，最终屏障消费后停Ready。ForwardRollback通过原签名发布路径安装旧内容，
再创建新身份；仅能选当前二进制已经静态包含的定义，替换运行二进制须走既有节点发布/重启，
不支持动态加载。原生v1未实现参数转换，明确拒绝；不隐式复用Python状态或Migrate。

私有状态只在节点内持有。Web checkpoint 为版本化进度摘要。观察策略保留现有驻留日志恢复合同。
Book 策略使用 Writer 的归档段与活动段，从完整已提交历史逐事务验证、重放规范 Book；历史触发重建入场状态和
IntentSequence，恢复阶段抑制候选提交。实时与重放从同一已提交状态取价。缺失历史、提交边界或持久发布绑定时拒绝恢复。
当前每个 Writer 可绑定一个 Book 原生策略。恢复沿用 Web 保存的不可变 ConfigVersion 绑定，Writer 复核日志中的发布、
定义和配置版本。现有权威节点嵌入端消费签名发布绑定，模拟执行路径消费 Writer 的已提交命令并提交回报。

## Linux Engine 与 Web 绑定

正式 Engine 通过 `engine.json` 的 `native_strategy` 选择已有 StrategyInstance。字段为
`{"identity":9,"shard":1}`，identity 对应已提交的部署归属。此配置要求 `recovery_sources`，
同一 Engine 配置选择一个原生实例或 Python StrategyHost。Engine 从状态目录读取 32 字节的
`native-control.key`，并从实际运行映像计算 SHA-256。文件按现有节点权限配置交付。

监督器向 Web 提供原有 `--engine-authority-fd`，通过 `relay_engine_strategy(..., native=True)`
转发有界 `T` 帧。共享 Engine 连接上的其他命令使用同一把锁串行化完整请求和回复。
未显式启用原生转发时保留现有的只读和配对审批权限。Web 启动参数 `--native-strategy-config`
指向 JSON 配置，包含 `release_root`、`version_root`、`release_records`、`release_key`、
`control_key`、`native_inventory`、`shard` 和 `placement`。placement 包含
`decision_domain`、`portfolio_identity`、`scopes`、`risk_budget`，与节点预先配置的部署归属一致。
control_key 指向与 Engine 同一份控制密钥的受限副本。

先由原有签名 ReleaseArtifact 发布流程安装不可变制品，并从 `current/ringwin` 启动 role。
Web 读取发布记录并复核签名、包摘要和安装字节，Engine 再复核实际运行映像、编译清单与部署归属。
Web 将绑定、状态、启停和恢复请求交给 Engine 内的同一 Writer。正式原生入口在一个 Writer 回合内
持久提交并应用激活屏障。Venue 恢复完成前拒绝原生请求。暂停挂单关闭后，Writer 从当前 OMS 与对账
状态提交生命周期进度。Engine 重启后撤销旧激活，Web 恢复记录后须再次显式 EnableTrading。

此入口支持已发布的 Book 原生实例及其生命周期。制品发布仍由现有节点发布流程负责，静态换代仍经节点发布与重启。

## 独立发布 Linux 动态策略包

使用节点批准的 Linux `native-strategies.json` 和项目锁定的 Zig。已有清单可直接使用。
需要生成清单时，`zig build native-inventory -Dtarget=x86_64-linux-gnu` 只生成清单和合同。
发布工具只编译 `native_book_pair.so`，为 Linux x86-64 GNU 目标使用 ReleaseSafe 和基线 CPU。

```sh
python tools/build-native-strategy-package.py \
  --native-inventory /path/to/native-strategies.json \
  --signing-key /path/to/release.key \
  --definition-identity a21994db11534bf5b193c5aa89000101 \
  --artifact-id native-book-pair-a --release-root /path/to/releases
```

更新算法时分配新的定义身份和制品 ID。制品使用 `payload_format=strategy_bundle_v3`。
签名覆盖归档摘要，归档中的规范 JSON `strategy-manifest.json` 版本为 1，记录定义身份、库路径和
SHA-256、配置和状态合同的身份、版本和摘要、核心兼容元组、Zig 版本、目标及 C ABI 版本。
归档还包含实际库 `lib/native_book_pair.so` 和两份合同。包摘要是规范 JSON 的 SHA-256。

在 Web 操作台点击「安装签名策略库」，输入命令输出中的节点本地 `manifest_path` 和
`manifest_sha256`，确认审批。已安装的版本各有独立选项，按定义身份、包摘要和
ReleaseArtifact 定位。重试同一制品复用目录。同一包以新制品 ID 重签时，回执返回已安装的
制品 ID。安装只登记策略包和发布记录，保持 Engine 当前
映像、进程和交易授权。

### C ABI 1

三个导出符号使用 C 调用约定。以下结构字段顺序固定，整数按目标的 64 位小端布局，
各字段对齐为 8 字节。

| 结构 | 字段 |
| --- | --- |
| Leg（40 字节） | `u64 instrument_low, instrument_high, rules_version`，`i64 limit_ticks, quantity_lots` |
| Config（80 字节） | `Leg buy, sell` |
| State（16 字节） | `u64 next_intent_sequence, inside_limits`。后者为 0 或 1 |
| Price（24 字节） | `u64 rules_version, ticks_low`，`i64 ticks_high`。价格是有符号 i128，规则版本为 0 表示缺失健康报价 |

- `uint32_t ringwin_native_book_pair_abi_version(void)` 返回 1。
- `int32_t ringwin_native_book_pair_create(const Config *, State *)` 校验配置并初始化私有状态。
- `int32_t ringwin_native_book_pair_on_book(const Config *, State *, const Price (*)[2], uint64_t *sequence)`
  接收策略进程从已提交盘口和健康状态取出的两腿价格，顺序为买腿最优卖价、卖腿最优买价。
  有信号时 `sequence` 返回第一腿的 IntentSequence，两腿沿用输入价格和配置数量。无信号时返回序号 0。

调用方持有配置、私有状态和输入输出缓冲区。回调使用初始化时的同一份不可变配置和策略库返回的状态。
初始化与回调返回 0 表示成功，返回 -1 时保留
原缓冲区内容。状态布局仅供同版本 C ABI 调用；恢复合同使用 Rebuild。

### 首次绑定和 Rebuild

Linux x86-64 GNU 的正式 `ringwin` 构建链接系统动态加载器。部署节点时仍只需发布一个 Engine
可执行文件。Engine 为目标 StrategyInstance 启动同一映像的独立策略子进程，由子进程核对
已安装库与签名登记的 SHA-256，并对同一份已校验的字节检查 C ABI 和初始化状态。

在 Web 选中已安装的版本，点击「创建并预热新实例」，补齐目标 StrategyInstanceIdentity、
VirtualPortfolio、DecisionDomain、ConfigVersion、配置摘要和节点已封存的放置范围。
Engine 固定当前 Writer 提交屏障，在策略进程内按 ShardSequence 重建。盘口与健康状态来自
每个已提交事实组的投影，缺失健康报价用 ABI 1 的规则版本 0 表示。子进程确认完整覆盖
屏障后，Web 显示绑定的包、StrategyCursor 和 Ready。重建输出始终丢弃，Ready 阶段的交易授权为关闭。

### 显式启用动态实例

在 Engine 状态目录部署 32 字节的 `native-control.key`，并将 Web 的 `control_key` 指向同一密钥的受限副本。
动态实例直接使用已封存的部署放置，`engine.json` 可省略静态 `native_strategy` 配置。
在 Ready 实例上确认 EnableTrading 后，Writer 提交激活事实，Web 在子进程确认同一屏障前显示 Activating。
随后 Web 显示 Trading 和已应用的激活提交序号。符合条件的双腿候选使用各自已提交盘口，
按共同风控、预留和 OMS 路径提交，Gateway 从 Writer 读取已提交的派发证据。

策略子进程的请求和响应由独立线程处理。单次响应超时、进程退出或观察队列已满时，
Writer 以 `strategy_process_fault` 撤销对应实例的激活。Web 显示 Stopped 和故障原因。
失权会话的候选无法创建新订单，原 Writer 继续提交已建订单的执行回报和对账事实。
