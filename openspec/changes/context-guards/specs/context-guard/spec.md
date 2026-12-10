# Spec Delta

## Purpose

本能力规定身份上下文挂上期间，会话可以执行哪些语句、能否修改参数、能否经数据库发起对外连接。目标是让带令牌的会话只做一件事：按上下文读写数据。

## ADDED Requirements

### Requirement: 上下文内的语句白名单
上下文存在时，系统 SHALL 只执行下列语句：查询与数据修改（SELECT、INSERT、UPDATE、DELETE、MERGE）；事务控制（`BEGIN`、`START TRANSACTION`、`COMMIT`、`ROLLBACK`、`SAVEPOINT`、`RELEASE`、`ROLLBACK TO`）；`SHOW`；`SET TRANSACTION`、`SET CONSTRAINTS`；`EXPLAIN`；`PREPARE`、`EXECUTE`、`DEALLOCATE`；不带 `WITH HOLD` 的 `DECLARE CURSOR` 以及 `FETCH`、`MOVE`、`CLOSE`；`DISCARD`；经客户端传输的 `COPY`（`TO STDOUT`、`FROM STDIN`）；`CALL`、`DO`；`LOCK`。没有上下文的会话 MUST NOT 受本要求影响。

#### Scenario: 数据读写与会话控制照常
- **WHEN** 在上下文内执行查询、数据修改、`BEGIN`/`COMMIT`、`SHOW search_path`、`PREPARE`/`EXECUTE`、普通游标、`COPY … TO STDOUT`
- **THEN** 正常执行

#### Scenario: 没有上下文时不受影响
- **WHEN** 在没有令牌的连接上执行 `CREATE TEMP TABLE t (a int)`
- **THEN** 按 PG 原有权限执行

### Requirement: 上下文内拒绝白名单以外的语句
上下文存在时，白名单以外的语句 MUST 报错，说明该语句不能在身份上下文内执行。这包括全部创建、修改、删除对象的语句（含临时对象、`CREATE TABLE AS`、`SELECT INTO`），以及 `LOAD`、`VACUUM`、`ANALYZE`、`LISTEN`、`NOTIFY` 等。`EXPLAIN` 中的语句、过程体与匿名块中执行的语句 SHALL 同样受白名单约束。

#### Scenario: 上下文内建表
- **WHEN** 在上下文内执行 `CREATE TABLE t (a int)`
- **THEN** 报错，说明该语句不能在身份上下文内执行，表没有建立

#### Scenario: 上下文内建临时表
- **WHEN** 在上下文内执行 `CREATE TEMP TABLE t AS SELECT 1`
- **THEN** 报错，临时表没有建立

#### Scenario: SELECT INTO
- **WHEN** 在上下文内执行 `SELECT 1 AS a INTO t`
- **THEN** 报错

#### Scenario: 经 EXPLAIN 执行
- **WHEN** 在上下文内执行 `EXPLAIN ANALYZE CREATE TABLE t AS SELECT 1`
- **THEN** 报错，表没有建立

#### Scenario: 匿名块中的 DDL
- **WHEN** 在上下文内执行 `DO $$ BEGIN EXECUTE 'CREATE TABLE t (a int)'; END $$`
- **THEN** 报错，表没有建立

#### Scenario: 管理语句
- **WHEN** 在上下文内执行 `VACUUM`、`ANALYZE`、`LOAD '…'` 或 `LISTEN c`
- **THEN** 各自报错

#### Scenario: 服务器文件
- **WHEN** 在上下文内执行读写服务器文件或程序的 `COPY`
- **THEN** 报错，即使连接账号有相应权限

### Requirement: 上下文内不能修改会话参数
上下文存在时，`SET`、`SET LOCAL`、`RESET`、`RESET ALL`、`SET SESSION CHARACTERISTICS` 与 `set_config()` MUST 报错，参数保持不变。这同样适用于 `SET ROLE`、`RESET ROLE`、`SET SESSION AUTHORIZATION`、`RESET SESSION AUTHORIZATION` 与 `search_path`。

