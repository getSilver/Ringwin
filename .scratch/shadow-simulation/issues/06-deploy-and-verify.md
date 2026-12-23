# 06 在远程 Linux 部署并验收完整影子交易

Type: task
Status: blocked
Assignee:
Blocked by: [07 用策略发现并在独立仿真账户跨标的试单](07-discover-and-trial-before-approval.md)
Parent: [模块地图](../map.md)

## Question

怎样在目标节点验收全市场发现、策略试单、模拟成交入账和常驻白名单审批？

## What to build

在 `204.57.42.158` 部署可常驻的 Linux ShadowSimulation，复用现有 Web。扫描器发现已接入市场的配对，策略判断是否在独立仿真账户先试单，SystemOwner 从目标节点的试单结果选线并批准常驻策略白名单。

## 验收条件

- [ ] 远程安装可识别版本的制品并启用正式角色。运行绑定、状态目录、凭证访问权限和运维步骤可追溯，重启时保留运行身份、白名单和持久状态。用部署配置和运行证据核实外部连接只用于公共行情。
- [ ] 在没有逐配对评估包和预设币种名单的情况下，现场扫描并记录策略对不同标的的判断、覆盖和缺项。已启用的独立仿真账户可以在常驻审批前跨标的试单，范围受执行支持、已提交的授权和风险预算约束。
- [ ] 承接 [03 的实时行情自然触发验收](03-live-book-execution.md)。实时双腿公共盘口自然触发正式策略，至少取得一组双腿订单和模拟成交。核对策略决策盘口与订单到达时的撮合盘口，关联策略、仿真账户、ClientOrderId、Fill、持仓、账本与 Writer 屏障。核实没有真实下单或资金调用。
- [ ] 在 Web 从已入账的试单结果选线，核对覆盖、成交、费用、损益及剩余敞口，记录选择理由和常驻白名单批准回执及配置版本。首个验收配对避开旧试运行组合。显式启用常驻策略后，用新盘口重新判断。
- [ ] 重启后以原身份重新查询并核对订单、成交、持仓、账本及白名单。记录目标节点版本、命令或查询入口、可核对的证据及运行限制。缺少线上合格路线或实际成交时保持工单未完成，并记录观测状态和原因。

## 原链路部署记录

- 2026-12-13 UTC，在 `vmi3835478` 安装提交 `68bd3b72f8fa79032817e78ed6436ea95d32fe34`
  的 Linux x86-64 制品。版本目录为 `/opt/ringwin-shadow06/68bd3b72`，从该目录执行
  `sha256sum -c SHA256SUMS` 可核对 `ringwin`、`ringwin-scanner-market` 和
  `ringwin-control-projection`。三个远端摘要与本机构建一致。在远端版本目录执行
  `./zig-out/bin/ringwin --production-role invalid`，入口返回 `UnknownRole`。
  构建使用 Zig `0.17.0-dev.315+5b647b792`，仅编译三个入口。
- `ringwin-shadow06-scanner.service` 已启用，运行提交内的 `python/control_plane_node.py`，
  复用原 Web 静态资源与 Python 环境，监听 `127.0.0.1:8766`。服务以独立的
  `ringwin-shadow06` 用户运行，状态目录 `/var/lib/ringwin-shadow06` 权限为 `0700`，
  TOTP 存储为服务用户所有、权限 `0600`，独立 SystemOwner 的初始化材料仅 root 可读。
  既有 `ringwin-scanner.service` 与 BTC 试运行保留原服务及状态。
- 当前运行只启用扫描器的生产公共目录和盘口接入。运行视图显示 OKX
  `https://www.okx.com` 和 Hyperliquid `https://api.hyperliquid.xyz` 的实际环境
  均为 `production`。两个来源均完成发现并写入行情归档。部署没有给扫描服务配置交易所凭证、
  Engine 审批 relay 或 Gateway。继续采集时，归档占用状态盘空间。

## 原链路现场观测

