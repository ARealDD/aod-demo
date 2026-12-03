# Proposal

## Why

Grant 和 Filter 目前没有接入 PostgreSQL 的依赖管理，表结构或角色变化后会留下失效或含义改变的授权：

- 谓词引用的列被删除或改类型、谓词使用的函数被删除，DDL 都能成功，要到受限用户查询时才报错；删函数后的报错还是内部错误 `cache lookup failed for function`。
- 列清单按列号记录。排除清单（`ALL COLUMNS EXCEPT ssn`）中的列被删除、再加回同名列后，新列对受限用户可读。
- 被授予的角色被删除后，Grant 留在 `pg_datagrant` 中，指向一个已不存在的角色 OID。

PG 的 RLS 策略在同样的情况下会在 DDL 时阻止，并支持 CASCADE。Data Grant 应当与之一致，让问题在执行 DDL 时暴露出来，而不是在业务查询时。

## What Changes

- Grant 和 Filter 登记对所依赖对象的依赖：所在的表；谓词引用的列、函数、运算符、类型等；列清单（包含式和排除式）中的列；被授予的角色（PUBLIC 除外）。
- 删除上述列或函数时 SHALL 被阻止并说明哪条 Grant 依赖它；带 CASCADE 时整条 Grant（全部操作）一并删除。
- 修改谓词引用的列的类型 SHALL 报错；只出现在列清单中的列可以改类型。
- 角色仍是某条 Grant 的被授予者时，`DROP ROLE` SHALL 被阻止；`DROP OWNED BY` SHALL 删除授给该角色的 Grant 和 Filter。
- 删除表时连带删除 Grant 改为经由依赖机制完成，对外行为不变。
- Grant 和 Filter 能被 PG 的对象描述函数识别（报错信息、`pg_describe_object` 等）。
- **BREAKING**：以前能成功的 `DROP COLUMN`、`ALTER COLUMN TYPE`、`DROP FUNCTION`、`DROP ROLE` 在涉及 Grant 时会报错，需要加 CASCADE 或先删除 Grant。
- pg_dump 不导出 Grant 这一不足写入规格的"已知限制"；导出支持另立变更。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

- `data-grant`：重写"依赖对象变化后的行为"，从"不接入依赖管理"改为按上述规则阻止或级联；"已知限制"补充 pg_dump 一条。

## Impact

- 代码：`src/backend/commands/datagrant.c`（登记依赖、按依赖机制删除）；`src/backend/catalog/dependency.c`（删除分支）；`src/backend/catalog/objectaddress.c`（对象描述）；`src/backend/catalog/pg_shdepend.c`（`DROP OWNED`）；`src/backend/commands/tablecmds.c`（改列类型）；`src/backend/catalog/heap.c`（去掉删表时的专门调用）。不改系统表结构，不需要 initdb。
- 测试：`src/test/regress/sql/datagrant.sql` 改写原来的"删除谓词列"用例，增补上述各类 DDL 的用例。
- 已登记的 Grant：本变更之前登记的 Grant 没有依赖记录，需要重新登记才受保护。当前只有演示环境，不做迁移。
