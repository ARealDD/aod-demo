# 带令牌对照基准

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

运行方式见上一级目录的 `bench_identity.sh`。
