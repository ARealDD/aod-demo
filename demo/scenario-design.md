# 星海通信 · 客户经营分析场景说明

> 状态：按实现描述（2026-12-10）。初版为设计稿（2026-12-04），本版按 `demo/scenario/` 的脚本与实际生成结果改写。
> 用途：为 Data Grant 与身份模型提供一套可生成、可演示、可做性能验证的业务数据与权限场景。
> 边界：只描述数据与业务逻辑，不包含应用实现；应用形态假设为 NL2SQL 数据分析。
> 变更：`openspec/changes/archive/2026-12-10-demo-scenario-data/`
> 行为基线：`openspec/specs/data-grant/spec.md`、`openspec/specs/identity/spec.md`、`openspec/specs/context-guard/spec.md`
> 相关文档：用法见 `scenario/README.md`，生成与性能基线见 `scenario/BASELINE.md`，接入真实 OAuth 服务见仓库根的 `HANDOVER-agent-oauth.md`。
>
> 文中的“实际值”取自 S 档（`cust=20000`，`seed=42`）的生成结果，M 档的行数取自 `BASELINE.md`。

## 0. 摘要

场景取电信运营商的省级分公司，核心链路是“组织 → 客户 → 订购 → 订单 / 账单 / 缴费 / 用量 → 工单 / 商机”，另有一条旧系统导入的对照链路。

- **数据**：由固定 seed 确定性生成，静态维度加组合规则，不依赖数据文件。规模由客户数 `cust` 一个参数控制，S 档约 240 万行，M 档约 1600 万行。同一 seed 两次独立生成，行数与校验和完全一致。
- **权限**：11 个数据角色、56 条 Data Grant。8 个业务角色的谓词读取令牌中的 claim（`sub`、`org_id`、`org_path`）；另外 3 个角色演示单元格级权限——同一列只在部分行上可读，谓词只引用表列。人员与门店不是库内对象，以令牌进入上下文；登录账号 `telecom_app` 只负责连接和提交令牌。
- **演练**：问题库 Q0–Q15 以各人的令牌连接执行，覆盖读遮蔽、组织子树、写前置与后置条件、整行引用、聚合遮蔽、自治 agent 和单元格级权限，结果全部符合预期（第 5 节）。
- **性能**：有意保留旧系统文本表、无 GIN 的 `jsonb` 与数组、长文本、宽表等结构；9 条基准查询的 M 档耗时见第 6 节。

---

## 1. 业务叙事

虚构主体：**星海通信江海省公司**。下辖 6 个地市、24 个网格、120 家门店（合作门店与自有厅）；经营 5G 套餐、家庭宽带、政企专线和增值包。

“经营分析助手”是面向内部人员的 NL2SQL 产品。使用者与他们在演示中的身份：

| 人物 | 岗位 | 令牌主体 `sub` | 数据角色 | 关注点 |
|---|---|---|---|---|
| 王建国（小王） | 江北网格客户经理 | `e10231` | `dr_sales` | 自己名下客户的套餐、流量、账单、流失风险 |
| 李国强（老李） | 江海市分公司区域经理 | `e10005` | `dr_manager` | 全市各网格的订单、收入、回款 |
| 陈敏（小陈） | 省公司财务 | `e10011` | `dr_finance` | 账单、缴费、欠费账龄、回款率 |
| 周晓燕（小周） | 江北网格客服 | `e10023` | `dr_service` | 投诉工单、联系方式、处理进度 |
| 赵磊（小赵） | 省公司风控 | `e10031` | `dr_risk` | 信用分、欠费、账龄 |
| 周老板 | 周氏通讯江北店 | `d10001` | `dr_dealer` | 本店订单、佣金、客户名单 |
| 林悦（小林） | 省公司数据分析 | `e10042` | `dr_analyst` | 套餐、区域、时间的聚合指标 |
| 运营监控 agent | 自治 agent | `ops-agent` | `dr_ops_agent` | 工单与用量的监控口径 |
| 星联网优 | 网络优化外包 | `v10001` | `dr_netopt` | 数据事件的小区与流量、语音事件的时长 |
| 孙婷 | 投诉质检 | `q10001` | `dr_qa` | 投诉工单的内容与处理时效 |
| 郑洁 | 区域稽核 | `a10001` | `dr_audit` | 开放城市的账单金额、在网客户的电话 |
| 阿杰 | DBA | （不带令牌） | — | 建库、登记授权、性能 |

典型对话（对应第 5 节问题库）：

- 小王：“我名下这个月流量下降超过 30% 的高价值客户有哪些？”
- 老李：“江海市各网格的宽带订单金额排名。”
- 小陈：“全省欠费账龄分布和本月回款率。”
- 小周：“本网格最近几单投诉处理到哪了？”
- 周老板：“我门店的订单和佣金。”

---

## 2. 数据模型

### 2.1 ER 图

```
                         ┌────────────────┐
                         │    org_unit    │
                         │ 省公司>地市>网格 │
                         └───┬────────┬───┘
                           1 │        │ 1
                   ┌─────────▼──┐  ┌──▼─────────┐
                   │  employee  │  │   dealer   │
                   │ 客户经理/  │  │ 门店        │
                   │ 客服/财务… │  │（外部主体） │
                   └──┬──────┬──┘  └──┬─────────┘
                     1│      │1       │1
            ┌─────────▼──┐  ┌▼────────▼─────┐        ┌──────────────┐
            │sales_target│  │   customer    │1──────1│customer_person│
            │ 月度目标    │  │ 个人 / 政企    │1──────1│customer_org   │
            └────────────┘  └─┬─────┬─────┬─┘        └──────────────┘
                            1 │    1│    1│
               ┌──────────────▼┐ ┌──▼────────┐ ┌▼──────────┐
               │ subscription  │ │sales_order│ │  ticket   │
               │ 号码/线路      │ │ 订单       │ │ 工单/投诉  │
               └─┬──────┬──────┘ └──┬────────┘ └───────────┘
               1 │     1│           │*
                 │      │           │1
          ┌──────▼┐ ┌───▼───────────┐ ┌──▼────────┐
          │ bill  │ │usage_monthly  │ │  product  │
          │ 月账单 │ │usage_event    │ │ 套餐/产品 │
          └───┬───┘ └───────────────┘ └───────────┘
            1 │
             *│
          ┌───▼─────┐
          │ payment │
          └─────────┘

附加关系：
customer *────* employee      account_team（政企客户的服务团队：客户经理 / 售前 / 交付）
customer 1────* sales_lead    线索与商机，归客户经理
subscription *─1 product      订购的套餐
customer_wide                 每客户一行的汇总宽表（由上述各表聚合生成）
metric_definition             指标口径，供 NL2SQL 语义层使用
legacy.bill_import            旧系统账单导入，全部为文本
legacy.customer_legacy        旧系统客户表，用 PG 的 GRANT + RLS 授权
```

### 2.2 组织树

