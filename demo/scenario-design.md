# 星海通信 · 客户经营分析场景说明

> 状态：设计稿（2026-12-04）
> 用途：为 Data Grant 与身份模型提供一套可生成、可演示、可做性能验证的业务数据与权限场景。
> 边界：只描述数据与业务逻辑，不包含应用实现；应用形态假设为 NL2SQL 数据分析。
> 行为基线：`openspec/specs/data-grant/spec.md`；身份模型见 `identity-model-requirements.md`。

## 0. 摘要

场景取电信运营商的省级分公司，核心链路是“组织 → 客户 → 订购 → 账单/用量 → 工单/商机”。数据由固定种子确定性生成，静态维度加组合规则，不依赖数据文件；规模分 S/M/L 三档，M 档约 1600 万行。权限设计同时覆盖两方面能力：

- **单元格级权限**：按操作 × 列 × 行谓词授权，无权单元格读出为 NULL；
- **身份模型**：令牌携带 claim 与 Data Role，同一套 Grant 通过 claim 谓词服务不同的人、网格和 agent。

场景中有意保留旧系统导入表、JSONB、数组、长文本、缺失索引等“不理想但真实”的结构，用于观察权限判定与查询性能的相互影响。

---

## 1. 业务叙事

虚构主体：**星海通信江海省公司**。下辖 6 个地市、24 个网格、120 家合作门店；经营 5G 套餐、家庭宽带、政企专线和增值包。

“经营分析助手”是面向内部人员的 NL2SQL 产品。使用者与关注点：

| 人物 | 岗位 | 关注点 |
|---|---|---|
| 小王 | 江北网格客户经理 | 自己名下客户的套餐、流量、账单、到期与流失风险 |
| 老李 | 江海市分公司区域经理 | 全市各网格的新增、收入、回款、离网 |
| 小陈 | 省公司财务 | 账单、缴费、欠费账龄、回款率 |
| 小周 | 客服 | 投诉工单、联系方式、处理进度 |
| 小赵 | 风控 | 信用分、欠费、异常用量 |
| 老周 | 合作门店老板 | 本店订单、佣金、客户名单 |
| 小林 | 数据分析师 | 套餐、区域、时间的聚合指标 |
| 阿杰 | DBA | 授权、审计、性能 |

典型对话：

- 小王：“我名下这个月流量下降超过 30% 的高价值客户有哪些？”
- 老李：“江北区各网格本月新增宽带订单金额排名。”
- 小陈：“全省欠费账龄分布和本月回款率。”
- 小周：“尾号 8821 的客户最近一次投诉处理到哪了？”
- 老周：“我门店这个月的订单和佣金。”

---

## 2. 数据模型

### 2.1 ER 图

```
                         ┌────────────────┐
                         │    org_unit    │
                         │ 集团>地市>网格  │
                         └───┬────────┬───┘
                           1 │        │ 1
                   ┌─────────▼──┐  ┌──▼─────────┐
                   │  employee  │  │   dealer   │
                   │ 客户经理/  │  │ 渠道/门店   │
                   │ 客服/财务  │  │（外部主体） │
                   └──┬──────┬──┘  └──┬─────────┘
                     1│      │1       │1
            ┌─────────▼──┐  ┌▼────────▼─────┐
            │sales_target│  │   customer    │
            │ 月度目标    │  │ 个人 / 政企    │
            └────────────┘  └─┬────┬────┬────┘
                            1 │    │1   │1
                              │    │    │
               ┌──────────────▼┐ ┌─▼────┐ ┌▼──────────┐
               │ subscription  │ │order │ │  ticket   │
               │ 号码/线路      │ │订单  │ │ 工单/投诉  │
               └─┬────┬────┬───┘ └──┬───┘ └───────────┘
               1 │   1│   1│        │*
                 │    │    │        │
          ┌──────▼┐ ┌─▼────▼───┐ ┌──▼────────┐
          │ bill  │ │ usage_*  │ │  product  │
          │ 月账单 │ │ 使用量    │ │ 套餐/产品 │
          └───┬───┘ └──────────┘ └───────────┘
            1 │
             *│
          ┌───▼─────┐
          │ payment │
          └─────────┘

附加关系：
customer *────* employee      account_team（政企客户成员：客户经理/售前/交付）
customer 1────* sales_lead    （线索/商机，归客户经理）
subscription 1─* usage_event  （明细事件，大表）
subscription 1─* usage_monthly（月汇总，分析主表）
```

