# 原生 StrategyDefinition 构建合同 v1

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