```
星海通信江海省公司 (O-00)                         客户占比
├── 江海市分公司 (O-01)                            35%
│   ├── 江北网格 (O-0101)   王建国、周晓燕、周氏通讯江北店
│   ├── 江南网格 (O-0102)
│   ├── 高新网格 (O-0103)
│   └── 城东网格 (O-0104)
├── 海州市分公司 (O-02)  海州东 / 海州西 / 港口 / 开发区     20%
├── 临港市分公司 (O-03)  临港北 / 临港南 / 保税区 / 环湖     15%
├── 青川市分公司 (O-04)  青川城 / 青川北 / 青川南 / 新城区   12%
├── 南岭市分公司 (O-05)  南岭城 / 东岭 / 西岭 / 山南         10%
└── 北湖市分公司 (O-06)  北湖城 / 湖东 / 湖西 / 北湖开发区    8%
```

组织编码形如 `O-0101`（地市两位 + 网格两位）。`org_unit.path` 保存从根到当前节点的编码数组。区域经理的可见范围由令牌中的 `org_path` claim 决定，例如李国强为 `["O-01","O-0101","O-0102","O-0103","O-0104"]`。

### 2.3 表目录

“受管”指开启了 `data_grants_only`：带令牌时只按 Data Grant 判定，不带令牌的普通账号读不到数据。列级说明见附录 A。

| 表 | S 档行数 | M 档行数 | 受管 | 说明 |
|---|---:|---:|:-:|---|
| `org_unit` | 31 | 31 | | 组织树，三级 |
| `employee` | 600 | 600 | | 员工与汇报线 |
| `dealer` | 120 | 120 | | 门店，外部主体 |
| `product` | 90 | 90 | ✓ | 套餐与增值产品，含成本 |
| `customer` | 20 000 | 105 000 | ✓ | 客户主档，个人与政企 |
| `customer_person` | 19 048 | 100 000 | ✓ | 个人属性 |
| `customer_org` | 952 | 5 000 | ✓ | 政企属性 |
| `account_team` | 2 086 | 10 990 | | 政企客户服务团队 |
| `subscription` | 30 574 | 160 257 | ✓ | 号码 / 线路 |
| `sales_order` | 80 000 | 420 000 | ✓ | 订单，每客户 4 条 |
| `bill` | 366 888 | 1 923 084 | ✓ | 月账单，每订购 12 个月 |
| `payment` | 340 654 | 1 784 966 | ✓ | 缴费，每张有缴费的账单一条 |
| `usage_monthly` | 366 888 | 1 923 084 | ✓ | 月用量，每订购 12 个月 |
| `usage_event` | 978 368 | 5 128 224 | ✓ | 使用明细，每订购 32 条 |
| `ticket` | 50 015 | 262 631 | ✓ | 工单，每客户 2–3 条 |
| `sales_lead` | 34 285 | 180 000 | ✓ | 线索与商机 |
| `sales_target` | 7 200 | 7 200 | ✓ | 月度目标，每员工 12 个月 |
| `metric_definition` | 30 | 30 | | 指标口径 |
| `customer_wide` | 20 000 | 105 000 | ✓ | 汇总宽表，46 列 |
| `legacy.bill_import` | 120 000 | 630 000 | | 旧系统账单导入，全文本 |
| `legacy.customer_legacy` | 20 000 | 105 000 | | 旧系统客户，PG GRANT + RLS |
| **合计** | **约 240 万** | **约 1600 万** | | |

### 2.4 范围冗余列

Data Grant 的谓词只能引用本表的列，所以需要按人、按网格、按门店切分的表都带有范围列，生成时从客户主档复制下来：

| 列 | 含义 | 出现在 |
|---|---|---|
| `org_id` | 归属网格 | customer、subscription、sales_order、bill、payment、usage_monthly、usage_event、ticket、sales_lead、sales_target |
| `owner_employee_id` | 归属客户经理 | customer、subscription、sales_order、bill、usage_monthly、usage_event、sales_lead |
| `dealer_id` | 归属门店 | customer、subscription、sales_order |
| `handler_employee_id` | 工单处理人 | ticket |
| `employee_id` | 目标所属员工 | sales_target |

有了这些列，一条 Grant 就能服务同一角色的所有人：谓词写成 `owner_employee_id = claim_text('sub')`，不同的人只是令牌不同。`40_verify.sql` 会检查订购与客户、账单与订购之间的范围列是否一致。

### 2.5 业务规则

已实现的规则：

1. **组织**：员工属于唯一组织。每个网格 24 人：区域经理 1、客户经理 16、客服 3、渠道经理 2、数据分析 2；省公司另有财务、风控、数据分析、DBA 各 6 人。
2. **客户**：每 21 个客户中有 1 个政企客户，其余为个人。个人客户约 5% 没有客户经理；约 5% 的客户归属门店。客户经理从所在网格的客户经理中取，客服从所在网格的客服中取。
3. **订购**：个人客户 1–2 条（40% 为 2 条），政企客户 2–6 条；状态为在用、停机、销户；约 18% 的订购有欠费。
4. **订单**：每客户 4 条，时间分布在 2025 年全年；状态为已完成、处理中、已取消；约 20% 有一成折扣；佣金为月费的 3%–8%。
5. **账单**：每条订购 2025 年 12 个月各一张，金额为月费上浮 0%–29%，应缴日为账期后 20 天；缴费状态为已缴、部分缴费（缴 30%）、未缴。
6. **缴费**：每张有缴费的账单一条记录，方式为微信、支付宝、银行卡、营业厅、代扣。
7. **用量**：月用量按订购逐月生成；使用明细只覆盖 2025 年 11 月，每条订购 32 条事件。
8. **工单**：4 类（网络、账单、服务、终端），8 种描述模板；“服务”类视为投诉。
9. **销售**：线索阶段为接触、报价、成交、流失；月度目标按员工和月份。
10. **派生指标**：ARPU、离网率、欠费账龄、回款率、投诉率等 30 条口径写入 `metric_definition`。

初版设计中提到、但**没有实现**的规则：订购的“预开户”状态与套餐变更历史；客户调岗后历史订单保留原归属；月用量由明细汇总而来（两者独立生成）；套餐按热度加权（实际均匀抽取）；新增、离网的季节性峰值。

---

## 3. 数据生成

### 3.1 原则

- **确定性**：不调用 `random()`。取值函数 `demo.rand(seed, n, m)` 对 `md5(seed || ':' || n)` 的前 7 位十六进制取模，`demo.pick(数组, seed, n)` 据此从静态数组中取一项。同一 seed 在任何环境生成同一份数据。
- **无外部文件**：维度写成 SQL 内的数组与 `VALUES` 列表，事实表用 `generate_series` 组合，只依赖 PostgreSQL 内置函数。
- **可读**：姓名由 20 个姓与 20 个名组合；公司名由“城市 + 行业 + 后缀”组合；地址由“城市 + 道路 + 门牌 + 楼栋”组合；套餐名如“星海5G·畅享99元档”；工单内容是 8 条中文描述模板。
- **固定人物**：生成后把 6 名员工与 1 家门店改成固定的姓名、岗位和组织，便于演示。
- **可校验**：`40_verify.sql` 输出各表行数、9 张事实表的校验和、归属一致性与异常数量。

