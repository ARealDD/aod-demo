# data-grant Specification

## Purpose

Data Grant 在 PostgreSQL 内核中按"操作 × 列 × 行谓词"授权，实现单元格级访问控制：受限用户只能读写被授权的行和单元格，无权读取的单元格读出为 NULL。

本文件是 Data Grant 全部外部可见行为的需求基线，自成一体，不依赖其他文档；实现与测试以本文件为准，行为变更通过 OpenSpec 变更流程修改本文件。Grant 授给数据角色；会话的判定身份是其身份上下文中的已启用数据角色集，上下文由连接提交的令牌建立（见 `identity` 规格）。

## 记号

| 记号 | 含义 |
|---|---|
| T、r、c | 受保护的表、表中一行、表中一列 |
| op | 操作：SELECT、INSERT、UPDATE、DELETE |
| Gᵢ | 当前用户适用的第 i 条 Grant：对其包含的每个 op 有列集 Cᵢ^op，所有 op 共用行谓词 Pᵢ |
| Fⱼ | 当前用户适用的第 j 条 Filter：保留列集 C'ⱼ，行谓词 Qⱼ |
| R^op(r) | 行条件：(∨{ Pᵢ(r) \| op ∈ Gᵢ }) ∧ (∧ⱼ Qⱼ(r))；Filter 部分只在 op = SELECT 时存在 |
| V_c^op(r) | 单元格条件：∨{ Pᵢ(r) \| c ∈ Cᵢ^op }；op = SELECT 且 c 不在 ∩ⱼ C'ⱼ 中时恒为假 |
| o、n | 一行修改前的旧值、修改后的新值 |
| W | 写语句的写入列集（见需求"写入列集"） |
| 受限用户 | 在受管表（开启了 `data_grants_only`，或数据库级强制开关打开时的业务表）上受 Data Grant 约束的会话：有上下文的会话；没有上下文时，既非超级用户也非表属主的用户 |
| u | 上下文的主体标识为 u、已启用角色集包含 Grant 被授予者的会话 |

## 示例数据

场景中引用的示例数据如下。

**示例 A**：表 `dg_t(id, x, y, a, b, c)`，受限用户 u 有 G1 = `SELECT (id, a, b)` 谓词 `x > 0`，G2 = `SELECT (id, a, c)` 谓词 `y > 0`。行：

| id | x | y | a | b | c |
|---|---|---|---|---|---|
| 1 | 1 | -1 | a1 | b1 | c1 |
| 2 | -1 | 1 | a2 | b2 | c2 |
| 3 | 1 | 1 | a3 | b3 | c3 |
| 4 | -1 | -1 | a4 | b4 | c4 |
| 5 | NULL | 1 | a5 | b5 | c5 |
| 6 | 1 | -1 | a6 | NULL | c6 |

**示例 B**：表 `emp(id, owner, phone, salary)`，行 1 属于 u，行 2 属于别人。Grant 授给 u 的数据角色：`SELECT (id, owner, phone), UPDATE (phone, owner)`，谓词 `owner = claim_text('sub')`。

**示例 C**：表 `dg_w(id, k, c1, c2)`，受限用户 u 有：
- g1 = `SELECT (id, c1, c2), UPDATE (id, c1, c2)`，谓词 `c1 > 10`；
- g2 = `SELECT (id, c2), UPDATE (id, c2), INSERT (id, k, c2), DELETE`，谓词 `k = 1`。

行：r1 = (1, 0, 20, 5) 命中 g1；r2 = (2, 1, 5, 5) 命中 g2，c1 被遮蔽；r3 = (3, 0, 5, 5) 都不命中。k 列完全不可读。

## Requirements

### Requirement: Grant 的组成
一条 Grant SHALL 由被授予者、目标表、操作清单和一个行谓词组成。被授予者 SHALL 是数据角色。操作清单中的每个操作 MAY 各带列清单；同一条 Grant 的所有操作 SHALL 共用这一个谓词。

#### Scenario: 一条 Grant 带两种操作
- **GIVEN** 数据角色 analyst 已存在
- **WHEN** 表属主登记 `CREATE DATA GRANT g ON emp AS SELECT (id, owner, phone), UPDATE (phone, owner) WHERE (owner = claim_text('sub')) TO analyst`
- **THEN** 系统记录两个操作：SELECT 覆盖 id、owner、phone，UPDATE 覆盖 owner、phone
- **AND** 两个操作使用同一个谓词

### Requirement: Filter 只作用于 SELECT
一条 Filter SHALL 由被授予者、目标表、保留列和行谓词组成，只作用于 SELECT。Filter MUST NOT 单独授予任何权限，只收窄 Grant 授予的 SELECT 范围。

#### Scenario: Filter 收窄读
- **GIVEN** 表 `dg_f(id, region, note, memo)` 有行 (1, east) 和 (2, west)；受限用户有 Grant `SELECT, INSERT, UPDATE`（全部列、无谓词）和 Filter（保留 id、region、note，谓词 `region = 'east'`）
- **WHEN** 该用户执行 `SELECT * FROM dg_f`
- **THEN** 只返回行 1，且 memo 为 NULL

#### Scenario: 只有 Filter 时没有任何权限
- **WHEN** 受限用户在某表上只有 Filter、没有 Grant，执行 `SELECT count(*)`
- **THEN** 结果为 0

### Requirement: Grant 与 Filter 的组合
同一操作的各条 Grant SHALL 取或；各条 Filter SHALL 取且；两者再取且。不适用于当前用户的 Grant 和 Filter MUST NOT 参与计算。

#### Scenario: 多条 Grant 取并
- **WHEN** 示例 A 的用户 u 执行 `SELECT id FROM dg_t`
- **THEN** 返回满足 `x > 0 OR y > 0` 的行 1、2、3、5、6，不返回行 4

#### Scenario: Filter 与 Grant 取交
- **WHEN** 在示例 A 上再给 u 加 Filter（保留 id、a、c，谓词 `id <> 3`）后执行 `SELECT * FROM dg_t`
- **THEN** 返回行 1、2、5、6，且 b 列全部为 NULL

