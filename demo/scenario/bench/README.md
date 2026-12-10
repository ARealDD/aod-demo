# 带令牌对照基准

`bench_identity.sh` 有两套：`pairs`（P1–P6）与 `masking`（M1–M6）。

## pairs：带令牌与裸表

每个配对两条查询，返回相同的结果：

- `pN_bare.sql`：表属主不带令牌执行。按规格，无上下文时属主不受 Data Grant 约束，所以这是裸表耗时；查询中显式写出该角色的数据范围；
- `pN_token.sql`：以登录账号 `telecom_app` 连接，提交该角色的最终用户令牌执行。查询中不写范围条件，范围由 Grant 决定。

| 配对 | 角色（令牌） | 查询 | 范围来源（带令牌） | 观察 |
|---|---|---|---|---|
| P1 | 王建国 `e10231`，`dr_sales` | 本人名下月用量，按月汇总（原 B1） | `owner_employee_id = claim_text('sub')` | claim 等值谓词能否走索引 |
| P2 | 李国强 `e10005`，`dr_manager` | 江海市账单按月汇总（原 B2） | `claim_json('org_path') ? org_id` | 失去并行、用不上索引 |
| P3 | 李国强 `e10005`，`dr_manager` | 江海市月用量与收入按月汇总（新增） | 同上 | 大表聚合 |
| P4 | 赵磊 `e10031`，`dr_risk` | 江北网格客户—订购—账单关联（原 B3） | 无行谓词 | 只有遮蔽开销 |
| P5 | 赵磊 `e10031`，`dr_risk` | 工单内容包含“断网”（原 B4） | 无行谓词 | 长文本扫描加遮蔽 |
| P6 | 林悦 `e10042`，`dr_analyst` | 各类套餐 ARPU 与用量（原 B9） | 无行谓词 | 大表关联聚合的遮蔽开销 |

带令牌的查询不能照搬原基准的 SQL：原 B1 带有 `WHERE owner_employee_id = 'e10231'`，而客户经理在 `usage_monthly` 上读不到这一列，条件读到的是 NULL，结果为 0 行。P4 原 B3 按 `segment` 分组，风控读不到 `segment`，改为按 `value_tier` 分组。

原基准中没有纳入的四条：

| 原基准 | 原因 |
|---|---|
| B5 `customer.profile` 过滤 | 没有任何角色可读 `profile`，带令牌时恒为 0 |
| B6 `customer.tags` 过滤 | 没有任何角色可读 `tags`，带令牌时恒为 0 |
| B7 旧系统文本日期 | `legacy.bill_import` 不受管，登录账号没有它的权限 |
| B8 宽表 | `customer_wide` 没有 Grant，带令牌时为 0 行 |

## masking：单元格遮蔽的开销

前 8 个角色在每张表上只有一条 Grant：列清单内的列在所有可见行上都可读，改写时原样输出；列清单外的列替换为常量 NULL。所以 `pairs` 测不到遮蔽表达式的开销。`masking` 使用三个单元格级角色（同一列只在部分行上可读，读出时包成 `CASE WHEN 谓词 THEN 列 END`），谓词只引用表列，不引用 claim。

每项三条查询：

- `mN_raw.sql`：表属主执行同一条 SQL，不遮蔽。结果与带令牌不同，看“受保护与否”的总差；
- `mN_hand.sql`：表属主手写行过滤与 `CASE`，结果与带令牌相同，用来区分遮蔽机制本身的开销与内核改写带来的计划差异；
- `mN_token.sql`：以角色的令牌执行。

| 编号 | 角色（令牌） | 测什么 |
|---|---|---|
| M1a / M1b / M1c | 星联网优 `v10001`，`dr_netopt` | `usage_event` 上只有行过滤 / 1 个遮蔽列 / 3 个遮蔽列 |
| M2a / M2b / M2c | 郑洁 `a10001`，`dr_audit` | `bill.amount` 的遮蔽条件由 1 / 3 / 6 条 Grant 的谓词 OR 组成 |
| M3a / M3b | 郑洁 | 遮蔽列上的非 leakproof 条件：`LIKE` 前缀、`IS NULL` |
| M4a / M4b | 郑洁 / 孙婷 `q10001`，`dr_qa` | 遮蔽列上的 leakproof 条件：等值、范围 |
| M5 | 孙婷 | 按遮蔽列排序取前 10 |
| M6a / M6b | 孙婷 | 判别函数 `is_column_authorized` 在 WHERE / SELECT 中 |

M2 的永久配置是 3 条城市 Grant。`m2a_pre.sql`、`m2b_pre.sql`、`m2c_pre.sql` 分别设为 1、3、6 条，`masking_post.sql` 恢复为 3 条，由脚本自动执行。

M5 的原始一侧写 `ORDER BY opened_at DESC LIMIT 10`，带令牌一侧必须写 `DESC NULLS LAST`：遮蔽后的行在排序键上为 NULL，`DESC` 默认 NULL 在前。

运行方式见上一级目录的 `bench_identity.sh` 与 `README.md`。
