# 交接：Agent CLI + OAuth 服务 + 本分支 PostgreSQL 的部署配置

> 日期：2026-12-10
> 适用版本：`datagrant-demo` 分支，身份模型 C1–C5 已落地（`identity-context`、`identity-authorization`、`context-guards`、`identity-key-source`、`identity-handshake`）
> 行为基线：`openspec/specs/identity/spec.md`、`openspec/specs/data-grant/spec.md`、`openspec/specs/context-guard/spec.md`
> 完整示例：`demo/scenario/permissions.sql`、`demo/scenario/identity/`
>
> 标注约定：**[推断]** 表示根据实现推出、未实测；**未确认** 表示依赖外部产品（IdP、驱动）的行为，落地前需要实测。

---

## 0. 目标形态

agent 访问数据库时，先从 OAuth 服务取得令牌，连接时经驱动协议提交给内核。内核验签后建立上下文，Data Grant 按上下文里的数据角色与 claim 判定每一行、每个单元格。

```
 ┌──────────────┐  ① 登录 / 取令牌        ┌──────────────────┐
 │  Agent CLI   │ ──────────────────────▶ │   OAuth 服务     │
 │ (本分支libpq)│ ◀────────────────────── │  (签发 JWT)      │
 └──────┬───────┘   access / user token   └────────┬─────────┘
        │                                          │ ② JWKS
        │ ③ 连接：登录账号 + 令牌                   ▼
        │   (TLS，协议扩展 _pq_.identity)   ┌──────────────────┐
        ▼                                  │  JWKS 刷新器     │
 ┌────────────────────────────────────┐    │ 原子写本地文件    │
 │  PostgreSQL（datagrant-demo 分支） │◀───┘                  │
 │  ④ 验签：iss/aud/exp/iat/nbf/kid   │    └──────────────────┘
 │  ⑤ 上下文：主体、应用、数据角色、claim │
 │  ⑥ Data Grant：行谓词读 claim，     │
 │     无权单元格返回 NULL            │
 └────────────────────────────────────┘
```

需要部署和配置的是四个部分：**OAuth 服务**、**JWKS 刷新器**、**数据库**、**Agent CLI**。下面按这个顺序展开，第 6 节是验证清单，第 7 节是排查。

---

## 1. 先选接入形态

内核接受三种令牌组合（identity 规格“令牌只经协议提交”“生效令牌与已启用角色集”）：

| 组合 | 生效令牌（谓词读谁的 claim） | 应用维度 | 典型用法 |
|---|---|---|---|
| 访问令牌 + 最终用户令牌 | 最终用户令牌 | 有（访问令牌的 `client_id`） | 服务端 agent 代多个用户 |
| 只有访问令牌 | 访问令牌 | 有 | 本机 CLI 代当前用户（委托令牌）；自治 agent |
| 只有最终用户令牌 | 最终用户令牌 | 无（审计里应用一项为空） | 人直接用命令行工具连接 |

两点约束决定了 Agent CLI 怎么选：

- **访问令牌要求 `aud` 是本库**，最终用户令牌的 `aud` 不校验。只交最终用户令牌时，同一签发方发给任何应用的用户令牌都会被接受。
- **双令牌形态需要应用持有自己的凭证**（客户端密钥或私钥，用 client credentials 取访问令牌）。装在用户电脑上的 CLI 是公开客户端，保存不了这类凭证。

据此推荐：

| CLI 运行在哪里 | 推荐形态 | 说明 |
|---|---|---|
| **用户自己的电脑**（交互式） | **形态 A：委托访问令牌** | 用户在 CLI 里登录（授权码 + PKCE，或设备码），OAuth 服务签发 `aud` 为本库、`client_id` 为 CLI 的访问令牌，CLI 把它作为**访问令牌**提交。主体是用户，应用是 CLI，一个令牌就够 |
| **受控主机上的服务**（代多个用户） | **形态 B：应用凭证 + 事务级用户令牌** | 服务用 client credentials 取应用凭证，固定在连接上；每个事务提交当前用户的令牌。这是 C5 设计的主路径 |
| **无人值守的 agent** | **形态 C：只有应用凭证** | client credentials，角色和 claim 都来自 agent 自己的令牌 |