### 3.2 规模档位

| 档 | `cust` | 客户 | 订购 | 账单 | 使用明细 | 总行数 | 生成耗时（本机） |
|---|---:|---:|---:|---:|---:|---:|---|
| S | 20 000 | 2 万 | 3.1 万 | 37 万 | 98 万 | 约 240 万 | 约 4 分钟 |
| M | 105 000 | 10.5 万 | 16 万 | 192 万 | 513 万 | 约 1600 万 | 约 22 分钟 |
| L | 500 000 | 50 万 | 约 76 万 | 约 915 万 | 约 2440 万 | 约 7600 万（估算） | 未实测 |

耗时主要花在 WAL 与检查点写入上，详见 `BASELINE.md`。L 档没有实际生成过，按比例估算；建议先把 `usage_event` 与 `bill` 改成按月分区再生成。

### 3.3 实际分布（S 档）

| 项 | 实际值 |
|---|---|
| 客户所在地市 | 江海 35%、海州 20%、临港 15%、青川 12%、南岭 10%、北湖 8% |
| 政企客户 | 952（4.8%） |
| 没有客户经理的客户 | 960（4.8%） |
| 归属门店的客户 | 1 021（5.1%） |
| 客户状态 | 在网 91.8%、停机 5.3%、销户 3.0% |
| 价值等级 | 高价值约 15%、中价值约 45%、低价值约 40% |
| 信用分低于 600 | 2 429（12.1%） |
| 没有标签的客户 | 5 999（30%） |
| 订购状态 | 在用 88.2%、停机 6.9%、销户 4.9% |
| 账单缴费状态 | 已缴 82.0%、部分缴费 10.9%、未缴 7.2% |
| 工单状态 | 已结单 78.3%、处理中 13.8%、待处理 7.9% |
| 线索阶段 | 接触 34.6%、报价 30.1%、成交 19.9%、流失 15.4% |
| 产品 | 5G 套餐 30 个（39–399 元/月）、家庭宽带 20 个（600–5400 元/年）、政企专线 15 个（800–12000 元/月）、增值包 25 个（10–99 元/月）；订购时均匀抽取 |
| 时间范围 | 订单、账单、用量为 2025 年全年；使用明细为 2025 年 11 月 |

### 3.4 刻意保留的异常（S 档实际数量）

| 异常 | 数量 | 用途 |
|---|---:|---|
| 客户缺手机号 | 607（3.0%） | 演示原本为 NULL 与遮蔽为 NULL 的区别 |
| 客户缺地址 | 406（2.0%） | 同上 |
| 订单门店与客户归属不一致 | 34（渠道订单的约 1%） | 数据质量 |
| 月用量收入异常（乘以 1.35） | 1 854（0.5%） | 数据质量 |
| 政企客户重名 | 724 | 公司名只有 240 种组合，政企客户本身就大量重名；另有约 1% 被刻意改成与其他客户同名 |

### 3.5 性能劣化对象

| 对象 | 设计 | 对应基准 |
|---|---|---|
| `legacy.bill_import` | 全 `text`，日期如 `2025/3/1`，金额如 `1,280.00`，无主键、无索引 | B7 |
| `customer.profile` | `jsonb` 存渠道、时段、终端品牌等偏好，没有 GIN 索引 | B5 |
| `customer.tags` | `text[]`，没有 GIN 索引 | B6 |
| `ticket.content` | 长文本，用 `LIKE '%断网%'` 查询 | B4 |
| `customer_wide` | 46 列宽表 | B8 |
| `usage_event` | 不分区的明细表，按订购与时间各有一个索引 | — |
| 低选择度索引 | `customer.city`、`customer.status`、`ticket.status` 上的索引 | — |

### 3.6 脚本与执行顺序

`run.sh` / `run.ps1` 按下表顺序执行，参数为规模档位、seed 和库名：

| 顺序 | 文件 | 内容 |
|---|---|---|
| 1 | `00_schema.sql` | 重建 `telecom`、`legacy` 两个 schema 与 21 张表 |
| 2 | `05_comments.sql` | 表与关键列的中文注释（NL2SQL 语义层） |
| 3 | `10_dimensions.sql` | 组织树、员工、门店、产品、指标口径，取值函数 `demo.rand` / `demo.pick` |
| 4 | `20_generate.sql` | 按 `cust` 与 `seed` 生成全部事实数据与宽表，最后 `ANALYZE` |
| 5 | `30_legacy.sql` | 旧系统表与 RLS 策略、数据质量异常 |
| 6 | `25_indexes.sql` | 数据写完后统一建索引 |
| 7 | `40_verify.sql` | 行数、校验和、一致性检查 |
| 8 | `permissions.sql` | 签发方、11 个数据角色、登录账号、受管标签、56 条 Grant |

另有两个单独执行的脚本：`50_benchmark.sql`（基准查询）和 `60_scenarios.sql`（问题库演练）。

---

## 4. 权限与身份

### 4.1 身份配置

| 项 | 演示中的取值 |
|---|---|
| 受信签发方 `iss` | `https://idp.telecom.example`（本地演示 IdP） |
| 公钥文件 | `scenario/identity/jwks.json`，提交在仓库中，不运行刷新器 |
| `aud` | `telecom` |
| 角色 claim / 用户标识 claim | `roles` / `sub` |
| 纳入上下文的 claim | `sub`、`name`、`org_id`、`org_path` |
| 应用标识 claim | 未配置 |
| 令牌最长有效期 | 2 000 000 000 秒（演示令牌约 63 年有效） |
| 登录账号 | `telecom_app`：普通登录账号，只有 schema `USAGE` 与三张维度表（`org_unit`、`employee`、`dealer`）的 `SELECT` |

令牌由 `identity_test issue` 按 `scenario/identity/identities.txt` 签发，写入 `tokens.psql`。各人的 claim：

| 主体 | `roles` | `org_id` | `org_path` | 提交方式 |
|---|---|---|---|---|
| `e10231` 王建国 | `dr_sales` | `O-0101` | — | 最终用户令牌 |
| `e10005` 李国强 | `dr_manager` | `O-01` | 江海市及其 4 个网格 | 最终用户令牌 |
| `e10011` 陈敏 | `dr_finance` | — | — | 最终用户令牌 |
| `e10023` 周晓燕 | `dr_service` | `O-0101` | — | 最终用户令牌 |
| `e10031` 赵磊 | `dr_risk` | — | — | 最终用户令牌 |
| `e10042` 林悦 | `dr_analyst` | — | — | 最终用户令牌 |
| `d10001` 周氏通讯江北店 | `dr_dealer` | — | — | 最终用户令牌 |
| `ops-agent` 运营监控 | `dr_ops_agent` | — | — | 访问令牌（`client_id = ops-monitor`） |
| `v10001` 星联网优 | `dr_netopt` | — | — | 最终用户令牌 |
| `q10001` 孙婷 | `dr_qa` | — | — | 最终用户令牌 |
| `a10001` 郑洁 | `dr_audit` | — | — | 最终用户令牌 |