#### Scenario: 不适用的 Grant 不参与
- **WHEN** 一个没有任何适用 Grant 的角色查询示例 A 的表（表上有授给其他角色的 Grant）
- **THEN** 返回 0 行

### Requirement: 谓词按原值求值
谓词 SHALL 按行的原始值求值，不受遮蔽影响；谓词结果为 NULL 时 SHALL 按"不满足"处理。

#### Scenario: 谓词为 NULL
- **WHEN** 示例 A 的用户 u 读取行 5（x 为 NULL，y = 1）
- **THEN** b 被遮蔽为 NULL，c 返回 c5

### Requirement: 判定身份
上下文存在时，判定身份 SHALL 是上下文中的已启用角色集；Data Grant 只对被授予者在这个集合中的条目生效。上下文不存在时，角色集为空，Data Grant 一律不命中。

`session_user`、`current_user`、数据库角色之间的成员关系 MUST NOT 参与 Data Grant 的判定。`PUBLIC` 不再作为被授予者，系统 MUST NOT 提供"对所有人生效"的 Data Grant。

#### Scenario: 通过角色成员关系获得 Grant
- **GIVEN** 数据库角色 boss 是 mgr 的成员，表上有授给数据角色 mgr 的 Grant，上下文中的角色集不含 mgr
- **WHEN** boss 在上下文内查询该表
- **THEN** 不命中 mgr 的 Grant，返回 0 行

#### Scenario: 角色集命中
- **GIVEN** 上下文中的已启用角色集为 {analyst}，表上有授给 analyst 的 Grant
- **WHEN** 在上下文内查询该表
- **THEN** 按该 Grant 的行列条件返回

#### Scenario: 角色集不含被授予者
- **GIVEN** 表上有授给 analyst 的 Grant，上下文中的角色集为 {op_agent}
- **WHEN** 在上下文内查询该表
- **THEN** 返回 0 行，不因为连接账号是 analyst 而放行

#### Scenario: 没有上下文
- **GIVEN** 表上有授给 analyst 的 Grant
- **WHEN** 在没有上下文的连接上查询该表
- **THEN** Data Grant 不命中，结果与"没有 Grant"相同

#### Scenario: 连接账号的成员关系不参与
- **GIVEN** 连接账号是数据库角色 boss，boss 是 mgr 的成员；上下文中的角色集不含任何被授予者
- **WHEN** 在上下文内查询表
- **THEN** 不因为 boss 继承了 mgr 的权限而命中授给 mgr 的 Grant

### Requirement: 单元格能否执行操作
单元格 (r, c) 能否执行 op SHALL 由 R^op(r) 与 V_c^op(r) 共同决定。

#### Scenario: 同一列在不同行上权限不同
- **WHEN** 示例 C 的用户 u 查询 `is_column_authorized(c1, 'UPDATE')`
- **THEN** r1 为真，r2 为假

### Requirement: 登记 Grant
系统 SHALL 提供 `CREATE [OR REPLACE] DATA GRANT 名称 AS 操作清单 ON 表 [WHERE (谓词)] TO 被授予者[, …]` 登记 Grant。被授予者 SHALL 是数据角色的名称，在数据角色命名空间内解析；数据库角色名与 `PUBLIC` SHALL 被拒绝。谓词括在圆括号中；省略 `WHERE` 表示谓词恒真。执行者 MUST 是表属主或超级用户。

#### Scenario: 使用默认参数
- **GIVEN** 数据角色 mgr 已存在
- **WHEN** 表属主执行 `CREATE DATA GRANT g_mgr AS SELECT ON dg_t TO mgr`
- **THEN** mgr 可以读取全部行、全部列

#### Scenario: 被授予者是数据库角色
- **GIVEN** 数据库角色 regress_user 存在，且没有同名数据角色
- **WHEN** 执行 `CREATE DATA GRANT g AS SELECT ON t TO regress_user`
- **THEN** 报错提示数据角色不存在，表和已有 Grant 不受影响

#### Scenario: 被授予者是 PUBLIC
- **WHEN** 执行 `CREATE DATA GRANT g AS SELECT ON t TO PUBLIC`
- **THEN** 报错，`PUBLIC` 不再是允许的被授予者

### Requirement: 操作清单的写法
操作清单 SHALL 采用 `操作 [ (列, …) | (ALL COLUMNS EXCEPT 列, …) ] [, …]` 的形式，紧跟在 `AS` 之后。操作为 SELECT、INSERT、UPDATE、DELETE，不区分大小写；列名规则同 SQL 标识符，可以加双引号。不符合写法时 MUST 报语法错误。

#### Scenario: 排除式列清单
- **WHEN** 执行 `CREATE DATA GRANT g AS SELECT (ALL COLUMNS EXCEPT ssn, salary), UPDATE (name) ON emp TO r`
- **THEN** SELECT 覆盖除 ssn、salary 外的全部列，UPDATE 只覆盖 name

#### Scenario: 写法错误
- **WHEN** 操作清单为 `SELECT (a`、`SELECT (a,)`、`SELECT (ALL COLUMNS a)`、`SELECT UPDATE` 或 `TRUNCATE`
- **THEN** 报语法错误，表和已有 Grant 不受影响

### Requirement: 未写列清单与新增列
不写列清单的操作 SHALL 覆盖全部列，包括以后新增的列；`ALL COLUMNS EXCEPT` SHALL 覆盖除所列之外的全部列，同样包括以后新增的列（在使用时展开）。

#### Scenario: 新增列自动可见
- **GIVEN** 用户有 `SELECT (ALL COLUMNS EXCEPT ssn, salary)`
- **WHEN** 表属主执行 `ALTER TABLE … ADD COLUMN email text` 并写入数据
- **THEN** 该用户能读到 email 的原值

### Requirement: 操作清单的约束
DELETE MUST NOT 带列清单；同一操作 MUST NOT 在清单中出现两次；列 MUST 存在且不能是系统列。违反时登记 SHALL 报错。

#### Scenario: 违反约束
- **WHEN** 操作清单为 `DELETE (a)`、`SELECT, select`、`SELECT (nope)` 或 `SELECT (ctid)`
- **THEN** 登记分别报错：DELETE 不能带列清单、操作重复、列不存在、系统列不能使用