不推荐 CLI 只交最终用户令牌（演示脚本 `60_scenarios.sql` 用的就是这种）：它没有应用维度，也不校验 `aud`，只适合演示和人工排查。

下文以**形态 A** 为主线，形态 B、C 的差异单独标出。

**开工前先确认三件事**，它们在接入时最容易出问题：

1. **Agent CLI 用什么驱动。** 令牌只能经本分支的 libpq 提交；自行实现协议的驱动（node-postgres、JDBC、pgx 等）目前用不了。见 5.1。
2. **OAuth 服务的角色 claim 能否只放数据角色。** 令牌里出现任何一个未登记的角色名，整份令牌都会被拒绝；内核只读顶层 key。见 2.1。
3. **访问令牌是否带 `client_id`。** 缺失时，应用一项取成用户 ID，审计上分不清应用。见 2.1。

---

## 2. OAuth 服务

内核不关心 OAuth 服务是哪一款，只看令牌内容。下面是对令牌的硬性要求（identity 规格“令牌校验”“生效令牌与已启用角色集”）。

### 2.1 令牌格式

| 项 | 要求 | 不满足时 |
|---|---|---|
| 格式 | JWT（JWS），header 带 `kid` | 拒绝 |
| 签名算法 | **只支持 RS256、ES256** | 拒绝 |
| `iss` | 与数据库登记的签发方完全一致（含末尾斜杠） | 拒绝 |
| `iat` | **必须有** | 拒绝 |
| `exp` | 必须有（过渡模式可放宽）；`exp - iat` ≤ 数据库登记的 `max_token_lifetime` | 拒绝 |
| `nbf` | 可选；有则允许 60 秒时钟偏差 | 拒绝 |
| `aud` | 访问令牌必须含本库的 `aud`，可以是字符串或数组 | 拒绝 |
| 用户标识 | 例如 `sub`，值稳定；不要用按应用变化的 pairwise `sub` | — |
| 角色 | **顶层** claim，值是**字符串数组**，每一项都必须是数据库中已存在的数据角色 | **整份令牌拒绝** |
| 应用标识 | 访问令牌带 `client_id` claim | 缺失时，应用一项会取成用户标识的值，审计上分不清应用 |

需要特别配置的三项：

1. **角色 claim 只放数据角色。** 内核遇到不认识的角色名会拒绝整份令牌，而很多 OAuth 服务默认会把 `offline_access` 一类的角色也放进来。建议单独定义一个 claim，例如 `db_roles`，只映射数据库用到的角色。内核只读顶层 key，不支持 `realm_access.roles` 这样的嵌套路径。
2. **访问令牌要带 `client_id`。** RFC 9068 规定的 JWT 访问令牌带有这个 claim，但不少实现在授权码流程签发的令牌里只放 `azp`。需要时加一个映射，把客户端 ID 写成 `client_id`。
3. **业务 claim 放在顶层。** Data Grant 谓词要用到的字段（如 `org_id`、`org_path`）都要映射进令牌：标量用字符串，列表用 JSON 数组。

### 2.2 客户端与受众

| 客户端 | 类型 | 授权方式 | 令牌用途 |
|---|---|---|---|
| `agent-cli` | 公开客户端 | 授权码 + PKCE，或设备码（RFC 8628） | 形态 A 的访问令牌，`aud` 含本库 |
| `nl2sql-assistant` | 机密客户端 | client credentials | 形态 B 的应用凭证 |
| 同上 | — | 用户在该应用登录 | 形态 B 的用户令牌，`azp` 为 `nl2sql-assistant` |
| `ops-monitor` | 机密客户端 | client credentials | 形态 C |

受众：为数据库定义一个资源标识，例如 `telecom`。签发给数据库的访问令牌都要带这个 `aud`，数据库登记签发方时填同一个值。

### 2.3 有效期