### 4.2 权限矩阵

下表按 `permissions.sql` 整理。“全部列”表示不写列清单；谓词为空表示全部行。

| 数据角色 | 表 | 可读列 | 可写 | 行谓词 |
|---|---|---|---|---|
| `dr_sales` 客户经理 | customer | id、name、phone、address、city、org_id、owner_employee_id、segment、value_tier、status | UPDATE phone、address | `owner_employee_id = claim_text('sub')` |
| | subscription | id、customer_id、product_id、msisdn、status、activated_at、arrears | | 同上 |
| | sales_order | id、customer_id、product_id、order_type、status、amount、created_at | | 同上 |
| | bill | id、subscription_id、period、amount、paid_amount、status | | 同上 |
| | usage_monthly | subscription_id、period、voice_min、data_mb | | 同上 |
| | sales_lead | id、customer_id、stage、expected_value、created_at | | 同上 |
| | sales_target | org_id、employee_id、period、target_amount | | `employee_id = claim_text('sub')` |
| | ticket | id、customer_id、category、status、opened_at | | `org_id = claim_text('org_id')` |
| | product | id、name、category、monthly_fee | | |
| `dr_manager` 区域经理 | customer | id、name、phone、address、city、org_id、segment、value_tier、status | | `claim_json('org_path') ? org_id` |
| | bill | id、subscription_id、org_id、period、amount、paid_amount、status | | 同上 |
| | payment | id、bill_id、org_id、amount、method、paid_at | | 同上 |
| | sales_order | id、customer_id、product_id、order_type、status、org_id、amount、discount、commission、created_at | | 同上 |
| | usage_monthly | subscription_id、org_id、period、voice_min、data_mb、revenue | | 同上 |
| | sales_target | org_id、employee_id、period、target_amount | | 同上 |
| | ticket | id、customer_id、org_id、category、priority、status、opened_at | | 同上 |
| | product | id、name、category、monthly_fee、cost、attrs | | |
| `dr_service` 客服 | ticket | id、customer_id、category、priority、status、content、opened_at、closed_at | UPDATE status、content、closed_at | `org_id = claim_text('org_id')` |
| | customer | id、name、phone、address、city、status | | 同上 |
| `dr_finance` 财务 | customer | id、name、city、org_id、value_tier、status | | |
| | bill | 全部列 | UPDATE paid_amount、status | |
| | payment | 全部列 | INSERT bill_id、org_id、amount、method、account_no、paid_at | |
| | sales_order | id、customer_id、org_id、order_type、status、amount、discount、commission、created_at | | |
| | ticket | id、customer_id、category、status、opened_at | | |
| | product | 全部列 | | |
| `dr_risk` 风控 | customer | id、name、city、org_id、value_tier、credit_score、status | | |
| | subscription | id、customer_id、org_id、status、activated_at、credit_limit、arrears | | |
| | bill | id、subscription_id、org_id、period、amount、paid_amount、status、due_date | | |
| | usage_monthly | subscription_id、org_id、period、voice_min、data_mb | | |
| | ticket | id、customer_id、category、status、content、opened_at | | |
| `dr_dealer` 渠道 | customer | id、name、phone、city、status | | `dealer_id = claim_text('sub')` |
| | sales_order | id、customer_id、product_id、order_type、status、org_id、dealer_id、amount、discount、commission、created_at | UPDATE status、dealer_id | 同上 |
| | subscription | id、customer_id、product_id、msisdn、status | | 同上 |
| | product | id、name、category、monthly_fee | | |
| `dr_analyst` 分析师 | customer | id、city、org_id、segment、value_tier、status | | |
| | customer_org | customer_id、industry、scale | | |
| | subscription | id、product_id、org_id、status | | |
| | sales_order | id、product_id、order_type、status、org_id、amount、created_at | | |
| | bill | id、subscription_id、org_id、period、amount | | |
| | usage_monthly | subscription_id、org_id、period、voice_min、data_mb、revenue | | |
| | ticket | id、category、priority、status、opened_at | | |
| | product | id、name、category、monthly_fee、attrs | | |
| `dr_ops_agent` 运营 agent | usage_monthly | subscription_id、org_id、period、voice_min、data_mb | | |
| | ticket | id、org_id、category、priority、status、opened_at | | |
| | subscription | id、org_id、status | | |
| | product | id、category | | |
| `dr_netopt` 网络优化外包 | usage_event | id、subscription_id、org_id、event_time、event_type、bytes、cell_id | | `event_type = '数据'` |
| | usage_event | id、subscription_id、org_id、event_time、event_type、duration_sec | | `event_type = '语音'` |
| `dr_qa` 投诉质检 | ticket | id、org_id、category、priority、status | | |
| | ticket | customer_id、content、opened_at、closed_at | | `category = '服务'` |
| `dr_audit` 区域稽核 | customer | id、name、city、org_id、value_tier、status | | |
| | customer | phone | | `status = '在网'` |
| | bill | id、subscription_id、org_id、period、status | | |
| | bill | amount、paid_amount（3 条 Grant，各一个城市） | | `org_id IN (江海市 / 海州市 / 临港市的 4 个网格)` |

后三个角色在同一张表上有多条 Grant，列清单与谓词各不相同，因此是**单元格级**的：

| 角色 | 部分可读的列 | 可读的行 | 其余行读出 |
|---|---|---|---|
| `dr_netopt` | `bytes`、`cell_id` | 数据事件 | NULL（语音事件）；短信事件整行不可见 |
| | `duration_sec` | 语音事件 | NULL（数据事件） |
| `dr_qa` | `customer_id`、`content`、`opened_at`、`closed_at` | 服务类（投诉）工单 | NULL |
| `dr_audit` | `phone` | 在网客户 | NULL |
| | `amount`、`paid_amount` | 江海、海州、临港三市的账单 | NULL |

读出时，这些列被改写为 `CASE WHEN 谓词 THEN 列 END`。前 8 个角色每张表只有一条 Grant，列要么在所有可见行上可读（原样输出），要么全部不可读（替换为常量 NULL），不会出现这种表达式。

从矩阵可以读出几条设计意图：

- **身份证号 `id_number`、对端号码 `peer_number` 不授给任何角色**，对所有带令牌的连接都读出 NULL；
- **信用分只授给风控，成本只授给区域经理与财务，佣金只授给区域经理、财务与渠道**；
- **客户联系方式**授给客户经理、区域经理、客服与渠道（渠道只有电话），财务、风控、分析师看不到；
- **分析师和运营 agent 拿不到客户标识**（姓名、电话、地址），只能做聚合；
- `customer_person`、`customer_wide` 没有任何 Grant；`usage_event` 只授给网络优化外包，`sales_lead` 只授给客户经理。其余角色在这些表上带令牌时读出 0 行；
- 演示没有使用 Filter，列的收窄都通过 Grant 的列清单完成。

