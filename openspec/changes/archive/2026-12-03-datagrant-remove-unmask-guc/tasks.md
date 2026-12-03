# Tasks

## 1. 删除开关

- [x] 1.1 删除 `guc_tables.c` 中的 `datagrant_unmask_quals` 条目、`rewriteDataGrant.c` 中的变量与两处判断、头文件的声明。验证：`pg.sh rebuild` 通过；`SHOW datagrant_unmask_quals` 报未知参数；`SELECT id FROM dg_t WHERE b = 'b1'` 在 `enable_seqscan = off` 下仍为 `Index Cond: (b = 'b1')`。

## 2. 测试

- [x] 2.1 删除 `dg_same` 辅助函数与所有 `SET/RESET datagrant_unmask_quals`，把 `SELECT dg_same($$Q$$)` 改为直接执行 `Q`；更新期望输出。验证：`datagrant` 回归通过，且结果与删除前一致。

## 3. 规格与集成校验

- [x] 3.1 删除规格需求"条件改写的开关"；改写"优化不改变结果"的场景。验证：`openspec validate --all --strict` 通过。
- [x] 3.2 跑 PG 全量回归，确认全部通过。验证：无 `regression.diffs`。

## Workflow follow-up

- 全量回归通过后提交、`/opsx:archive` 归档，归档后再提交。