- 访问令牌有效期建议 5–15 分钟，数据库 `max_token_lifetime` 设为它的上限（例如 3600 秒），两边要匹配，否则内核会拒绝有效期过长的令牌；
- CLI 用刷新令牌在到期前续期（见 5.3）；
- 已签发的令牌在 `exp` 之前始终有效：内核没有吊销接口（撤销登记 C7 尚未实现），收回权限的最长延迟就是令牌有效期。

### 2.4 示例：Keycloak（未确认，按实际版本核对）

- Realm 签名密钥使用 RS256；
- 客户端 `agent-cli`：Public client，开启 Standard flow（PKCE S256）与 Device authorization grant；关闭 “Full scope allowed”，只授予数据库用到的角色；
- Client scope `telecom-db`：
  - Audience mapper，Included Custom Audience = `telecom`；
  - User Realm Role mapper，Token Claim Name = `db_roles`，Multivalued 开、Add to access token 开；
  - User Attribute mapper：`org_id`（字符串）、`org_path`（Multivalued，JSON 数组）；
  - Hardcoded claim 或 Client ID mapper，把客户端 ID 写成 `client_id`；
- 服务账号的 `sub` 是一个 UUID，不会和用户的 `sub` 重复，满足 E8 的前提（同一签发方内用户与应用的 `sub` 不重合）。

---

## 3. JWKS 刷新器

内核**不联网**，只读本地公钥文件（identity 规格“公钥的获取与缓存”）。需要一个独立的小进程，定期把 OAuth 服务的 JWKS 写到数据库服务器本地。

要求：

1. 从 OAuth 服务的 `jwks_uri` 取回 JSON，**先写到同目录的临时文件，再 `rename` 覆盖目标文件**，保证内核读到的始终是完整文件；
2. 文件属主是运行数据库服务的操作系统账号（或 root），权限 `0644`，**不得全局可写**，大小不超过 1 MB。不满足时内核按取键失败处理，拒绝令牌。Windows 上只检查大小与是否全局可写，不检查属主；
3. 刷新间隔要小于数据库登记的 `jwks_ttl`（默认 300 秒），建议 60 秒；
4. 刷新器失败时**保留旧文件**，不要写空文件。

行为说明：

- 令牌的 `kid` 不在缓存里时，内核立即重读文件（同一签发方 1 秒内只读一次），所以 OAuth 服务轮换密钥后，只要刷新器已经落地新文件，新令牌马上能用；
- 读取失败后，该签发方的旧缓存不再用于接受新令牌，直到重新读取成功；
- 缓存在每个后端进程内，不跨会话共享。

示例（Linux，systemd timer 或 cron 每分钟执行）：

```bash
#!/bin/sh
set -eu
URL=https://idp.example.com/realms/telecom/protocol/openid-connect/certs
DST=/etc/postgresql/jwks/telecom.json
TMP=$(mktemp "$DST.XXXXXX")
curl -fsS --max-time 10 "$URL" -o "$TMP"
[ "$(stat -c %s "$TMP")" -le 1048576 ]
jq -e '.keys | length > 0' "$TMP" >/dev/null
chmod 0644 "$TMP"
mv -f "$TMP" "$DST"
```

---

## 4. 数据库

### 4.1 构建、初始化与连接安全

1. **构建**：`meson setup … -Dssl=openssl`，验签依赖 OpenSSL；
2. **initdb**：身份模型新增了系统表，旧数据目录不能直接复用。旧库里的 Data Grant 不迁移，需要在数据角色上重建；
3. **TLS**：令牌是持有者凭证，经连接发送。服务端开启 `ssl = on`，`pg_hba.conf` 对应用的登录账号只开 `hostssl`，客户端用 `sslmode=verify-full`。内核本身不强制 TLS；
4. **时钟**：数据库服务器开启 NTP。`exp`、`nbf` 只允许 60 秒偏差。

`pg_hba.conf` 示例：

```
# 应用登录账号：只允许 TLS，SCRAM 口令
hostssl  telecom  telecom_app  10.0.0.0/8  scram-sha-256
# 管理账号：只在本机
host     telecom  dba          127.0.0.1/32  scram-sha-256
```