### 4.3 令牌组合

| 组合 | 生效令牌（谓词读谁的 claim） | 已启用角色 | 演示中 |
|---|---|---|---|
| 访问令牌 + 最终用户令牌 | 最终用户令牌；访问令牌的 claim 对谓词不可见 | 两个令牌的角色取并集 | 尚未演示（见第 9 节） |
| 只有访问令牌 | 访问令牌 | 访问令牌的角色 | 运营 agent（Q12） |
| 只有最终用户令牌 | 最终用户令牌 | 最终用户令牌的角色 | 10 名人员（Q0–Q11、Q13–Q15） |

### 4.4 身份与查询流程

```
人员 / 应用
     │ 1) 取得令牌（演示中由 identity_test 预先签发）
     ▼
psql / 驱动 ──2) 登录 telecom_app，经协议提交令牌──▶ 内核
                                                   │ 3) 验签：iss、aud、exp、iat、kid
                                                   ▼
                                     每个事务建立上下文（内容 ID）
                                     主体、数据角色、claim
                                                   │ 4) 改写：按角色匹配 Grant，
                                                   │    谓词中 claim_text / claim_json 取值
                                                   ▼
                                   行过滤 + 无权单元格读出 NULL
```

```
“我名下流量下降的高价值客户”
      │
      ▼
语义层（中文 COMMENT + metric_definition）→ SQL
      │
      ▼
以王建国的令牌执行
      │
      ▼
owner_employee_id = claim_text('sub') → 只剩 e10231 名下的行；
phone 可读；id_number、credit_score 读出 NULL
      │
      ▼
结果表（应用可用 is_column_authorized 标出遮蔽的单元格）
```

---

## 5. 问题库与实际结果

`60_scenarios.sql` 以 `telecom_app` 加各人的令牌重新连接后执行。下表是 S 档的实际结果，全部符合预期。

| # | 主体 | 问题 | 实际结果 |
|---|---|---|---|
| Q0 | 王建国 | 连接后的上下文 | `pg_context_info()`：主体 `e10231`，角色 `{dr_sales}`，claim 为 `sub`、`name`、`org_id` |
| Q1 | 王建国 | 我名下本月流量下降超过 30% 的高价值客户 | 9 个客户，降幅 32.2%–94.1%；`id_number`、`credit_score` 全部为 NULL；其中 2 人手机号原本就为空 |
| Q2 | 李国强 | 江海市各网格宽带订单金额排名 | 只出现江海市 4 个网格（江北 1 615 单最多）；换王建国连接后，订单表只可见本人名下的 472 行 |
| Q3 | 陈敏 | 全省欠费账龄分布与回款率 | 账龄 1–30 天 5 504 张、31–90 天 11 093 张、90 天以上 49 459 张；11 月回款率 85.09%；2 万客户中可读手机号为 0 |
| Q4 | 周晓燕 | 本网格最近几单投诉 | 5 条服务类工单，客户姓名、电话、工单内容均可见 |
| Q5 | 赵磊 | 信用分低于 600 且至少两个月欠费的客户 | 前 10 名信用分 535–599、欠费 4–13 个月；电话为 NULL |
| Q6 | 周老板 | 本店订单与佣金 | 221 单、金额 264 129.00、佣金 15 044.42；其他门店的订单 0 行，按门店分组只出现 `d10001` |
| Q7 | 林悦 | 各类套餐的 ARPU 与离网率 | 4 类：政企专线 5 015.51、家庭宽带 2 195.59、5G 套餐 186.22、增值包 41.49；2 万客户中可读姓名为 0 |
| Q8 | 王建国 | 修改本人客户的电话 | 客户 59（吴秀兰）更新成功；对不可见的客户执行更新，影响 0 行 |
| Q9 | 周老板 | 把本店订单改到别的门店 | 报错 `new row violates data grants for table "sales_order"`：新行不再满足 `dealer_id = claim_text('sub')` |
| Q10 | 王建国 | `UPDATE … WHERE customer IS NOT NULL` | 报错 `column "customer_type" of table "customer" is not readable under data grants`：整行引用视为引用全部列 |
| Q11 | 王建国 | 聚合中的遮蔽值 | `count(*)` 118、`count(phone)` 113（5 人原本就没有手机号）、`count(id_number)` 0 |
| Q12 | 运营 agent | 未结工单按网格统计；客户表 | 工单按网格聚合可见（江南网格 1 007 单最多）；客户表 0 行 |
| Q13 | 星联网优 | 各类事件的可读情况；流量最高的小区 | 数据事件 684 646 条，`bytes` 全部可读、`duration_sec` 0；语音事件 215 809 条，反之；短信事件不出现；`peer_number` 可读 0；流量前 5 的小区各约 208–211 MB |
| Q14 | 孙婷 | 各类工单的内容是否可读；最近 5 条投诉 | 只有服务类 12 605 条的 `content` 可读，`is_column_authorized(content)` 同样只在这 12 605 条上为真；`ORDER BY opened_at DESC LIMIT 5` 返回 5 条时间为 NULL 的终端、账单类工单，改为 `DESC NULLS LAST` 才得到 11 月 26 日的 5 条投诉 |
| Q15 | 郑洁 | 各城市账单与金额；客户电话 | 六市账单全部计数；江海、海州、临港的金额全部可读（江海 189 103 397.03），青川、南岭、北湖可读 0、合计为 NULL；在网客户 18 350 人中电话可读 17 799（其余原本没有电话），停机、销户客户可读 0 |

### 5.1 写路径

演示中授予的写权限：

| 角色 | 表 | 可写 | 说明 |
|---|---|---|---|
| 客户经理 | customer | UPDATE phone、address | 只能改本人名下的客户（Q8） |
| 客服 | ticket | UPDATE status、content、closed_at | 只能改本网格的工单 |
| 财务 | bill | UPDATE paid_amount、status | 全省，没有行谓词 |
| 财务 | payment | INSERT 6 列 | 全省，没有行谓词 |
| 渠道 | sales_order | UPDATE status、dealer_id | 新行仍须满足本店谓词，改到别的门店会报错（Q9） |

财务登记缴费时“金额不超过账单”这类跨表的业务约束，Data Grant 的谓词表达不了（谓词只能引用本表的列），需要用约束或触发器实现，演示中没有做。

### 5.2 对 NL2SQL 生成 SQL 的建议

- **数据范围交给 Grant，不在 SQL 里重复写。** 带令牌时，客户经理在 `usage_monthly` 上读不到 `owner_employee_id`。如果生成的 SQL 再写一遍 `WHERE owner_employee_id = 'e10231'`，条件读到的是 NULL，结果为 0 行，而且不报错。只写业务条件（时间、类别等），范围由 Grant 决定；
- **按列过滤或分组前，先确认该列对当前角色可读。** 例如风控读不到 `segment`，按它分组会得到一个 NULL 组。可以在生成前按角色裁剪语义层（只暴露可读列），或者用 `is_column_authorized(列)` 检查；
- **按可能被遮蔽的列排序时写 `NULLS LAST`。** 遮蔽后的行在排序键上为 NULL，`ORDER BY 列 DESC` 默认把 NULL 排在最前，“最近 N 条”会返回 N 条被遮蔽的行而不报错（Q14）。也可以先过滤到该列可读的行（如 `WHERE category = '服务'`）；
- **大表上的范围谓词会影响性能**，见第 6 节。

