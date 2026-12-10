# PostgreSQL Data Grant Demo：单元格级访问控制与身份模型

本仓库是 PostgreSQL 18.6 源码上的实验分支 `datagrant-demo`，实现 Data Grant：按“操作 × 列 × 行谓词”授权，让受限用户只能读写被授权的行和单元格，无权读取的单元格读出为 NULL。

- 行为基线是 `openspec/specs/` 下的规格（`data-grant`、`identity`、`context-guard`），各自成一体；行为变更走 OpenSpec 变更流程。
- Data Grant 的判定身份来自连接提交的令牌所建立的身份上下文，Grant 授给数据角色，见“身份模型”一章。
- 上游 PostgreSQL 的构建与安装说明见 `doc/`。

## 快速上手

```sql
CREATE DATA ROLE sales;                  -- Grant 授给数据角色
CREATE TABLE emp (id int PRIMARY KEY, owner name, phone text, salary numeric);
INSERT INTO emp VALUES (1, 'wang', '100', 9000), (2, 'li', '200', 12000);

-- 一条 Grant：SELECT 读三列，UPDATE 写两列，行谓词读取令牌中的用户标识
CREATE DATA GRANT emp_self AS
  SELECT (id, owner, phone), UPDATE (phone, owner)
  ON emp WHERE (owner = claim_text('sub')) TO sales;

-- 开启表选项后生效；未开启时保持 PG 原有行为
ALTER TABLE emp SET (data_grants_only = on);

-- 以 sub = wang、roles 含 sales 的令牌连接后（见“身份模型”一章）：
SELECT * FROM emp;                           -- 只看到自己那一行，salary 为 NULL
SELECT is_column_authorized(salary) FROM emp; -- false，区分“本来就 NULL”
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

- 名称是单个标识符，不带 schema 限定；同一张表内唯一，Grant 与 Filter 共用命名空间。被授予者是数据角色，可以写多个；`PUBLIC` 与数据库角色不能作为被授予者。
- 只有表属主或超级用户能执行 `CREATE` 和 `DROP`；只能作用于普通表。
- 不写列清单表示全部列；`(ALL COLUMNS EXCEPT …)` 表示全部列减去所列。两者都包含以后新增的列。`SELECT ()` 表示一列都不保留，可用于 Filter。
- `DELETE` 是整行操作，不能带列清单；同一操作不能重复；列必须存在且不能是系统列。
- `WHERE` 必须写成 `WHERE (谓词)`。谓词是单个布尔表达式，只能引用本表的列、常量、`claim_text`/`claim_json` 与普通函数，不能含子查询、volatile 函数、聚合函数或窗口函数；省略 `WHERE` 表示恒真。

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
- **依赖管理** — Grant 依赖表、谓词引用的列与函数、列清单中的列和被授予的数据角色；删列、删函数时阻止或按 CASCADE 删除，数据角色仍持有 Grant 时不能删除。
- **查看与共存** — `pg_data_grants` 视图和 psql `\d+` 可查看授权；有上下文时，受管表只按 Data Grant 判定，不再检查账号的表权限与 RLS，视图和函数（含 `SECURITY DEFINER`）同样按上下文判定。
- **计划与索引** — 登记、删除 Grant 或身份上下文变化后，缓存计划重新改写；strict 且 leakproof 的条件改写回原列，以便使用索引。
- **启用与豁免** — 表选项 `data_grants_only` 或数据库级开关 `data_grants_mandatory` 开启后生效，关闭时保持 PG 原有行为。有上下文时没有豁免；没有上下文时，超级用户与表属主不受约束（属主豁免为暂定规则），其他账号读不到数据。
- **读写一致** — `COPY TO`、`INSERT … SELECT`、`CREATE TABLE AS` 写出遮蔽后的值；统计忽略遮蔽值；`SELECT … FOR UPDATE` 按 SELECT 处理。

## 已知缺口

- **语句支持范围**：受限用户对受保护表执行 `INSERT … ON CONFLICT`、`MERGE`、`COPY … FROM` 会报错；`TRUNCATE` 不受 Data Grant 约束，只由表上的 TRUNCATE 权限控制。
- **只支持普通表**：分区表、视图、外部表等不能启用 Data Grant，授权只能登记在基表上。
- **跨表条件**：谓词只能引用目标表的列，不支持 Oracle 的 `WHEN … GRANTED ON` 跨表条件，也不支持授权的起止时间。
- **导出与恢复**：`pg_dump` 不导出 Grant 和 Filter；恢复后，启用了 `data_grants_only` 的表上受限用户查不到数据。
- **按原始数据求值的旁路**：唯一键、外键检查按原始数据进行；系统统计视图和 EXPLAIN 的行数估计也基于原始数据，可能间接反映不可见数据是否存在。
- **索引改写范围**：只有 strict 且 leakproof 的运算符条件能改写回原列。LIKE、正则、numeric 比较、`IS NULL`、列被函数包裹、物化 CTE、子查询输出列等条件仍先遮蔽再比较，可能用不上索引。改写生效时，索引查找会先访问不可读的行再过滤，耗时可能有细微差别。
- **系统列**：`ctid` 等系统列不遮蔽。

## 身份模型（C1–C5）

数据库不签发身份，只验证外部 IdP 签发的令牌（JWT）。应用用一个普通登录账号连接，连接后提交令牌；内核验签后为每个事务建立只读的**身份上下文**，Data Grant 按上下文中的数据角色与 claim 判定。整个模型分五步落地，需求草案见 `identity-model-requirements.md`：

| 编号 | 内容 | 变更（`openspec/changes/archive/`） |
|---|---|---|
| C1 | 身份基础：数据角色、受信签发方、令牌验签、按事务绑定的上下文、内容 ID | `2026-12-07-identity-context` |
| C2 | 上下文决定授权：Grant 授给数据角色，谓词读取 claim，受管表不再看账号权限与 RLS | `2026-12-10-identity-authorization` |
| C3 | 执行面护栏：上下文内只读写数据，语句白名单、参数冻结、不能外连 | `2026-12-10-context-guards` |
| C4 | 信任锚补全：公钥文件有效期、过渡模式、`nbf` 与 `aud` 数组 | `2026-12-10-identity-key-source` |
| C5 | 协议级身份建立：应用凭证固定在连接上，用户令牌按事务提交 | `2026-12-10-identity-handshake` |

### 快速上手

```sql
-- 超级用户：登记签发方。公钥由外部刷新器写到本地文件（内核不联网取键）
SELECT pg_create_trusted_issuer(
  'https://idp.example.com',        -- iss
  '/etc/aod/jwks/idp.json',         -- 公钥文件（本机路径或 file://）
  'aod',                            -- 访问令牌的 aud
  'roles', 'sub',                   -- 角色 claim、用户标识 claim
  3600,                             -- 令牌最长有效期（秒）
  ARRAY['sub', 'region'],           -- 纳入上下文的 claim
  NULL,                             -- 应用标识 claim（两个令牌须属于同一应用时填写）
  300, true, true);                 -- jwks_ttl、enforce_exp、enforce_aud