> PG 18 自带 `oauth` 认证方式，可以用 OAuth 令牌认证**登录账号**。它和本分支的身份上下文是两回事：前者决定“谁能登录”，后者决定“这一事务代表谁、能看到什么”。两者能否共用同一个令牌，未验证。

### 4.2 账号划分

| 账号 | 用途 | 要求 |
|---|---|---|
| `dba`（或超级用户） | 建表、登记签发方、登记 Grant | **不能用于建立上下文**：超级用户提交令牌会被断开连接 |
| 表属主 | 拥有业务表 | 不要给应用使用：没有上下文时，表属主不受 Data Grant 约束 |
| `telecom_app` | 应用登录账号，只负责连接和提交令牌 | 非超级用户、非表属主；只授予 schema `USAGE`、要用到的函数 `EXECUTE`、序列 `USAGE` |

受管表在上下文内会跳过账号的表、列权限与 RLS，所以 `telecom_app` **不需要**业务表的 `GRANT`。schema、函数、序列这些非表对象仍然按账号权限判定（data-grant 规格“函数内部的查询”）。

### 4.3 初始化脚本

以 DBA 身份执行一次。下面按星海通信演示场景写，换成自己的表和 claim 即可。

```sql
-- 1. 数据角色：与 OAuth 服务里 db_roles 的取值一一对应
CREATE DATA ROLE dr_sales;
CREATE DATA ROLE dr_manager;
CREATE DATA ROLE dr_ops_agent;

-- 2. 受信签发方（参数依次见下表）
SELECT pg_create_trusted_issuer(
  'https://idp.example.com/realms/telecom',   -- iss
  '/etc/postgresql/jwks/telecom.json',        -- jwks_uri：本机路径或 file://
  'telecom',                                  -- aud
  'db_roles',                                 -- role_claim
  'sub',                                      -- user_claim
  3600,                                       -- max_token_lifetime（秒）
  ARRAY['sub', 'name', 'org_id', 'org_path'], -- included_claims：谓词要用的都列进来
  NULL,                                       -- app_claim：形态 B 填 'azp'
  300,                                        -- jwks_ttl（秒）
  true,                                       -- enforce_exp
  true);                                      -- enforce_aud

-- 3. 登录账号
CREATE ROLE telecom_app LOGIN PASSWORD '…';
ALTER ROLE telecom_app SET search_path = telecom, public;  -- 上下文内不能再 SET
GRANT USAGE ON SCHEMA telecom TO telecom_app;

-- 4. 受管范围：二选一
ALTER TABLE telecom.customer SET (data_grants_only = on);   -- 逐表
-- ALTER DATABASE telecom SET data_grants_mandatory = on;   -- 全库业务表

-- 5. Grant：谓词读上下文中的 claim
CREATE DATA GRANT sales_customer AS
  SELECT (id, name, phone, address, segment, value_tier, status),
  UPDATE (phone, address)
  ON telecom.customer WHERE (owner_employee_id = claim_text('sub'))
  TO dr_sales;

CREATE DATA GRANT mgr_customer AS
  SELECT (id, name, phone, address, city, org_id, segment, value_tier, status)
  ON telecom.customer WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;
```

`pg_create_trusted_issuer` 的参数：

| 参数 | 含义 | 注意 |
|---|---|---|
| `iss` | 签发方标识 | 与令牌中的 `iss` 逐字一致 |
| `jwks_uri` | 公钥文件 | `http(s)` 地址会被拒绝 |
| `aud` | 本库受众 | 只校验访问令牌 |
| `role_claim` | 角色 claim 的 key | 顶层字符串数组 |
| `user_claim` | 用户标识 claim 的 key | 必须在 `included_claims` 中 |
| `max_token_lifetime` | `exp - iat` 上限 | ≥ OAuth 服务的令牌有效期 |
| `included_claims` | 纳入上下文的 claim | 不在清单里的 claim，谓词读到 NULL；清单里的 claim 原文会写入上下文内容表 |
| `app_claim` | 应用标识 claim | 配置后，用户令牌中该 claim 必须等于访问令牌的 `client_id` |
| `jwks_ttl` | 公钥缓存有效期 | 默认 300 |
| `enforce_exp` / `enforce_aud` | 严格校验开关 | 关闭只用于接入过渡期：缺项记 WARNING 后放行 |