### Requirement: 谓词的约束
谓词 MUST 是单个布尔表达式，只能引用本表的列、常量、`claim_text`、`claim_json` 以及不违反下列限制的普通函数，MUST NOT 包含子查询、volatile 函数、聚合函数、窗口函数。违反时登记 SHALL 报错。

#### Scenario: 不允许的谓词
- **WHEN** 谓词为 `x > (SELECT 0)`、`x > random()`、`count(*) > 0`，或紧跟谓词后带有额外语句、子句
- **THEN** 登记报错，表和已有 Grant 不受影响

#### Scenario: 引用 claim
- **WHEN** 谓词为 `region = claim_text('region')`
- **THEN** 登记成功

### Requirement: 谓词读取上下文 claim
系统 SHALL 提供 `claim_text(key)` 与 `claim_json(key)` 两个函数，供 Data Grant 谓词读取上下文中的 claim。

- `claim_text(key)` SHALL 按 `claims ->> key` 求值，`claim_json(key)` SHALL 按 `claims -> key` 求值；
- 只读生效令牌中已纳入上下文的 claim；访问令牌的 claim 在带最终用户令牌时不可见；
- 没有上下文、key 不在纳入清单、或 claim 不存在时，两者都返回 NULL；
- 两者 MUST 标记为 `STABLE` 且不参与并行执行；
- 对所有人可执行，不暴露原始令牌。

#### Scenario: 读取 claim
- **GIVEN** 上下文中的 claim 为 `{"sub": "wang", "region": "east"}`
- **WHEN** 执行 `SELECT claim_text('region'), claim_json('region')`
- **THEN** 返回 `east` 与 `"east"`

#### Scenario: claim 缺失
- **WHEN** 执行 `SELECT claim_text('missing')`
- **THEN** 返回 NULL

#### Scenario: 没有上下文
- **WHEN** 在没有上下文的连接上执行 `SELECT claim_text('region')`
- **THEN** 返回 NULL

#### Scenario: 应用 claim 不可见
- **GIVEN** 请求同时带有访问令牌与最终用户令牌，访问令牌有 claim `tier = gold`，最终用户令牌没有
- **WHEN** 执行 `SELECT claim_text('tier')`
- **THEN** 返回 NULL

### Requirement: 登记 Filter
系统 SHALL 提供 `CREATE [OR REPLACE] DATA GRANT FILTER 名称 AS SELECT [ (保留列, …) ] ON 表 [WHERE (谓词)] TO 被授予者[, …]` 登记 Filter。不写列清单时 SHALL 保留全部列；`()` 时 SHALL 一列都不保留。Filter 只作用于 SELECT，不单独授权。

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

### Requirement: 登记与删除立即生效
Grant、Filter 的登记和删除 SHALL 立即生效：已缓存的执行计划在下次使用时重新改写。

#### Scenario: 预备语句跟随 Grant 变化
- **GIVEN** 示例 A 的用户 u 已执行过预备语句 `SELECT id, b, c FROM dg_t`，返回行 1、2、3、5、6
- **WHEN** 表属主删除 G2 后，u 再次执行该预备语句
- **THEN** 只返回行 1、3、6，c 全部为 NULL

### Requirement: 依赖对象与数据角色变化后的行为
Grant 和 Filter SHALL 依赖所在的表、谓词引用的对象（列、函数、运算符、类型等）、列清单中的列（包括 `ALL COLUMNS EXCEPT` 所列的列）以及被授予的数据角色。删除被依赖的列或函数 MUST 报错并指出依赖它的 Grant；带 CASCADE 时整条 Grant 的全部操作 SHALL 一并删除。谓词引用的列 MUST NOT 修改类型。被授予的数据角色仍持有 Grant 时 `DROP DATA ROLE` MUST 报错；删除该角色的 Grant 之后才能删除角色。数据库角色的删除与 `DROP OWNED BY` MUST NOT 影响任何 Grant。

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

#### Scenario: 被授予的数据角色被删除
- **GIVEN** 数据角色 dg_dep 持有 Grant dep_d
- **WHEN** 执行 `DROP DATA ROLE dg_dep`
- **THEN** 报错 `cannot drop data role "dg_dep" because data grants depend on it`，`pg_datagrant` 不变
- **AND** 删除 dep_d 之后，`DROP DATA ROLE dg_dep` 成功

#### Scenario: 数据库角色的变化不影响 Grant
- **WHEN** 删除一个数据库角色，或执行 `DROP OWNED BY` 该角色
- **THEN** 所有 Grant 与 Filter 保持不变

#### Scenario: Filter 同样适用
- **WHEN** 删除 Filter 的谓词或保留列引用的列，或删除 Filter 的被授予数据角色
- **THEN** 行为与 Grant 相同

### Requirement: 启用开关
表选项 `data_grants_only` 的含义 SHALL 是：该表只按上下文判定，账号的表权限与 RLS 不再生效。没有上下文时，该表上的 Data Grant 不命中，读取返回 0 行，写入按"没有对应 Grant"报错。

未带该标签的表，在数据库级强制开关关闭时 SHALL 保持 PG 原有行为，不参与 Data Grant。

#### Scenario: 带标签的表只认上下文
- **GIVEN** 示例 A 的表开启了 `data_grants_only`，连接账号有 SELECT 权限与 Grant
- **WHEN** 在没有上下文的连接上执行 `SELECT count(*)`
- **THEN** 返回 0 行

#### Scenario: 未开启时不生效
- **WHEN** 示例 A 的表登记了 Grant 但未开启 `data_grants_only`，强制开关关闭，用户 u 执行 `SELECT count(*)`
- **THEN** 结果为 6

### Requirement: 数据库级强制开关
系统 SHALL 提供数据库级布尔开关 `data_grants_mandatory`，默认关闭，只有超级用户能修改。打开时，所有业务表 SHALL 按 `data_grants_only` 表的规则判定；关闭时，只有带该标签的表受管。系统目录与系统函数不受开关影响。

#### Scenario: 打开后所有业务表受管
- **GIVEN** 开关打开，表 dg_t 没有 `data_grants_only` 标签
- **WHEN** 在上下文内查询 dg_t，上下文角色集没有任何对应 Grant
- **THEN** 返回 0 行