### 2.2 组织树

```
星海通信江海省公司 (O-00)                     ~100%
├── 江海市分公司 (O-01)                       35%
│   ├── 江北网格 (O-0101)   小王
│   ├── 江南网格 (O-0102)
│   └── 高新网格 (O-0103)
├── 海州市分公司 (O-02)                       20%
├── 临港市分公司 (O-03)                       15%
├── 青川市分公司 (O-04)                       12%
├── 南岭市分公司 (O-05)                       10%
└── 北湖市分公司 (O-06)                        8%
```

`org_unit.path` 保存从根到当前节点的 ID 数组，用于组织子树的范围判断。

### 2.3 表目录（M 档规模）

| 表 | 行数 | 关键列 | 说明 |
|---|---:|---|---|
| `org_unit` | 31 | `id`、`parent_id`、`level`、`path` | 集团/地市/网格三级 |
| `employee` | 600 | `id`、`org_id`、`role_title`、`manager_id` | 员工与汇报线 |
| `dealer` | 120 | `id`、`org_id`、`type`、`status` | 合作门店，外部主体 |
| `product` | 90 | `id`、`category`、`monthly_fee`、`cost`、`attrs` | 套餐与增值包 |
| `customer` | 105k | `id`、`customer_type`、`name`、`id_number`、`phone`、`address`、`org_id`、`owner_employee_id`、`dealer_id`、`segment`、`credit_score`、`tags`、`profile` | 个人 10 万 + 政企 5 千 |
| `customer_person` | 100k | `customer_id`、`gender`、`birth_date`、`occupation` | 个人属性 |
| `customer_org` | 5k | `customer_id`、`industry`、`scale`、`contact_name`、`contact_phone` | 政企属性 |
| `account_team` | 12k | `customer_id`、`employee_id`、`team_role` | 政企客户成员，多对多 |
| `subscription` | 160k | `id`、`customer_id`、`product_id`、`msisdn`、`status`、`org_id`、`owner_employee_id`、`dealer_id`、`credit_limit`、`arrears` | 号码/线路 |
| `order` | 420k | `id`、`customer_id`、`product_id`、`org_id`、`owner_employee_id`、`dealer_id`、`amount`、`discount`、`commission`、`created_at` | 订单 |
| `bill` | 1.92M | `id`、`subscription_id`、`org_id`、`owner_employee_id`、`period`、`amount`、`paid_amount`、`status`、`due_date` | 月账单 |
| `payment` | 1.7M | `id`、`bill_id`、`org_id`、`amount`、`method`、`paid_at` | 缴费 |
| `usage_monthly` | 1.92M | `subscription_id`、`org_id`、`owner_employee_id`、`period`、`voice_min`、`data_mb`、`sms_count`、`revenue` | 月用量 |
| `usage_event` | 5M+ | `id`、`subscription_id`、`org_id`、`owner_employee_id`、`event_time`、`event_type`、`duration_sec`、`bytes`、`cell_id`、`peer_number` | 使用明细 |
| `ticket` | 260k | `id`、`customer_id`、`org_id`、`handler_employee_id`、`category`、`priority`、`status`、`content`、`opened_at`、`closed_at` | 工单/投诉 |
| `sales_lead` | 180k | `id`、`customer_id`、`org_id`、`owner_employee_id`、`stage`、`expected_value` | 线索/商机 |
| `sales_target` | 7.2k | `org_id`、`employee_id`、`period`、`target_amount` | 月度目标 |
| `metric_definition` | 30 | `name`、`caliber`、`formula`、`owner` | NL2SQL 指标口径 |
| `legacy_bill_import` | 600k | 全部 `text` | 旧系统导入，刻意劣化 |

