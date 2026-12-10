# Tasks

## 1. 角色与令牌

- [x] 1.1 `permissions.sql`：新增数据角色 `dr_netopt`、`dr_qa`、`dr_audit` 与 design D1 的 10 条 Grant。验证：在 S 档上重跑无报错，`pg_data_grants` 中 11 个角色、56 条 Grant。
- [x] 1.2 `identity/identities.txt` 追加 `v10001`、`q10001`、`a10001`，用 `identity_test issue` 重新签发 `jwks.json` 与 `tokens.psql`。验证：11 个人员的令牌都能建立上下文，`pg_context_info()` 主体与角色正确。

## 2. 问题库

- [x] 2.1 `60_scenarios.sql` 新增 Q13–Q15（design D3）。验证：S 档上结果符合预期，包括 Q14 两种排序写法的差别。

## 3. 遮蔽基准

- [x] 3.1 `bench/` 下写 M1–M6 的 `mN_raw.sql`、`mN_hand.sql`、`mN_token.sql`，M2 的 `_pre.sql` 与 `masking_post.sql`。验证：每项“手写等价”与“带令牌”结果一致。
- [x] 3.2 `bench_identity.sh` 增加套件参数与 `masking` 套件（design D6），失败时也恢复 M2 的 Grant。验证：S 档上跑通；跑完后 `dr_audit` 在 `bill` 上仍是 3 条城市 Grant。
- [x] 3.3 M 档上运行 `masking` 套件，并用新令牌重跑 `pairs` 套件确认不受影响。验证：结果一致性全部为“是”。

## 4. 文档

- [x] 4.1 `BASELINE.md` 新增“单元格遮蔽”一节：结果表与归纳（逐行 CASE、谓词条数、索引、排序、判别函数）。
- [x] 4.2 `scenario-design.md`：人物与令牌表、权限矩阵、设计意图、Q13–Q15 结果、6.2 遮蔽基准摘要、5.2 NL2SQL 建议（按遮蔽列排序须 `NULLS LAST`）、第 7 节“单元格遮蔽”一行改为部分可读的例子、角色与 Grant 数量。
- [x] 4.3 `scenario/README.md`、`bench/README.md`、`HANDOVER-agent-oauth.md`：人物表、角色数量、套件用法、令牌已重新签发的说明。
- [x] 4.4 `openspec validate --all --strict` 通过。

## Workflow follow-up

- 完成后提交、归档，归档后再提交。本变更不涉及规格。