---

## 6. 性能验证

`50_benchmark.sql` 的 9 条查询，M 档耗时（取自 `BASELINE.md`）：

| 编号 | 查询 | 关注点 | 耗时 |
|---|---|---|---:|
| B1 | 本人名下的月用量 | `owner_employee_id` 索引 | 14 ms |
| B2 | 江海市全年账单聚合 | 组织范围聚合 | 299 ms |
| B3 | 客户、订购、账单三表关联 | 关联代价 | 460 ms |
| B4 | 工单内容 `LIKE '%断网%'` | 长文本全表扫描 | 110 ms |
| B5 | `profile ->> 'channel'` | 无 GIN 的 jsonb | 161 ms |
| B6 | `tags @> ARRAY['VIP']` | 无 GIN 的数组 | 161 ms |
| B7 | 旧系统文本日期过滤 | 类型转换与全表扫描 | 1 000 ms |
| B8 | 宽表 `SELECT *` 与列裁剪 | 宽表代价 | 52 / 46 ms |
| B9 | 各类套餐 ARPU 与用量 | 192 万行聚合 | 6 324 ms |

这些数字**不含 Data Grant 的开销**：基准以表属主身份、不带令牌执行，按规格属主不受约束。

### 6.1 带令牌对照

`bench_identity.sh` 把 6 个查询分别以“表属主不带令牌”和“角色令牌”执行，两侧结果相同，每条重复 10 次取平均（M 档，2026-12-10，完整表格见 `BASELINE.md` 第 3 节）：

| 配对 | 角色 | 查询 | 行谓词 | 裸表 | 带令牌 | 倍数 |
|---|---|---|---|---:|---:|---:|
| P1 | 客户经理 | 本人名下月用量 | `owner_employee_id = claim_text('sub')` | 11 ms | 20 ms | 1.8 |
| P2 | 区域经理 | 江海市账单按月汇总 | `claim_json('org_path') ? org_id` | 382 ms | 1 688 ms | 4.4 |
| P3 | 区域经理 | 江海市用量与收入按月汇总 | 同上 | 399 ms | 1 718 ms | 4.3 |
| P4 | 风控 | 客户—订购—账单关联 | 无 | 466 ms | 461 ms | 1.0 |
| P5 | 风控 | 工单内容包含“断网” | 无 | 105 ms | 73 ms | 0.7 |
| P6 | 分析师 | 各类套餐 ARPU 与用量 | 无 | 5 666 ms | 5 600 ms | 1.0 |

结论：

- **开销集中在引用 claim 的谓词上。** 没有行谓词的 P4–P6 两侧持平，计划相同、都能并行；单元格遮蔽本身的开销在这几条查询上测不出来；
- **`claim_json('org_path') ? org_id` 让查询慢约 4.4 倍**：claim 函数不参与并行，查询整条串行；`?` 运算逐行求值，用不上 `org_id` 索引。裸表一侧并行加位图索引扫描；
- **`claim_text('sub')` 的等值比较仍能走索引**（P1），只多约 8.5 ms。

原基准中 B5–B8 没有对照：`profile`、`tags` 没有角色可读，旧系统表不受管，宽表没有 Grant。

### 6.2 单元格遮蔽

P4–P6 测不到遮蔽开销，因为前 8 个角色每张表只有一条 Grant，不会生成 `CASE` 表达式。`bench_identity.sh masking` 用 3 个单元格级角色测量，每项对照“原始”（表属主执行同一 SQL）与“手写等价”（表属主自己写出行过滤与 `CASE`）。M 档结果（完整表格见 `BASELINE.md` 第 4 节）：

| 类别 | 编号 | 带令牌 / 原始 | 带令牌 / 手写等价 | 说明 |
|---|---|---:|---:|---|
| 只有行过滤 | M1a | 2.1 | 1.0 | 计数不能再走仅索引扫描，逐行求谓词 |
| 遮蔽列 1 个 / 3 个 | M1b / M1c | 1.2 / 1.4 | 1.0 / 1.1 | 每多一个遮蔽列约 +10% |
| 谓词 1 / 3 / 6 条 | M2a–c | 1.2 / 1.9 / 2.2 | 1.0 | 遮蔽条件是各谓词的 OR |
| `LIKE`、`IS NULL` | M3a / M3b | 82 / 42 | 1.0 / 0.7 | 不改写回原列，索引失效 |
| 等值、范围 | M4a / M4b | 1.1 / 3.5 | **0.04** | 改写回原列，仍走索引；手写 `CASE` 做不到 |
| 排序取前 10 | M5 | 57 | 1.0 | 排序键是 `CASE`，只能全表排序 |
| 判别函数 | M6a / M6b | 0.8 / 1.5 | 1.0 / 1.2 | 无明显额外开销 |

结论：遮蔽机制本身与应用手写的 `CASE` 代价相同；“受保护”的代价来自逐行计算，随遮蔽列数与谓词条数增长；最大的差别在索引——leakproof 条件靠内核改写保住了索引，`LIKE`、`IS NULL` 与按遮蔽列排序则会退化为全表处理。

## 7. 与内核能力的对应

| 能力 | 场景中的体现 |
|---|---|
| 列遮蔽 | 身份证号、信用分、成本、佣金等列按角色整列读出 NULL（Q1、Q3、Q5、Q7、Q11） |
| 单元格遮蔽 | 同一列只在部分行上可读：外包的流量与时长、质检的投诉内容、稽核的城市金额与在网电话（Q13–Q15） |
| 行谓词读 claim | “我名下”“本店”按 `sub`，网格按 `org_id`，组织子树按 `org_path`（Q1、Q2、Q4、Q6） |
| 多表关联 | 每张表按各自的 Grant 判定，关联发生在遮蔽之后（Q1、Q5、Q7） |
| 写前置与后置条件 | Q8 只能改可见行；Q9 新行越出谓词时报错 |
| 写语句不能读不可读的列 | Q10 整行引用报错 |
| 聚合与遮蔽 | Q11：`count(*)` 计行，`count(列)` 只计可读单元格 |
| 判别函数 | `is_column_authorized(列)` 区分原本为 NULL 与遮蔽为 NULL（`README.md` 中的示例） |
| 身份上下文 | Q0 查看上下文；登录账号本身没有业务表权限 |
| 自治 agent | Q12 只有访问令牌，读到的是 agent 自己的角色 |
| 执行面护栏 | 带令牌的连接不能 `SET`、建表、外连（`README.md` 说明） |
| 兼容层对照 | `legacy.customer_legacy` 用 PG 的 GRANT 与 RLS（`owner_code = current_user`），不受 Data Grant 约束 |
| Filter | 演示没有使用 |

