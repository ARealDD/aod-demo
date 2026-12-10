# Proposal

## Why

Data Grant 与身份模型的演示、联调和性能验证目前依赖零散的小表，覆盖不到真实业务里的组织层级、客户主档、订阅、账单、用量、工单与渠道，也无法观察单元格级权限在千万行规模下的行为。需要一套自足、可重复生成、可读的业务数据与权限场景。

场景说明已整理在 `demo/scenario-design.md`，涵盖业务叙事、数据模型、生成规则、权限矩阵、NL2SQL 问题库与性能设计。

## What Changes

- 新增 `demo/scenario/` 下的建表、维度、生成、旧系统导入、校验与基准查询脚本；
- 生成规则使用固定 seed 与静态维度组合，支持 S/M/L 三档规模，不依赖外部数据文件；
- 提供权限场景脚本：按客户经理、区域经理、客服、财务、风控、渠道、分析师、运营 agent 登记 Grant 与 Filter；
- 提供基准查询与度量口径，覆盖遮蔽列过滤、聚合、关联、JSONB、数组、长文本与旧系统文本列；
- 生成后输出行数与校验和，便于跨环境比对。

本变更不改变内核行为，不新增或修改任何规格。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

（无，演示数据与脚本）

## Impact

- 代码：仅新增 `demo/scenario/` 下的 SQL 与运行脚本，不改内核；
- 文档：`demo/scenario-design.md`（已加入）、`demo/scenario/README.md`；
- 运行环境：需要一个可重建的演示库；M 档预计数 GB 磁盘、生成时间 1–2 分钟。
