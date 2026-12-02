# Design

## Context

见 proposal.md — Why。既有的 OPT-2 / OPT-4 改写在重写器 `rewriteDataGrant.c` 中完成，发生在 `fireRIRrules`，早于规划器。遮蔽把列引用替换为 `CASE WHEN V_c THEN c ELSE NULL END`（`mask_column_var`）。直接查基表时，比较的参数就是这个 CASE 所在层的列，重写器能定位到表列并改写回原列。

经 security_invoker 视图、FROM 子查询、CTE 访问时，遮蔽发生在子查询层，输出列是上述 CASE；外层比较引用的是子查询的输出列，重写阶段无法得知它对应哪张表哪一列。规划器 `pull_up_subqueries` 把子查询拍平后，比较变成基表上的 `p(CASE WHEN V_c THEN c ELSE NULL END, …) op k`——V_c 与 c 都已落在同一基表上（实测：`CASE WHEN (dg_t.x > 0) THEN dg_t.b END = 'b1'`）。此时重写阶段已过。security_invoker 视图、FROM 子查询、可内联 CTE 拍平后产生相同的条件形状。

## Goals / Non-Goals

**Goals:**
- 在规划器拍平子查询之后，把拍平得到的 `p(CASE WHEN V_c THEN c ELSE NULL END, …)` 改写为 `V_c AND p(c, …)`；位于 `NOT` 之下时改写为 `V_c AND NOT p(c, …)`，与 OPT-4 一致。
- 统一覆盖 security_invoker 视图、FROM 子查询、会被内联的普通 CTE。
- 复用 `datagrant_unmask_quals` 开关与开关两态逐条比对验证。

**Non-Goals:**
- 不处理物化 / 递归 CTE（`AS MATERIALIZED`、递归、因多次引用而物化）——它们不被拍平，CASE 留在 CTE 扫描内部，需另一套机制，列入已知限制。
- 不改动重写器既有挂接点、系统表、登记函数。
- 不改写用户自己书写的、与遮蔽无关的 CASE 表达式。

## Decisions

### D1：改写只作用于受保护关系上的遮蔽 CASE（实现 1A，不改核心节点）

要点是只改写 Data Grant 产生的 CASE，不碰用户手写的同形 CASE。实现方式：规划器 pass 遇到 `p(CASE …)` 候选时，取出 CASE 的 THEN 分支的 Var，确认它属于一个启用了 Data Grant 的基表，且该 CASE 的结构与该列按当前生效 Grant 应得的遮蔽（V_c 与 THEN/ELSE 形状）一致。一致才改写。这把改写严格绑定到实际授权状态，而非自由的节点形状。

**备选（否决）**：
- 纯结构匹配、不校验授权状态（1B）——会顺带改写用户手写的 `CASE WHEN … THEN col ELSE NULL END`，实质变成一个作用于所有查询的通用规划器优化，影响面与证明成本都更大。
- 给 `CaseExpr` 增设标记字段——该节点会被序列化进存储的视图与规则（pg_rewrite），footprint 过宽，与"风险面最小"相悖。

### D2：挂接点在 pull_up_subqueries 之后、条件分配之前

在 `subquery_planner` 流程中，`pull_up_subqueries` 完成拍平后、jointree 条件被转成 RestrictInfo 之前，遍历拍平后的 jointree 条件（`FromExpr`、`JoinExpr` 的 quals），对其中只经过 AND / OR / NOT 的位置施加 D1 的改写。复用与 OPT-2 / OPT-4 相同的变换形状。只在 `datagrant_unmask_quals` 开启时运行。

**备选（否决）**：在 `pull_up_simple_subquery` 拍平那一步顺带改写——那一步尚未把外层比较与被拍平的输出列拼到一起，形状未定型；拍平完成后统一处理更简单、覆盖面一致。

### D3：NOT 的形式与 OPT-4 一致

`NOT p(CASE …)` 改写为 `V_c AND NOT p(c)`，V_c 留在 NOT 之外。理由同 OPT-4：V_c 为假时遮蔽版 `NOT p(NULL)=NULL`（不选中），改写版 `false AND …`（不选中）；若把 V_c 折进 NOT 内会错误选中 V_c 为假的行。

### D4：安全前提不变

仅对 strict + leakproof 的运算 p 改写，使规划器可在判断 V_c 之前先在原值上求 p；p 的其他参数仍为遮蔽后的值，只有 p 本身接触原值。与 OPT-2 相同。

## Risks / Trade-offs

- [改写了用户手写的无关 CASE，改变其求值] → D1 校验 THEN 分支的 Var 属于启用 Data Grant 的基表且结构与该列应得遮蔽一致；加对照用例：对无 Data Grant 的表上手写同形 CASE 不改写。
- [拍平后 V_c 与 c 的关系判断错误导致行集改变] → V_c 与 c 拍平后同在一个基表上；用视图 / 子查询 / CTE 三种入口、含 V_c 为真 / 假 / NULL 的行做开关两态逐条比对。
- [与 OPT-2 / OPT-4 重复改写或相互干扰] → 重写器已改写的（直接查基表）此时 CASE 已不在条件中，规划器 pass 只会遇到未改写的拍平条件；加既含直接访问又含子查询访问的混合用例验证。
- [选择率估计、按索引先访问不可读行] → 与既有 OPT-2 相同，已在规格"已知限制"，不新增承诺。

## Migration Plan

纯内核规划器逻辑扩展，无数据迁移。`datagrant_unmask_quals` 关闭即回到改写前行为，可作为回退开关。
