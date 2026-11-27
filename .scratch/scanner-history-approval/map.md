# 从扫描历史确认策略配对

Status: closed

## Destination

SystemOwner 在现有 Web 控制面按最近 24 小时、7 天或 15 天复盘跨所机会，由前端汇总币种排名，选定配对后一次确认加入策略白名单。StrategyInstance 按当前市场与策略条件决定何时开仓。

## Definition of done

15 天历史可跨扫描服务重启查询，前端完成所选区间的汇总。历史确认沿用核心 Writer 的 PairTradingAuthorization，已批准路线在当前机会缺失时等待，在符合既有策略和交易准入条件时方可进入开仓流程。

## Rules

按 Frontier 认领。以现有 OwnerSession Web、核心 Writer 和 StrategyHost 的可观察行为核对完成条件。本规格遵循仓库约定，不新增单元测试或测试用例。

## Route

需求与完成口径见[原规格](issues/01-history-ranking-and-approval.md)。实施按下列两张票推进。

| 票据 | 直接阻塞票 |
|---|---|
| [01 从 15 天历史明细查看币种排名](issues/01-history-ranking.md) | 无 |
| [02 从历史确认配对，策略等待当前机会](issues/02-historical-pair-approval.md) | [01 从 15 天历史明细查看币种排名](issues/01-history-ranking.md) |

## Frontier

当前无待处理工单。

## Decisions so far

- 首版保留最近 15 天机会事件，时间选项为最近 24 小时、7 天、15 天。
- 服务端持久化和分页提供明细，前端完成整个所选区间的排名。
- 机会事件和覆盖记录使用 Python 标准库 SQLite 持久化，复用认证 Web 历史入口，按固定查询窗口及事件开始时间和身份做游标分页。具体边界见 [01](issues/01-history-ranking.md#持久化与分页决策)。
- SystemOwner 只确认一次白名单。历史负责提供选线依据，当前市场与策略评估负责产生开仓机会。
- 本图接续[跨所价差套利从扫描到交易](../cross-venue-arbitrage-workflow/map.md)的既有能力。

- [历史排名](issues/01-history-ranking.md) 和 [历史批准](issues/02-historical-pair-approval.md) 已完成定向离线验收，记录了跨重启历史、认证确认和双 IOC 开平仓证据。

## Not yet specified

Windows 离线验收已确认 Python 3.9.18 可用 SQLite 3.41.2。目标部署 15 天实际事件量下的磁盘占用、分页耗时及前端取数耗时仍待量测。

## Out of scope

自动加名单、扩大保留期、按任意日期查询、改变策略开仓条件或实盘交易授权。
