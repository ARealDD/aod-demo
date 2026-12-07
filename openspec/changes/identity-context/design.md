# Design

## Context

见 proposal.md — Why。当前分支上，身份的唯一来源是 `GetUserId()`：改写器在 `src/backend/rewrite/rewriteDataGrant.c:180` 取当前用户，豁免判断在 `src/backend/commands/datagrant.c:669` 用 `superuser_arg`。树上没有任何令牌、签名或外部身份相关的代码。

PG 的启动包里已经有协议级选项的位置：以 `_pq_.` 开头的参数不被当作 GUC，服务端在 `src/backend/tcop/backend_startup.c:798` 收集后回 `NegotiateProtocolVersion`（同文件 941 行），连接继续。前端消息的分派在 `src/backend/tcop/postgres.c:398` 与 415 行。

构建环境：`meson.build:1486` 起是可选的 SSL 依赖，当前构建的 `meson-log.txt:4711` 为 `openssl : NO`，机器上没有 MSVC 可用的 OpenSSL 头文件与库。

Oracle 的对应机制是 End User + Application Identity + Data Role；本变更只取 Data Role 这一个库内对象，End User 与 Application Identity 按需求文档 E1 不建对象，只以令牌形式进入上下文。Oracle 对照只用于说明取舍，不进规格。

## Goals / Non-Goals

**Goals:**

- 令牌能提交、能校验、能拒绝；拒绝路径可枚举、可测试。
- 上下文内容可复现：相同的输入得到相同的内容 ID。
- 上下文按事务绑定，事务结束即消失，不跨事务残留。
- 本变更结束时，任何现有查询的授权结果与变更前逐条相同。

**Non-Goals:**

- 不接入授权判定：Data Grant 仍然按数据库角色判定（另立变更）。
- 不做执行面护栏：`SET ROLE`、DDL、新建连接的限制另立变更。
- 不做请求记录与审计外送：内容表明细本变更建好，请求记录等审计存放位置确定后再做。
- 不做令牌与发送方的绑定（DPoP），不定最终用户令牌的 `aud` 规则（需求文档 G1）。
- 不改 `data-grant` 的任何需求。

## Decisions

### D1：验签后端（已确认：OpenSSL）

E7 要求按"公钥地址"验签，必须有一份非对称密码学实现。原先的构建没有 OpenSSL（`meson-log.txt` 中 `openssl : NO`），比较过三条路：

| 方案 | 内容 | 代价 | 判断 |
|---|---|---|---|
| A. 启用 OpenSSL | 用现成的 OpenSSL 开发文件，构建加 `-Dssl=openssl` | 一次全量重建；与 Linux 目标一致 | **采用** |
| B. Windows CNG | 用系统自带的 BCrypt | 不用装依赖，但只在 Windows 可用，与最终部署平台不一致 | 备选 |
| C. 自带精简实现 | 内置 Ed25519 与 SHA-256 | 支持的算法变窄；主流 IdP 默认 RS256 | 不推荐 |

本机采用的是 A，使用 Anaconda 自带的 OpenSSL 3.0.18，没有引入新的下载：

- 头文件复制到 `C:\Users\zym\tools\openssl-include\openssl`。只放 `openssl/` 一个目录，避免把 Anaconda 的其他头文件带进全局包含路径。
- 导入库复制为 `C:\Users\zym\tools\openssl-libs\ssl.lib`、`crypto.lib`。Anaconda 原名是 `libssl.lib`、`libcrypto.lib`，而 PG 的探测按 `ssl`、`crypto` 找库。
- 运行时 DLL（`libssl-3-x64.dll`、`libcrypto-3-x64.dll`）复制到 `C:\Users\zym\pg18dg\install\bin`。
- 构建配置：`-Dssl=openssl -Dextra_include_dirs=C:\Users\zym\tools\openssl-include -Dextra_lib_dirs=C:\Users\zym\tools\openssl-libs`。

验证：`openssl : YES`，生成的 `pg_config.h` 中 `USE_OPENSSL` 为 1，服务器正常启动，全量回归通过。

**备选（否决）**：把 Anaconda 的整个 include 目录加进 `extra_include_dirs`。否决理由：那里面还有别的 PostgreSQL 头文件，会让 `src/test/modules/oauth_validator` 的头文件解析出错。