### 2.4 范围冗余列

Data Grant 的谓词只能引用本表的列，因此凡是需要按人行级或组织级切分的表，都带上范围列：

- `org_id`：客户归属网格；
- `owner_employee_id`：客户经理或处理人；
- `dealer_id`：渠道门店；
- `customer_id`：便于与客户主档对齐。

这些列在“客户调岗、门店更换”时只改范围列，不改历史事实。这样一条 Grant 就能服务同一角色的全体人员，而不是按人逐条登记。

### 2.5 业务规则

1. **组织**：员工属于唯一网格；经理管理子树；客户归属网格，调岗后历史订单保留原归属。
2. **客户**：个人客户以身份证号唯一；政企客户以统一社会信用代码唯一。B2C 可由员工或门店持有，B2B 由 `account_team` 共同服务。
3. **订购**：一个号码一条有效订购，状态为 `预开户 → 在用 → 停机 → 销户`；套餐变更保留历史。
4. **账单**：月账单 = 套餐费 + 超套用量 − 折扣；缴费不超过账单；`overdue_days` 由账期与缴费日推导。
5. **用量**：月汇总由明细汇总而来，刻意保留约 0.5% 的不一致，用于数据质量演示。
6. **工单**：按类别（网络/账单/服务/终端）、优先级、处理人流转；结单时写处理说明。
7. **销售**：线索漏斗 `线索 → 接触 → 报价 → 成交/流失`；月度目标按员工和网格两级。
8. **派生指标**：ARPU、离网率、欠费账龄、高价值客户、流量下降率，口径写入 `metric_definition`。

---

## 3. 数据生成

### 3.1 原则

- **确定性**：同一 `seed` 在任何环境生成同一份数据；不使用 `random()`，使用 `md5(seed || ':' || 行号)` 或 `hashtextextended` 取模。
- **无外部文件**：维度写成 SQL 内的 `VALUES` 列表，事实用 `generate_series` 组合；不依赖 CSV、`pg_dump` 或二进制文件。
- **静态与组合结合**：城市、街道、姓氏、名字、行业、套餐名、投诉模板是静态种子；最终记录由种子排列组合得到。
- **可读**：客户姓名、公司名、地址、套餐名、投诉内容都像真实业务数据，便于演示讲解。
- **可重复校验**：生成后输出各表行数与若干列的校验和，便于跨环境比对。

### 3.2 规模档位

| 档 | 客户 | 订购 | 使用明细 | 账单 | 适用 |
|---|---:|---:|---:|---:|---|
| S | 2 万 | 3 万 | 100 万 | 36 万 | 日常开发、快速重建 |
| M | 10 万 | 16 万 | 500 万 | 192 万 | 演示默认 |
| L | 50 万 | 80 万 | 4000 万 | 960 万 | 性能验证，建议分区 |

### 3.3 分布

- 城市客户占比按组织树权重分配；
- 套餐热度按加权抽取，主流套餐占多数，长尾套餐少量存在；
- 月新增客户 1%–3%，离网 0.8%–1.5%，春节与开学季有峰值；
- 客单价落在 39–399 元，政企订单金额高一个数量级；
- 约 5% 客户归属门店渠道，其余归属客户经理。

### 3.4 刻意保留的异常

- 3% 客户缺手机号，2% 缺地址；
- 1% 政企客户名称重复但信用代码不同；
- 0.5% 月用量与明细汇总不一致；
- 少量订单的 `dealer_id` 与客户归属不一致，用于写后置条件演示。

