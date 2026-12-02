# Spec Delta

## MODIFIED Requirements

### Requirement: 优化不改变结果
所有优化对任何查询、任何用户返回的行、值、影响行数和报错 SHALL 与不优化时完全相同。

#### Scenario: 开关两种状态下结果一致
- **WHEN** 同一查询分别在 `datagrant_unmask_quals` 开、关时执行，查询涵盖比较、`= ANY(数组)`、AND / OR / NOT 嵌套、`IN (子查询)`、内外连接、子查询对外层的引用，经视图 / FROM 子查询 / CTE 的访问，以及 `IS NULL`、LIKE 等不改写的条件
- **THEN** 两次结果逐条相同

### Requirement: 条件改写回原列
形如 p(…, m(c), …) 的条件 SHALL 改写为 V_c AND p(…, c, …)；当该条件位于 NOT 之下时 SHALL 改写为 V_c AND NOT p(…, c, …)，使 V_c 留在 NOT 之外。改写的目的是使用 c 上的索引或用于 hash / merge join。前提同时满足：p 是运算符（含 `= ANY(数组)`，不含 `<> ALL(数组)`）且其函数为 strict 和 leakproof；p 的参数是部分可读列 c 本身，或是经视图、FROM 子查询、可内联 CTE 访问 c 时得到的遮蔽结果，后者在这些访问展开到基表后识别；p 位于 WHERE 或 JOIN ON 中只经过 AND / OR / NOT 的位置，或位于其中 `IN (子查询)` 的比较内；c 为部分可读列。

#### Scenario: 使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引
- **WHEN** u 执行 `SELECT id FROM dg_t WHERE b = 'b1'`
- **THEN** 计划为 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

#### Scenario: NOT 之下使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引
- **WHEN** u 执行 `SELECT id FROM dg_t WHERE NOT (b <> 'b1')`
- **THEN** 计划为 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

#### Scenario: IN 子查询的比较作用在原列上
- **GIVEN** 示例 A 的表、以及含 b1、b2、zz 的 dg_u
- **WHEN** u 执行 `SELECT id FROM dg_t WHERE b IN (SELECT b FROM dg_u)`
- **THEN** 半连接的连接条件作用在原始列 b 上（例如 `Hash Cond: (dg_t.b = dg_u.b)`），而非遮蔽后的值；列条件 `x > 0` 作为过滤条件保留

#### Scenario: 经 FROM 子查询访问时使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引
- **WHEN** u 执行 `SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b = 'b1'`
- **THEN** 计划为基表上的 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

#### Scenario: 经 security_invoker 视图访问时使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引，并建有 `SELECT * FROM dg_t` 的 security_invoker 视图 dg_v
- **WHEN** u 执行 `SELECT id FROM dg_v WHERE b = 'b1'`
- **THEN** 计划为基表上的 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

#### Scenario: 经可内联 CTE 访问时使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引
- **WHEN** u 执行 `WITH s AS (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1'`
- **THEN** 计划为基表上的 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

### Requirement: 不改写的条件
不满足需求"条件改写回原列"前提的条件 SHALL 保持先遮蔽、再比较，包括：条件本身不支持索引；运算不是 leakproof（numeric 比较、LIKE、正则、列被函数包裹），且 OR 中任一分支属于此类时整个 OR 不改写；结果依赖遮蔽后的值（`IS NULL`、`coalesce`、ORDER BY、GROUP BY、min/max）；条件引用不会展开到基表的访问的输出列（物化或递归 CTE，含 LIMIT 等而不能展开的子查询或视图）；条件中的 CASE 并非由 Data Grant 的遮蔽产生。

#### Scenario: LIKE 不改写
- **WHEN** u 执行 `SELECT id FROM dg_t WHERE b LIKE 'b1%'`
- **THEN** 计划中的条件为 `CASE WHEN (x > 0) THEN b ELSE NULL END ~~ 'b1%'`，不使用 b 上的索引

#### Scenario: 引用子查询输出列不改写
- **WHEN** u 执行 `WITH s AS MATERIALIZED (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1'`
- **THEN** 不使用 b 上的索引，条件仍作用在遮蔽后的值上

#### Scenario: 用户书写的同形 CASE 不改写
- **WHEN** 查询在一张未启用 Data Grant 的表上书写 `CASE WHEN … THEN 列 ELSE NULL END = k` 形式的条件
- **THEN** 该 CASE 不被改写，按原样求值
