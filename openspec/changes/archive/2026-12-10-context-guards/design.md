# Design

## Context

上下文是否存在由 `identity_context_active()` 判断：带令牌的连接每个事务都有上下文，并行 worker 从 leader 继承这一标志（C2）。因此"上下文内"的限制，实际上覆盖带令牌连接上的全部语句（事务控制与 `DISCARD` 例外，C1 已经保证令牌过期后它们仍可执行）。

已确认的接入点：

- 所有工具语句（顶层、扩展协议、SPI 内）最终都经过 `ProcessUtility`（`src/backend/tcop/utility.c`）；普通的 SELECT/INSERT/UPDATE/DELETE/MERGE 不经过它。`SELECT INTO` 在解析后变成 `CreateTableAsStmt`，也经过它。
- 参数修改最终都经过 `set_config_option_ext`（`src/backend/utils/misc/guc.c`）；`RESET ALL` 走 `ResetAllOptions`，不经过它。`BEGIN ISOLATION LEVEL …` 与 `SET TRANSACTION …` 在内部用 `SetPGVariable` 设置 `transaction_isolation`、`transaction_read_only`、`transaction_deferrable`。函数定义的 `SET` 子句以 `GUC_ACTION_SAVE` 应用，并行 worker 启动时用 `RestoreGUCState` 恢复 leader 的参数。
- `dblink`、`postgres_fdw`（以及复制用的 `libpqwalreceiver`）建连都调用 `src/include/libpq/libpq-be-fe-helpers.h` 中的 `libpqsrv_connect_prepare()`，这是一个内联函数，编译进各扩展。

## Goals / Non-Goals

**Goals:**

- 上下文内只能执行白名单中的语句；新增的语句类型默认被拒绝。
- 上下文内不能修改任何会话级参数，`search_path`、当前角色、会话授权因此在上下文内固定。
- 上下文内不能经后端发起数据库连接。
- 游标、事务都不能超出当前上下文的生命周期。

**Non-Goals:**

- E19.5（名称解析在建立上下文时完成）：上下文内禁止 DDL、`search_path` 固定之后，只有其他会话并发的 DDL 会改变解析结果；冻结名称解析需要改动名称查找与计划缓存，另立变更。
- 函数层面的对象创建（大对象之外）：内核函数中没有其他创建对象的入口；扩展自带的函数不在本变更范围。
- 不经 `libpqsrv_*` 直接调用 libpq 的第三方扩展。

## Decisions

### D1：语句用白名单

上下文内，`ProcessUtility` 入口按语句类型放行：

| 语句 | 处理 |
|---|---|
| `BEGIN`、`START TRANSACTION`、`COMMIT`、`ROLLBACK`、`SAVEPOINT`、`RELEASE`、`ROLLBACK TO` | 放行 |
| `PREPARE TRANSACTION`、`COMMIT PREPARED`、`ROLLBACK PREPARED` | 拒绝（D4） |
| `SHOW` | 放行 |
| `SET TRANSACTION …`、`SET CONSTRAINTS …` | 放行（事务级） |
| 其他 `SET`、`RESET`、`RESET ALL`、`SET SESSION CHARACTERISTICS` | 拒绝（D2） |
| `EXPLAIN` | 放行；其中的语句若是工具语句（例如 `EXPLAIN ANALYZE CREATE TABLE AS`），按本表递归判断 |
| `PREPARE`、`EXECUTE`、`DEALLOCATE` | 放行（`PREPARE` 只接受可规划的语句） |
| `DECLARE CURSOR`、`FETCH`、`MOVE`、`CLOSE` | 放行；`WITH HOLD` 拒绝（D4） |
| `DISCARD` | 放行 |
| `COPY … TO STDOUT`、`COPY … FROM STDIN` | 放行；读写服务器文件或程序的 `COPY` 拒绝 |
| `CALL`、`DO` | 放行；过程体与匿名块中的语句同样经过本表 |
| `LOCK` | 放行 |
| 其余全部（DDL、`CREATE TABLE AS`、`SELECT INTO`、临时对象、`GRANT`、`COMMENT`、`REFRESH MATERIALIZED VIEW`、`VACUUM`、`ANALYZE`、`CLUSTER`、`REINDEX`、`CHECKPOINT`、`LOAD`、`LISTEN`、`UNLISTEN`、`NOTIFY`、`ALTER SYSTEM`、`CREATE/DROP DATA GRANT/ROLE` 等） | 拒绝 |

报错统一为 `ERRCODE_INSUFFICIENT_PRIVILEGE`，消息说明"该语句不能在身份上下文内执行"，并带上命令标签。

**备选（否决）**：按 `log_statement` 的 ddl 分类只拒绝 DDL。否决理由：`LOAD`、`VACUUM` 等非 DDL 管理语句仍可执行，新增语句类型默认放行，与"上下文内只做数据读写"的目标相反。

