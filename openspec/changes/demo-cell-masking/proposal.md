# Proposal

## Why

带令牌对照基准（`demo-identity-benchmark`）显示，没有行谓词的配对两侧持平，“单元格遮蔽本身的开销测不出来”。原因是演示里每个角色在每张表上只有一条 Grant：列清单内的列在所有可见行上都可读，改写时原样输出；列清单外的列直接替换为常量 NULL。遮蔽表达式 `CASE WHEN 谓词 THEN 列 END` 从未出现。

这同时说明演示只展示了“行级 + 列级”，没有一个真正的**单元格级**例子——同一列在一些行上可读、在另一些行上不可读。

2026-12-10 在 M 档上用临时 Grant 做的实验看到：

- 遮蔽列上的 `LIKE` 前缀：裸表走索引 1.9 ms，带令牌退化为顺序扫描 59 ms（`LIKE` 不是 leakproof，条件不能改写回原列）；
- 遮蔽列上的等值比较：改写回原列后仍走索引，两侧持平；
- 单个简单 `CASE` 的求和被测量波动掩盖，多列遮蔽约 +16% 但标准差很大，需要更多重复；
- 按遮蔽列 `ORDER BY … DESC LIMIT 10`：遮蔽后的行在排序键上为 NULL，`DESC` 默认 NULL 在前，返回的会是被遮蔽的行，不报错。

## What Changes

- **演示新增 3 个具有单元格级权限的数据角色**（永久加入）：网络优化外包 `dr_netopt`（`usage_event`）、投诉质检 `dr_qa`（`ticket`）、区域稽核 `dr_audit`（`customer`、`bill`）。每个角色在同一张表上有多条列清单与谓词不同的 Grant，谓词不引用 claim。
- **令牌并入现有身份清单**：`identities.txt` 新增 3 人，用 `identity_test issue` 重新签发。工具每次生成新的签名密钥，所以 `jwks.json` 与全部 11 张令牌一起更新。
- **问题库新增 Q13–Q15**，演示部分可读列的读出、`is_column_authorized`、聚合与排序的表现。
- **遮蔽基准 M1–M6**：逐行 `CASE` 的计算、谓词条数、非 leakproof 运算失去索引、leakproof 运算保留索引、排序取前 N、判别函数。每项对照“表属主执行同一 SQL（原始）”与“表属主手写等价遮蔽（手写等价）”。
- 文档同步：`BASELINE.md`、`scenario-design.md`、场景 README、`HANDOVER-agent-oauth.md` 中的角色数量与人物。

本变更不改变内核行为，不修改规格。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

（无，演示数据、权限与基准脚本）

## Impact

- 修改：`demo/scenario/permissions.sql`、`60_scenarios.sql`、`identity/identities.txt`、`identity/jwks.json`、`identity/tokens.psql`、`bench_identity.sh`、`BASELINE.md`、`README.md`、`bench/README.md`、`demo/scenario-design.md`、`HANDOVER-agent-oauth.md`；
- 新增：`demo/scenario/bench/` 下的 M1–M6 查询文件；
- 已签发的演示令牌全部失效，使用演示场景的环境需要拉取新的 `tokens.psql` 与 `jwks.json`，并重新执行 `permissions.sql`（重新登记公钥文件不需要，路径不变）；
- 运行环境：需要 M 档数据；M1、M2 每条重复 30 次，完整跑一遍约 30–40 分钟。
