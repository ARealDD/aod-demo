# Proposal

## Why

Data Grant 目前只能通过 `pg_create_data_grant` / `pg_create_data_filter` / `pg_drop_data_grant` 三个函数管理，没有 DDL 语法，也没有可查询的目录视图：查看授权要手写 `pg_datagrant` 的查询，谓词和列号都需要自己还原。这与 Oracle Deep Data Security 的 `CREATE DATA GRANT` 形态差距较大，也不好融入 DBA 的日常脚本与工具。

## What Changes

- 新增 DDL 语法，形态对齐 Oracle（`AS 权限清单 ON 表 [WHERE 谓词] TO 被授予者`）：

  ```sql
  CREATE [OR REPLACE] DATA GRANT <名称> AS <权限清单> ON <表> [WHERE <谓词>] TO <被授予者>[, …];
  CREATE [OR REPLACE] DATA GRANT FILTER <名称> AS SELECT [ (<保留列>) ] ON <表> [WHERE <谓词>] TO <被授予者>[, …];
  DROP DATA GRANT [IF EXISTS] <名称> ON <表>;
  ```

- `OR REPLACE` 整体替换同表同名的旧定义（权限、谓词、被授予者都可改），不存在时等同创建。
- `TO` 支持多个被授予者，一条语句为每个被授予者建立同样的权限与谓词。
- **BREAKING**：删除 `pg_create_data_grant`、`pg_create_data_filter`、`pg_drop_data_grant` 三个函数；语法是唯一入口。
- 新增 `pg_data_grants` 系统视图；`psql` 的 `\d+ 表` 增加 Data grants 一段。
- 唯一索引改为包含被授予者，以支持一条语句多个被授予者；需要 initdb。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

- `data-grant`：把"登记 Grant""操作清单的写法""操作清单的约束""谓词的约束""登记 Filter""管理权限与命名""删除 Grant 与 Filter"改为描述 DDL 语法；新增"整体替换""多个被授予者""查看 Grant 与 Filter"三条需求。

## Impact

- 语法：`src/backend/parser/gram.y`、`src/include/nodes/parsenodes.h`、`src/backend/tcop/utility.c`。
- 命令：`src/backend/commands/datagrant.c`；系统表 `pg_datagrant` 的唯一索引加入 `dgrole`，需要 initdb；删除 `pg_proc.dat` 与 `system_functions.sql` 中的三个函数。
- 查看：`system_views.sql` 新增 `pg_data_grants`；`src/bin/psql/describe.c`。
- 测试：`src/test/regress/sql/datagrant.sql` 全面改写为 DDL 写法，保持原覆盖并增补新用例。
- 已登记的授权：本变更之前用函数登记的 Grant 在 initdb 后不复存在；演示环境不做迁移。
- `pg_dump` 导出仍不支持，另立变更。
