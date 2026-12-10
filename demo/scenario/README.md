# 星海通信 · 客户经营分析场景

一套用于演示和验证 Data Grant 与身份模型的业务数据。场景说明（业务叙事、ER 图、权限矩阵、问题库）见 [`../scenario-design.md`](../scenario-design.md)。

- 数据由固定 seed 组合生成，不依赖外部数据文件；同一 seed 可跨环境复现。
- 规模分 S / M / L 三档，M 档约 1600 万行。
- 权限矩阵覆盖客户经理、区域经理、客服、财务、风控、渠道、分析师与运营 agent。

## 前置条件

- PostgreSQL 18.6 的 data grant 分支（本仓库构建产物）；
- 当前用户是超级用户（要创建登录账号、登记受信签发方）；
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
| `permissions.sql` | 受信签发方、数据角色、登录账号与 Data Grant |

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
psql -d telecom_demo -v scenario_dir="$PWD" -f permissions.sql
```

`scenario_dir` 是本目录的绝对路径：服务端从 `identity/jwks.json` 读取演示 IdP 的公钥。脚本先删除本场景的 Data Grant 并重新登记签发方，数据角色和登录账号不存在才创建，可重复执行。

### 验证

```bash
psql -d telecom_demo -f 40_verify.sql    # 行数、校验和、一致性
psql -d telecom_demo -f 50_benchmark.sql # 9 条基准查询（表属主，不带令牌）
psql -d telecom_demo -f 60_scenarios.sql # NL2SQL 问题演练
```

同一 `seed`、同一 `cust` 下连续生成两次，`40_verify.sql` 的行数与校验和应完全一致。

### 带令牌对照基准

`50_benchmark.sql` 以表属主身份执行，按规格不受 Data Grant 约束，测的是裸表耗时。`bench_identity.sh` 有两套对照：

| 套件 | 内容 |
|---|---|
| `pairs`（默认） | P1–P6：同一问题分别以“表属主不带令牌、显式写出范围”和“角色令牌”执行，两侧结果相同 |
| `masking` | M1–M6：单元格遮蔽的开销。每项三条查询：表属主执行同一 SQL（原始）、表属主手写行过滤与 `CASE`（手写等价，结果与带令牌相同）、角色令牌 |

```bash
PSQL=psql PGBENCH=pgbench ./bench_identity.sh telecom_demo 10            # pairs，每条 10 次
PSQL=psql PGBENCH=pgbench ./bench_identity.sh telecom_demo 10 masking    # M1、M2 每条 30 次（N_HEAVY），其余 10 次
```

`masking` 套件中的 M2 会临时增删稽核（`dr_audit`）在 `bill` 上的城市金额 Grant，脚本结束时（包括中途失败）执行 `bench/masking_post.sql` 恢复为 3 条。

- 裸表一侧以 `BARE_USER`（默认 `$PGUSER`）连接，带令牌一侧以 `telecom_app` 连接，令牌从 `identity/tokens.psql` 读取，经环境变量 `PGENDUSERTOKEN` 传给 libpq；
- 输出一张 Markdown 表：结果是否一致、各侧平均延迟与标准差、比值，以及计划特征（是否并行、是否用索引、是否排序、是否有 claim 过滤）；
- 每一项的说明、以及原基准中 B5–B8 没有纳入的原因见 `bench/README.md`。

本机的生成耗时、数据库大小与两组基准结果见 [`BASELINE.md`](BASELINE.md)。

### L 档分区（可选）

```sql
CREATE TABLE usage_event_part (LIKE usage_event INCLUDING ALL) PARTITION BY RANGE (event_time);
-- 按月创建分区后迁移数据，再对比 50_benchmark.sql 中 B4、B9 的计划。
```

分区只用于性能对比，不影响权限语义。

## 演示人物

人员不是库内对象。每人一个令牌，由演示 IdP（`https://idp.telecom.example`）签发，清单在 [`identity/identities.txt`](identity/identities.txt)，签发结果在 `identity/tokens.psql`。

| 令牌 | 员工/门店 | 岗位 | 数据角色 | 关注点 |
|---|---|---|---|---|
| `e10231` | 王建国 | 江北网格客户经理 | `dr_sales` | 自己名下客户 |
| `e10005` | 李国强 | 江海市区域经理 | `dr_manager` | 全市各网格 |
| `e10011` | 陈敏 | 省公司财务 | `dr_finance` | 账单、回款、欠费 |
| `e10023` | 周晓燕 | 江北网格客服 | `dr_service` | 工单与联系方式 |
| `e10031` | 赵磊 | 省公司风控 | `dr_risk` | 信用分与欠费 |
| `d10001` | 周氏通讯江北店 | 合作门店 | `dr_dealer` | 本店订单与佣金 |
| `e10042` | 林悦 | 省公司数据分析 | `dr_analyst` | 聚合指标 |
| `ops_agent` | — | 运营 agent | `dr_ops_agent` | 监控与聚合 |
| `v10001` | 星联网优 | 网络优化外包 | `dr_netopt` | 数据事件的小区与流量、语音事件的时长 |
| `q10001` | 孙婷 | 投诉质检 | `dr_qa` | 投诉工单的内容与处理时效 |
| `a10001` | 郑洁 | 区域稽核 | `dr_audit` | 开放城市的账单金额、在网客户的电话 |