CREATE DATA ROLE sales;             -- 令牌的 roles claim 中列出的名字
CREATE ROLE crm_app LOGIN;          -- 应用的登录账号，本身不带业务权限
```

带令牌连接（libpq 连接参数，psql 可直接使用）：

```bash
psql "host=db dbname=crm user=crm_app identity_token=$APP_TOKEN end_user_token=$USER_TOKEN"
```

```sql
SELECT subject, roles, claims FROM pg_context_info();   -- 当前事务的上下文
SELECT * FROM emp;                                       -- 按上下文判定
CREATE TEMP TABLE t (a int);                             -- 报错：上下文内不能建对象
```

连接池里的应用：访问令牌在建连时提交一次，用户令牌按事务提交，和第一条语句一起发出：

```c
PQsetTransactionIdentity(conn, user_token);   /* 只对下一个事务有效，不等待应答 */
res = PQexec(conn, "SELECT ...");
```

演示场景 `demo/scenario/` 是完整的例子：8 个数据角色、登录账号 `telecom_app`、演示 IdP 与固定令牌，谓词全部读取 claim。

### 接口

SQL：

```sql
CREATE DATA ROLE 名称;                    -- 不支持 OR REPLACE
DROP DATA ROLE [IF EXISTS] 名称;           -- 仍持有 Grant 时报错
SELECT * FROM pg_data_roles;

pg_create_trusted_issuer(iss, jwks_uri, aud, role_claim, user_claim,
                         max_token_lifetime, included_claims, app_claim,
                         jwks_ttl, enforce_exp, enforce_aud)
pg_alter_trusted_issuer(…同上…)            -- 整体替换
pg_drop_trusted_issuer(iss)
SELECT * FROM pg_trusted_issuers;          -- 以上均只限超级用户

claim_text(key) → text                     -- 上下文中的 claim，供谓词使用
claim_json(key) → jsonb
pg_context_info() → (content_id, issuer, subject, roles, claims)