---

## 8. 文件清单

| 文件 | 内容 |
|---|---|
| `demo/scenario-design.md` | 本文 |
| `demo/scenario/README.md` | 前置条件、一键重建、常用操作、演示人物、令牌与公钥刷新、连接池用法 |
| `demo/scenario/BASELINE.md` | 生成耗时、各表行数、裸表基准与带令牌对照、可复现性 |
| `demo/scenario/bench/`、`bench_identity.sh` | 带令牌对照基准的成对查询与运行脚本 |
| `demo/scenario/*.sql` | 见 3.6 节 |
| `demo/scenario/run.sh`、`run.ps1` | 一键重建 |
| `demo/scenario/identity/` | 身份清单 `identities.txt`、公钥 `jwks.json`、令牌 `tokens.psql` |
| `HANDOVER-agent-oauth.md`（仓库根） | 接入真实 OAuth 服务与 Agent CLI 的配置，6.1 节说明如何把本场景接过去 |

---

## 9. 已确认事项与后续

已确认：

1. 领域取电信；银行版只需替换事实表，骨架不变。
2. 默认规模 M（约 1600 万行），S 用于日常迭代。
3. 人行级范围直接用 claim 谓词表达。
4. 暂不纳入 S2 的 agent 记忆表，以及 S3 的每 agent 配额与统计表。
5. 保留旧系统兼容 schema 作为固定对照。

已完成：

- 带令牌连接的对照基准（变更 `demo-identity-benchmark`，结果见第 6.1 节与 `BASELINE.md` 第 3 节）。
- 单元格级权限的演示与遮蔽开销基准（变更 `demo-cell-masking`，结果见第 6.2 节与 `BASELINE.md` 第 4 节）。

后续（计划另起变更）：

- “应用代人访问”的演示：应用凭证固定在连接上，用户令牌按事务提交，配置 `app_claim` 校验两个令牌属于同一应用；
- L 档按月分区的对比。

已知限制（内核侧，另行讨论）：

- 引用 claim 的谓词使整条查询不能并行；
- `claim_json(…) ? 列` 这类集合判断用不上该列的 B-tree 索引。在内核改进之前，大表上的范围谓词宜写成等值比较（如 `org_id = claim_text('org_id')`），至少能用上索引。
- 遮蔽列上的 `LIKE`、`IS NULL` 不改写回原列，用不上索引；按遮蔽列排序取前 N 只能全表排序。
- 同一列的单元格级 Grant 条数越多，遮蔽条件越长；宜尽量用一条谓词表达。

---

## 附录 A：数据字典

由数据库中的表定义与中文注释导出。“受管”表示开启了 `data_grants_only`。

### `telecom.org_unit`

组织单元：省公司、地市分公司、网格三级。未受管。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | text | 是 | 组织编码，如 O-0101 |
| `parent_id` | text |  | 上级组织编码 |
| `name` | text | 是 |  |
| `level` | integer | 是 | 层级：0 省公司、1 地市、2 网格 |
| `path` | text[] | 是 | 从根到当前节点的组织编码数组 |
| `city` | text |  | 所属地市 |
| `created_at` | date | 是 |  |

### `telecom.employee`

员工：客户经理、区域经理、客服、财务、风控、数据分析、渠道经理、DBA。未受管。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | text | 是 | 员工编号，与演示角色同名，如 e10231 |
| `name` | text | 是 |  |
| `org_id` | text | 是 | 所属组织 |
| `role_title` | text | 是 | 岗位 |
| `manager_id` | text |  | 直接上级 |
| `phone` | text |  |  |
| `hired_at` | date | 是 |  |
| `status` | text | 是 |  |

### `telecom.dealer`

合作门店与自有厅。未受管。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | text | 是 | 门店编码，如 d10001 |
| `name` | text | 是 |  |
| `org_id` | text | 是 | 所属网格 |
| `type` | text | 是 | 门店类型：合作门店、自有厅 |
| `contact_name` | text |  |  |
| `settlement_account` | text |  | 结算账号，敏感 |
| `status` | text | 是 |  |

### `telecom.product`

套餐与增值产品。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | text | 是 |  |
| `name` | text | 是 |  |
| `category` | text | 是 | 产品类别：5G套餐、家庭宽带、政企专线、增值包 |
| `monthly_fee` | numeric(10,2) | 是 | 月费或包年费 |
| `cost` | numeric(10,2) | 是 | 成本，敏感 |
| `attrs` | jsonb | 是 | 套餐属性：语音分钟、流量、带宽、合约期 |
| `launched_at` | date | 是 |  |

### `telecom.customer`

客户主档，个人与政企。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | bigint | 是 | 客户编号 |
| `customer_type` | text | 是 | 客户类型：个人、政企 |
| `name` | text | 是 |  |
| `id_number` | text |  | 身份证号或统一社会信用代码，敏感 |
| `phone` | text |  | 联系电话，敏感 |
| `address` | text |  | 装机地址，敏感 |
| `city` | text | 是 |  |
| `org_id` | text | 是 | 归属网格，用于按组织划分数据范围 |
| `owner_employee_id` | text |  | 归属客户经理，用于按人划分数据范围 |
| `dealer_id` | text |  | 归属门店，渠道客户才有 |
| `segment` | text | 是 | 细分市场：大众、年轻、家庭、商企、政企 |
| `value_tier` | text | 是 | 价值等级：高价值、中价值、低价值 |
| `credit_score` | integer |  | 信用分，风控专用，敏感 |
| `status` | text | 是 | 客户状态：在网、停机、销户 |
| `tags` | text[] | 是 | 客户标签数组，如 VIP、高流量 |
| `profile` | jsonb | 是 | 偏好画像：办理渠道、偏好时段、终端品牌、最近登录天数 |
| `created_at` | date | 是 |  |

### `telecom.customer_person`

个人客户属性。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `customer_id` | bigint | 是 |  |
| `gender` | text |  |  |
| `birth_date` | date |  | 出生日期 |
| `occupation` | text |  | 职业 |
| `employer` | text |  |  |

### `telecom.customer_org`

政企客户属性。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `customer_id` | bigint | 是 |  |
| `industry` | text |  | 所属行业 |
| `scale` | text |  | 企业规模：小微、中型、大型 |
| `reg_capital` | numeric(14,2) |  | 注册资本，敏感 |
| `contact_name` | text |  |  |
| `contact_phone` | text |  |  |

### `telecom.account_team`

政企客户服务团队。未受管。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `customer_id` | bigint | 是 |  |
| `employee_id` | text | 是 |  |
| `team_role` | text | 是 | 团队角色：客户经理、售前、交付 |

### `telecom.subscription`

