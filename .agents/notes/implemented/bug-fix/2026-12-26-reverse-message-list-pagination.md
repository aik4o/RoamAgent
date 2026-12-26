# Agent Note: 聊天消息反向分页列表与防级联加载

Status: implemented

## Problem

在手机端查看长会话并上拉加载更早历史消息时，旧版正向 `ListView` 存在两个严重交互缺陷：其一，顶部插入历史消息后列表内容高度突增，导致视图位置突然跳到底部或错位，打断阅读；其二，滚动监听在惯性滑动阶段连续多次触发 `loadOlderMessages`，引发重复分页请求与剧烈抖动。

## Decision

在 [`apps/android/lib/screens/workspace_home_screen.dart`](../../../../apps/android/lib/screens/workspace_home_screen.dart) 中将聊天消息列表改为 `ListView.builder(reverse: true)` 锚定底部最新消息，并引入两层触发保护：

- **单次武装机制（`_olderLoadArmed`）**：仅当滚动到顶部阈值（`extentAfter <= 80`）且已武装时触发一次分页加载，触发后立即解除武装，必须回滚离开顶部区域（`extentAfter > 180`）才重新武装。
- **900ms 冷却时间（`_lastOlderLoadAt`）**：防止惯性回弹或列表重绘在短时间内重复拉取。
- 同步移除聊天区原有的下拉 `RefreshIndicator` 箭头，避免与“查看更早历史”手势冲突；同时在列表顶部显式展示当前已加载条数、是否有更多历史以及加载中状态。

## Alternatives considered

- **正向 `ListView` + 手动计算 `maxScrollExtent` 差值补偿 `jumpTo`**：由于 Markdown 卡片、代码块和可折叠工具卡片高度动态变化，首帧无法准确获知插入项的渲染高度，手动补偿极易出现闪跳或滚过头。
- **纯点击“加载更多”按钮取消自动滚动加载**：彻底消除误触发但单手翻阅长会话体验繁琐；反向列表配合武装/冷却机制兼顾了顺滑自动加载与手动按钮兜底。

## Consequences

- **收益**：加载更早历史消息时，用户正在阅读的当前位置保持纹丝不动，且单次滑动最多触发一页拉取，彻底消除跳底与雪崩请求。
- **代价**：消息数组索引与 `ListView` 渲染下标呈倒序映射，且新消息到达时的“跳到底部”对应 `scroll.jumpTo(0)`，维护列表项定位逻辑时需注意坐标方向。
