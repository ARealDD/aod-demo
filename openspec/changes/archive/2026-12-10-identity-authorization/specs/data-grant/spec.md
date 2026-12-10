# Spec Delta

## Purpose

本增量把 Data Grant 的判定接到身份上下文上：被授予者换成数据角色，判定只依据上下文的角色集与 claim；引入数据库级强制开关和"只认上下文"的表标签；受管表上不再叠加账号的表权限与 RLS。

## RENAMED Requirements

- FROM: `### Requirement: 当前用户`
- TO: `### Requirement: 判定身份`

## MODIFIED Requirements

### Requirement: Grant 的组成
一条 Grant SHALL 由被授予者、目标表、操作清单和一个行谓词组成。被授予者 SHALL 是数据角色。操作清单中的每个操作 MAY 各带列清单；同一条 Grant 的所有操作 SHALL 共用这一个谓词。

#### Scenario: 一条 Grant 带两种操作
- **GIVEN** 数据角色 analyst 已存在
- **WHEN** 表属主登记 `CREATE DATA GRANT g ON emp AS SELECT (id, owner, phone), UPDATE (phone, owner) WHERE (owner = claim_text('sub')) TO analyst`
- **THEN** 系统记录两个操作：SELECT 覆盖 id、owner、phone，UPDATE 覆盖 owner、phone
- **AND** 两个操作使用同一个谓词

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

### Requirement: 谓词的约束
谓词 MUST 是单个布尔表达式，只能引用本表的列、常量、`claim_text`、`claim_json` 以及不违反下列限制的普通函数，MUST NOT 包含子查询、volatile 函数、聚合函数、窗口函数。违反时登记 SHALL 报错。

#### Scenario: 不允许的谓词
- **WHEN** 谓词为 `x > (SELECT 0)`、`x > random()`、`count(*) > 0`，或紧跟谓词后带有额外语句、子句
- **THEN** 登记报错，表和已有 Grant 不受影响

#### Scenario: 引用 claim
- **WHEN** 谓词为 `region = claim_text('region')`
- **THEN** 登记成功

### Requirement: 查看 Grant 与 Filter
系统 SHALL 提供 `pg_data_grants` 视图，每个（名称、被授予者、操作）一行，列出 schema、表、名称、类型（GRANT 或 FILTER）、被授予者、操作、列清单、列清单是否为排除式、谓词文本。被授予者 SHALL 显示数据角色名。视图对所有人可读，与 `pg_policies` 相同。`\d+ 表` SHALL 列出该表上的 Grant 和 Filter。

#### Scenario: 查询视图
- **GIVEN** 一条授给数据角色 analyst 的 Grant
- **WHEN** 查询 `pg_data_grants`
- **THEN** 被授予者一列为 `analyst`

#### Scenario: \d+ 列出授权
- **WHEN** 执行 `\d+ 表`
- **THEN** 在 Policies 段之后列出该表上的 Grant 和 Filter，每个名称与被授予者一行

## REMOVED Requirements

### Requirement: 依赖对象变化后的行为

## ADDED Requirements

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

### Requirement: 系统对象的例外
上下文存在时，`pg_catalog`、`information_schema` 命名空间下的关系与 `pg_catalog` 中的函数 SHALL 始终可读、可执行，不受 Data Grant 与强制开关的约束。其他 schema 中的业务对象按本规格判定。

#### Scenario: 系统目录可读
- **GIVEN** 上下文中的角色集没有任何 Grant，强制开关打开
- **WHEN** 查询 `pg_class` 或调用 `current_database()`
- **THEN** 正常返回，不报错、不遮蔽
