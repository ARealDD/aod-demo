# Tasks

## 1. 目录、语法与分派

- [x] 1.1 把 `pg_datagrant` 的唯一索引改为 `(dgrelid, dgname, dgcmd, dgrole)`，`pg.sh rebuild --initdb` 通过。验证：重建后实例可用，原有测试中与索引相关的结果不变。
- [x] 1.2 `parsenodes.h` 新增 `CreateDataGrantStmt`、`DropDataGrantStmt`、`DataGrantPrivSpec`；`gram.y` 增加 `CREATE [OR REPLACE] DATA GRANT [FILTER] … AS … ON … [WHERE …] TO …` 与 `DROP DATA GRANT [IF EXISTS] … ON …` 产生式。验证：编译通过；`CREATE DATA GRANT x AS SELECT ON t TO r` 能被解析到命令分派（暂时可报未实现）。
- [x] 1.3 `utility.c` 增加分派、命令标签与日志级别。验证：语句进入命令层，`CREATE`/`DROP` 都能执行到空实现。

## 2. 命令实现

- [x] 2.1 `CREATE DATA GRANT`：解析表、属主检查、权限清单与列校验、谓词分析（改用语法树表达式），按（被授予者 × 操作）插入行并登记依赖，锚点仍为第一行（design.md D3、D5）。验证：规格"登记 Grant""操作清单的写法""操作清单的约束""谓词的约束"的场景全部符合；`pg_depend`、`pg_shdepend` 与单被授予者时一致。
- [x] 2.2 `CREATE DATA GRANT FILTER`：保留列规则（不写 = 全部，`()` = 无）。验证：规格"登记 Filter"的场景符合。
- [x] 2.3 `OR REPLACE` 整体替换（design.md D4）。验证：规格"整体替换"的场景符合；旧定义的 `pg_depend`、`pg_shdepend` 不残留。
- [x] 2.4 `DROP DATA GRANT [IF EXISTS]` 删除整名（全部操作、全部被授予者），删除经由 `performMultipleDeletions`。验证：规格"删除 Grant 与 Filter"的场景符合。
- [x] 2.5 删除 `pg_create_data_grant`、`pg_create_data_filter`、`pg_drop_data_grant` 的 `pg_proc.dat` 条目与 `system_functions.sql` 声明；删除文件内旧的文本解析器。验证：编译通过，调用这些函数报 `does not exist`。

## 3. 查看

- [x] 3.1 `system_views.sql` 新增 `pg_data_grants`（列见 design.md D6）。验证：规格"查看 Grant 与 Filter"的查询场景符合，列清单与谓词可读。
- [x] 3.2 `psql describe.c` 在 `\d+` 的 Policies 段之后增加 Data grants 段，查询失败时跳过（design.md D6）。验证：`\d+` 输出与规格场景一致；对不含该视图的服务器不报错。

## 4. 测试

- [x] 4.1 把 `datagrant.sql` 中所有函数调用改写为 DDL，保持原有覆盖面（读写路径、条件改写、依赖、判别函数）。验证：全量回归中 `datagrant` 通过。
- [x] 4.2 增补用例：语法错误、`OR REPLACE`、多被授予者、`DROP … IF EXISTS`、`pg_data_grants` 视图。验证：规格全部场景都有对应用例。

## 5. 规格与集成校验

- [x] 5.1 `openspec validate --all --strict` 通过；对照改写后的需求逐条核对实现与测试。
- [x] 5.2 跑 PG 全量回归，确认全部通过；期望输出按 LF 规则更新。

## Workflow follow-up

- 全量回归通过后提交、`/opsx:archive` 归档，归档后再提交。
- `pg_dump` 导出这些新语法另立变更。
