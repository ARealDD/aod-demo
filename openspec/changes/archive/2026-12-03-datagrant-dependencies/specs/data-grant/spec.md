# Spec Delta

## MODIFIED Requirements

### Requirement: 依赖对象变化后的行为
Grant 和 Filter SHALL 依赖所在的表、谓词引用的对象（列、函数、运算符、类型等）、列清单中的列（包括 `ALL COLUMNS EXCEPT` 所列的列）以及被授予的角色（PUBLIC 除外）。删除被依赖的列或函数 MUST 报错并指出依赖它的 Grant；带 CASCADE 时整条 Grant 的全部操作 SHALL 一并删除。谓词引用的列 MUST NOT 修改类型。被授予者仍持有 Grant 时 `DROP ROLE` MUST 报错，`DROP OWNED BY` SHALL 删除授给该角色的 Grant。

#### Scenario: 谓词列被删除
- **GIVEN** 表 `dg_s(id, k, v, w)` 上有 Grant g3 = `SELECT (id, v)`，谓词 `k > 0`
- **WHEN** 表属主执行 `ALTER TABLE dg_s DROP COLUMN k`
- **THEN** 报错 `cannot drop column k of table dg_s because other objects depend on it`，DETAIL 为 `data grant g3 on table dg_s depends on column k of table dg_s`，表和 Grant 都不变

#### Scenario: 带 CASCADE 删除谓词列
- **WHEN** 表属主执行 `ALTER TABLE dg_s DROP COLUMN k CASCADE`
- **THEN** 列 k 被删除，提示 `drop cascades to data grant g3 on table dg_s`，`pg_datagrant` 中不再有 g3 的任何操作

#### Scenario: 列清单中的列被删除
- **GIVEN** Grant `SELECT (id, note), UPDATE (note)`，另一条 Grant `SELECT (ALL COLUMNS EXCEPT ssn)`
- **WHEN** 表属主分别删除 note 和 ssn（不带 CASCADE）
- **THEN** 两次都报错并指出依赖它的 Grant；带 CASCADE 时对应的整条 Grant 被删除

#### Scenario: 修改列类型
- **WHEN** 表属主修改谓词引用的列的类型
- **THEN** 报错 `cannot alter type of a column used in a data grant predicate`
- **AND** 只出现在列清单中的列可以修改类型，Grant 不变

#### Scenario: 修改列名
- **WHEN** 表属主修改谓词或列清单中的列的名称
- **THEN** 修改成功，Grant 照常生效

#### Scenario: 谓词使用的函数被删除
- **GIVEN** Grant 的谓词为 `f(k)`
- **WHEN** 删除函数 f（不带 CASCADE）
- **THEN** 报错并指出依赖它的 Grant；带 CASCADE 时该 Grant 被删除

#### Scenario: 被授予角色被删除
- **WHEN** 删除一个持有 Grant 的角色
- **THEN** 报错 `role … cannot be dropped because some objects depend on it`，DETAIL 列出 `target of data grant … on table …`；`pg_datagrant` 不变

#### Scenario: DROP OWNED 删除角色的 Grant
- **GIVEN** 角色 r 持有 Grant gr，同一张表上还有授给 PUBLIC 的 Grant gp 和授给其他角色的 Grant go
- **WHEN** 执行 `DROP OWNED BY r` 后再 `DROP ROLE r`
- **THEN** gr 被删除，gp、go 保留，`DROP ROLE r` 成功

#### Scenario: Filter 同样适用
- **WHEN** 删除 Filter 的谓词或保留列引用的列，或删除 Filter 的被授予角色
- **THEN** 行为与 Grant 相同
