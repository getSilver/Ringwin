# 跨交易所套利动态资金分配

Status: closed

## Destination

已批准路线按两腿实际容量竞争组合资金，并随执行结果调整下一次开仓规模。承接[跨交易所套利工作流](../cross-venue-arbitrage-workflow/map.md)。

## Definition of done

正式策略入口可追溯从核心资金事实、数量档、双腿准入回执到下一机会重算的完整过程。更换为其他受支持资产与标的仅需调整路线配置。

## Rules

使用批准路线和已激活的产品规则解析资产、账户、标的、Venue 与单位。Python 提议数量，核心按[跨账户组 ADR](../../docs/adr/0017-own-cross-account-groups-in-one-decision-domain.md)共同准入并持有预留。

## Route

| 工单 | 直接阻塞 |
|---|---|
| [01 单条套利路线按当前可用资金准入](issues/01-route-funds.md) | 无 |
| [02 资金或深度受限时自动选择较小的双腿规模](issues/02-size-ladder.md) | [01 单条套利路线按当前可用资金准入](issues/01-route-funds.md) |
| [03 按执行结果更新下一机会的预算](issues/03-execution-feedback.md) | [01 单条套利路线按当前可用资金准入](issues/01-route-funds.md) |
| [04 多个币种机会竞争共享资金并逐笔重算](issues/04-shared-capital.md) | [02 资金或深度受限时自动选择较小的双腿规模](issues/02-size-ladder.md)、[03 按执行结果更新下一机会的预算](issues/03-execution-feedback.md) |

## Frontier

无。

## Decisions so far

[01](issues/01-route-funds.md) 已通过正式 StrategyHost 的双 IOC 及两种 Maker 腿序的离线定向验收。现货腿沿用买入开仓、卖出退出，Writer 核对退出库存并持有双腿准入与预留。

[02](issues/02-size-ladder.md) 的策略包资金回调已通过离线正式 Host、Writer 和模拟 Gateway 双 IOC 联测。两腿按配对数量重新估值，开平仓沿用选中档。03 使用已有固定档验证执行反馈，04 汇合两条路径。

[03](issues/03-execution-feedback.md) 已通过正式 StrategyHost 的两种 Maker 腿序离线定向验收。开仓组回执与资金投影使用同一 Writer 游标，后续机会读取当前资金及周期限制。部分成交、撤单迟到成交和未对冲周期继续由核心事实控制可开仓额度。

[04](issues/04-shared-capital.md) 将同批已批准路线的数量档送入既有评分。策略一次提交一笔，明确回执到达后用 Writer 投影重建下一笔的数量档。离线定向回放覆盖跨标的共享账户的缩量、跳过和拒绝后续选。

## Not yet specified

无。

## Out of scope

组合间资金划转、交易所间调拨、修改机会评分及实盘资格认定。
