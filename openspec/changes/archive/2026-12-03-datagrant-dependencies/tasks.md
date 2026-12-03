# Tasks

## 1. 依赖登记与删除

- [x] 1.1 登记 Grant / Filter 时按 design.md D1、D2 登记依赖：首行对表 AUTO、对谓词对象和列清单中的列 NORMAL、对被授予角色登记共享依赖；其余各行对首行 INTERNAL。验证：`pg.sh rebuild` 通过；登记后查询 `pg_depend`、`pg_shdepend`，记录与 D2 一致。
- [x] 1.2 `doDeletion` 增加 `pg_datagrant` 分支；`pg_drop_data_grant` 改用 `performMultipleDeletions`；删除 `heap.c` 中的专门调用和 `RemoveDataGrantsForRelation`（D3）。验证：`pg_drop_data_grant` 和删表后，`pg_datagrant`、`pg_depend`、`pg_shdepend` 中不留相关记录。
- [x] 1.3 `objectaddress.c` 增加 `pg_datagrant` 的描述与标识（D4）。验证：`pg_describe_object`、`pg_identify_object` 对 Grant 和 Filter 的首行返回 `data grant … on table …` / `data filter … on table …`。

## 2. DDL 行为与回归测试

- [x] 2.1 删除谓词列、列清单列（包含式与排除式）、谓词函数时阻止，CASCADE 删除整条 Grant。在 `datagrant.sql` 中改写原来的"删除谓词列"用例并增补这些用例，包括 Filter。验证：报错与 DETAIL 符合规格场景；CASCADE 后 `pg_datagrant` 中不留该 Grant 的任何操作。
- [x] 2.2 改列类型（D5）：谓词列报错，只在列清单中的列允许；改列名不受影响。在 `datagrant.sql` 增补用例。验证：符合规格场景"修改列类型""修改列名"，改名后受限用户查询结果不变。
- [x] 2.3 `DROP ROLE` 被阻止，`DROP OWNED BY` 只删除授给该角色的 Grant 和 Filter（D6）。在 `datagrant.sql` 增补用例，覆盖授给 PUBLIC 和其他角色的 Grant 不受影响。验证：符合规格场景"被授予角色被删除""DROP OWNED 删除角色的 Grant"。

## 3. 规格与集成校验

- [x] 3.1 在主规格 `openspec/specs/data-grant/spec.md` 的"已知限制"中补充：pg_dump 不导出 Grant 和 Filter，恢复后受限用户在启用 `data_grants_only` 的表上查不到数据。验证：`openspec validate --all --strict` 通过。
- [x] 3.2 跑 PG 全量回归，确认全部通过；期望输出按 LF 规则更新。验证：无 `regression.diffs`。
- [x] 3.3 对照规格"依赖对象变化后的行为"的全部场景逐条核对实现与测试。验证：每个场景在 `datagrant.sql` 中都有对应用例。

## Workflow follow-up

- 全量回归通过后提交、`/opsx:archive` 归档，归档后再提交。
- pg_dump 导出 Grant 另立变更。