#### Scenario: 默认关闭
- **GIVEN** 开关未设置
- **WHEN** 查询未打标签的表
- **THEN** 按账号的 `GRANT` 与 RLS 判定，与 Data Grant 无关

### Requirement: 豁免
没有上下文时，超级用户与表属主 MUST NOT 受 Data Grant 约束；经普通视图访问时，按视图属主判断是否豁免。上下文存在时 MUST NOT 有任何豁免：属主在受管表上同样只按上下文的角色集与 claim 判定，切换到对象属主（`SECURITY DEFINER` 函数、普通视图等）也不改变这一点。

无上下文时的属主豁免是暂定规则，最终语义待定。

#### Scenario: 表属主读取
- **GIVEN** 表带有 `data_grants_only` 标签
- **WHEN** 表属主在没有上下文的连接上执行 `SELECT *`
- **THEN** 返回全部 6 行的原值

#### Scenario: 超级用户读取
- **WHEN** 超级用户执行 `SELECT *`
- **THEN** 返回全部 6 行的原值

#### Scenario: 属主在上下文内
- **GIVEN** 表属主创建了上下文，角色集为 {analyst}，表上有授给 analyst 的部分列 Grant
- **WHEN** 属主在上下文内查询
- **THEN** 看到的是被授予的列与行，而不是全部原值

#### Scenario: 超级用户属主的 SECURITY DEFINER 函数
- **GIVEN** 超级用户创建了执行 `SELECT count(*)` 的 `SECURITY DEFINER` 函数，上下文角色集的 Grant 只命中部分行
- **WHEN** 在上下文内调用该函数
- **THEN** 结果是被授予的行数，不因函数属主是超级用户而豁免

### Requirement: 与 PG 表权限和 RLS 共存
未受管的表 SHALL 照常检查 PG 表权限与 RLS。受管表在上下文存在时，SHALL 跳过账号的表权限、列权限与 RLS 策略，判定只来自 Data Grant；表与 RLS 的存在 MUST NOT 产生额外的放行或拦截。

#### Scenario: 缺少表权限
- **WHEN** 表未打标签、强制开关关闭，账号没有 SELECT 权限
- **THEN** 报错 `permission denied for table`

#### Scenario: 受管表跳过账号权限
- **GIVEN** 表打了标签，账号没有任何表权限，上下文中有对应 Grant
- **WHEN** 在上下文内查询
- **THEN** 正常返回被授予的行与列，不报权限错误

#### Scenario: 与 RLS 叠加
- **GIVEN** 受管表上定义了只允许 `id = 1` 的 RLS 策略，Data Grant 允许全部行
- **WHEN** 在上下文内查询
- **THEN** 返回全部被授予的行，RLS 策略不参与

### Requirement: 系统对象的例外
上下文存在时，`pg_catalog`、`information_schema` 命名空间下的关系与 `pg_catalog` 中的函数 SHALL 始终可读、可执行，不受 Data Grant 与强制开关的约束。其他 schema 中的业务对象按本规格判定。

#### Scenario: 系统目录可读
- **GIVEN** 上下文中的角色集没有任何 Grant，强制开关打开
- **WHEN** 查询 `pg_class` 或调用 `current_database()`
- **THEN** 正常返回，不报错、不遮蔽

### Requirement: 经视图访问时的身份
上下文存在时，经视图访问 SHALL 按上下文判定：普通视图与 `security_invoker` 视图都按查询者的上下文改写底层表，视图属主不参与。视图本身的 SELECT 权限在上下文内 SHALL 跳过。没有上下文时，按原有规则（普通视图按属主、`security_invoker` 视图按调用者）。

#### Scenario: 两种视图
- **GIVEN** 表属主建普通视图和 `security_invoker` 视图，上下文角色集有部分列的 Grant
- **WHEN** 在上下文内分别查询两个视图
- **THEN** 两者都只返回被授予的列与行，与直接查表相同

### Requirement: 函数内部的查询
上下文存在时，函数内部执行的查询 SHALL 按上下文判定，与函数的 `SECURITY DEFINER` 属性及属主无关。函数的 EXECUTE 权限仍按账号检查。没有上下文时，按原有规则（`SECURITY DEFINER` 函数按属主，其他按调用者）。

#### Scenario: 两种函数
- **GIVEN** 表有 2 行，上下文角色集的 Grant 只命中其中 1 行；表属主创建了执行 `SELECT count(*)` 的 `SECURITY DEFINER` 函数和普通函数
- **WHEN** 在上下文内分别调用两个函数
- **THEN** 结果都是 1

### Requirement: 计划缓存
同一个预备语句或缓存计划，在当前内容 ID 变化后、切换当前角色后、或在 Grant、Filter、表选项变化后，SHALL 在下次执行时重新改写。内容 ID 相同、当前角色相同的执行 SHALL 复用计划。

#### Scenario: 切换角色
- **WHEN** 同一个预备语句先在表属主下执行、再 `SET ROLE` 为 u 执行，两次都没有上下文
- **THEN** 两次都不命中 Data Grant，结果与没有 Grant 时相同

#### Scenario: 切换身份
- **GIVEN** 同一个预备语句，先在角色集为 {analyst} 的上下文中执行，再在角色集为 {op_agent} 的上下文中执行
- **THEN** 第二次按 op_agent 的 Grant 重新改写，不使用第一次的计划

### Requirement: 行可见性
受限用户 SHALL 只看到 R^SELECT 为真的行。用户在该表上没有任何 SELECT Grant 时，查询 SHALL 返回 0 行而不报错。

#### Scenario: 不满足任何 Grant 的行
- **WHEN** 示例 A 的用户 u 查询
- **THEN** 行 4 不返回

### Requirement: 单元格遮蔽
可见行上 V_c^SELECT 为假的单元格 SHALL 返回 NULL；不被任何 SELECT Grant 覆盖或被 Filter 去掉的列 SHALL 整列为 NULL。

#### Scenario: 示例 A 的结果
- **WHEN** 示例 A 的用户 u 执行 `SELECT * FROM dg_t ORDER BY id`
- **THEN** 结果为 (1, NULL, NULL, a1, b1, NULL)、(2, NULL, NULL, a2, NULL, c2)、(3, NULL, NULL, a3, b3, c3)、(5, NULL, NULL, a5, NULL, c5)、(6, NULL, NULL, a6, NULL, NULL)

