# Spec Delta

## MODIFIED Requirements

### Requirement: 登记 Grant
系统 SHALL 提供 `CREATE [OR REPLACE] DATA GRANT 名称 AS 操作清单 ON 表 [WHERE 谓词] TO 被授予者[, …]` 登记 Grant。被授予者为角色名或 `PUBLIC`；省略 `WHERE` 表示谓词恒真。执行者 MUST 是表属主或超级用户。

#### Scenario: 使用默认参数
- **WHEN** 表属主执行 `CREATE DATA GRANT g_mgr AS SELECT ON dg_t TO mgr`
- **THEN** mgr 可以读取全部行、全部列

### Requirement: 操作清单的写法
操作清单 SHALL 采用 `操作 [ (列, …) | (ALL COLUMNS EXCEPT 列, …) ] [, …]` 的形式，紧跟在 `AS` 之后。操作为 SELECT、INSERT、UPDATE、DELETE，不区分大小写；列名规则同 SQL 标识符，可以加双引号。不符合写法时 MUST 报语法错误。

#### Scenario: 排除式列清单
- **WHEN** 执行 `CREATE DATA GRANT g AS SELECT (ALL COLUMNS EXCEPT ssn, salary), UPDATE (name) ON emp TO r`
- **THEN** SELECT 覆盖除 ssn、salary 外的全部列，UPDATE 只覆盖 name

#### Scenario: 写法错误
- **WHEN** 操作清单为 `SELECT (a`、`SELECT (a,)`、`SELECT (ALL COLUMNS a)`、`SELECT UPDATE` 或 `TRUNCATE`
- **THEN** 报语法错误，表和已有 Grant 不受影响

### Requirement: 操作清单的约束
DELETE MUST NOT 带列清单；同一操作 MUST NOT 在清单中出现两次；列 MUST 存在且不能是系统列。违反时登记 SHALL 报错。

#### Scenario: 违反约束
- **WHEN** 操作清单为 `DELETE (a)`、`SELECT, select`、`SELECT (nope)` 或 `SELECT (ctid)`
- **THEN** 登记分别报错：DELETE 不能带列清单、操作重复、列不存在、系统列不能使用

### Requirement: 谓词的约束
谓词 MUST 是单个布尔表达式，只能引用本表的列，MUST NOT 包含子查询、volatile 函数、聚合函数、窗口函数。违反时登记 SHALL 报错。

#### Scenario: 不允许的谓词
- **WHEN** 谓词为 `x > (SELECT 0)`、`x > random()`、`count(*) > 0`，或紧跟谓词后带有额外语句、子句
- **THEN** 登记报错，表和已有 Grant 不受影响

### Requirement: 登记 Filter
系统 SHALL 提供 `CREATE [OR REPLACE] DATA GRANT FILTER 名称 AS SELECT [ (保留列, …) ] ON 表 [WHERE 谓词] TO 被授予者[, …]` 登记 Filter。不写列清单时 SHALL 保留全部列；`()` 时 SHALL 一列都不保留。Filter 只作用于 SELECT，不单独授权。

#### Scenario: 空的保留列
- **WHEN** 执行 `CREATE DATA GRANT FILTER f AS SELECT () ON dg_f TO u` 后查询
- **THEN** 可见行照常返回，所有列均为 NULL

### Requirement: 管理权限与命名
只有表属主或超级用户 SHALL 能执行 `CREATE` 和 `DROP DATA GRANT`；它们只能作用于普通表。名称 MUST 是一个标识符，不带 schema 限定；在一张表内 MUST 唯一，Grant 与 Filter 共用同一命名空间。

#### Scenario: 非属主登记
- **WHEN** 非属主执行 `CREATE DATA GRANT`
- **THEN** 报错 `must be owner of table`

#### Scenario: 重名与非普通表
- **WHEN** 不使用 `OR REPLACE` 以已存在的名称登记（无论已有的是 Grant 还是 Filter），或者目标是视图
- **THEN** 分别报错 `already exists` 和 `only supported on plain tables`

### Requirement: 删除 Grant 与 Filter
`DROP DATA GRANT [IF EXISTS] 名称 ON 表` SHALL 删除该名称下的全部操作和全部被授予者；删除表时，表上的 Grant 和 Filter SHALL 一并删除。

#### Scenario: 删表连带删除
- **WHEN** 删除所有带 Grant 的测试表
- **THEN** `pg_datagrant` 中不再有记录

## ADDED Requirements

### Requirement: 整体替换
`CREATE OR REPLACE DATA GRANT` SHALL 在同表同名已存在时以新定义整体替换旧定义（权限、谓词、被授予者），不存在时作用同 `CREATE`。替换 MUST NOT 影响其他表上的同名 Grant。

#### Scenario: 替换谓词与列清单
- **GIVEN** 表上已有 Grant g = `SELECT (id, b)`，谓词 `x > 0`
- **WHEN** 执行 `CREATE OR REPLACE DATA GRANT g AS SELECT (id, c) ON t WHERE (y > 0) TO u`
- **THEN** 受限用户以新定义读取，旧定义及其依赖不再存在

#### Scenario: 不存在时直接创建
- **WHEN** 以 `OR REPLACE` 登记一个不存在的名称
- **THEN** 结果与不带 `OR REPLACE` 的登记相同

### Requirement: 多个被授予者
`TO` 后面的列表 SHALL 为每个被授予者建立同一权限清单与谓词的 Grant。这些 Grant 共享名称，被授予者可以各自独立生效；组合与判定规则与单被授予者时相同。`DROP` 和 `OR REPLACE` 作用于整个名称。

#### Scenario: 两个角色各自生效
- **WHEN** 执行 `CREATE DATA GRANT g AS SELECT (id) ON t TO r1, r2`
- **THEN** r1 和 r2 都能读到 id，组合规则与其他 Grant 相同

#### Scenario: 整体删除
- **WHEN** 删除该名称
- **THEN** 两个被授予者的行一并删除

### Requirement: 查看 Grant 与 Filter
系统 SHALL 提供 `pg_data_grants` 视图，每个（名称、被授予者、操作）一行，列出 schema、表、名称、类型（GRANT 或 FILTER）、被授予者、操作、列清单、列清单是否为排除式、谓词文本。视图对所有人可读，与 `pg_policies` 相同。`\d+ 表` SHALL 列出该表上的 Grant 和 Filter。

#### Scenario: 查询视图
- **WHEN** 对一条 `SELECT (ALL COLUMNS EXCEPT ssn), UPDATE (note)` 谓词 `region = 'east'` 的 Grant 查询 `pg_data_grants`
- **THEN** 返回两行：SELECT 一行（列清单为 `{ssn}`、排除式为真），UPDATE 一行（列清单为 `{note}`、排除式为假），谓词文本为 `region = 'east'::text`

#### Scenario: \d+ 列出授权
- **WHEN** 执行 `\d+ 表`
- **THEN** 在 Policies 段之后列出该表上的 Grant 和 Filter，每个名称与被授予者一行
