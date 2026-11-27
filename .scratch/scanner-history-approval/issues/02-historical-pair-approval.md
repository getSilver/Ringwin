# 02 从历史确认配对，策略等待当前机会

Type: task
Status: resolved
Assignee:
Blocked by: [01 从 15 天历史明细查看币种排名](01-history-ranking.md)
Parent: [模块地图](../map.md) · [原规格](01-history-ranking-and-approval.md)

## Question

SystemOwner 如何一次确认历史配对，让获准的 StrategyInstance 等到当前机会满足策略条件再开仓？

## What to build

从历史配对选择贯通到核心 Writer 持久批准，再到 StrategyInstance 对当前机会的评估与既有开仓准入。历史入口可用后移除实时机会列表和实时批准入口。

## 验收条件

- [x] SystemOwner 在扫描运行、暂停或停止时，均可从保留期内的历史选择配对和目标策略，并一次确认。核心按当前部署解析并确认所选双腿、方向、执行模式、StrategyInstance 和 VirtualPortfolio 对应的 PairTradingAuthorization。
- [x] Web 展示核心回执，既有回执查询与撤销路径可用。历史批准提交时无需等待机会重现。
- [x] 策略依赖批准关联评估交付时，已批准路线可取得针对当前配对的新鲜评估。当前机会缺失、过期或未达既有策略条件时继续等待，历史价格、数量和时间引用仅用于复盘。
- [x] 出现符合策略条件的当前机会后，已批准路线无需再次人工确认即可进入既有开仓流程，并接受交易启用、风险、Writer 准入及 Gateway 发送资格检查。

## Answer

- 认证 Web 停扫后按留存事件身份确认。合成 Demo × Testnet 夹具验证 Writer 仅接受选定策略、组合及两腿，保持原身份回执查询、跨 Web 重启核对和撤销。
- 双 IOC 定向联合验收中，批准 98765 提交到 Writer 屏障 78。StrategyHost 在开仓决策时重读当前评估，缺失、过期、费率版本变化和缺腿时保持零订单。符合条件的评估产生首意图 7，模拟 Gateway 完成双腿开平仓。清空当前评估后已有周期仍能减仓。
- 同一夹具的 IOC 查询定向验收通过。Host 重启后以原周期 7 和原意图 8 发出未决订单查询，Writer 保留两笔原订单。
- 部署 Web 的批准入口要求历史事件身份。Web 先保存待确认请求，重启后按原身份向 Writer 核对回执并恢复评估交付。认证定向用例重现了 Writer 已提交、Web 仅保留待确认请求的状态。
- 仍在扫描范围内、双腿盘口新鲜的已批准配对在现有评估额度内轮转优先。当前评估交付独立于历史批次落盘结果。