订购：一个号码或一条线路。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | bigint | 是 |  |
| `customer_id` | bigint | 是 |  |
| `product_id` | text | 是 |  |
| `msisdn` | text | 是 | 手机号码 |
| `status` | text | 是 | 订购状态：预开户、在用、停机、销户 |
| `activated_at` | date | 是 |  |
| `terminated_at` | date |  |  |
| `org_id` | text | 是 | 归属网格 |
| `owner_employee_id` | text |  | 归属客户经理 |
| `dealer_id` | text |  | 归属门店 |
| `credit_limit` | numeric(10,2) |  | 信用额度，政企专用 |
| `arrears` | numeric(10,2) | 是 | 欠费金额 |

### `telecom.sales_order`

订单：新装、续约、升级、增值。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | bigint | 是 |  |
| `customer_id` | bigint | 是 |  |
| `product_id` | text | 是 |  |
| `order_type` | text | 是 | 订单类型 |
| `status` | text | 是 | 订单状态：已完成、处理中、已取消 |
| `org_id` | text | 是 | 归属网格 |
| `owner_employee_id` | text |  | 归属客户经理 |
| `dealer_id` | text |  | 归属门店 |
| `amount` | numeric(12,2) | 是 | 订单金额 |
| `discount` | numeric(12,2) | 是 | 折扣金额 |
| `commission` | numeric(12,2) | 是 | 门店佣金，渠道专用，敏感 |
| `created_at` | timestamp without time zone | 是 |  |

### `telecom.bill`

月账单。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | bigint | 是 |  |
| `subscription_id` | bigint | 是 |  |
| `org_id` | text | 是 | 归属网格 |
| `owner_employee_id` | text |  | 归属客户经理 |
| `period` | date | 是 | 账期月份 |
| `amount` | numeric(10,2) | 是 | 应收金额 |
| `paid_amount` | numeric(10,2) | 是 | 已缴金额 |
| `status` | text | 是 | 缴费状态：已缴、部分缴费、未缴 |
| `due_date` | date | 是 | 应缴日期，用于计算欠费账龄 |

### `telecom.payment`

缴费记录。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | bigint | 是 |  |
| `bill_id` | bigint | 是 |  |
| `org_id` | text | 是 |  |
| `amount` | numeric(10,2) | 是 |  |
| `method` | text | 是 | 缴费方式：微信、支付宝、银行卡、营业厅、代扣 |
| `account_no` | text |  | 缴费账号，敏感 |
| `paid_at` | timestamp without time zone | 是 | 缴费时间 |

### `telecom.usage_monthly`

月使用量汇总。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `subscription_id` | bigint | 是 |  |
| `org_id` | text | 是 |  |
| `owner_employee_id` | text |  |  |
| `period` | date | 是 | 统计月份 |
| `voice_min` | integer | 是 | 语音通话分钟数 |
| `data_mb` | bigint | 是 | 移动数据流量，单位 MB |
| `sms_count` | integer | 是 | 短信条数 |
| `revenue` | numeric(10,2) | 是 | 计费收入，敏感 |

### `telecom.usage_event`

使用明细事件。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | bigint | 是 |  |
| `subscription_id` | bigint | 是 |  |
| `org_id` | text | 是 |  |
| `owner_employee_id` | text |  |  |
| `event_time` | timestamp without time zone | 是 | 事件时间 |
| `event_type` | text | 是 | 事件类型：数据、语音、短信 |
| `duration_sec` | integer |  | 持续秒数 |
| `bytes` | bigint |  | 数据字节数 |
| `cell_id` | text |  | 基站小区编号 |
| `peer_number` | text |  | 对端号码，敏感 |

### `telecom.ticket`

工单与投诉。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | bigint | 是 |  |
| `customer_id` | bigint | 是 |  |
| `org_id` | text | 是 | 归属网格 |
| `handler_employee_id` | text |  | 处理人 |
| `category` | text | 是 | 工单类别：网络、账单、服务、终端 |
| `priority` | text | 是 | 优先级：高、中、低 |
| `status` | text | 是 | 工单状态：待处理、处理中、已结单 |
| `content` | text |  | 客户描述，长文本，敏感 |
| `opened_at` | timestamp without time zone | 是 | 受理时间 |
| `closed_at` | timestamp without time zone |  | 结单时间 |

### `telecom.sales_lead`

线索与商机。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `id` | bigint | 是 |  |
| `customer_id` | bigint |  |  |
| `org_id` | text | 是 | 归属网格 |
| `owner_employee_id` | text |  | 归属客户经理 |
| `stage` | text | 是 | 阶段：线索、接触、报价、成交、流失 |
| `expected_value` | numeric(12,2) | 是 | 预计金额 |
| `created_at` | date | 是 |  |

### `telecom.sales_target`

月度销售目标。受管（`data_grants_only`）。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `org_id` | text | 是 |  |
| `employee_id` | text | 是 |  |
| `period` | date | 是 | 目标月份 |
| `target_amount` | numeric(14,2) | 是 | 目标金额 |

### `telecom.metric_definition`

指标口径，供 NL2SQL 语义层使用。未受管。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `name` | text | 是 |  |
| `display_name` | text | 是 |  |
| `caliber` | text | 是 | 口径说明 |
| `formula` | text | 是 | 计算方式 |
| `owner` | text | 是 |  |

### `telecom.customer_wide`

客户宽表：每客户一行，供列裁剪与 SELECT * 对比。受管（`data_grants_only`）。

每客户一行的汇总宽表，共 46 列：`customer_id`、`name`、`customer_type`、`city`、`org_id`、`owner_employee_id`、`dealer_id`、`segment`、`value_tier`、`credit_score`、`phone`、`address`、`gender`、`birth_date`、`occupation`、`industry`、`scale`、`subscription_cnt`、`active_cnt`、`arpu`、`data_mb_avg`、`voice_min_avg`、`bill_total`、`arrears_total`、`ticket_cnt`、`complaint_cnt`、`lead_cnt`、`last_order_at`、`last_ticket_at`、`churn_risk`、`last_login_days`、`preferred_channel`、`preferred_time`、`device_brand`、`device_model`、`monthly_fee`、`product_name`、`product_category`、`contract_end`、`is_family`、`family_size`、`broadband_flag`、`vip_flag`、`note_1`、`note_2`、`note_3`。

### `legacy.bill_import`

旧系统账单导入，全部为文本，无索引。未受管。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `bill_no` | text |  |  |
| `customer_name` | text |  |  |
| `amount_text` | text |  | 金额文本，带千分位 |
| `bill_date_text` | text |  | 日期文本，格式 YYYY/M/D |
| `status_text` | text |  | 状态文本，缩写与中文混用 |
| `raw_line` | text |  |  |

### `legacy.customer_legacy`

旧系统客户表，用 PG 的 GRANT 与 RLS 授权。未受管。

| 列 | 类型 | 非空 | 说明 |
|---|---|---|---|
| `cust_no` | text |  |  |
| `cust_name` | text |  |  |
| `phone_text` | text |  |  |
| `address_text` | text |  |  |
| `owner_code` | text |  | 客户经理代码 |
| `org_code` | text |  | 网格编码 |
| `created_text` | text |  |  |