### 3.5 性能劣化对象

| 对象 | 设计 | 观察点 |
|---|---|---|
| `legacy_bill_import` | 全 `text`，日期 `2025/3/1`，金额 `1,280.00`，无主键无索引 | 旧系统迁移、类型转换、全表扫描 |
| `customer.profile` | `jsonb` 存偏好，无 GIN | `profile->>'channel'` 过滤 |
| `customer.tags` | `text[]`，无 GIN | `tags @> '{VIP}'` |
| `usage_event` | 不分区，`event_time` 有索引但查询按 `date_trunc` | 时间范围扫描与索引失效 |
| `ticket.content` | 长文本，`LIKE '%断网%'` | TOAST 与全表扫描 |
| 低选择度索引 | `status`、`city` 上的冗余索引 | 计划选择与统计信息 |
| 宽表 | `customer_wide` 60+ 列 | `SELECT *` 的代价 |

### 3.6 建议脚本拆分

```
demo/scenario/
  00_schema.sql       表、注释（中文 COMMENT 供 NL2SQL 语义层使用）
  10_dimensions.sql   静态维度与组织树
  20_generate.sql     按 scale/seed 生成客户、订购、账单、用量、工单
  30_legacy.sql       旧系统导入表与数据质量异常
  25_indexes.sql      数据写完后统一建索引
  40_verify.sql       行数、校验和、引用完整性检查
  50_benchmark.sql    基准查询
  60_scenarios.sql    NL2SQL 问题演练
  permissions.sql     角色与 Data Grant
  run.sh / run.ps1    一键重建
```

---

## 4. 权限与身份场景

### 4.1 主体 × 权限矩阵

| 主体（Data Role） | 行范围 | 可读列示例 | 遮蔽列 | 可写 | 演示点 |
|---|---|---|---|---|---|
| 客户经理 `dr_sales` | `owner_employee_id = claim_text('sub')` | 客户姓名、电话、地址、套餐、账单金额、月用量、本人工单 | 身份证、信用分、成本、佣金 | 客户联系方式、工单备注 | 一条 Grant 服务全体客户经理 |
| 区域经理 `dr_manager` | `claim_json('org_path') ? org_id` | 同上 + 回款、毛利 | 身份证、银行卡 | — | 组织子树、聚合对比 |
| 客服 `dr_service` | 本网格工单 | 联系方式、工单内容 | 金额、信用分、身份证 | 工单处理 | Filter 去掉金额列 |
| 财务 `dr_finance` | 全省 | 账单、缴费、订单金额 | 电话、地址、身份证、工单内容 | 缴费登记 | 列级 + 写后置条件 |
| 风控 `dr_risk` | 全省 | 信用分、欠费、账龄 | 电话、地址、营销标签 | — | 敏感列的反向组合 |
| 渠道 `dr_dealer` | `dealer_id = claim_text('sub')` | 本店订单、佣金、客户姓名 | 身份证、其他门店、成本 | 订单 | 外部主体 + 共享实例 |
| 分析师 `dr_analyst` | 聚合 | 套餐、用量、收入（无客户列） | 全部客户标识 | — | 只给非敏感维度 |
| 运营 agent `dr_ops_agent` | 监控与聚合 | 用量趋势、告警 | 客户明细 | — | 自治 agent（E8） |
| DBA 阿杰 | 全部 | 全部 | — | DDL | 属主豁免与治理 |

### 4.2 Grant 示意

谓词用 `claim_text(key)`、`claim_json(key)` 读取上下文中的 claim（见 `scenario/permissions.sql`）。