### Requirement: 遮蔽在读出时生效
WHERE、JOIN、ORDER BY、GROUP BY、聚合和窗口函数 SHALL 只看到遮蔽后的值；用户自定义函数 MUST NOT 看到原值，也 MUST NOT 看到 R^SELECT 之外的行。

#### Scenario: 不能用条件探测被遮蔽的值
- **WHEN** 示例 A 的用户 u 执行 `SELECT id FROM dg_t WHERE b = 'b2'`
- **THEN** 返回 0 行

#### Scenario: 用户函数只看到遮蔽值
- **WHEN** u 在 WHERE 中调用一个会输出参数的低代价函数 `f(a || '/' || coalesce(b, '-'))`
- **THEN** 函数只收到 a1/b1、a2/-、a3/b3、a5/-、a6/- 五个值

### Requirement: 各种读取方式适用同一规则
子查询、CTE、视图、LATERAL、子查询对外层的引用、整行引用 SHALL 适用同一遮蔽规则；外连接补出的空行，其整行引用 SHALL 仍为 NULL。

#### Scenario: 整行引用
- **WHEN** 示例 A 的用户 u 执行 `SELECT row_to_json(t) FROM dg_t t`
- **THEN** 每行 JSON 中 x、y 为 null，b、c 与需求"单元格遮蔽"的结果相同

#### Scenario: 外连接
- **WHEN** u 执行 `SELECT u.b, t IS NULL FROM dg_u u LEFT JOIN dg_t t ON t.b = u.b`（dg_u 含 b1、b2、zz）
- **THEN** b1 匹配到行 1；b2、zz 未匹配，`t IS NULL` 为真

### Requirement: 读出后写出的数据
`COPY t TO`、`INSERT … SELECT`、`CREATE TABLE AS` SHALL 读到并写出遮蔽后的值。

#### Scenario: COPY TO
- **WHEN** 示例 A 的用户 u 执行 `COPY dg_t TO stdout`
- **THEN** 输出 5 行，内容与需求"单元格遮蔽"的结果相同

### Requirement: 遮蔽对统计结果的影响
`count(*)` SHALL 计入有遮蔽单元格的行；`count(列)`、`sum` 等 SHALL 忽略遮蔽值；GROUP BY SHALL 把原本为 NULL 与被遮蔽为 NULL 的值归为同一组。

#### Scenario: 计数
- **WHEN** 示例 A 的用户 u 执行 `SELECT count(*), count(b), count(c), count(x) FROM dg_t`
- **THEN** 结果为 5、2、3、0

### Requirement: 系统列不遮蔽
系统列（如 ctid）MUST NOT 被遮蔽。

#### Scenario: 读取 ctid
- **WHEN** 受限用户查询 `SELECT ctid, id`
- **THEN** 可见行的 ctid 返回实际值

### Requirement: 加锁读
`SELECT … FOR UPDATE/SHARE` SHALL 只按 SELECT 的规则处理，不要求行可更新。

#### Scenario: 只有 SELECT Grant 时加锁
- **WHEN** 只有 SELECT Grant 的受限用户执行 `SELECT id FROM t FOR UPDATE`
- **THEN** 返回全部可见行，不报错

### Requirement: 判别函数：能否读
`is_column_authorized(列)` SHALL 返回这一行的这个单元格能否读，用于区分原本为 NULL 与因无权而为 NULL。

#### Scenario: 区分两种 NULL
- **WHEN** 示例 A 的用户 u 查询行 6 的 `b, is_column_authorized(b)` 和行 2 的同样内容
- **THEN** 行 6 为 (NULL, 真)，行 2 为 (NULL, 假)

### Requirement: 判别函数：能否执行操作
`is_column_authorized(列, 操作)` SHALL 返回这个单元格能否执行该操作，操作取 `'SELECT'`、`'INSERT'` 或 `'UPDATE'`。`'UPDATE'` 为真表示一条只写这一列的 UPDATE 在这一行上不会被跳过；新值能否通过事后校验不在判断范围内。

#### Scenario: 判断可写
- **WHEN** 示例 C 的用户 u 查询 `is_column_authorized(c2, 'UPDATE')` 和 `is_column_authorized(k, 'INSERT')`
- **THEN** c2 在 r1、r2 上都为真；k 在 r1 上为假，在 r2 上为真

### Requirement: 判别函数：不支持 DELETE
`is_column_authorized` 的操作参数 MUST NOT 为 `'DELETE'`，因为 DELETE 是整行操作。

#### Scenario: 传入 DELETE
- **WHEN** 调用 `is_column_authorized(c1, 'DELETE')`
- **THEN** 报错 `invalid operation "DELETE"`

### Requirement: 判别函数：参数必须是列
`is_column_authorized` 的第一个参数 MUST 直接写列名（可带表别名），并且是本查询或外层查询 FROM 中直接出现的表的列；传字符串常量、表达式或视图的列时，SHALL 在执行时报错。

#### Scenario: 传入表达式
- **WHEN** 调用 `is_column_authorized(b || 'x')`、`is_column_authorized('salary')` 或传入视图的列
- **THEN** 报错 `argument of is_column_authorized must be a column of a table referenced directly in the query`

### Requirement: 判别函数：恒为真的情况
对未受保护的表、豁免用户和系统列，`is_column_authorized` SHALL 恒为真。

#### Scenario: 未受保护的表
- **WHEN** 对未开启 `data_grants_only` 的表调用 `is_column_authorized(b)`
- **THEN** 每行都为真

### Requirement: 判别函数：在 RETURNING 中
`is_column_authorized` 用在 RETURNING 中时，SHALL 按返回的那一版行（旧值或新值）求值。

#### Scenario: 更新后不再可读
- **GIVEN** SELECT Grant 的谓词为 `status = 'open'`，UPDATE Grant 覆盖 status
- **WHEN** 受限用户执行 `UPDATE t SET status = 'closed' WHERE id = 1 RETURNING is_column_authorized(note)`
- **THEN** 返回假

