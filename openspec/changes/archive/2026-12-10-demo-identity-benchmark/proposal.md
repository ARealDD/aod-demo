# Proposal

## Why

`demo/scenario/BASELINE.md` 的 9 条基准是表属主在不带令牌的连接上测的。按规格，这时属主不受 Data Grant 约束，所以这些数字只是裸表的耗时，不含权限判定的开销。场景说明 `demo/scenario-design.md` 第 9 节把“带令牌连接的基准”列为后续第一项。

在 S 档上的初步实验（2026-12-10）已经看到三个现象，都需要在 M 档上量化：

- 区域经理按组织汇总账单（B2）：裸表 128 ms，走并行与 `org_id` 索引；带令牌 529 ms，谓词 `claim_json('org_path') ? org_id` 引用了 claim，查询不能并行，也用不上索引；
- 分析师的套餐聚合（B9）没有 claim 谓词，带令牌比裸表慢约 10%，来自单元格遮蔽；
- 原基准 B1 带着 `WHERE owner_employee_id = 'e10231'`，以客户经理的令牌执行时返回 0 行：这一列对客户经理不可读，读出为 NULL。带令牌的查询必须按角色改写，不能照搬原 SQL。

## What Changes

- 新增一组成对的基准：每对包含一条裸表查询（表属主、不带令牌、显式写出角色的数据范围）和一条带令牌查询（以该角色的令牌连接、不写范围条件，由 Grant 决定范围）。两条查询应返回相同的结果，脚本同时核对；
- 新增运行脚本：用 `pgbench` 重复执行每条查询、取延迟，并记录计划特征（是否并行、是否用索引、是否有 claim 过滤）；
- 在 M 档上用同一份构建重测裸表与带令牌两组数字，写入 `BASELINE.md`；
- 场景说明第 6、9 节同步更新；新发现的限制（claim 谓词不并行、不走索引；NL2SQL 不应在 SQL 中重复写范围条件）记入文档。

本变更不改变内核行为，不修改规格。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

（无，演示与基准脚本）

## Impact

- 新增：`demo/scenario/bench/`（成对的查询文件）、`demo/scenario/bench_identity.sh`；
- 修改：`demo/scenario/BASELINE.md`、`demo/scenario-design.md`、`demo/scenario/README.md`；
- 运行环境：需要一份 M 档数据，以及与当前代码一致的构建（`install/` 目录的二进制早于 C4/C5，需重新安装或使用构建目录的临时安装）。