**遗留**：这组路径是本机的权宜配置，正式构建应改用独立的 OpenSSL SDK（Windows 与 Linux 各一份），不依赖 Anaconda。C1 支持 RS256 与 ES256 两种签名。

### D2：令牌经专用前端消息提交，不用启动包参数

启动包里的 `_pq_.` 参数只能在连接建立时给一次，连接池在不重连的情况下无法换身份；需求 E19 还要求连接归还时卸下。所以机制放在前端消息上。已确认的接入点：

- 消息类型：`src/include/libpq/protocol.h` 里前端消息是单字节常量，`J` 目前未被任何方向使用，新增 `#define PqMsg_SetIdentity 'J'`。
- 服务端长度表：`src/backend/tcop/postgres.c:390–460` 的 `switch (qtype)` 必须为新类型加一项，否则会走 `default` 报 `invalid frontend message type`（同文件 454 行）。令牌可能到几 KB，按 `PQ_LARGE_MESSAGE_LIMIT` 处理，`doing_extended_query_message` 置 false。
- 服务端分派：`src/backend/tcop/postgres.c:4750` 起的主循环 `switch (firstchar)`；未知类型在 5019–5023 行报 FATAL。处理器只解析消息体、记下令牌，不进入扩展查询流程。
- libpq 关键字：`PQconninfoOptions[]` 在 `src/interfaces/libpq/fe-connect.c:200`；不加启动包参数，所以在 `PQconnectdbParams`（同文件 765 行）拿到 `CONNECTION_OK` 之后、返回之前发送这条消息。发送走 `pqPacketSend`。
- psql：连接参数从 `src/fe_utils/connect_utils.c` 进来，用 libpq 的自动发送即可，不需要 psql 侧改代码。
- 应答：这条消息是"一问一答"。服务端处理完总是回 `ReadyForQuery`；拒绝时先回错误（令牌校验失败为 FATAL，随后断开）。`PQsetIdentity()` 与连接后的自动发送都等到这个应答再返回，失败原因留在 `PQerrorMessage()`。实现中发现，如果成功时不回应答、失败时回"错误 + `ReadyForQuery`"，客户端会把这组应答当成下一条语句的结果，之后的应答全部错开一位，所以两种情况都要回应答。
- 事务内提交：libpq 在本地检查事务状态，事务块内或有未完成的查询时直接返回失败，不发消息，当前事务不受影响、令牌保持原样。服务端仍保留同样的检查，供不经 libpq 的驱动使用；在服务端触发时按普通错误处理，事务进入中止状态。

**备选（否决）**：只用启动包参数。否决理由是无法在连接池里换身份；且 psql 的每条语句自成事务，启动包给一次的值与事务绑定难以对上。

**备选（否决）**：提供一个 SQL 函数建立上下文。否决理由是 E11 明确禁止。

### D3：令牌校验失败即断开，不降级

令牌提交时校验，失败则报错并结束连接。不能出现"令牌不对，于是按无上下文继续"的路径：那会让调用方在出错后继续以存量形态访问数据，行为不可预期。

会话重置（`DISCARD ALL`）SHALL 一并清除连接上的令牌。这不违反 E11——它只清除、不建立——但能让使用连接池的部署在重置连接时自动回到无上下文形态。

### D4：令牌中的角色名必须对应已存在的数据角色

角色 claim 是字符串数组。数组中有任何一个名称不对应已存在的数据角色时，整份令牌拒绝，不忽略未知名称。理由：忽略会让生效角色集与签发方的意图不一致，而在授权阶段这种不一致表现为"看起来有这个角色，实际选不到行"，很难定位。数组为空或 claim 缺失同样拒绝（E5）。

### D5：诊断接口是只读函数

`pg_context_info()` 返回一行：内容 ID、签发方、主体标识、角色集、claim（jsonb）。无上下文时返回零行。不返回原始令牌，也不返回过期时间以外的令牌元数据。它是排查"为什么这条策略没命中"的唯一入口，C1 的测试也依赖它。

### D6：数据角色独立成表，DDL 走语法

新增系统表 `pg_datarole`，只有 OID 与名称，不带 schema、不带登录属性。`CREATE DATA ROLE` / `DROP DATA ROLE` 进 `gram.y`，与 `CREATE DATA GRANT` 的写法保持一致。受信签发方的参数较多（七个字段），用函数接口 `pg_create_trusted_issuer` 一类，不另加语法。