修改用 `pg_alter_trusted_issuer`（参数相同，整体替换），删除用 `pg_drop_trusted_issuer(iss)`，查看用 `pg_trusted_issuers` 视图。

### 4.4 两个开关的选择

| 选项 | 受管范围 | 适用 |
|---|---|---|
| 表选项 `data_grants_only` | 打标签的表 | 存量库逐步接入，其他表按原有 `GRANT`、RLS 运行 |
| `data_grants_mandatory = on` | 所有业务表（系统目录除外） | 新库，或 agent 专用库 |

两种情况下，受管表在**没有上下文**时都读不到数据（表属主和超级用户除外），所以配置漏掉时的现象是“查询返回 0 行”，而不是权限错误。

---

## 5. Agent CLI

### 5.1 驱动

令牌提交用的是本分支新增的协议扩展（`J`、`U` 消息与启动选项 `_pq_.identity`），**只有本分支的 libpq 实现了它**。

| CLI 的实现方式 | 可用性 |
|---|---|
| C/C++ 直接链接本分支的 libpq | 可用，全部功能 |
| 基于 libpq 的驱动（psycopg 3、psycopg2 等） | 连接参数 `identity_token` / `end_user_token` 能经 conninfo 传到 libpq，形态 A、C 可用 **[推断]**；事务级接口 `PQsetTransactionIdentity` 驱动没有封装，形态 B 需要自行调用 C 接口 |
| 自行实现协议的驱动（node-postgres、JDBC、pgx 等） | 不可用，需要按协议扩展自行实现 |

服务端不认识 `_pq_.identity` 时，libpq 会报错并结束连接，不会在没有身份的情况下继续执行。

### 5.2 libpq 接口

| 接口 | 作用 |
|---|---|
| 连接参数 `identity_token`（环境变量 `PGIDENTITYTOKEN`） | 访问令牌，连接建立后自动提交 |
| 连接参数 `end_user_token`（环境变量 `PGENDUSERTOKEN`） | 粘连的最终用户令牌 |
| `PQsetIdentity(conn, access_token, end_user_token)` | 在空闲连接上重新提交连接级令牌（续期）；等待服务端应答；服务端拒绝时连接结束 |
| `PQsetTransactionIdentity(conn, end_user_token)` | 为下一个事务排队一个用户令牌，和事务的第一条语句同一次往返发出；传 NULL 或空串表示清除 |

令牌通过环境变量或 API 传入，**不要写在命令行参数里**，避免出现在进程列表与 shell 历史中。

### 5.3 形态 A 的流程（本机 CLI 代当前用户）

```
CLI 启动
 ├─ 本地没有有效的刷新令牌 → 设备码或授权码 + PKCE 登录
 ├─ 用刷新令牌换访问令牌（aud = telecom，client_id = agent-cli）
 ├─ 连接：host=… dbname=telecom user=telecom_app sslmode=verify-full
 │        identity_token=<访问令牌>
 │        options='-c statement_timeout=30s'   ← 参数只能在这里设
 ├─ 每次执行 agent 生成的 SQL（每个事务自动按令牌建立上下文）
 └─ 访问令牌到期前 1–2 分钟：
      ├─ 用刷新令牌换新访问令牌
      └─ 在两个事务之间调用 PQsetIdentity(conn, 新令牌, NULL)
         （同一签发方、同一 client_id 才算续期，否则连接被断开）
```

要点：

- 续期只能在**事务之外**进行，事务块内提交令牌会被拒绝；
- 令牌到期后，下一条语句报错，内核不会退回无上下文的形态执行。CLI 应当在到期前续期，或者在收到过期错误后续期并重试；
- 用户切换账号时，重建连接。应用凭证一旦固定，不能从连接上移除。

### 5.4 形态 B 的差异（服务端 agent 代多个用户）

