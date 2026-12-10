# Tasks

## 1. 基准查询

- [x] 1.1 在 `demo/scenario/bench/` 写 P1–P6 的成对查询文件（`pN_bare.sql`、`pN_token.sql`），按 design D1 的范围条件。验证：S 档上每对结果的行数与 md5 一致。
- [x] 1.2 在文件头注明角色、令牌与观察点；说明 B5–B8 不纳入的原因。

## 2. 运行脚本

- [x] 2.1 `demo/scenario/bench_identity.sh`：参数为库名与重复次数；依次预热、用 pgbench 计时、执行 EXPLAIN 提取计划特征、核对结果；输出 Markdown 表。验证：S 档上完整跑通。
- [x] 2.2 带令牌的一侧以 `telecom_app` 连接，令牌经 `PGENDUSERTOKEN` 传入，从 `identity/tokens.psql` 读取。验证：脚本中不出现明文令牌。

## 3. M 档测量

- [x] 3.1 用与当前代码一致的构建，在独立集群上生成 M 档（`run.sh M 42`）。验证：`40_verify.sql` 的行数与 `BASELINE.md` 一致。
- [x] 3.2 运行 `bench_identity.sh`，得到 P1–P6 两侧的平均延迟、标准差与计划特征。验证：每对结果一致。

## 4. 文档

- [x] 4.1 `BASELINE.md` 新增“带令牌对照”一节：结果表、原因归纳（遮蔽 / 不并行 / 不走索引）、B5–B8 不纳入的说明；原裸表数字标为 12 月 7 日的构建。
- [x] 4.2 `scenario-design.md`：第 6 节加入对照结果摘要，第 9 节划掉已完成的一项；5 节之后补“NL2SQL 不重复写范围条件”的建议；已知限制加入 claim 谓词不并行、不走索引。
- [x] 4.3 `scenario/README.md`：说明 `bench_identity.sh` 的用法。
- [x] 4.4 `openspec validate --all --strict` 通过。

## Workflow follow-up

- 完成后提交、归档，归档后再提交。本变更不涉及规格。
