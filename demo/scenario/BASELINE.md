# 生成与性能基线

> 记录时间：2026-12-07，seed=42
> 环境：Windows 11，PostgreSQL 18.6 data grant 分支（assert 构建），
> 共享集群 5433 端口，磁盘写入约 2 MB/s。
> 数字用于对照和回归，不作为硬件性能结论。

## 1. 生成耗时与规模

| 档 | 客户 | 总行数（约） | 耗时 | 数据库大小 |
|---|---:|---:|---|---:|
| S | 2 万 | 240 万 | 3 分 44 秒 | — |
| M | 10.5 万 | 1600 万 | 21 分 58 秒 | 1946 MB |

M 档各表行数：

| 表 | 行数 |
|---|---:|
| customer | 105 000 |
| customer_person | 100 000 |
| customer_org | 5 000 |
| account_team | 10 990 |
| subscription | 160 257 |
| sales_order | 420 000 |
| bill | 1 923 084 |
| payment | 1 784 966 |
| usage_monthly | 1 923 084 |
| usage_event | 5 128 224 |
| ticket | 262 631 |
| sales_lead | 180 000 |
| sales_target | 7 200 |
| customer_wide | 105 000 |
| legacy.bill_import | 630 000 |
| legacy.customer_legacy | 105 000 |

耗时构成（S 档）：生成 20_generate 约 2 分 50 秒，其中 `usage_event` 100 秒、
`usage_monthly` 与 `bill` 各约 20–30 秒；建索引 9 秒；其余脚本不到 5 秒。
慢在 WAL 与检查点写入，不在 md5 或查询本身（纯内存验证：64 万行表达式计算约 6 秒）。

## 2. 基准查询（M 档，`50_benchmark.sql`）

| 编号 | 查询 | 执行时间 |
|---|---|---:|
| B1 | 本人名下月用量（`owner_employee_id` 索引） | 14 ms |
| B2 | 江海市组织子树账单聚合 | 299 ms |
| B3 | 客户—账单—用量三表关联 | 460 ms |
| B4 | 工单内容 `LIKE '%断网%'` | 110 ms |
| B5 | `profile->>'channel'`（无 GIN） | 161 ms |
| B6 | `tags @> ARRAY['VIP']`（无 GIN） | 161 ms |
| B7 | 旧系统文本日期过滤（63 万行） | 1000 ms |
| B8a | 宽表 `SELECT *` | 52 ms |
| B8b | 宽表列裁剪 | 46 ms |
| B9 | 各套餐 ARPU 与用量（192 万行聚合） | 6324 ms |

观察：

- 人行级范围查询（B1）走索引，14 ms；同一条查询在关闭 Data Grant 时应接近此值。
- B7 的成本主要来自 `to_date` 与全表扫描，正好对应“旧系统文本列”的设计意图。
- B9 是唯一超过 1 秒的聚合，用于对比分区前后的差异。

## 3. 可复现性

同一 `seed`、同一 `cust` 连续生成两次（S 档，两次独立数据库），
`40_verify.sql` 中 9 张表的行数与校验和完全一致。

## 4. 说明

- 不同硬件上的绝对耗时会差一个数量级，比较应以同一机器上的前后变化为准；
- 首次生成后建议执行 `VACUUM (ANALYZE)` 之外的统计信息已由脚本内的 `ANALYZE` 覆盖；
- L 档（50 万客户）预计生成 1 小时以上，建议先分区再生成。
