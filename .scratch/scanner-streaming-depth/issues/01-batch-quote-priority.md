# 01 用批量报价更新重点路线

Type: task
Status: resolved
Assignee:
Blocked by: 无
Parent: [模块地图](../map.md)

## Question

怎样从已发现的路线中挑出值得持续取深度的路线？

## What to build

复用 OKX 批量 ticker 与 Hyperliquid allMids，为两腿报价有效的路线更新跟踪优先级。

## 完成条件

- [x] 记录报价变化前后的重点集合，说明入选、升降和退出原因。
- [x] 一腿缺报或过期时更新排序和状态。仅有粗筛证据的机会显示待深度确认，批准入口拒绝该机会。

## Answer

扫描按行情来源每 2 秒刷新 OKX 批量买卖报价和 Hyperliquid allMids。粗筛报价有效期为 5 秒，OKX 使用 ticker 源时间，allMids 使用本地接收时间。按扫描器支持的交易方向计算正价差，取前 8 条作为重点路线。已有轮询每轮优先尝试重点路线，其余路线继续轮转。双腿深度评估沿用 5 秒时效和 1 秒采样时差。

当前重点集合见 `market.coverage.quote_priority`，路线状态附带排名与原因。`operations` 历史中的 `quote_priority_changed` 保存变化前后的集合及每条路线的排名变化。只有粗筛证据时，正式 Web 候选表显示「待深度确认」并标注报价粗筛价差。批准入口返回 HTTP 400。前端随 RingwinUi 提交 `2b36949` 更新。

离线协议验收使用 10 条已发现路线。初始 TOKEN0 入选，随后 TOKEN1 与 TOKEN2 入选，集合由 `[TOKEN0]` 变为 `[TOKEN0, TOKEN1, TOKEN2]`。报价改变后变为 `[TOKEN2, TOKEN1, TOKEN0]`，历史记录了 TOKEN2 从第 3 升至第 1、TOKEN0 从第 1 降至第 3。TOKEN1 的 OKX 报价缺失、TOKEN0 的 OKX 报价过期后，集合仅保留 TOKEN2。退出事件分别记录 `leg_1_quote_missing` 和 `leg_1_quote_stale`。粗筛候选的归档回放一致，批准请求返回 `current evaluated candidate required: pending_depth`。