后三人的 Grant 是单元格级的：同一列只在一部分行上可读（例如质检只能读服务类工单的内容），读出时其余行为 NULL。演示见 `60_scenarios.sql` 的 Q13–Q15。

> 2026-12-10 新增后三人时重新签发了全部令牌（签发工具每次生成新密钥），此前的 `tokens.psql` 与 `jwks.json` 已失效。

所有人都用登录账号 `telecom_app` 连接，再带上自己的令牌：人员令牌作为最终用户令牌（人直接连接），运营 agent 的令牌作为访问令牌（没有最终用户）。`telecom_app` 本身没有业务表的权限，不带令牌时在受管表上读不到数据。

```sql
\ir identity/tokens.psql
\c postgresql:///telecom_demo?host=localhost&user=telecom_app&end_user_token=:tok_e10231
SELECT subject, roles, claims FROM pg_context_info();
SELECT id, name, phone, id_number, credit_score FROM customer ORDER BY id LIMIT 5;
```

`id_number`、`credit_score` 读出为 NULL，`is_column_authorized(credit_score)` 可以区分“本来没有”和“无权读取”。

带令牌的连接上，会话状态是固定的：`SET`、`RESET`、`search_path`、`SET ROLE` 都会报错，也不能建临时表、建表或经 `dblink`、`postgres_fdw` 外连（见内核的 `context-guard` 能力）。需要的参数用连接参数 `options=-c 参数=值` 或 `ALTER ROLE telecom_app SET 参数 = 值` 预先设定。

### 连接池里的用法

- 应用凭证（访问令牌）在连接上提交一次，之后固定：同一应用可以续期，换成另一个应用的凭证会断开连接。每个应用使用自己的登录账号，连接池按登录账号分池。
- 用户身份按事务提交：libpq 的 `PQsetTransactionIdentity(conn, 用户令牌)` 把令牌和事务的第一条语句放在同一次往返中发出，事务结束自动解除，流水线模式下同样可用。
- 用户令牌被拒时连接不会断开，但此后的语句都会报错（`COMMIT`、`ROLLBACK`、`DISCARD ALL` 除外），直到提交新的令牌、提交空令牌或执行 `DISCARD ALL`；不会以"只有应用身份"的方式继续执行。
- 连接归还连接池时的 `DISCARD ALL` 只清除用户令牌，应用凭证保留。

## 与身份模型的衔接

Grant 授给 11 个数据角色。前 8 个角色的谓词读取上下文中的 claim：

| 语义 | 谓词 |
|---|---|
| 我名下 | `owner_employee_id = claim_text('sub')` |
| 本店 | `dealer_id = claim_text('sub')` |
| 本网格 | `org_id = claim_text('org_id')` |
| 组织子树（区域经理） | `claim_json('org_path') ? org_id` |

以前一人一个 PG 角色、一个城市一组 Grant；现在人员差异全部由令牌的 claim 表达，换人、换网格只需重新签发令牌，不改 Grant。

后 3 个角色（`dr_netopt`、`dr_qa`、`dr_audit`）的谓词有意只引用表列（如 `event_type = '数据'`、`category = '服务'`），不引用 claim，用来单独测量单元格遮蔽的开销。

人员或 claim 变化后，用测试辅助程序重新签发（需要本仓库的构建目录）：

```bash
identity_test issue identity/identities.txt identity
```

`identity_test` 位于构建目录的 `src/test/modules/test_identity/`。在 Windows 上运行时，`PATH` 需要包含构建得到的 libpq 所在目录与 OpenSSL 的 DLL 目录。每次签发都会生成新的签名密钥，所有令牌与 `jwks.json` 一起变化。签发方的 `max_token_lifetime` 登记为 2000000000 秒，演示令牌在约 63 年内有效。

### 公钥刷新（外部刷新器）

内核只读本地公钥文件，不联网取键（临时方案，后续可能支持 `http(s)`）。生产环境需要一个刷新器：

1. 从 IdP 取回 JWKS，先写到同目录的临时文件，再 `rename` 覆盖目标文件，保证内核读到的永远是完整文件；
2. 建议每 60 秒刷新一次，签发方登记的 `jwks_ttl` 默认 300 秒，轮换在两者之内生效；
3. 文件属主为运行数据库服务的操作系统账号（或 root），权限 `0644`，不得全局可写，大小不超过 1 MB。

演示场景不启动刷新器，公钥文件是提交在仓库里的固定文件。

旧系统表 `legacy.customer_legacy` 仍用 PG 的 GRANT 与 RLS 授权（`owner_code = current_user`），作为兼容层的对照，不受 Data Grant 约束。

## 已知取舍

- 旧系统 `legacy.bill_import` 全部为 `text`，日期与金额格式不统一，无索引，用于观察类型转换代价；
- `customer.profile`、`customer.tags` 故意不建 GIN 索引；
- `ticket.content` 是长文本，`LIKE '%…%'` 必然全表扫描；
- 约 1% 的订单归属门店与客户不一致，约 0.5% 的月用量收入异常，用于数据质量与后置条件演示；
- 工单、订单等地市归属列是冗余的，跨表一致性由 `40_verify.sql` 检查。