- 通过 `ssh -N -L 8766:127.0.0.1:8766 root@204.57.42.158` 转发现有 Web，
  以独立 SystemOwner 建立 `OwnerSession`。
  认证 `POST /api/scanner` 的 `history` 操作以 `window_ms=86400000` 查询实际历史。
  16:33:12 UTC 查询显示约 4 小时 3 分钟已观察，`evaluated_wall_ms=0`，
  `opportunity_state=unevaluable`。运行视图有 2 个公共行情来源、0 个候选，历史有 0 条达标事件。
- 当前目录中没有正式评估包和手动费率。扫描器记录 `evaluation_inputs_missing`、
  `plans=0`，两条公共来源分别报告 1799 和 33 个品种的资产登记缺项。状态目录没有
  权威分片日志可供 Web 投影已登记资产。已有 BTC 诊断包和试运行不满足本票选线条件。
- 16:33 UTC 执行 `systemctl restart ringwin-shadow06-scanner`，主进程由 `113217`
  变为 `125895`。原 SQLite 文件和配置文件的 inode 一致，认证 Web 仍读到配置版本
  `2` 和 `14637823 ms` 已持久化的扫描覆盖。扫描器按正常重启语义进入 `Stopped`，
  已从认证入口执行 `start`。16:35 UTC 查询确认扫描器已返回 `Running` 且存储健康。
- 当时部署的扫描器把逐配对评估包作为达标事件的前置输入，正式交易角色和自然成交均未验收。
  新链路由 [07](07-discover-and-trial-before-approval.md) 接续，仍需核对跨所资产登记、有效费率和执行支持。
  已部署版本的 `live_book_ioc_v1` 清单校验支持 OKX 现货和 Hyperliquid 逐仓线性永续。

## 当前目标节点复查

- 2026-12-14 06:40 UTC，隔离扫描和既有扫描服务均为 `active`。隔离 SQLite 共记录
  `65445495 ms` 的 `unevaluable` 覆盖，达标事件为 0。状态目录没有可投影的
  `shard-*.journal` 或 `manual-fees.json`。远端仍运行原扫描制品。

## 现场恢复有效扫描

- 2026-12-14 06:56 UTC，为 06 实例部署 `/opt/ringwin-shadow06/scan-8a30634b0ad4`。
  发现目录原能识别两家 Venue，但缺少已提交的资产登记，导致跨所配对队列为空。
  用现有核心事件和只读投影初始化 ETH、SOL、USDT、USDC 的观察登记。重放确认两家
  Venue 的 7 条代码绑定，Writer 屏障为 14 至 17。登记文件在
  `/var/lib/ringwin-shadow06/observation-registry/shard-observation.journal`，
  只供扫描器读取。源目录证据和生成工具保存在远端 `/var/tmp/ringwin-shadow06`。
  两家市场的其余未登记品种仍独立显示。
- 通过现有 FeeSchedules 保存并从认证 Web 读回 v1。OKX 现货 Maker/Taker 为
  `0.08% / 0.10%`，试单扫描采用 OKX 支持的报价币付费方式，当前两组报价币为 USDT。
  Hyperliquid 永续为 `0.015% / 0.045%`，以 USDC 计费。配置的 `5000 USDT`
  用作每条路线扫描时的试算上限，此次操作没有向 Writer 写入 OpeningBalance。
- 认证 `GET /api/scanner` 中 `market.coverage` 报告 4 条新鲜路线、10 轮扫描、无盘口请求失败。
  ETH、SOL 的 OKX 现货对 Hyperliquid 永续路线均以费率 v1 得出
  `trial_entry_edge`。其余两条新鲜路线为 OKX 永续对 Hyperliquid 永续，当前试单执行范围
  返回 `trial_execution_unsupported`。新扫描判断可在 `market.coverage.routes[].trial`
  核对，旧评估包历史字段继续反映原评估路径。
- 06 实例使用原 Web 和市场二进制，重启后从认证入口恢复扫描。正式交易角色、
  仿真资金入账、自然成交与常驻白名单审批仍待验收。

