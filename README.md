# PostgreSQL Data Grant Demo：单元格级访问控制

本仓库是 PostgreSQL 18.6 源码上的实验分支 `datagrant-demo`，实现 Data Grant：按“操作 × 列 × 行谓词”授权，让受限用户只能读写被授权的行和单元格，无权读取的单元格读出为 NULL。

- 行为基线是 `openspec/specs/data-grant/spec.md`，自成一体；行为变更走 OpenSpec 变更流程。
- 当前用户即当前数据库角色（含通过角色成员关系继承的身份），本 demo 不含独立身份模型。
- 上游 PostgreSQL 的构建与安装说明见 `doc/`。

## 快速上手

```sql
CREATE ROLE wang;
CREATE TABLE emp (id int PRIMARY KEY, owner name, phone text, salary numeric);
GRANT SELECT, UPDATE ON emp TO PUBLIC;
INSERT INTO emp VALUES (1, 'wang', '100', 9000), (2, 'li', '200', 12000);

-- 一条 Grant：SELECT 读三列，UPDATE 写两列，行谓词限定 owner = current_user
CREATE DATA GRANT emp_self AS
  SELECT (id, owner, phone), UPDATE (phone, owner)
  ON emp WHERE (owner = current_user) TO PUBLIC;

-- 开启表选项后生效；未开启时保持 PG 原有行为
ALTER TABLE emp SET (data_grants_only = on);

SET ROLE wang;
SELECT * FROM emp;                       -- 只看到自己那一行，salary 为 NULL
SELECT is_column_authorized(salary);     -- false，区分“本来就 NULL”
RESET ROLE;
```

## 完整语法

```sql
-- 登记 Grant；同名可用 OR REPLACE 整体替换
CREATE [OR REPLACE] DATA GRANT 名称 AS 操作清单
  ON 表 [WHERE (谓词)] TO 被授予者 [, ...];

-- 登记 Filter；只收窄 SELECT
CREATE [OR REPLACE] DATA GRANT FILTER 名称 AS SELECT [ (保留列, ...) ]
  ON 表 [WHERE (谓词)] TO 被授予者 [, ...];

-- 删除整个名称（Grant 或 Filter）
DROP DATA GRANT [IF EXISTS] 名称 ON 表;

-- 操作清单
操作清单 := 操作 [ (列, ...) | (ALL COLUMNS EXCEPT 列, ...) ] [, ...]
操作     := SELECT | INSERT | UPDATE | DELETE
```

规则：

- 名称是单个标识符，不带 schema 限定；同一张表内唯一，Grant 与 Filter 共用命名空间。被授予者是角色名或 `PUBLIC`，可以写多个。
- 只有表属主或超级用户能执行 `CREATE` 和 `DROP`；只能作用于普通表。
- 不写列清单表示全部列；`(ALL COLUMNS EXCEPT …)` 表示全部列减去所列。两者都包含以后新增的列。`SELECT ()` 表示一列都不保留，可用于 Filter。
- `DELETE` 是整行操作，不能带列清单；同一操作不能重复；列必须存在且不能是系统列。
- `WHERE` 必须写成 `WHERE (谓词)`。谓词是单个布尔表达式，只能引用本表的列，不能含子查询、volatile 函数、聚合函数或窗口函数；省略 `WHERE` 表示恒真。

其他相关语法：

```sql
ALTER TABLE 表 SET (data_grants_only = on | off);

SELECT is_column_authorized(列);                 -- 能否读
SELECT is_column_authorized(列, 'SELECT');       -- 能否执行该操作
SELECT is_column_authorized(列, 'INSERT');
SELECT is_column_authorized(列, 'UPDATE');

SELECT * FROM pg_data_grants;   -- schemaname, tablename, grantname, kind,
                                -- grantee, cmd, cols, excluded, predicate

\d+ 表                          -- 在 Policies 段之后列出 Data grants
```

`is_column_authorized` 的第一个参数必须直接写列名（可带表别名），不能是字符串、表达式或视图的列；操作参数不接受 `'DELETE'`。它在 RETURNING 中按返回的那一版行求值，也可以放在 WHERE 中按“能做什么”筛选行。