ALTER DATABASE 库 SET data_grants_mandatory = on;   -- 所有业务表受管
```

协议与 libpq：

| 接口 | 作用 |
|---|---|
| 连接参数 `identity_token` / `end_user_token`（环境变量 `PGIDENTITYTOKEN` / `PGENDUSERTOKEN`） | 建连时提交访问令牌（应用凭证）与连接级的用户令牌 |
| `PQsetIdentity(conn, access, user)` | 连接建立后提交或续期；访问令牌为 NULL 时应用凭证不变，等待应答 |
| `PQsetTransactionIdentity(conn, user)` | 为下一个事务提交用户令牌，随下一条请求发出，不等待应答，流水线模式可用 |
| 前端消息 `J` / `U` | 分别对应上面两类提交；服务端对 `U` 不回应答 |
| 启动选项 `_pq_.identity` | 带令牌的连接声明身份扩展；服务端不认识时，libpq 报 “server does not support identity tokens” 并结束连接 |

### 主要功能

- **身份不在库内** — 最终用户与应用都不是库内对象；数据角色是独立的对象体系，不是数据库角色，只承载 Grant。
- **库内验签** — RS256 / ES256 签名、`iss` 在受信名单、`exp`、`iat`、最长有效期、`nbf`（60 秒容差）、访问令牌的 `aud`（字符串或数组）；令牌中的角色名必须都是已存在的数据角色。
- **公钥文件与有效期** — 公钥只读本地文件，由外部刷新器原子替换；按签发方的 `jwks_ttl` 定期重读，`kid` 未命中立即重读；读取失败即拒绝新令牌，不沿用旧公钥。文件须属于服务账号、不得全局可写、不超过 1 MB。
- **过渡模式** — 签发方的 `enforce_exp`、`enforce_aud` 关闭时，令牌缺少 `exp` / `aud` 只记警告并放行；签名、`iss` 与取值不符仍拒绝。
- **上下文按事务绑定** — 每个事务开始时建立、结束时解除，事务内不变；同一内容得到同一内容 ID，计划缓存按内容 ID 区分；内容表只追加、同一内容只写一次，不保存原始令牌。
- **应用凭证固定** — 连接上首个访问令牌确定该连接属于哪个应用；同一应用可以续期，换成另一个应用会断开连接；`DISCARD ALL` 只清除用户令牌。
- **事务级用户令牌** — 每个事务可以换一个用户，不增加往返；事务级令牌优先于连接级用户令牌，事务结束自动解除，连接池安全。
- **失败不降级** — 连接级令牌被拒时断开连接；事务级令牌被拒时连接保留，但除 `COMMIT`、`ROLLBACK`、`DISCARD ALL` 外的语句都报错，直到提交新令牌，不会以“只有应用身份”执行。
- **上下文决定授权** — 已启用角色集是两个令牌角色的并集；受管表只按 Data Grant 判定，视图、`SECURITY DEFINER` 函数与并行查询都按上下文；超级用户不能建立上下文。
- **执行面护栏** — 上下文内只放行数据读写与少量会话控制语句，DDL、临时对象、`VACUUM`、`LOAD`、`LISTEN`、`WITH HOLD` 游标、两阶段提交、大对象的创建与删除都被拒绝；会话参数（含 `search_path`、`SET ROLE`）冻结；`dblink`、`postgres_fdw` 不能建连。

### 已知缺口

- **取键是临时方案**：内核不支持 `http(s)` 公钥地址，轮换依赖外部刷新器按时替换文件；公钥缓存在各后端内，不跨会话共享，也没有查看缓存状态的接口。
- **撤销**：没有撤销登记（C7）；令牌在 `exp` 之前一直有效，验签缓存期间撤销也不会生效。
- **会话参数**：上下文内不能 `SET`，驱动或框架在连接后发送的 `SET` 会报错，需要改成连接参数 `options` 或 `ALTER ROLE … SET`。
- **名称解析**：没有在建立上下文时冻结（E19.5），其他会话并发的 DDL 仍可能改变语句之间的解析结果。
- **范围之外的对象**：上下文内函数的 EXECUTE、序列、类型等非表对象仍按登录账号的权限；外键检查与物化视图刷新不按上下文；`file_fdw` 等不建连的外部数据包装器未限制。
- **应用凭证**：一旦固定不能移除，共用同一登录账号的不同应用不能共用连接。
- **驱动与连接池**：只有 libpq 实现了 `J`、`U` 与 `_pq_.identity`；其他语言驱动、第三方连接池转发身份消息、PoP（持有证明）都还没有。
- **错误位置**：事务级令牌被拒的原因出现在下一条语句上。
- **审计**：没有请求记录与审计外送；内容表持续累积，没有清理策略。

## 文档

- `openspec/specs/data-grant/spec.md` —— Data Grant 行为基线，含示例数据、每条需求的场景和已知限制。
- `openspec/specs/identity/spec.md`、`openspec/specs/context-guard/spec.md` —— 身份模型与执行面护栏的行为基线。
- `identity-model-requirements.md` —— 身份模型需求草案（E1–E20、缺口 G1–G6）。
- `demo/scenario/README.md` —— 演示场景：数据生成、权限、令牌与公钥刷新。
- `openspec/changes/` —— 已归档和进行中的变更。
- `HANDOVER-agent-oauth.md` —— 部署交接：OAuth 服务、JWKS 刷新器、数据库与 Agent CLI 的配置，以及验证清单与排查。
- `../research/pg-demo/datagrant-cell-design.md` —— 设计与实现说明。
