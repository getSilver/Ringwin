# 03 用实时规范盘口撮合已获授权的影子订单

Type: task
Status: in-progress
Assignee:
Blocked by: [02 让正式交易链在隔离虚拟账户提交模拟成交](02-isolated-trading-chain.md)
Parent: [模块地图](../map.md)

## Question

如何让真实生产公共盘口驱动策略和 SimulatedVenue，并把逐档成交写回正式核心？

## What to build

把部署支持范围内的两腿公共市场事实接入正式 Linux 行情及恢复链。StrategyInstance 消费 Writer 已提交的规范行情。SimulatedVenue 按订单模拟到达时健康的 L2 和生效规则逐档匹配，将回报送回同一 Writer。

## 验收条件

- [ ] 两个来源使用同一可核对的接收顺序，实时规则、盘口、健康变化与原始捕获引用能经正式入口提交。环境、Venue、Instrument、规则版本与仿真账户路由可追溯，范围可以配置，恢复保持来源边界和顺序。
- [ ] 用实时双腿实际盘口驱动已启用策略。核对订单的策略输入与模拟到达时用于撮合的盘口，以及数量、限价和逐档消耗。IOC 部分成交、无成交和余量撤销可反映在规范订单终态，无法证明的深度不产生成交。
- [ ] 盘口过期、断线、序号缺口或规则变化时阻止依赖失效行情的新撮合。恢复后以有效的新证据重新准入，同一份流动性预算不能在同一撮合范围重复分配。
- [ ] 成交回报进入隔离 OMS、持仓和账本，能够按 OrderCommand 关联各 Fill、费用、行情引用和 Writer 屏障。没有可用输入时可查询等待或拒绝原因。此切片可使用已配置的兼容运行范围验证，最终远程验收路线由统计与白名单确定。

## 运行入口

在已配置的隔离 Engine 和 Gateway 状态目录放置相同的 `run-manifest.json`，选用
`execution_model="live_book_ioc_v1"`。设置 `max_book_age_ns`，并在 `public_books` 配置两条生产公共行情，
每条包含 `venue`、`symbol`、`instrument`、`version`、`stream`、`tick`、`lot`、`minimum_lots`
及适用的 `minimum_notional_atoms`。Engine 启动时核对正式账本使用的价格和数量单位。
现有策略 Host 和白名单继续生效。此模式从提交日志恢复，`engine.json` 无需配置历史单源
`recovery_sources`。重启后的可撮合盘口来自新会话。

正式 Linux role 的可信 supervisor 使用 `python/shadow_market_relay.py`，传入 `--engine`、
`--gateway`、`--worker`（`ringwin-scanner-market`）、`--raw-directory` 和 `--public-books`。
公开行情配置是两个 scanner worker 配置的 JSON 数组，分别绑定 OKX 和 Hyperliquid 的实际
品种、元数据和规则。relay 将两条连接的包放入同一接收队列，原始帧按捕获会话存档，
规范事件经正式 Engine 提交。启动 supervisor 前创建原始捕获目录。

撮合模型使用 Gateway 处理订单时的最新已提交盘口和实际进程时钟。当前模型支持主动限价
IOC，不另加模拟网络延迟。每个盘口的可用深度由该仿真范围内的命令共享。逐档结果通过
原 Gateway 回写 Writer。Engine 的只读 `shadow_market` 返回盘口准入状态，`shadow_order`
返回 OrderCommand、策略游标、撮合盘口原始引用、逐档成交、费用、账本与提交屏障。

## 验收进度

- 在 WSL 上通过现有 `verify_scanner_shadow_depth.py --recover` 对接 OKX、Hyperliquid 生产公共端点，
  核对 BTC 和 ETH 的双腿真实行情、两源重连及 RawIngress 重放。OKX 增量核对捕获到被跳过更新
  `87007873395` 后的缺口，并在原始捕获序号 `13` 恢复健康快照。
- 留待兼容运行实例复核：以已配置并获授权的真实 StrategyInstance 触发两腿，核对策略盘口、
  撮合盘口、部分成交和撤余量、隔离账本以及重启查询。公共行情捕获证据只覆盖输入和恢复。