下列情形 SHALL 照常生效：连接建立时给出的参数（连接参数 `options`、`ALTER ROLE … SET`、`ALTER DATABASE … SET`）；事务特性（`BEGIN ISOLATION LEVEL …`、`SET TRANSACTION …`）；函数定义自带的 `SET` 子句。

#### Scenario: 切换角色
- **WHEN** 在上下文内执行 `SET ROLE` 某个角色、`RESET ROLE` 或 `SET SESSION AUTHORIZATION` 某个角色
- **THEN** 报错，当前角色不变

#### Scenario: 修改 search_path
- **WHEN** 在上下文内执行 `SET search_path = public`，或 `SELECT set_config('search_path', 'public', false)`
- **THEN** 报错，`search_path` 保持建立上下文时的值

#### Scenario: 规划参数
- **WHEN** 在上下文内执行 `SET enable_seqscan = off` 或 `SET LOCAL work_mem = '64MB'`
- **THEN** 报错

#### Scenario: 连接参数中预先设定
- **GIVEN** 连接参数中带有 `options=-c enable_seqscan=off`，并提交了令牌
- **WHEN** 在上下文内执行 `SHOW enable_seqscan`
- **THEN** 返回 `off`

#### Scenario: 事务特性
- **WHEN** 在上下文内执行 `BEGIN ISOLATION LEVEL REPEATABLE READ` 或 `SET TRANSACTION READ ONLY`
- **THEN** 正常执行

#### Scenario: 函数自带的 SET 子句
- **GIVEN** 函数定义为 `… SET search_path = pg_catalog`
- **WHEN** 在上下文内调用该函数
- **THEN** 函数内按 `pg_catalog` 解析名称，返回后 `search_path` 恢复原值

### Requirement: 上下文内不能发起数据库连接
上下文存在时，经数据库服务端发起的数据库连接（`dblink` 的各连接函数、`postgres_fdw` 的外部表访问等使用服务端连接接口的扩展）MUST 报错，不建立连接。

#### Scenario: dblink
- **GIVEN** 已安装 `dblink`
- **WHEN** 在上下文内执行 `SELECT dblink_connect('dbname=postgres')` 或 `SELECT * FROM dblink('dbname=postgres', 'SELECT 1') AS t(a int)`
- **THEN** 报错，说明身份上下文内不能发起数据库连接

#### Scenario: postgres_fdw
- **GIVEN** 管理员预先定义了 `postgres_fdw` 外部表
- **WHEN** 在上下文内查询该外部表
- **THEN** 报错

#### Scenario: 没有上下文时不受影响
- **WHEN** 在没有令牌的连接上执行 `dblink_connect`
- **THEN** 按原有权限建立连接

### Requirement: 游标与事务不超出上下文
上下文存在时，`DECLARE … WITH HOLD` MUST 报错；`PREPARE TRANSACTION`、`COMMIT PREPARED`、`ROLLBACK PREPARED` MUST 报错。普通游标 SHALL 随事务结束失效。

#### Scenario: WITH HOLD 游标
- **WHEN** 在上下文内执行 `DECLARE c CURSOR WITH HOLD FOR SELECT 1`
- **THEN** 报错，游标没有建立

#### Scenario: 两阶段提交
- **WHEN** 在上下文内的事务中执行 `PREPARE TRANSACTION 'x'`
- **THEN** 报错，事务没有进入准备状态

### Requirement: 上下文内不能创建或删除大对象
上下文存在时，创建大对象（`lo_create`、`lo_creat`、`lo_from_bytea`、`lo_import` 及客户端接口）与删除大对象（`lo_unlink`）MUST 报错。读写已有大对象的内容 SHALL 照常按原有权限进行。

#### Scenario: 创建大对象
- **WHEN** 在上下文内执行 `SELECT lo_create(0)`
- **THEN** 报错，没有新的大对象

#### Scenario: 读取已有大对象
- **GIVEN** 连接账号对某个大对象有读权限
- **WHEN** 在上下文内执行 `SELECT lo_get(该对象)`
- **THEN** 正常返回内容