```sql
-- 客户经理：自己名下客户，身份证号永远不可读
CREATE DATA GRANT sales_customer AS
  SELECT (id, name, phone, address, segment, value_tier, status)
  ON customer WHERE (owner_employee_id = claim_text('sub'))
  TO dr_sales;

-- 区域经理：本组织子树，含回款
CREATE DATA GRANT manager_bill AS
  SELECT (id, customer_id, period, amount, paid_amount, status)
  ON bill WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;

-- 客服：本网格工单，金额列不进列清单
CREATE DATA GRANT service_ticket AS
  SELECT (id, customer_id, category, status, content, opened_at)
  ON ticket WHERE (org_id = claim_text('org_id'))
  TO dr_service;

-- 分析师：只有维度与状态，没有客户标识
CREATE DATA GRANT FILTER analyst_ticket AS
  SELECT (id, category, status, opened_at) ON ticket TO dr_analyst;
```

### 4.3 令牌与上下文

```json
{
  "sub": "u-10231",
  "employee_id": "E10231",
  "org_id": "O-0101",
  "org_path": ["O-00", "O-01", "O-0101"],
  "dealer_id": null,
  "roles": ["dr_sales"],
  "agent_id": "agt-sales-01",
  "purpose": "customer_analysis"
}
```

三种令牌组合：

| 组合 | 场景 | 权限特征 |
|---|---|---|
| 访问令牌 + 最终用户令牌 | 应用代人访问，如销售助手代小王 | 角色与 claim 取并集 |
| 只有访问令牌 | 自治 agent，如运营监控 | 谓词读到 agent 自己的 claim |
| 只有用户令牌 | 人直连，如命令行查询 | 没有应用维度，范围更窄 |

### 4.4 身份与查询流程

```
最终用户 / 应用
     │ 1) 从 IdP 取令牌
     ▼
驱动 ──2) 载荷：令牌，事务绑定──▶ 内核
                                    │ 3) 验签、受信签发方、有效期
                                    ▼
                              上下文（内容 ID）
                              claims + Data Roles
                                    │ 4) 改写 / 规划
                                    ▼
                    Data Grant：行谓词(claim) + 列清单
                                    │ 5) 执行
                                    ▼
                          行过滤 + 单元格遮蔽(NULL)
```

```
"我名下流量下降的高价值客户"
      │
      ▼
语义层（COMMENT + metric_definition）→ SQL
      │
      ▼
驱动带令牌执行
      │
      ▼
owner = claim_text('sub')；phone 可读；id_number → NULL
      │
      ▼
结果表 + 遮蔽标记 → 应用展示
```

---

## 5. NL2SQL 问题库

| # | 问题 | 涉及表 | 期望效果 |
|---|---|---|---|
| Q1 | 我名下这个月流量下降超 30% 的高价值客户 | customer、usage_monthly | 只出现小王名下；身份证为 NULL |
| Q2 | 江北区各网格新增宽带订单金额排名 | order、org_unit | 老李看全市，小王只看本网格 |
| Q3 | 全省欠费账龄分布与回款率 | bill、payment | 小陈看到金额，客户电话为 NULL |
| Q4 | 尾号 8821 的客户最近一次投诉处理到哪了 | ticket、customer | 客服看到内容与电话，看不到金额 |
| Q5 | 信用分低于 600 且连续两月欠费的客户 | customer、bill | 风控看到信用分，电话为 NULL |
| Q6 | 我门店本月佣金与订单 | order、dealer | 渠道只看本店，其他门店为 0 行 |
| Q7 | 各套餐 ARPU 与离网率 | product、usage_monthly | 分析师只看到聚合，无客户明细 |
| Q8 | 把张三的联系电话改成新号码 | customer（写） | 只有本人客户可写；他人客户 0 行 |

### 5.1 写路径用例

- 客户经理改自己客户的电话，成功；改邻网格客户，0 行；
- 客服追加处理说明，只覆盖 `ticket.content`，不碰金额；
- 财务登记缴费，后置条件校验金额不超过账单；
- 渠道下单，`dealer_id` 与 claim 不一致时被后置条件拒绝；
- `UPDATE customer SET ... WHERE customer IS NOT NULL` 整行引用报不可读列错误；
- 聚合中的遮蔽值：`count(*)` 计入行，`sum(amount)` 忽略 NULL，用于解释“合计偏小”。