1. 服务启动时用 client credentials 取应用凭证，连接参数 `identity_token=<应用凭证>`；
2. 签发方登记时 `app_claim = 'azp'`，用户令牌必须由本应用登录取得（`azp = nl2sql-assistant`）；
3. 每个事务开始前调用 `PQsetTransactionIdentity(conn, 用户令牌)`，再发事务的第一条语句。服务端成功时没有应答，可以和语句流水线发送；
4. 用户令牌被拒时**连接保留**，但之后的语句（`COMMIT`、`ROLLBACK`、`DISCARD ALL` 除外）都会报错，直到提交新令牌、提交空令牌或执行 `DISCARD ALL`。报错出现在下一条语句上，而不是提交令牌的调用上；
5. 连接归还连接池时执行 `DISCARD ALL`：清除用户令牌，保留应用凭证。连接池按登录账号分池，每个应用使用自己的登录账号；
6. 不提交用户令牌的事务只有应用身份。如果不希望出现这种事务，就不要给应用凭证授予能读业务数据的角色；
7. 同一张用户令牌在多个事务里重复提交时，内核会缓存验签结果。

### 5.5 上下文内能做什么

带令牌的连接只用于读写数据（context-guard 规格）：

| 允许 | 拒绝 |
|---|---|
| `SELECT`、`INSERT`、`UPDATE`、`DELETE` | 全部 DDL，包括临时表、`SELECT … INTO` |
| `BEGIN` / `COMMIT` / `ROLLBACK`、`SET TRANSACTION` | `SET`、`SET LOCAL`、`RESET`、`set_config()`，包括 `SET ROLE` 与 `search_path` |
| `EXPLAIN`、`PREPARE` / `EXECUTE`、普通游标 | `WITH HOLD` 游标、两阶段提交 |
| `COPY … TO STDOUT` / `FROM STDIN` | 读写服务器文件的 `COPY` |
| `CALL`、`DO`、`LOCK`、`DISCARD` | `VACUUM`、`ANALYZE`、`LOAD`、`LISTEN` |
| | `dblink`、`postgres_fdw` 等发起数据库连接的扩展，大对象的创建与删除 |

对 CLI 的影响：

- 驱动或框架如果在连接后自动发 `SET`（时区、`application_name`、`search_path` 等），这些语句会报错。把这类参数改到连接参数 `options` 中，或者用 `ALTER ROLE telecom_app SET …` 预设；
- agent 生成的 SQL 不能建临时表存放中间结果，改用 CTE 或子查询；
- 引用 claim 的查询不能并行执行，大表聚合的耗时会比裸表高。

---

## 6. 验证清单

按顺序执行，每一步都有明确的预期。

| # | 操作 | 预期 |
|---|---|---|
| 1 | 刷新器运行一次后，查看公钥文件 | 存在、权限 `0644`、内容含 `keys` |
| 2 | `SELECT * FROM pg_trusted_issuers` | 一行，各字段与登记一致 |
| 3 | CLI 不带令牌，以 `telecom_app` 连接，查受管表 | 0 行 |
| 4 | CLI 带令牌连接，执行 `SELECT * FROM pg_context_info()` | 一行：主体是用户的 `sub`，角色集正确，claim 含 `org_id` 等 |
| 5 | 查 `customer` | 只返回该用户名下的行；未授权列为 NULL |
| 6 | `SELECT id, is_column_authorized(id_number) FROM customer LIMIT 5` | 全为假 |
| 7 | 在上下文内执行 `SET search_path = public` | 报错 |
| 8 | 用超级用户账号带令牌连接 | 连接被断开 |
| 9 | 用其他客户端签发的、`aud` 不含 `telecom` 的访问令牌连接 | 连接被拒绝 |
| 10 | 令牌的 `db_roles` 含一个未登记的角色名 | 连接被拒绝 |
| 11 | 等访问令牌到期，不续期，执行查询 | 报令牌过期错误，不返回数据 |
| 12 | 到期前调用 `PQsetIdentity` 续期，再查询 | 正常 |
| 13 | 在 OAuth 服务轮换签名密钥，等刷新器写完新文件后用新令牌连接 | 接受 |
| 14 | （形态 B）同一连接先后提交两个用户的事务级令牌 | 两个事务的 `pg_context_info()` 主体不同 |
| 15 | （形态 B）提交 `azp` 不符的用户令牌后执行查询 | 报错，连接保留；`DISCARD ALL` 之后恢复 |