## 主要功能

- **单元格级读授权** — 一条 Grant 由操作、列清单和行谓词组成；同一操作的多条 Grant 取并，行可见后逐格判定列权限。
- **Filter 收窄读权限** — 只作用于 SELECT，用保留列和行谓词收窄 Grant 的读范围；不单独授权，也不限制写语句写哪些列。
- **单元格遮蔽** — 无权读取的单元格返回 NULL，行仍保留在结果中；WHERE、JOIN、排序、聚合和窗口函数只看到遮蔽后的值。
- **判别函数** — `is_column_authorized` 区分原生 NULL 与无权 NULL，判断单元格能否读、能否 INSERT/UPDATE，可用于 WHERE 和 RETURNING。
- **写路径控制** — 按语句实际写出的列集判断；旧值不在范围内的行被跳过且不计影响行数，新值越出范围则整条语句报错。
- **语句准入** — UPDATE、DELETE 需同时具备对应操作和 SELECT 的 Grant，INSERT 需 INSERT 的 Grant；缺失时在执行前报错。
- **DDL 管理** — 提供 CREATE、OR REPLACE、DROP；OR REPLACE 整体替换旧定义，TO 可写多个被授予者，名称在表内唯一。
- **依赖管理** — Grant 依赖表、谓词引用的列与函数、列清单中的列和被授予角色；删列、删函数、删角色时阻止或按 CASCADE 删除。
- **查看与共存** — `pg_data_grants` 视图和 psql `\d+` 可查看授权；与 PG 表权限、RLS 取交，视图和函数按执行身份计算。
- **计划与索引** — 登记、删除或切换角色后缓存计划重新改写；strict 且 leakproof 的条件改写回原列，以便使用索引。
- **启用与豁免** — 表选项 `data_grants_only` 开启后生效，关闭时保持 PG 原有行为；超级用户和表属主不受约束。
- **读写一致** — `COPY TO`、`INSERT … SELECT`、`CREATE TABLE AS` 写出遮蔽后的值；统计忽略遮蔽值；`SELECT … FOR UPDATE` 按 SELECT 处理。

## 已知缺口

- **语句支持范围**：受限用户对受保护表执行 `INSERT … ON CONFLICT`、`MERGE`、`COPY … FROM` 会报错；`TRUNCATE` 不受 Data Grant 约束，只由表上的 TRUNCATE 权限控制。
- **只支持普通表**：分区表、视图、外部表等不能启用 Data Grant。经视图访问时按视图属主或调用者（security_invoker）的身份计算，但授权只能登记在基表上。
- **跨表条件**：谓词只能引用目标表的列，不支持 Oracle 的 `WHEN … GRANTED ON` 跨表条件，也不支持授权的起止时间。
- **导出与恢复**：`pg_dump` 不导出 Grant 和 Filter；恢复后，启用了 `data_grants_only` 的表上受限用户查不到数据。
- **按原始数据求值的旁路**：唯一键、外键检查按原始数据进行；系统统计视图和 EXPLAIN 的行数估计也基于原始数据，可能间接反映不可见数据是否存在。
- **计划缓存**：角色成员关系变化后，已缓存的执行计划不会自动重新改写；需要切换当前角色，或让 Grant、Filter、表选项发生变化。
- **索引改写范围**：只有 strict 且 leakproof 的运算符条件能改写回原列。LIKE、正则、numeric 比较、`IS NULL`、列被函数包裹、物化 CTE、子查询输出列等条件仍先遮蔽再比较，可能用不上索引。改写生效时，索引查找会先访问不可读的行再过滤，耗时可能有细微差别。
- **身份模型**：当前用户就是数据库角色；令牌验签、终端用户上下文等不在本 demo 范围。
- **系统列**：`ctid` 等系统列不遮蔽。

## 文档

- `openspec/specs/data-grant/spec.md` —— 行为基线，含示例数据、每条需求的场景和已知限制。
- `openspec/changes/` —— 已归档和进行中的变更。
- `HANDOVER.md` —— 构建环境与命令、代码地图、工作约定和待办。
- `../research/pg-demo/datagrant-cell-design.md` —— 设计与实现说明。
