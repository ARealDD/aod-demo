# Proposal

## Why

Data Grant 已经能把遮蔽列上 strict 且 leakproof 的比较改写回原列（`p(m(c)) → V_c AND p(c)`），让受限用户也能用上索引。但这套改写目前只在 WHERE、JOIN ON 中经过 AND / OR 的位置生效。两类很常见的写法还落在改写范围之外，受限用户只能全表扫描：

- `NOT` 之下的比较，例如 `NOT (email <> 'u42@x.com')`（表属主会被规划器化简成 `email = …` 并走索引）；
- `IN (子查询)`，例如 `email IN (SELECT email FROM ref)`。

这两类都在重写器的同一层（不涉及视图、FROM 子查询、CTE 的输出列），补全后无需改动规划器即可使用索引，结果不变。

## What Changes

- 条件改写扩展到 `NOT` 之下：当 `NOT` 的直接子节点是可改写的 strict + leakproof 运算（参数直接是部分可读列）时，改写为 `V_c AND NOT p(c)`。此形式与现有的 `V_c AND p(c)` 不同——V_c 必须留在 `NOT` 外层，否则 V_c 为假的行会被错误选中。
- 条件改写扩展到 `IN (子查询)`（`ANY` 形式的子链接）的 `testexpr`：对 `testexpr` 中形如 `p(m(c), …)` 的比较按既有规则改写。`<> ALL(子查询)` 等 `ALL` 形式不在此列。
- 相应更新"不改写的条件"需求：从其中移除"`IN (子查询)` 中的比较"和"`NOT` 之下的条件"；仍保留"引用视图、FROM 子查询、CTE 的输出列"（这类根因在规划器，不在本次范围）。
- 会话参数 `datagrant_unmask_quals` 对新增的两类改写同样适用；关闭后结果与安全语义不变。

本次不改动规划器，不改变任何查询返回的行、值、影响行数或报错；不引入新的登记语法或函数。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

- `data-grant`: 扩展"条件改写回原列"的适用位置，纳入 `NOT` 之下的比较与 `IN (子查询)` 的 testexpr；相应收窄"不改写的条件"；"优化不改变结果"的覆盖场景补入这两类。

## Impact

- 代码：`src/backend/rewrite/rewriteDataGrant.c`，集中在 `mutate_qual`（遍历扩展到 `NOT` 与 `SubLink`）与 `unmask_operator`（NOT 形式的改写）。不涉及系统表、登记函数、规划器。
- 测试：`src/test/regress/sql/datagrant.sql` 增补用例，沿用开关两态逐条比对的辅助函数，并用 EXPLAIN 展示索引使用。
- 规格：`openspec/specs/data-grant/spec.md` 中"条件改写回原列""不改写的条件""优化不改变结果"三条需求。
- 运行行为：仅影响受限用户上述两类查询的执行计划（由全表扫描变为可用索引），对外可见的结果不变。
