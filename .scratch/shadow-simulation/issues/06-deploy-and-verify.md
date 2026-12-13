# 06 在远程 Linux 部署并验收完整影子交易

Type: task
Status: ready-for-agent
Assignee:
Blocked by: [05 完成所选策略的交易周期并在中断后恢复](05-close-and-recover-shadow-cycle.md)
Parent: [模块地图](../map.md)

## Question

怎样在目标节点验收从扫描统计、选线审批到模拟成交及账本的完整真实运行？

## What to build

在 `204.57.42.158` 部署可常驻的 Linux ShadowSimulation，复用现有 Web 操作入口。现场以目标机产生的统计选线结果触发实际影子运行和查询验收。

## 验收条件

- [ ] 远程安装可识别版本的制品并启用正式角色。运行绑定、状态目录、凭证访问权限和运维步骤可追溯，重启时保留运行身份、白名单和持久状态。用部署配置和运行证据核实外部连接只用于公共行情。
- [ ] 在目标节点查看实际扫描统计，选择满足覆盖、经济评估与执行支持条件的配对，在 Web 确认白名单后显式启用影子策略。记录候选、选择依据、批准回执和配置版本。首个验收配对避开现有 OKX 现货与 Hyperliquid 永续试运行组合。
- [ ] 承接 [03 的实时行情自然触发验收](03-live-book-execution.md)。在现场由实时双腿公共盘口自然触发已启用的正式策略，取得至少一组双腿订单及模拟成交。查询持仓变化和账本分录，核对策略决策盘口与订单到达时的撮合盘口，关联策略、仿真账户、ClientOrderId、Fill 和 Writer 屏障。核实没有真实下单或资金调用。
- [ ] 重启后以原身份重新查询并核对订单、成交、持仓、账本及白名单。记录目标节点版本、命令或查询入口、可核对的证据及运行限制。缺少线上合格路线或实际成交时保持工单未完成，并记录观测状态和原因。

## 目标节点记录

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

## 现场验收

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
- 正式交易角色、白名单审批、策略启用、双腿自然成交和逐单恢复均待验收。扫描器需要
  已提交的跨所资产登记、适用于所选路线的正式评估包及有效费率，才能生成用于选线的达标事件。
  当前 `live_book_ioc_v1` 的清单校验仅支持 OKX 现货和 Hyperliquid 逐仓线性永续。
  选线仍须避开本票排除的试运行组合，超出当前 Venue 或产品范围的候选需要先补齐执行支持。
