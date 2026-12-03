# Design

## Context

见 proposal.md — Why。`pg_datagrant` 中一条 Grant 按操作存成多行（共用名称和谓词，各有列清单）；Filter 是一行，`dgcmd` 为 `'*'`。删表时由 `heap.c` 专门调用 `RemoveDataGrantsForRelation` 清理。除此之外没有任何依赖记录。

PG 的 RLS 策略是最接近的样板：谓词引用的对象、所在的表、被授予的角色都登记了依赖，删除、对象描述、改列类型、`DROP OWNED` 各有一个按系统表分派的分支（`dependency.c`、`objectaddress.c`、`tablecmds.c`、`pg_shdepend.c`）。本设计沿用这些机制，为 `pg_datagrant` 各加一个分支。

## Goals / Non-Goals

**Goals:**
- 用户确认的规则：谓词引用的对象被删除时阻止、CASCADE 时删除整条 Grant（1A）；列清单（包含式和排除式）中的列被删除时同样阻止（2A）；被授予角色有 Grant 时 `DROP ROLE` 被阻止，`DROP OWNED BY` 删除其 Grant（3A）。
- 一条 Grant 在报错信息中只出现一次，CASCADE 时整体删除。
- 不改系统表结构，不需要 initdb。

**Non-Goals:**
- pg_dump 导出 Grant（用户确认 4A：另立变更）。
- 为本变更之前登记的 Grant 补登依赖。

## Decisions

### D1：首行代表整条 Grant

一条 Grant 的第一行（登记时最先插入的一行）登记这条 Grant 的全部依赖；其余各行对首行登记 `DEPENDENCY_INTERNAL`。

- 报错信息只列出首行，因为经由内部依赖找到的对象不单独报告。
- 删除首行时，依赖机制会自动删除其余各行，所以 CASCADE 总是删除整条 Grant。
- 对象描述对任一行都返回同一文本（`data grant g on table t`），首行之外的行不会出现在用户可见的输出里。

**备选（否决）**：
- 每行各自登记依赖：同一条 Grant 在 DETAIL 中重复出现；某列只在一个操作的列清单中时，CASCADE 只删除那一行，Grant 剩下一部分，不符合"整条删除"。
- 改系统表为每条 Grant 一行、按操作存数组：要改系统表结构、initdb，以及改写器读取 Grant 的代码，改动面远大于本变更的目标。

### D2：登记哪些依赖

首行登记：
- 对所在的表：`DEPENDENCY_AUTO`。删表时 Grant 自动删除，不需要 CASCADE；`heap.c` 中的专门调用和 `RemoveDataGrantsForRelation` 随之删除。
- 谓词：`recordDependencyOnSingleRelExpr`，对本表各列及其他对象都用 `DEPENDENCY_NORMAL`，因此删除时被阻止。与 CHECK 约束登记表达式依赖的方式相同，只是 CHECK 约束对本表列用的是 AUTO。
- 列清单：各操作的列清单（包含式和排除式）中出现的每一列取并集，逐列登记 `DEPENDENCY_NORMAL`。不写列清单（全部列）时不登记。
- 被授予的角色：`recordSharedDependencyOn(..., SHARED_DEPENDENCY_POLICY)`；PUBLIC 不登记。

### D3：删除

- `dependency.c` 的 `doDeletion` 增加 `DataGrantRelationId` 分支，按 OID 删除一行，并使表的 relcache 失效，让已缓存的计划重新改写。
- `pg_drop_data_grant` 改为把该名称下的全部行放进 `ObjectAddresses`，调用 `performMultipleDeletions`。这样依赖记录（`pg_depend`、`pg_shdepend`）由通用机制清理，删除也能触发 `sql_drop` 事件触发器。

### D4：对象描述

`objectaddress.c` 为 `pg_datagrant` 增加：`ObjectProperty` 条目（通用对象函数按类别查找时会用到，缺了会报 `unrecognized class ID`）、`getObjectDescription`（`data grant %s on %s` / `data filter %s on %s`，按 `dgkind` 区分，格式参考策略的 `policy %s on %s`）、`getObjectTypeDescription`、`getObjectIdentityParts`，以及 `ObjectType` 枚举值 `OBJECT_DATA_GRANT`。没有把 "data grant" 加进按名称解析的对象类型表，所以仍不支持 `pg_get_object_address` 反查，与 Grant 没有 DDL 语法一致。

### D5：修改列类型

`tablecmds.c` 的 `RememberAllDependentForRebuilding` 增加 `DataGrantRelationId` 分支：如果该列出现在 Grant 的谓词中，报错 `cannot alter type of a column used in a data grant predicate`（与策略的处理一致：不尝试重建表达式）；只出现在列清单中时允许。列清单记录的是列号，改类型不影响它的含义；PG 的列级 GRANT 在改类型后也保留。

### D6：DROP ROLE 与 DROP OWNED

- `DROP ROLE` 被通用的共享依赖检查阻止，DETAIL 为 `target of data grant g on table t`。
- `pg_shdepend.c` 的 `shdepDropOwned` 中，`SHARED_DEPENDENCY_POLICY` 分支原来调用 `RemoveRoleFromObjectPolicy`（只适用于策略）。增加判断：类别为 `pg_datagrant` 时直接把该对象加入待删除列表。一条 Grant 只有一个被授予者，所以等同于策略"删掉最后一个角色时整条删除"。

**备选（否决）**：新增一种共享依赖类型。要改 `SharedDependencyType`、描述文本以及 `REASSIGN OWNED` 等多处分派，换来的只是 DETAIL 措辞不同。

## Risks / Trade-offs

- [已有的 Grant 没有依赖记录] → 演示环境中没有残留对象；proposal 已注明需要重新登记。
- [首行被单独删除，其余各行留下] → 删除只经过 `pg_drop_data_grant`（全部行一起删）和依赖机制（内部依赖保证一起删），没有单独删除一行的入口。
- [通用对象函数遇到新类别时报错] → 跑全量回归，其中 `object_address`、`misc_sanity` 等测试会遍历对象类别；另外直接用 `pg_describe_object`、`pg_identify_object` 检查。
- [BREAKING：原来能执行的 DDL 现在报错] → 与 RLS 策略一致，报错信息给出依赖的 Grant 和 CASCADE 提示。

## Migration Plan

重新编译安装即可，不需要 initdb。已有的 Grant 删除后重新登记即可获得依赖记录。