### Requirement: 判别函数：用于筛选
`is_column_authorized` SHALL 可以用在 WHERE 中，按"能做什么"筛选行。

#### Scenario: 筛选可读的行
- **WHEN** 示例 A 的用户 u 执行 `SELECT id FROM dg_t WHERE is_column_authorized(c)`
- **THEN** 返回行 2、3、5

### Requirement: 只能修改看得见的行
UPDATE 和 DELETE SHALL 只作用于 R^SELECT 为真的行。单元格 MAY 可写而不可读。

#### Scenario: 修改别人的行
- **WHEN** 示例 B 中 u 执行 `UPDATE emp SET phone = 'x'`
- **THEN** 只更新行 1，行 2 被跳过，结果为 `UPDATE 1`

#### Scenario: 可写不可读
- **GIVEN** 用户有 `SELECT (id)` 和 `UPDATE (pw)`
- **WHEN** 执行 `UPDATE c2 SET pw = 'new' WHERE id = 1`
- **THEN** 更新成功，但该用户读到的 pw 仍为 NULL

### Requirement: 写入列集
写入列集 W SHALL 按语句中写出的列确定：UPDATE 取 SET 列表，INSERT 取显式给出的列（不写列名时，按提供的值对应到前几列）。判断 MUST NOT 依赖值是否真的变化；未写出的列取默认值，不参与判断。

#### Scenario: 未授权的列出现在 SET 中
- **WHEN** 示例 B 中 u 执行 `UPDATE emp SET phone = 'y', salary = 0`
- **THEN** 两行都被跳过，结果为 `UPDATE 0`

### Requirement: UPDATE 的前置与后置条件
UPDATE 中，旧值不满足 R^SELECT(o) ∧ R^UPDATE(o) ∧（对 W 中每一列 c：V_c^UPDATE(o)）的行 SHALL 被跳过；新值不满足 R^UPDATE(n) ∧（对 W 中每一列 c：V_c^UPDATE(n)）时，整条语句 SHALL 报错。

#### Scenario: 把行改出范围
- **WHEN** 示例 B 中 u 执行 `UPDATE emp SET owner = '<另一个用户>'`
- **THEN** 报错 `new row violates data grants for table "emp"`，数据不变

#### Scenario: 把单元格改出范围
- **WHEN** 示例 C 中 u 执行 `UPDATE dg_w SET c1 = 5 WHERE id = 1`
- **THEN** 报错 `new row violates data grants`

### Requirement: DELETE 的前置条件
DELETE 中，不满足 R^SELECT(o) ∧ R^DELETE(o) 的行 SHALL 被跳过。

#### Scenario: 只删有 DELETE 权限的行
- **WHEN** 示例 C 中 u 执行 `DELETE FROM dg_w`
- **THEN** 只删除 r2

### Requirement: INSERT 的后置条件
INSERT 中，新行不满足 R^INSERT(n) ∧（对 W 中每一列 c：V_c^INSERT(n)）时，整条语句 SHALL 报错。

#### Scenario: 插入范围外的行或列
- **WHEN** 示例 C 中 u 执行 `INSERT INTO dg_w (id, k, c2) VALUES (9, 0, 9)` 或 `INSERT INTO dg_w (id, k, c1) VALUES (9, 1, 9)`
- **THEN** 都报错 `new row violates data grants`

#### Scenario: 插入范围内的行
- **WHEN** u 执行 `INSERT INTO dg_w (id, k, c2) VALUES (9, 1, 9)`
- **THEN** 插入成功

### Requirement: 跳过与报错的分界
按旧值判断不在写范围内的行或单元格 SHALL 被跳过，效果与 WHERE 没有选中相同，且不计入影响行数；调用方给出的新值越出范围时 SHALL 报错。

#### Scenario: 同一语句中的两种情况
- **WHEN** 示例 B 中 u 执行 `UPDATE emp SET owner = '<另一个用户>'`
- **THEN** 行 2 因旧值不在范围内被跳过，行 1 因新值越出范围导致整条语句报错

### Requirement: 没有对应 Grant 时报错
UPDATE、DELETE 要求至少有一条该操作的 Grant 和至少一条 SELECT Grant；INSERT 要求至少有一条 INSERT Grant。不满足时，整条语句 SHALL 在执行前报错。

#### Scenario: 没有对应 Grant
- **WHEN** 示例 B 中 u 执行 `DELETE FROM emp` 或 `INSERT INTO emp …`
- **THEN** 报错 `permission denied for table emp`，详情为 `No data grant allows DELETE`（或 INSERT）

#### Scenario: 没有 SELECT Grant
- **WHEN** 只有 `UPDATE (pw)` 的用户执行 `UPDATE c2 SET pw = 'new'`
- **THEN** 报错，详情为 `No data grant allows SELECT on this table`

### Requirement: Filter 不约束写
Filter 的行条件和保留列 MUST NOT 限制写入的列或新值，只通过需求"只能修改看得见的行"间接限制可修改的行。

#### Scenario: 写入 Filter 范围外
- **GIVEN** 需求"Filter 只作用于 SELECT"场景中的 `dg_f`
- **WHEN** 用户执行 `UPDATE dg_f SET memo = 'x'`、`UPDATE dg_f SET region = 'west' WHERE id = 1` 和 `INSERT INTO dg_f VALUES (3, 'west', …)`
- **THEN** 三条语句都成功；第一条只更新行 1（行 2 不可见）

### Requirement: 触发器与生成列
BEFORE 触发器、生成列改动的列 MUST NOT 计入 W；UPDATE 和 INSERT 的后置条件 SHALL 在触发器执行之后的新行上检查。

#### Scenario: 触发器把谓词列改出范围
- **GIVEN** Grant 谓词为 `id >= 1`，BEFORE UPDATE 触发器把 id 改为 -1
- **WHEN** 受限用户执行只写 b 的 UPDATE
- **THEN** 报错 `new row violates data grants`

### Requirement: 经视图写入
经视图写入时，SHALL 按需求"经视图访问时的身份"确定身份，规则与直接写基表相同。

