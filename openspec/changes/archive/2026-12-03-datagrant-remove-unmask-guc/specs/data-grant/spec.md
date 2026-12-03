# Spec Delta

## REMOVED Requirements

### Requirement: 优化不改变结果
**Reason**: 该需求的场景以已删除的会话参数 `datagrant_unmask_quals` 的开关两态为前提；随开关删除，以新名称"优化不改变查询结果"重新表述。

**Migration**: 行为不变；验证方式改为回归测试中固定的期望输出，见需求"优化不改变查询结果"。

## ADDED Requirements

### Requirement: 优化不改变查询结果
所有优化对任何查询、任何用户返回的行、值、影响行数和报错 SHALL 与不优化时完全相同。

#### Scenario: 改写后的查询返回固定的期望结果
- **WHEN** 回归测试执行需求"条件改写回原列"各场景中的查询
- **THEN** 每条查询的返回结果与该查询固定的期望输出相同；这些期望值在改写上线时已与未改写时逐一核对，之后保持不变

## REMOVED Requirements

### Requirement: 条件改写的开关
**Reason**: 条件改写始终生效；开关是临时的，已不再需要，且规格不承诺可关闭。

**Migration**: 删除脚本中的 `SET datagrant_unmask_quals` / `RESET datagrant_unmask_quals`，设置该参数会报 `unrecognized configuration parameter`。
