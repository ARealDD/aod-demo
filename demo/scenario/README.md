# 星海通信 · 客户经营分析场景

一套用于演示和验证 Data Grant 与身份模型的业务数据。场景说明（业务叙事、ER 图、权限矩阵、问题库）见 [`../scenario-design.md`](../scenario-design.md)。

- 数据由固定 seed 组合生成，不依赖外部数据文件；同一 seed 可跨环境复现。
- 规模分 S / M / L 三档，M 档约 1600 万行。
- 权限矩阵覆盖客户经理、区域经理、客服、财务、风控、渠道、分析师与运营 agent。

## 前置条件

- PostgreSQL 18.6 的 data grant 分支（本仓库构建产物）；
- 当前用户能创建 schema 与角色；
- `psql` 在 PATH 中，连接参数用 `PGHOST`、`PGPORT`、`PGUSER`、`PGPASSWORD`。

## 一键重建

```bash
cd demo/scenario
./run.sh              # M 档，seed 42，库 telecom_demo
./run.sh S            # 小规模，十几秒完成
./run.sh M 7 my_db    # M 档，seed 7，库名 my_db
```

Windows PowerShell：

```powershell
.\run.ps1 M 42
```

脚本依次执行：

| 文件 | 内容 |
|---|---|
| `00_schema.sql` | 重建 `telecom`、`legacy` schema，19 张表 |
| `05_comments.sql` | 表与关键列的中文注释，供 NL2SQL 语义层使用 |
| `10_dimensions.sql` | 组织树、员工、门店、产品、指标口径 |
| `20_generate.sql` | 客户、订购、订单、账单、缴费、用量、工单、线索、目标、宽表 |
| `30_legacy.sql` | 旧系统导入表、PG GRANT + RLS 对照、数据质量异常 |
| `25_indexes.sql` | 数据写完后统一建索引 |
| `40_verify.sql` | 行数、校验和、归属一致性检查 |
| `permissions.sql` | 角色与 Data Grant |

## 规模

| 档 | `cust` | 客户 | 订购 | 账单 | 使用明细 | 生成时间（参考） |
|---|---:|---:|---:|---:|---:|---|
| S | 20 000 | 2 万 | 3 万 | 36 万 | 100 万 | 2–4 分钟 |
| M | 105 000 | 10.5 万 | 16 万 | 192 万 | 512 万 | 20–25 分钟 |
| L | 500 000 | 50 万 | 80 万 | 960 万 | 2560 万 | 1 小时以上 |

生成时间取决于磁盘写入速度：脚本以 `INSERT … SELECT` 逐行生成，
慢盘上瓶颈在 WAL 与检查点。索引在 `25_indexes.sql` 中统一创建，
避免边插边维护索引的随机写。

L 档建议把 `usage_event` 与 `bill` 按月分区，步骤见下节。

## 常用操作

### 只重做数据，不动结构

```bash
psql -d telecom_demo -v cust=105000 -v seed=42 -f 20_generate.sql
psql -d telecom_demo -v cust=105000 -v seed=42 -f 30_legacy.sql
psql -d telecom_demo -f 25_indexes.sql
psql -d telecom_demo -f 40_verify.sql
```

`20_generate.sql` 假定相关表为空；重做前先重建表结构，或 `TRUNCATE` 这些表。

### 只重建权限

```bash
psql -d telecom_demo -f permissions.sql
```

脚本先删除本场景的 Data Grant 与角色，再重建，可重复执行。

### 验证

```bash
psql -d telecom_demo -f 40_verify.sql    # 行数、校验和、一致性
psql -d telecom_demo -f 50_benchmark.sql # 9 条基准查询
psql -d telecom_demo -f 60_scenarios.sql # NL2SQL 问题演练
```

本机的生成耗时、数据库大小与基准查询结果见 [`BASELINE.md`](BASELINE.md)。

```bash
psql -d telecom_demo -f 50_benchmark.sql
```

同一 `seed`、同一 `cust` 下连续生成两次，`40_verify.sql` 的行数与校验和应完全一致。

### L 档分区（可选）

```sql
CREATE TABLE usage_event_part (LIKE usage_event INCLUDING ALL) PARTITION BY RANGE (event_time);
-- 按月创建分区后迁移数据，再对比 50_benchmark.sql 中 B4、B9 的计划。
```

分区只用于性能对比，不影响权限语义。

## 演示人物

| 角色 | 员工/门店 | 岗位 | 关注点 |
|---|---|---|---|
| `e10231` | 王建国 | 江北网格客户经理 | 自己名下客户 |
| `e10005` | 李国强 | 江海市区域经理 | 全市各网格 |
| `e10011` | 陈敏 | 省公司财务 | 账单、回款、欠费 |
| `e10023` | 周晓燕 | 江北网格客服 | 工单与联系方式 |
| `e10031` | 赵磊 | 省公司风控 | 信用分与欠费 |
| `d10001` | 周氏通讯江北店 | 合作门店 | 本店订单与佣金 |
| `e10042` | 林悦 | 省公司数据分析 | 聚合指标 |
| `dr_ops_agent` | — | 运营 agent | 监控与聚合 |

```sql
SET ROLE e10231;
SELECT id, name, phone, id_number, credit_score FROM customer ORDER BY id LIMIT 5;
RESET ROLE;
```

`id_number`、`credit_score` 读出为 NULL，`is_column_authorized(credit_score)` 可以区分“本来没有”和“无权读取”。

## 与身份模型的衔接

当前内核的谓词只能引用表列与会话函数，因此：

- “我名下”写成 `owner_employee_id = current_user::text`，最高效的做法是一个人员一个角色；
- 组织子树写成显式 `org_id IN (...)`，一个城市一组 Grant；
- 渠道写成 `dealer_id = current_user::text`。

身份模型落地后，这些谓词改为引用令牌 claim，例如：

```sql
CREATE DATA GRANT sales_customer AS
  SELECT (id, name, phone, address, segment, value_tier, status)
  ON customer WHERE (owner_employee_id = claim.employee_id)
  TO dr_sales;
```

角色数从“一人一角色 + 一城一组”收敛为 8 个 Data Role，`permissions.sql` 中的 Grant 结构保持不变。

## 已知取舍

- 旧系统 `legacy.bill_import` 全部为 `text`，日期与金额格式不统一，无索引，用于观察类型转换代价；
- `customer.profile`、`customer.tags` 故意不建 GIN 索引；
- `ticket.content` 是长文本，`LIKE '%…%'` 必然全表扫描；
- 约 1% 的订单归属门店与客户不一致，约 0.5% 的月用量收入异常，用于数据质量与后置条件演示；
- 工单、订单等地市归属列是冗余的，跨表一致性由 `40_verify.sql` 检查。
