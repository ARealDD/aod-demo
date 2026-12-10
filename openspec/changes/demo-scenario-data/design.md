# Design

## Context

见 `demo/scenario-design.md`。场景取电信运营商省级分公司，核心链路是组织、客户、订购、账单/用量、工单/商机；应用形态假设为 NL2SQL 分析。目标是同时支撑单元格级权限与身份模型的演示。

## Goals / Non-Goals

**Goals:**

- 生成式、确定性、可跨环境复现的数据；
- M 档约 1600 万行，足以观察计划形态与延迟；
- 数据可读，适合演示讲解；
- 覆盖读、写、聚合、关联、Filter、判别函数与 claim 谓词；
- 刻意保留若干性能不理想的表与类型，用于对比。

**Non-Goals:**

- 不搭建应用或 NL2SQL 服务；
- 不引入扩展依赖；
- 不修改内核代码与行为规格；
- 不在本变更内实现身份模型，只按目标形态设计 claim 谓词。

## Decisions

### D1：领域取电信

数据量、渠道主体、使用明细与账单周期都比银行更自然；银行版可替换事实表，骨架不变。

### D2：固定种子 + 静态维度组合

用 `md5(seed || ':' || 行号)` 取模选择静态数组，避免 `random()` 导致的不可复现。维度用 SQL 内 `VALUES`，事实用 `generate_series`，不传数据文件。

### D3：范围列冗余

Data Grant 谓词只能引用本表列，因此 `subscription`、`bill`、`usage_*`、`order`、`ticket`、`sales_lead` 都带 `org_id`、`owner_employee_id`、`dealer_id`。这是“一条 Grant 服务全体同角色人员”的前提，也让 claim 谓词落地时无需改表。

### D4：三档规模

S/M/L 由 `scale` 参数控制，默认 M。L 档建议对 `usage_event` 与 `bill` 按月分区，S/M 不分区，便于对比计划。

### D5：权限矩阵按 Data Role 设计

客户经理、区域经理、客服、财务、风控、渠道、分析师、运营 agent 各自一组 Grant/Filter，授给 8 个数据角色 `dr_*`。

初版实现时身份模型尚未落地，曾用一人一个 PG 角色加 `current_user`、一个城市一组显式 `org_id IN (…)` 过渡。身份模型（C1–C5）落地后，演示脚本已改为数据角色加 claim 谓词：“我名下”“本店”写成 `owner_employee_id = claim_text('sub')`、`dealer_id = claim_text('sub')`，网格写成 `org_id = claim_text('org_id')`，区域经理写成 `claim_json('org_path') ? org_id`。人员与门店不再是库内对象，以令牌进入上下文；登录账号 `telecom_app` 只负责连接和提交令牌。

### D6：保留旧系统对照

`legacy_bill_import` 全 `text`、日期与金额格式不统一、无索引；同时保留 `legacy` schema 的 PG GRANT/RLS 对照，用于说明兼容层与 Data Grant 的边界。

### D7：中文注释作为语义层

表和列写中文 `COMMENT`，`metric_definition` 记录 ARPU、离网率、欠费账龄等口径，供 NL2SQL 选表与生成 SQL。

### D8：脚本拆分与幂等

按 `00_schema` 到 `50_benchmark` 拆分；建表脚本先 `DROP` 再建，生成脚本在空表上执行；`40_verify` 输出行数与校验和；一键脚本接收 `scale`、`seed`、连接串。

### D9：已确认的默认选择

- 领域取电信；银行版只替换事实表，骨架不变；
- 默认规模 M（`cust=105000`），S 用于日常迭代；
- 暂不纳入 S2 的 agent 记忆表与 S3 的配额、统计表；
- 保留旧系统对照 schema 与 PG GRANT/RLS 示例。

## Risks / Trade-offs

- [M 档生成时间与磁盘] → 提供 S 档用于日常开发；L 档单独说明分区。
- [固定种子与 PG 版本相关] → 使用 `md5` 而非内部哈希，跨大版本稳定；校验和随基线记录。
- [范围列冗余可能不一致] → `40_verify` 检查 `customer` 与事实表的范围列一致性，允许约 1% 历史差异。
- [基准以属主无上下文执行] → 属主在无上下文时豁免，`BASELINE.md` 的数字不含 Data Grant 开销；带令牌的基准与“应用代人访问”的演示另立变更。
- [L 档分区未提供] → 转为已知限制，随带令牌的基准一并处理。
