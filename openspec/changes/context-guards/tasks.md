# Tasks

## 1. 语句白名单

- [x] 1.1 在 `ProcessUtility` 入口实现上下文内的语句白名单（design.md D1），报错带命令标签；`EXPLAIN` 递归检查其中的工具语句。验证：需求"上下文内的语句白名单"的场景。
- [x] 1.2 `COPY` 只放行经客户端传输的形式；读写服务器文件、程序的 `COPY` 拒绝。验证：`COPY … TO STDOUT` 放行，`COPY … TO '/tmp/x'` 拒绝（即使账号有相应权限）。
- [x] 1.3 `DECLARE … WITH HOLD` 与两阶段提交语句拒绝（D4）。验证：需求"游标与事务不超出上下文"的场景。
- [x] 1.4 过程体、匿名块、PL/pgSQL 中经 SPI 执行的工具语句同样受白名单约束。验证：`DO` 块内的 `CREATE TABLE`、`SET` 被拒绝。

## 2. 参数

- [x] 2.1 `set_config_option_ext`：上下文内会话来源的 `SET`/`LOCAL` 报错；函数 `SET` 子句（`SAVE`）、并行 worker 恢复参数、事务特性三项参数除外（D2）。验证：需求"上下文内不能修改会话参数"的场景。
- [x] 2.2 `RESET ALL`、`SET SESSION CHARACTERISTICS` 由语句白名单拒绝；`DISCARD ALL` 放行。验证：对应场景。
- [x] 2.3 连接参数 `options` 中设定的参数在上下文内生效。验证：`options=-c enable_seqscan=off` 后 `SHOW` 为 off。

## 3. 外连

- [x] 3.1 新增内核函数 `identity_check_outbound_connection()`，在 `libpqsrv_connect_prepare()` 中调用（D3）。验证：需求"上下文内不能发起数据库连接"的场景；复制不受影响（现有复制 TAP 不回归）。
- [x] 3.2 `dblink`、`postgres_fdw` 随构建重新编译；在测试实例上安装后验证。

## 4. 大对象

- [x] 4.1 `inv_create`、`inv_drop` 在上下文内报错（D5）。验证：需求"上下文内不能创建或删除大对象"的场景。

## 5. 测试

- [x] 5.1 调整 `datagrant` 回归测试：上下文内的临时表改为断言报错或改写；`SET enable_*` 改为带 `options` 的连接。验证：结果与改前一致。
- [x] 5.2 调整 TAP 的并行用例：`debug_parallel_query` 改由连接参数给出。
- [x] 5.3 新增 `context_guard` 回归测试（固定令牌，沿用 `datagrant` 的连接方式），覆盖语句白名单、参数、游标、两阶段提交、大对象各场景；外连场景放 TAP（需要 `dblink`、`postgres_fdw`）。
- [x] 5.4 全量回归、TAP 通过；`openspec validate context-guards --strict` 通过。

## 6. 规格与文档

- [ ] 6.1 归档时同步新能力 `context-guard`，删除 `identity` 规格"已知限制"中关于执行面护栏的一条，补上 E19.5 未实现、`file_fdw` 等不建连的外部数据包装器未限制两条。
- [x] 6.2 演示场景 README 与迁移说明：连接后的 `SET` 要改到连接参数。

## Workflow follow-up

- 全量回归通过后提交、归档。
- E19.5（名称解析冻结）另立变更。
