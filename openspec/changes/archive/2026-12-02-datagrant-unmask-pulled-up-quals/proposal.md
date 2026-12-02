# Proposal

## Why

见 [datagrant-unmask-not-insubquery 的 proposal](../archive/2026-12-01-datagrant-unmask-not-insubquery/proposal.md) — Why，以及"条件改写回原列"的既有能力。

遮蔽列上 strict + leakproof 的比较，在直接查询基表时能改写回原列、使用索引（OPT-2），`NOT` 与 `IN (子查询)` 也已覆盖（OPT-4）。但经 security_invoker 视图、FROM 子查询、CTE 访问时仍然走不了索引。原因是遮蔽发生在子查询这一层，输出列变成 `CASE WHEN V THEN c ELSE NULL END`；外层条件引用的是这个输出列，改写器在重写阶段看不出它对应哪张表的哪一列。规划器随后把子查询拍平，条件变成基表上的 `CASE WHEN V THEN c END = k`，但此时已经过了重写阶段。视图与 ORM 生成的子查询都很常见，这一项影响较大。

## What Changes

- 在规划器拍平子查询之后，对拍平得到的条件再识别并改写一次：形如 `p(CASE WHEN V THEN c ELSE NULL END, …)` 的 strict + leakproof 运算，改写为 `V AND p(c, …)`，使 c 上的索引（或 hash / merge join）可用；位于 `NOT` 之下时改写为 `V AND NOT p(c, …)`，与 OPT-4 一致。
- 覆盖 security_invoker 视图、FROM 子查询、会被内联的 CTE——它们拍平后产生相同的条件形状，由同一处改写统一处理。
- 仅作用于 WHERE、JOIN ON 中只经过 AND / OR / NOT 的位置（"是否为真"语义成立之处）。
- 复用会话参数 `datagrant_unmask_quals`：关闭后这部分改写也不生效，结果与安全语义不变。
- 不改写的情况（物化或递归 CTE、经过表达式包裹的输出列等）继续先遮蔽、再比较，归入"已知限制"。

本次不改变任何查询返回的行、值、影响行数或报错；不引入新的登记语法或函数。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

- `data-grant`: 扩展"条件改写回原列"，使其在经视图、FROM 子查询、可内联 CTE 访问时同样生效；相应收窄"不改写的条件"中关于这类输出列的表述；"优化不改变结果"的覆盖场景补入这几类访问方式。

## Impact

- 代码：规划器在 `pull_up_subqueries` 之后新增一处条件改写（约在 `subquery_planner` 流程内），与重写器 `rewriteDataGrant.c` 中既有的 `CASE WHEN V THEN c END` 识别逻辑对应，但作用在拍平后的分析树上。不涉及系统表、登记函数、重写器挂接点。
- 测试：`src/test/regress/sql/datagrant.sql` 增补视图、FROM 子查询、CTE 用例，沿用开关两态逐条比对，并用 EXPLAIN 展示索引使用。
- 规格：`openspec/specs/data-grant/spec.md` 中"条件改写回原列""不改写的条件""优化不改变结果"三条需求。
- 运行行为：仅影响受限用户经上述访问方式的查询计划（由全表扫描变为可用索引），对外可见结果不变。
