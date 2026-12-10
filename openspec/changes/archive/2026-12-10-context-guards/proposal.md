# Proposal

## Why

C2（`identity-authorization`）之后，上下文已经决定 Data Grant 的判定，但会话本身仍然可以做很多与上下文无关的事：切换数据库角色、建表建函数、修改 `search_path`、保留跨事务的游标、经 `dblink` 连到别处。这些操作要么改变后续语句的解析与执行环境，要么让一部分工作脱离当前上下文。需求文档 `identity-model-requirements.md` 的 E13、E15、E17、E19.2、E19.4 要求上下文挂上期间把会话收窄到"按上下文读写数据"这一件事上。

本变更是身份模型的第三步（C3）：在上下文挂上期间加三道执行面限制——语句、参数、外部连接。

## What Changes

- **语句白名单**：上下文内只放行数据读写与少数会话控制语句（事务控制、`SHOW`、`EXPLAIN`、预备语句、非 `WITH HOLD` 游标、`DISCARD`、`COPY` 经客户端、`CALL`/`DO`、`LOCK`、`SET TRANSACTION`、`SET CONSTRAINTS`）。其余语句一律报错，包括全部 DDL、临时对象、`LOAD`、`VACUUM`、`LISTEN` 等；以后新增的语句类型默认不放行。
- **禁止会话级参数修改**：上下文内 `SET`、`SET LOCAL`、`RESET`、`RESET ALL`、`set_config()` 一律报错，覆盖 `SET ROLE`、`SET SESSION AUTHORIZATION` 与 `search_path`。参数只能在连接参数（`options`）或 `ALTER ROLE … SET` 中预先设定。事务特性（隔离级别、只读、可延迟）与函数定义自带的 `SET` 子句不受影响。
- **禁止后端外连**：上下文内经 `dblink`、`postgres_fdw` 等后端发起的数据库连接一律报错。
- **禁止 `WITH HOLD` 游标与两阶段提交**：游标与事务都不能超出当前上下文的生命周期。
- **禁止创建、删除大对象**：大对象也是库内对象，按 E15 处理。

E19.5（名称解析在建立上下文时完成）本变更不做，写入已知限制。

## Capabilities

### New Capabilities

- `context-guard`：上下文挂上期间会话可执行的语句、可修改的参数，以及对外连接的限制。

### Modified Capabilities

（无。`identity` 规格"已知限制"中关于执行面护栏的一条在归档时删除；`data-grant` 不变。）

## Impact

- 语句入口：`src/backend/tcop/utility.c`（`ProcessUtility` 入口按白名单检查，`EXPLAIN` 递归检查其中的语句）。
- 参数：`src/backend/utils/misc/guc.c`（会话来源的修改在上下文内报错；并行 worker 恢复参数、函数自带的 `SET`、事务特性除外）。
- 外连：`src/include/libpq/libpq-be-fe-helpers.h` 的建连入口调用内核检查函数；`dblink`、`postgres_fdw` 重新编译即生效。
- 大对象：`src/backend/storage/large_object/inv_api.c` 的创建与删除入口。
- 测试：`datagrant` 回归测试中在上下文内建临时表、`SET enable_*` 的写法要改为在连接参数中设定；TAP 的并行用例同理。新增 `context-guard` 的回归与 TAP 用例。
- 驱动与连接池：连接后再发 `SET` 的驱动或框架在上下文内会报错，需要把这些参数改到连接参数中。