数据角色与数据库角色之间不建立任何授予关系；两者同名互不影响。这一点在 C2 引入 Data Grant 的被授予者之后仍然是硬边界。

### D7：内容表只追加，内容 ID 由规范化内容决定

新增 `pg_context` 存上下文内容，只追加、不修改、不提供删除接口。内容 ID 由规范化后的内容算出：角色集排序、claim 按 key 排序，`exp`、`iat`、`jti` 不参与。相同内容得到相同 ID 是规格承诺，具体算法（哈希与否）是实现选择。

### D8：本阶段授权不变

上下文挂上之后，Data Grant 与数据库权限的判定与没有上下文时完全相同。这条既是规格里的一条需求，也是 C1 的验收条件：现有 `datagrant` 回归测试在本变更前后应当逐条一致。

### D9：有效期按语句判断

上下文的有效期取两个令牌中最早的 `exp`。到达该时刻后，下一条语句报错，而不是让事务带着已过期的身份继续执行。事务开始时已过期的，整个事务直接报错。按语句判断比按事务开始时刻判断更贴近"上下文存活时间不超过最早的 `exp`"，代价是长事务里可能在中途被拒绝。

**备选（否决）**：只在事务开始时判断。否决理由是长事务可以远超令牌有效期，与需求不符。

## 验证记录

2026-12-04 用当前构建的 OpenSSL 3.0.18 做了两项验证，代码放在仓库外 `C:\Users\zym\tools\identity-spike\`（`gen.py` 生成密钥与签名，`verify.c` 用 EVP 验签）。

**RS256 与 ES256 都能验通。**

- 签名输入是 JWT 的 `base64url(header).base64url(payload)`；用 2048 位 RSA（PKCS#1 v1.5）与 P-256 ECDSA 各签一份。
- 验签走 `EVP_DigestVerifyInit` + `EVP_sha256` + `EVP_DigestVerify`。
- 结果：两份正例都返回成功，各把签名输入改一个字节后都返回失败。

**两条实现约束。**

- ES256 的 JWS 签名是 64 字节的 `r||s`，OpenSSL 要的是 DER。实现里必须先 `BN_bin2bn` 填两个 32 字节的大端整数，`ECDSA_SIG_set0` 组装，`i2d_ECDSA_SIG` 转 DER，再验签。RS256 不需要转换。
- Windows 上不能把 `FILE *` 直接交给 OpenSSL 的 PEM 读取函数（会报 `no OPENSSL_Applink`）。用 `BIO_new_mem_buf` + `PEM_read_bio_PUBKEY`，与 PG 自身的写法一致。

协议接入点按 D2 列的四处核对过：消息字节 `J` 空闲，长度表与分派循环各需加一项，libpq 在 `PQconnectdbParams` 返回前发送。

## Risks / Trade-offs

- **临时状态**：C1 之后、C2 之前，身份挂上了但不起作用。若在这个窗口里对外演示，容易让人误以为授权已经按令牌生效。缓解：规格里写明"上下文不改变授权判定"，演示材料注明阶段。
- **连接池**：令牌在连接上保持到被清除。驱动忘记清除时，下一个使用者会沿用上一个的身份。缓解：`DISCARD ALL` 一并清除；驱动的清除动作写进规格。
- **构建依赖**：启用 OpenSSL 会改变构建脚本与部署包，Windows 与 Linux 需要分别准备。
- **G1 未定**：最终用户令牌的 `aud` 暂不校验，同一签发方内的应用只要拿到某个用户的有效令牌就能以该用户身份建立上下文。C1 尚无授权效果，影响有限；C2 之前必须定。

## Migration

- 新增三张系统表，需要 initdb。
- 现有数据库角色、Data Grant、测试数据不受影响。
- 名单为空、没有连接提交令牌时，行为与变更前相同。

## Open Questions

- D1 的验签后端，见上。
- 同一连接连续两次提交令牌、且中间有事务时，后一次是否立即对新事务生效。首版：立即生效，事务内提交报错。
- G1 的 a/b 选型，以及 DPoP 是否纳入。
- 上述之外，C2 需要的四项决策（谓词引用 claim 的语法、E12 对非表对象的边界、E10 与 `data_grants_only` 的关系、外键检查的行为）不在本变更范围内。
