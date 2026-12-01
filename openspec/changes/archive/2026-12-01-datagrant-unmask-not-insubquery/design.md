# Design

## Context

见 proposal.md — Why。现有条件改写在 `rewriteDataGrant.c` 中由 `mutate_qual` 入口实现：它只在 `List`、`AND`/`OR` 的 `BoolExpr` 下递归，遇到运算符节点调用 `unmask_operator` 把 `p(m(c)) → V_c AND p(c)`；其余节点一律落到 `datagrant_mutator` 走普通遮蔽。因此 `NOT` 之下的比较、`IN (子查询)` 的 `testexpr` 都没有机会被改写。

改写发生在重写器（`fireRIRrules → ApplyDataGrants`），早于规划器。本次两类目标都位于查询的**同一层、同一条 qual 树内**，在重写器就能定位到对应的表列，不需要等规划器拍平子查询。视图、FROM 子查询、CTE（β 组）的根因在于遮蔽发生在子查询层、外层引用的是输出列，属于规划器阶段的问题，不在本次范围。

安全前提沿用既有做法：只有 strict + leakproof 的运算 p 才改写，使规划器可以在判断 V_c 之前先在原值上求 p；p 的其他参数仍被遮蔽，只有 p 本身接触原值。

## Goals / Non-Goals

**Goals:**
- `NOT` 之下形如 `NOT p(m(c))` 的条件改写为 `V_c AND NOT p(c)`。
- `IN (子查询)`（`ANY` 形式 SubLink）的 `testexpr` 中形如 `p(m(c), …)` 的比较按既有规则改写。
- 复用 `datagrant_unmask_quals` 开关；复用现有的开关两态逐条比对验证手段。

**Non-Goals:**
- 不处理视图、FROM 子查询、CTE 的输出列（β 组，另立变更）。
- 不处理 `ALL` 形式（`<> ALL(子查询)` 等）。
- 不改动规划器、系统表、登记函数、判别函数。

## Decisions

### D1：NOT 的改写形式必须把 V_c 留在外层

朴素做法是把 `NOT` 也纳入 `mutate_qual` 的向下递归，让子节点照常产出 `V_c AND p(c)`，于是整体变成 `NOT (V_c AND p(c))`。**这是错的**：当 V_c 为假时，`NOT (false AND …) = NOT false = true`，本不该选中的行会被选中，违反"优化不改变结果"。

正确形式是 `NOT p(m(c)) → V_c AND NOT p(c)`：
- V_c 为真：等价于 `NOT p(c)`，与遮蔽版 `NOT p(m(c))` 相同；
- V_c 为假：遮蔽版为 `NOT p(NULL) = NOT NULL = NULL`，在 WHERE 中视为不选中；改写版为 `false AND … = false`，同样不选中。

因此 `NOT` 需要专门处理：识别其直接子节点是否为可改写的运算，若是，取出 V_c 与原值比较，组合成 `V_c AND NOT p(c)`。实现上让 `unmask_operator` 支持"外包一层 NOT"的产出，或在 `mutate_qual` 的 `NOT` 分支里调用后再包 NOT 并把 V_c 提到外层。

**备选**：在 `NOT` 分支直接递归 `mutate_qual` —— 已论证不正确，排除。

### D2：IN (子查询) 在 testexpr 上复用 unmask_operator

`x IN (SELECT …)` 在分析树中是 `ANY` 形式的 `SubLink`，其 `testexpr` 是形如 `x = <子查询输出>` 的运算（规划器后续转成半连接）。左参数 `x` 若是部分可读列，就与普通 WHERE 中的比较同构，可直接对 `testexpr` 跑 `unmask_operator`。

在 `mutate_qual` 中识别 `SubLink`：对 `ANY_SUBLINK`（含由 `IN` 生成的）处理 `testexpr`，子查询本身（`subselect`）仍按子查询层级交给 `datagrant_mutator`（它内部的列引用照常遮蔽）。`ALL_SUBLINK`、`EXISTS_SUBLINK` 等不处理。

**备选**：等规划器把半连接建好后再改写 —— 那是规划器阶段，与 β 组同性质，超出本次范围；而 testexpr 在重写器已能看到外层列，无需后移。

### D3：遍历边界——只放宽到 NOT 与 ANY-SubLink 的 testexpr

`mutate_qual` 的"只关心真假"前提只在布尔连接词下成立。本次把放宽范围精确限定为：`NOT`（按 D1 形式），以及 `ANY` 形式 SubLink 的 `testexpr`。其余节点（函数参数、CASE、`IS NULL` 等）仍走普通遮蔽，维持"不改写的条件"需求。

## Risks / Trade-offs

- [NOT 形式写错导致行集改变] → 以 D1 的三值逻辑论证为准，并在回归测试中对含 NOT 的查询做开关两态逐条比对；覆盖 V_c 为真、为假、为 NULL 的行。
- [IN 子查询改写影响相关子查询或多层嵌套的层级（varlevelsup）] → testexpr 中的外层列 varlevelsup 处理沿用 `unmask_operator` 既有逻辑；用相关与非相关、单层与多层嵌套的用例比对结果。
- [误把 ALL 形式或非运算 testexpr 当作可改写] → 仅对 `ANY_SUBLINK` 且 testexpr 为 strict+leakproof 运算时改写，其余保持遮蔽；加对照用例确认 `<> ALL(子查询)` 不改写。
- [统计信息与耗时的细微差别] → 与既有改写相同，已列入规格"已知限制"，不新增承诺。

## Migration Plan

纯内核改写逻辑扩展，无数据迁移。`datagrant_unmask_quals` 关闭即回到改写前行为，可作为回退开关。