演示环境可以直接用 `demo/scenario/` 跑通第 3–7 项：`run.sh` 建库，`60_scenarios.sql` 以各人的令牌连接。演示用的签发方和令牌由 `identity_test issue` 生成，不需要真实的 OAuth 服务。

### 6.1 用星海通信演示场景联调

演示场景（变更 `demo-scenario-data`，已归档于 `openspec/changes/archive/2026-12-10-demo-scenario-data/`）提供了一套可确定性生成的电信客户经营数据，以及 11 个数据角色的 Grant（其中 3 个是单元格级权限的例子，谓词不读 claim）。业务叙事、ER 图、权限矩阵和 NL2SQL 问题库见 `demo/scenario-design.md`，用法见 `demo/scenario/README.md`。它适合作为 Agent CLI 的联调库：数据量足够（M 档约 1600 万行）、内容可读，问题库给出了每个角色的预期结果。

**现状与本文推荐形态的差距**

| 项 | 演示场景现在 | 本文推荐 |
|---|---|---|
| 签发方 | 本地演示 IdP `https://idp.telecom.example`，公钥是仓库里的固定文件 | 真实 OAuth 服务 + JWKS 刷新器 |
| 令牌组合 | 人员只交最终用户令牌（`end_user_token`），运营 agent 只交访问令牌 | 本机 CLI 用委托访问令牌（形态 A），服务端用双令牌（形态 B） |
| 角色 claim key | `roles` | 建议 `db_roles`，只映射数据角色 |
| 应用一致性 `app_claim` | 未配置（NULL） | 形态 B 配置为 `azp` |
| 令牌有效期 | 约 63 年（`max_token_lifetime` 2000000000） | 5–15 分钟，`max_token_lifetime` 3600 |

**接到真实 OAuth 服务要做的事**

1. 用 `pg_alter_trusted_issuer`（或删除后重新登记）把演示签发方换成真实的 `iss`、刷新器写出的公钥文件、真实的角色 claim key 与有效期上限；
2. 让 OAuth 服务按下表签发 claim。演示的 Grant 只用到三类 claim：

   | 谓词 | 出现次数 | 所需 claim | 示例值 |
   |---|---:|---|---|
   | `owner_employee_id = claim_text('sub')`、`dealer_id = claim_text('sub')` | 10 | `sub` = 员工号或门店号 | `e10231`、`d10001` |
   | `org_id = claim_text('org_id')` | 3 | `org_id` = 所在网格 | `O-0101` |
   | `claim_json('org_path') ? org_id` | 7 | `org_path` = 可见组织的 JSON 数组 | `["O-01","O-0101",…]` |

   演示人员与 claim 的完整对应见 `demo/scenario/identity/identities.txt`；
3. **`sub` 的取值要注意**：演示把员工号直接当 `sub`，而大多数 OAuth 服务的 `sub` 是 UUID。两种处理方式：
   - 让 OAuth 服务另发一个 `employee_id` claim，把它加入纳入清单，并把这 10 条 Grant 的谓词改为 `claim_text('employee_id')`（推荐，`sub` 保持 OAuth 服务的原值）；
   - 或者把签发方的 `user_claim` 设为 `employee_id`。谓词仍然要改，因为 `claim_text('sub')` 读的是 `sub` 这个 key 本身；
4. 门店账号（`d10001` 等）和运营 agent 在 OAuth 服务里分别建成用户和服务账号，并保证二者的 `sub` 不重复。

**还没有覆盖的部分**（记在 `demo/scenario-design.md` 第 10 节，计划另起变更处理）

- 演示脚本还没有“应用代人访问”的用例，形态 A、B 需要自行验证；
- `demo/scenario/BASELINE.md` 的基准是表属主在无上下文的连接上测的，不含 Data Grant 开销。带令牌后，引用 claim 的查询不能并行，大表聚合会变慢，评估性能时要重新测。

---

## 7. 排查