## Hyperliquid 资产登记范围

- 以原扫描实例报告的 33 个 Hyperliquid 生产永续品种为核对范围。根据现场公共品种目录，
  登记了 30 个 Hyperliquid 品种。其中 29 个有对应的 OKX 现货，FARTCOIN 在目标节点
  的 OKX 现货目录没有对应腿，仅登记 Hyperliquid 一侧。规范登记表共 63 条 Venue
  代码绑定，使用既有核心事件重放核对。
- 按 SystemOwner 指定，`kPEPE`、`kSHIB`、`kBONK` 排除在本次登记及跨所配对之外；
  已撤回三者的单位换算和登记。隔离扫描实例重启恢复后，Hyperliquid 资产缺项只剩这三个
  排除品种。扫描器仍显示其原 Venue 目录信息。
- 资产登记、跨所配对及可模拟执行分别核对。现有正式撮合范围仍是 OKX 现货与 Hyperliquid
  逐仓线性永续，试单还受报价、费率、双腿盘口、规则及风险授权约束。

## PAXG 正式隔离试单观察

- 2026-12-14 07:47 至 07:48 UTC，从现场扫描已覆盖的路线选择 PAXG 观察。独立仿真运行
  `56986849473132` 在 `/var/lib/ringwin-shadow06-trial/trial-54ubtlp_`。按 5,000 USDT
  总授权分配 2,500 USDT 到 OKX 仿真账，另一半按现场 `USDC-USDT` 卖一 `1.00054`
  加费折算为 2,496.154574 USDC，记入 Hyperliquid 仿真账。原始报价和分配在
  `allocation.json`。开仓费率使用用户给定版本，Gateway 沿用现货买入扣基础资产、永续扣 USDC。
- 试单 PairTradingAuthorization 在 Writer 屏障 `55` 提交，签名启用在屏障 `73` 提交。
  正式 Engine、StrategyHost、MarketFeed 和仿真 Execution Gateway 在两个公共行情源上
  观察 `100.85` 秒，记录 179 条盘口。策略交替报告 `trial_insufficient_depth_or_funds`
  和 `data_skew`，派发订单为 0。行情会话轮转期间有两个断线，后续重新取得双腿深度。
- 有序排空后，Engine 用原身份在屏障 `518` 恢复，等候新鲜深度。重启前后逐单证据均为空，
  双腿自然成交、已有交易状态恢复及常驻审批保持待验收。运行日志可通过
  `journalctl -u ringwin-shadow06-funded-trial` 查询。

## 远端合并为单实例

- 目标节点保留 `ringwin-shadow06-scanner.service`，已启用开机启动。最新扫描制品
  `scan-8a30634b0ad4` 继续读取原 06 状态目录，现独立使用
  `/opt/ringwin-shadow06/venv`，接管原 Web 入口 `127.0.0.1:8765`。
  访问隧道使用 `ssh -N -L 8765:127.0.0.1:8765 root@204.57.42.158`。
- 迁移原 Web 的 SystemOwner 口令和 TOTP，登录会话需重新建立。切换后从认证入口
  验证扫描已启动、费率 v1 和 Hyperliquid 的三个排除项，并观察到新鲜路线。随后删除
  旧服务、旧应用和状态目录，以及已撤回的扫描制品。复查只有一个 RingWin systemd
  实例和一个 Web 监听。06 观察登记、扫描历史及隔离试单验收证据可继续查询。

## 扫描范围与诊断的前端恢复

- 单实例扩展扫描后，认证响应包含 24 条行情证据，原前端上限为 16 条，导致整个
  扫描视图被判为无效。将证据上限与同一响应的行情观察上限对齐为 64 条。
- TypeScript 检查及前端构建通过。取自目标节点的实际响应经新版构建校验后可读出
  3 个扫描范围、85 条诊断路线、24 条行情证据。目标 Web 已提供
  `index-CYyZ4uaX.js`，下载摘要与部署制品相同，扫描进程继续运行。