---

## 6. 性能验证

### 6.1 基准查询

1. 按人行级范围扫描 `usage_monthly`，比较有无索引与条件改写；
2. 按月聚合 `bill`，比较分区与非分区；
3. 客户-账单-用量三表关联，观察遮蔽列的连接代价；
4. `ticket.content LIKE '%断网%'`，观察长文本扫描；
5. `customer.profile->>'channel'`，观察无 GIN 的 JSONB 过滤；
6. `customer.tags @> '{VIP}'`，观察数组过滤；
7. `legacy_bill_import` 按文本日期过滤，观察类型转换与全表扫描；
8. 20 个不同令牌的并发会话，观察上下文键控的计划缓存与每 agent 配额。

### 6.2 度量

- p50/p95 延迟、扫描行数、索引命中；
- 遮蔽与不改写两种计划的差异；
- 内存峰值、并发下的计划缓存命中；
- 生成耗时与磁盘占用。

---

## 7. 与当前内核的衔接

身份模型（C1–C5）已落地，场景按目标形态运行：

| 能力 | 当前状态 | 场景中的处理 |
|---|---|---|
| Data Grant | 已实现，授给数据角色 | 8 个数据角色 `dr_*`，一条 Grant 服务一类主体 |
| 身份与上下文 | 已实现：受信签发方、令牌验签、按事务绑定的上下文 | 演示 IdP 与固定令牌在 `scenario/identity/`；登录账号 `telecom_app` 只负责连接和提交令牌 |
| claim 谓词 | 已实现：`claim_text()`、`claim_json()` | “我名下”“本店”按 `sub`，网格按 `org_id`，区域经理按 `org_path` |
| 执行面护栏 | 已实现：上下文内禁止 DDL、`SET`、外连 | 需要的参数用连接参数或 `ALTER ROLE telecom_app SET` 预设 |
| 应用凭证与事务级用户令牌 | 已实现 | 演示脚本暂只覆盖“人直接连接”和“自治 agent”两种组合，“应用代人访问”另行补充 |
| Filter | 已实现 | 用于客服、分析师的列收窄 |
| 聚合遮蔽 | 已实现 | 问题库覆盖 |
| 旧系统兼容 | PG GRANT/RLS 仍可用 | `legacy` schema 作为对照，不受 Data Grant 约束 |

原先“一人一个 PG 角色、一个城市一组 Grant”的过渡写法已经取消：人员差异全部由令牌的 claim 表达，换人、换网格只需重新签发令牌，不改 Grant。

---

## 8. 交付物

后续实现（另起变更）产出：

- `demo/scenario/00_schema.sql` 至 `50_benchmark.sql`；
- 一键生成脚本 `run.sh` / `run.ps1`，参数 `scale`、`seed`；
- 各档位的行数与校验和基线；
- 一份权限场景脚本，按矩阵登记 Grant 并附查询结果说明。

---

## 9. 已确认事项

1. 领域取电信；银行版只替换事实表，骨架不变。
2. 默认规模 M（约 1600 万行），S 用于日常迭代。
3. 人行级范围直接用 claim 谓词演示（身份模型已落地）。
4. 暂不纳入 S2 的 agent 记忆表与 S3 的每 agent 配额、统计表。
5. 保留旧系统兼容 schema 作为固定对照。

## 10. 后续

- 基准查询目前以表属主无上下文执行，按规格属主豁免，测不到 Data Grant 的开销；需要补一组带令牌连接的基准。含 claim 的查询不能并行，聚合类查询的耗时会因此变化。
- “应用代人访问”（访问令牌 + 用户令牌，用户令牌按事务提交）尚未演示。
- L 档按月分区的对比尚未提供。