### D2：上下文内禁止会话级参数修改

`set_config_option_ext` 中：上下文存在、来源为会话（`PGC_S_SESSION`）、动作为 `SET` 或 `LOCAL` 时报错。以下情形不受影响：

- 函数定义自带的 `SET` 子句（动作为 `SAVE`）：参数由函数属主在建函数时写定，函数返回时恢复；上下文内又不能建函数，会话无法借此修改参数。
- 并行 worker 恢复 leader 的参数。
- 事务特性 `transaction_isolation`、`transaction_read_only`、`transaction_deferrable`：它们只在当前事务内有效，`BEGIN ISOLATION LEVEL …` 依赖它们。
- 连接建立时的参数（连接串 `options`、`ALTER ROLE/DATABASE … SET`）：来源不是会话，在上下文建立之前已经生效。

`RESET ALL` 不经过 `set_config_option_ext`，由 D1 的语句白名单拒绝。`DISCARD ALL` 同样会重置全部参数，但它同时清除令牌，下一个事务不再有上下文，因此放行。

**备选（否决）**：参数白名单（规划器参数、超时、显示类参数可以设置）。用户选择一律禁止：在上下文内会话状态完全固定，参数需要预先在连接参数或角色设置中给出。

### D3：后端发起的连接一律拒绝

在 `libpqsrv_connect_prepare()` 中调用内核函数 `identity_check_outbound_connection()`，上下文存在时报错。`dblink` 的各种连接函数、`postgres_fdw` 的外部表访问都因此被拒绝；复制进程（`libpqwalreceiver`）没有上下文，不受影响。

这一决定同时确定了 G5 中 `postgres_fdw` 的部分：上下文内不能访问外部表。文件外部表（`file_fdw`）不建连，不在本变更范围，写入已知限制。

### D4：游标与事务不超出上下文

- `DECLARE … WITH HOLD` 在上下文内报错；普通游标随事务结束失效，本来就不跨事务。
- 两阶段提交（`PREPARE TRANSACTION` 及其提交、回滚）在上下文内报错：准备好的事务会在连接断开后由其他会话提交，脱离了建立它的上下文。

### D5：大对象的创建与删除

大对象是库内对象（`pg_largeobject_metadata`），按 E15 在上下文内不能创建或删除。在 `inv_create` 与 `inv_drop` 入口检查，覆盖 `lo_create`、`lo_creat`、`lo_from_bytea`、`lo_import`、`lo_unlink` 及客户端的大对象接口。读写已有大对象的内容不受影响。

## Risks / Trade-offs

- **驱动与框架的启动 SET**：部分驱动或 ORM 在连接后发送 `SET`（时区、`extra_float_digits` 等）。如果它们在提交令牌之后发送，会在上下文内报错。缓解：在规格与迁移说明中写明，这些参数改用连接参数 `options` 或 `ALTER ROLE … SET`。
- **规划调优**：上下文内不能临时调整 `work_mem`、`enable_*` 等参数。需要时为应用的登录账号预设，或在连接参数中给出。
- **`ANALYZE` 被拒绝**：统计信息由维护会话或自动清理负责。
- **扩展的内联建连**：`libpqsrv_connect_prepare` 编译进扩展，旧扩展二进制需要重新编译才会带上检查。

## Migration

- 无系统表变更，不需要 initdb。
- 带令牌的应用：去掉连接后的 `SET`；需要的参数改到连接参数或角色设置中；不在上下文内建临时表，中间结果改用 CTE 或客户端处理。
- 依赖上下文内 `dblink`、`postgres_fdw` 的用法需要改由无上下文的维护连接完成。

## Open Questions

- E19.5 的实现方式（另立变更）。
- `file_fdw` 等不建连的外部数据包装器是否在上下文内禁止（G5 的剩余部分）。
- `NOTIFY` 是否需要放行（应用用它做事件通知时）。

## 验证记录

- 回归 `context_guard`（新增，235 组中的一组）：白名单放行与拒绝、`EXPLAIN` 与 `DO` 内的语句、`COPY` 的两种形式、参数冻结与连接参数、函数 `SET` 子句、事务特性、`WITH HOLD`、两阶段提交、大对象、`DISCARD ALL`、无上下文时不受影响，全部与期望一致。
- TAP `test_identity` 72 项通过，新增 `dblink`、`postgres_fdw` 的拒绝与无上下文时放行。
- `datagrant` 回归按新语义调整：临时表改为报错，`SET enable_*` 改为连接参数 `options`；其余结果逐行不变。
- 全量回归 235/235 通过。
- 实现备注：大对象没有 `GRANT` 语法，规格中"读取已有大对象"的场景由"无上下文时创建、上下文内读取"覆盖；删除同样在无上下文的连接上完成。