#### Scenario: security_invoker 视图
- **WHEN** 示例 C 的用户 u 经 security_invoker 视图执行 `UPDATE … SET c2 = c1`
- **THEN** 与直接对 dg_w 执行时一样报错（见需求"SET 直接读到遮蔽单元格"）

### Requirement: 写语句的 WHERE 与 RETURNING 用遮蔽值
写语句中的 WHERE 和 RETURNING SHALL 读到遮蔽后的值，与 SELECT 一致。

#### Scenario: 预览与修改选中相同的行
- **WHEN** 示例 C 中 u 执行 `UPDATE dg_w SET c2 = 0 WHERE c1 > 0`
- **THEN** 只更新 r1，与 `SELECT id FROM dg_w WHERE c1 > 0` 选中的行相同

### Requirement: 写语句不能引用完全不可读的列
写语句的 WHERE 或 SET 右侧 MUST NOT 引用当前用户完全不可读的列（没有任何 SELECT Grant 覆盖，或被 Filter 去掉）；否则 SHALL 在改写阶段报错。整行引用视为引用了全部列。

#### Scenario: 引用不可读的列
- **WHEN** 示例 C 中 u 执行 `UPDATE dg_w SET c2 = 0 WHERE k = 1`、`UPDATE dg_w SET c2 = k` 或 `UPDATE dg_w SET c2 = 0 WHERE dg_w IS NOT NULL`
- **THEN** 都报错 `column "k" of table "dg_w" is not readable under data grants`

### Requirement: SET 直接读到遮蔽单元格
SET 右侧直接引用的单元格（属于目标表，或 `UPDATE … FROM` 中的表）在某个实际被更新的行上不可读时，整条语句 SHALL 报错。判断依据是是否读取了该单元格，而不是结果是否为 NULL。

#### Scenario: 读到遮蔽单元格
- **WHEN** 示例 C 中 u 执行 `UPDATE dg_w SET c2 = c1 WHERE id IN (1, 2)` 或 `UPDATE dg_w SET c2 = coalesce(c1, 0) WHERE id = 2`
- **THEN** 报错 `new value depends on a cell of column "c1" … that is not readable`，并提示在 WHERE 中加 `is_column_authorized`

#### Scenario: 显式排除不可读的行
- **WHEN** u 执行 `UPDATE dg_w SET c2 = c1 WHERE id IN (1, 2) AND is_column_authorized(c1)`
- **THEN** 只更新 r1，c2 变为 20

### Requirement: 写语句中嵌套 SELECT 的读
写语句中嵌套的 SELECT（SET 中的子查询、`INSERT … SELECT`、CTE、FROM 中的子查询）读取受保护表时 SHALL 按 SELECT 规则遮蔽，读到 NULL 而不报错。

#### Scenario: 子查询读到遮蔽值
- **GIVEN** 表 c4u 的 secret 列只在 `k = 1` 的行上可读；目标表 c4t 有行 (1, v1)、(2, v2)
- **WHEN** 受限用户执行 `UPDATE c4t SET v = (SELECT secret FROM c4u WHERE c4u.id = c4t.id)`
- **THEN** 更新 2 行，c4t 行 2 的 v 变为 NULL

#### Scenario: 直接引用时仍报错
- **WHEN** 同一用户执行 `UPDATE c4t SET v = c4u.secret FROM c4u WHERE c4t.id = c4u.id`
- **THEN** 按需求"SET 直接读到遮蔽单元格"报错

### Requirement: RETURNING 的遮蔽
RETURNING SHALL 按返回的那一版行遮蔽：UPDATE、INSERT 返回新值，DELETE 返回旧值。返回新值时，若新行已不满足 R^SELECT，所有列 SHALL 返回 NULL 而不报错，该行仍计入影响行数。

#### Scenario: 更新后不再可读
- **GIVEN** SELECT Grant 的谓词为 `status = 'open'`，UPDATE Grant 覆盖 status
- **WHEN** 受限用户执行 `UPDATE dg_r SET status = 'closed' RETURNING *`
- **THEN** 返回一行全 NULL，结果为 `UPDATE 1`

### Requirement: 不支持 ON CONFLICT 与 MERGE
受限用户以受保护表为目标执行 `INSERT … ON CONFLICT` 或 MERGE 时，SHALL 报错。

#### Scenario: 不支持的语句
- **WHEN** 示例 C 中 u 执行 `INSERT … ON CONFLICT DO NOTHING` 或 `MERGE INTO dg_w …`
- **THEN** 报错 `is not supported on table "dg_w" protected by data grants`

### Requirement: 不支持 COPY FROM
受限用户对受保护表执行 `COPY … FROM` 时 SHALL 报错。

#### Scenario: COPY FROM
- **WHEN** 示例 A 的用户 u 执行 `COPY dg_t FROM stdin`
- **THEN** 报错 `COPY FROM not supported on table "dg_t" protected by data grants`

### Requirement: TRUNCATE 不受约束
TRUNCATE MUST NOT 受 Data Grant 约束，只由 PG 的 TRUNCATE 权限控制。

#### Scenario: 有 TRUNCATE 权限的受限用户
- **WHEN** 持有表 TRUNCATE 权限的受限用户执行 TRUNCATE
- **THEN** 执行成功

### Requirement: 条件改写回原列
形如 p(…, m(c), …) 的条件 SHALL 改写为 V_c AND p(…, c, …)；当该条件位于 NOT 之下时 SHALL 改写为 V_c AND NOT p(…, c, …)，使 V_c 留在 NOT 之外。改写的目的是使用 c 上的索引或用于 hash / merge join。前提同时满足：p 是运算符（含 `= ANY(数组)`，不含 `<> ALL(数组)`）且其函数为 strict 和 leakproof；p 的参数是部分可读列 c 本身，或是经视图、FROM 子查询、可内联 CTE 访问 c 时得到的遮蔽结果，后者在这些访问展开到基表后识别；p 位于 WHERE 或 JOIN ON 中只经过 AND / OR / NOT 的位置，或位于其中 `IN (子查询)` 的比较内；c 为部分可读列。

#### Scenario: 使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引
- **WHEN** u 执行 `SELECT id FROM dg_t WHERE b = 'b1'`
- **THEN** 计划为 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

