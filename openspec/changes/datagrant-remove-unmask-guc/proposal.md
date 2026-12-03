# Proposal

## Why

`datagrant_unmask_quals` 是条件改写最初上线时的临时开关，当初约定"后面再删"。改写本身是结果保持的（需求"优化不改变结果"），不需要保留关闭路径；保留它意味着代码里始终有两套执行路径，测试也要依赖一个对用户可见、但规格并不承诺的会话参数。

## What Changes

- **BREAKING**：删除会话参数 `datagrant_unmask_quals`；设置它会报 `unrecognized configuration parameter`。条件改写和规划器中的拍平改写无条件生效。
- 回归测试去掉 `SET/RESET datagrant_unmask_quals` 与 `dg_same` 两态比对，改为直接断言每条查询的固定期望输出。
- 规格删除"条件改写的开关"需求；"优化不改变结果"的场景改为以回归测试中的固定期望输出为准。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

- `data-grant`：删除"条件改写的开关"；调整"优化不改变结果"的验证场景。

## Impact

- 代码：`src/backend/utils/misc/guc_tables.c`（GUC 条目）、`src/backend/rewrite/rewriteDataGrant.c`（变量与两处判断）、`src/include/rewrite/rewriteDataGrant.h`（声明）。
- 测试：`src/test/regress/sql/datagrant.sql` 与期望输出。
- 运行行为：改写始终生效，查询结果不变。