| 现象 | 常见原因 | 检查 |
|---|---|---|
| 连接即断开，提示令牌被拒 | `iss` 不一致（多或少末尾斜杠）；`aud` 不含本库；`alg` 不是 RS256/ES256；缺 `iat`；`exp - iat` 超过上限 | 用 jwt 解码工具看令牌内容，与 `pg_trusted_issuers` 逐项对照 |
| 提示 `kid` 找不到 | 刷新器没有运行，或刚轮换还没写入 | 看公钥文件的修改时间与内容 |
| 公钥文件存在仍然取键失败 | 文件全局可写、超过 1 MB，或属主不对 | `ls -l` |
| 令牌整份被拒，提示角色 | 角色 claim 里有未登记的名称，或不是字符串数组，或为空 | 对照 `pg_data_roles` |
| 能连上但查询返回 0 行 | 没有建立上下文；角色集没有对应 Grant；谓词读的 claim 不在纳入清单（读到 NULL） | `pg_context_info()`、`pg_data_grants`、`claim_text('…')` |
| 能看到行，但某些列全是 NULL | 列不在 Grant 的列清单里，或该行不满足这一列所在 Grant 的谓词 | `is_column_authorized(列)` |
| 连接后第一条 `SET` 报错 | 驱动或框架自动发送会话参数 | 改为连接参数 `options` 或 `ALTER ROLE … SET` |
| 用户令牌被拒后所有语句都报错（形态 B） | 事务级失败状态 | 提交新令牌，或执行 `DISCARD ALL` |
| `nbf` 相关拒绝 | 数据库服务器与 OAuth 服务的时钟偏差超过 60 秒 | NTP |
| 审计里应用一项等于用户 ID | 访问令牌没有 `client_id` claim | OAuth 服务补 `client_id` 映射 |

---

## 8. 当前限制（部署时需要知道）

摘自 identity 规格“已知限制”，只列和这套部署直接相关的：

- 没有吊销接口，令牌在 `exp` 之前有效，验签缓存期间同样有效；
- 没有请求级审计记录，上下文内容表 `pg_context` 只追加、目前没有清理策略，其中保存了纳入清单中 claim 的原文（可能含个人数据），纳入清单宜精简；
- 签发方未配置 `app_claim` 时，不校验两个令牌是否属于同一个应用；
- 应用凭证固定后不能从连接上移除，共用一个登录账号的不同应用不能共用连接；
- 受信签发方的修改不会通知已缓存公钥的其他后端，各后端在下一次提交令牌时按新配置判定；
- 外键检查、物化视图刷新仍按原始数据和属主权限进行，不按上下文判定；
- 函数、序列、schema 等非表对象没有 Data Grant，仍按登录账号的权限判定；
- 名称解析不随上下文冻结：其他会话并发执行的 DDL 会改变语句之间的解析结果；
- 协议扩展只在本分支的 libpq 中实现。

---

## 9. 涉及的文件

| 主题 | 位置 |
|---|---|
| 身份需求 | `identity-model-requirements.md` |
| 行为规格 | `openspec/specs/identity/spec.md`、`openspec/specs/data-grant/spec.md`、`openspec/specs/context-guard/spec.md` |
| 设计与迁移说明 | `openspec/changes/archive/2026-12-10-identity-authorization/design.md`（迁移步骤一节） |
| 内核实现 | `src/backend/commands/identity.c`（验签、取键、上下文）、`src/backend/tcop/postgres.c`（消息分派） |
| libpq 接口 | `src/interfaces/libpq/libpq-fe.h`（`PQsetIdentity`、`PQsetTransactionIdentity`）、`fe-connect.c`（连接参数） |
| 完整示例 | `demo/scenario/permissions.sql`、`demo/scenario/identity/`、`demo/scenario/README.md` |
| 演示场景设计 | `demo/scenario-design.md`（业务叙事、权限矩阵、问题库）、`demo/scenario/BASELINE.md`（生成与性能基线）、`openspec/changes/archive/2026-12-10-demo-scenario-data/` |
| 测试工具 | `src/test/modules/test_identity/`（`identity_test issue` 签发演示令牌） |