#### Scenario: NOT 之下使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引
- **WHEN** u 执行 `SELECT id FROM dg_t WHERE NOT (b <> 'b1')`
- **THEN** 计划为 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

#### Scenario: IN 子查询的比较作用在原列上
- **GIVEN** 示例 A 的表、以及含 b1、b2、zz 的 dg_u
- **WHEN** u 执行 `SELECT id FROM dg_t WHERE b IN (SELECT b FROM dg_u)`
- **THEN** 半连接的连接条件作用在原始列 b 上（例如 `Hash Cond: (dg_t.b = dg_u.b)`），而非遮蔽后的值；列条件 `x > 0` 作为过滤条件保留

#### Scenario: 经 FROM 子查询访问时使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引
- **WHEN** u 执行 `SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b = 'b1'`
- **THEN** 计划为基表上的 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

#### Scenario: 经 security_invoker 视图访问时使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引，并建有 `SELECT * FROM dg_t` 的 security_invoker 视图 dg_v
- **WHEN** u 执行 `SELECT id FROM dg_v WHERE b = 'b1'`
- **THEN** 计划为基表上的 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

#### Scenario: 经可内联 CTE 访问时使用原列上的索引
- **GIVEN** 示例 A 的表在 b 上有索引
- **WHEN** u 执行 `WITH s AS (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1'`
- **THEN** 计划为基表上的 `Index Cond: (b = 'b1')`，列条件 `x > 0` 作为过滤条件保留

### Requirement: 只有运算本身接触原值
按需求"条件改写回原列"改写后，只有运算符 p 本身 SHALL 接触被遮蔽的原值；p 的其他参数 SHALL 仍按遮蔽后的值计算。

#### Scenario: 其他参数仍被遮蔽
- **WHEN** 示例 A 的用户 u 执行 `SELECT id FROM dg_t WHERE b = f(c)`，f 输出其参数
- **THEN** f 只收到遮蔽后的 c 值

### Requirement: 不改写的条件
不满足需求"条件改写回原列"前提的条件 SHALL 保持先遮蔽、再比较，包括：条件本身不支持索引；运算不是 leakproof（numeric 比较、LIKE、正则、列被函数包裹），且 OR 中任一分支属于此类时整个 OR 不改写；结果依赖遮蔽后的值（`IS NULL`、`coalesce`、ORDER BY、GROUP BY、min/max）；条件引用不会展开到基表的访问的输出列（物化或递归 CTE，含 LIMIT 等而不能展开的子查询或视图）；条件中的 CASE 并非由 Data Grant 的遮蔽产生。

#### Scenario: LIKE 不改写
- **WHEN** u 执行 `SELECT id FROM dg_t WHERE b LIKE 'b1%'`
- **THEN** 计划中的条件为 `CASE WHEN (x > 0) THEN b ELSE NULL END ~~ 'b1%'`，不使用 b 上的索引

#### Scenario: 引用子查询输出列不改写
- **WHEN** u 执行 `WITH s AS MATERIALIZED (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1'`
- **THEN** 不使用 b 上的索引，条件仍作用在遮蔽后的值上

#### Scenario: 用户书写的同形 CASE 不改写
- **WHEN** 查询在一张未启用 Data Grant 的表上书写 `CASE WHEN … THEN 列 ELSE NULL END = k` 形式的条件
- **THEN** 该 CASE 不被改写，按原样求值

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
系统 SHALL 提供 `pg_data_grants` 视图，每个（名称、被授予者、操作）一行，列出 schema、表、名称、类型（GRANT 或 FILTER）、被授予者、操作、列清单、列清单是否为排除式、谓词文本。被授予者 SHALL 显示数据角色名。视图对所有人可读，与 `pg_policies` 相同。`\d+ 表` SHALL 列出该表上的 Grant 和 Filter。

#### Scenario: 查询视图
- **GIVEN** 一条授给数据角色 analyst 的 Grant
- **WHEN** 查询 `pg_data_grants`
- **THEN** 被授予者一列为 `analyst`

#### Scenario: \d+ 列出授权
- **WHEN** 执行 `\d+ 表`
- **THEN** 在 Policies 段之后列出该表上的 Grant 和 Filter，每个名称与被授予者一行

### Requirement: 优化不改变查询结果
所有优化对任何查询、任何用户返回的行、值、影响行数和报错 SHALL 与不优化时完全相同。

#### Scenario: 改写后的查询返回固定的期望结果
- **WHEN** 回归测试执行需求"条件改写回原列"各场景中的查询
- **THEN** 每条查询的返回结果与该查询固定的期望输出相同；这些期望值在改写上线时已与未改写时逐一核对，之后保持不变

## 已知限制

以下是当前实现的限制，不属于行为承诺。

- 唯一键、外键检查按原始数据进行，不受 Data Grant 约束；插入或修改失败可能反映出不可见的数据是否存在。
- 系统统计视图和 EXPLAIN 的行数估计基于原始数据；需求"条件改写回原列"生效时，规划器直接用原始列的统计信息估算条件的选择率。
- 已缓存的执行计划在内容 ID、当前角色、`data_grants_mandatory`，或 Grant、Filter、表选项变化时重新改写；令牌的角色集在签发时确定，数据角色本身没有成员关系。
- 需求"条件改写回原列"生效时，按索引查找会先访问不可读的行再过滤掉，查询耗时可能有细微差别。
- `pg_dump` 不导出 Grant 和 Filter；恢复后，启用了 `data_grants_only` 的表上受限用户查不到数据。
- 本特性加入依赖管理之前登记的 Grant 和 Filter 没有依赖记录，删除相关列、函数或角色不会受阻，需要删除后重新登记。
- 上下文内只有表按 Data Grant 判定；函数的 EXECUTE、序列、类型等非表对象仍按连接账号的权限检查。
- 外键检查与物化视图刷新不按上下文判定，仍按原始数据与属主权限进行。
- 登记谓词时不校验 `claim_text`、`claim_json` 引用的 key 是否在签发方的纳入清单中；key 不在清单中时谓词按 NULL 求值。
- 引用 claim 的谓词使查询不能并行执行（claim 函数不参与并行）。
- 没有上下文时表属主豁免是暂定规则，最终语义待定。
