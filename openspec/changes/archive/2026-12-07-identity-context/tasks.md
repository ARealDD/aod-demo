# Tasks

## 0. 前置：验签后端与构建环境

- [x] 0.1 确认 design.md D1 的验签后端。按推荐方案准备 MSVC 可用的 OpenSSL，构建加 `-Dssl=openssl`。验证：`meson-log.txt` 中 `openssl` 为 YES；`pg.sh rebuild` 通过；服务能正常启动。
- [x] 0.2 选定验签算法范围（RS256、ES256）与 JWK 解析方式。验证：用固定密钥对签出的样例令牌在本构建上验签通过，篡改一个字节后失败。结果见 design.md 的"验证记录"：RS256 与 ES256 均通过，篡改均失败；ES256 需要 `r||s` 转 DER，PEM 用 BIO 读取。

## 1. 数据角色

- [x] 1.1 新增系统表 `pg_datarole`（OID 与名称），分配 OID；加唯一索引；登记 `pg_data_roles` 视图；同步 `system_views.sql` 与 catalog 校验所需的最小内容（D6）。验证：`pg.sh rebuild --initdb` 通过；`\d pg_datarole` 正常。
- [x] 1.2 `gram.y` 增加 `CREATE DATA ROLE` / `DROP DATA ROLE`，接入 `datagrant.c` 一带的目录操作。验证：创建、重名报错、`IF EXISTS` 删除、与同名数据库角色共存。
- [x] 1.3 明确隔离：数据角色不能登录、不能拥有对象、不能被 `GRANT` 给数据库角色。验证：`GRANT analyst TO someone` 对数据角色名报错；`ALTER ... OWNER TO` 数据角色名报错。
- [x] 1.4 回归测试：在 `src/test/regress/sql/datagrant.sql` 之后新增单独的 `identity` 测试文件并加入 `parallel_schedule`，覆盖需求"数据角色是独立的对象"的全部场景。验证：`datagrant` 与 `identity` 两组测试通过。

## 2. 受信签发方名单

- [x] 2.1 新增系统表 `pg_trusted_issuer`（`iss`、公钥地址、`aud`、角色 claim、用户标识 claim、纳入清单、`max_token_lifetime`），`iss` 唯一；新增 `pg_trusted_issuers` 视图（D6）。验证：`rebuild --initdb` 通过，视图可查。
- [x] 2.2 实现登记、修改、删除接口，仅超级用户可执行；校验用户标识 claim 在纳入清单中。验证：需求"受信签发方名单"的四个场景逐条通过。
- [x] 2.3 回归测试覆盖名单的增删改查与权限检查。验证：非超级用户调用报错；删除后该签发方的令牌被拒绝（与第 4 组联调）。

## 3. 协议入口

- [x] 3.1 定义前端消息（携带两个令牌，空表示清除），在 `src/backend/tcop/postgres.c` 的消息循环中分派，令牌存在后端私有状态，不放进 GUC（D2）。验证：在 TAP 测试中发送消息并查询 `pg_context_info()`。
- [x] 3.2 libpq 增加连接关键字 `identity_token`、`end_user_token` 与 `PQsetIdentity()`；连接成功后自动发送。验证：`psql "dbname=... identity_token=..."` 能建立上下文。
- [x] 3.3 `DISCARD ALL` 清除连接上的令牌。验证：需求"上下文按事务绑定"的场景"会话重置清除令牌"。
- [x] 3.4 事务内提交令牌报错。验证：对应场景通过。

## 4. 令牌校验

- [x] 4.1 令牌解析与声明校验：签名、`iss`、`exp`、`iat`、`exp - iat` 上限、访问令牌的 `aud`（D1、D3）。验签支持 RS256 与 ES256；ES256 的 `r||s` 要先转 DER，PEM 公钥用 BIO 读取。验证：需求"令牌校验"的七个场景逐条通过。
- [x] 4.2 公钥缓存与重新获取；获取失败后不再沿用旧缓存（E20）；删除签发方时丢弃其公钥。验证：需求"公钥的获取与缓存"的三个场景，以及"受信签发方名单"的"删除签发方后其令牌被拒绝"；失败路径用本地可控的公钥地址（TAP 起一个静态服务，或支持 `file://`）。
- [x] 4.3 生效令牌与角色集：并集、空集拒绝、未知名称拒绝、claim 形状校验（D4）。验证：需求"生效令牌与已启用角色集"的四个场景。
- [x] 4.4 校验失败断开连接，不降级（D3）。验证：需求"令牌校验失败不降级"的场景；断开后重连不带令牌可正常使用。

## 5. 上下文

- [x] 5.1 上下文内容构造与规范化、内容 ID 计算（D7）。验证：需求"上下文内容""内容 ID"的全部场景，包括 claim 顺序不影响 ID、嵌套对象按 key 排序、重启后内容 ID 不变。
- [x] 5.2 `pg_context` 内容表只追加，无删除接口；不保存原始令牌。验证：需求"上下文内容只追加"；检查表中没有令牌原文。
- [x] 5.3 事务开始时建立、`COMMIT` / `ROLLBACK` 时结束；有效期取两个令牌中最早的 `exp`，按语句判断（D9）。验证：需求"上下文按事务绑定""令牌过期"的场景，包括事务中途到期。

## 6. 诊断接口

- [x] 6.1 `pg_context_info()`：内容 ID、签发方、主体、角色集、claim。验证：需求"查看当前上下文"的两个场景。

## 7. 规格与集成校验

- [x] 7.1 回归测试补一条：带令牌与不带令牌执行同一条 `datagrant` 查询，结果逐条相同（需求"上下文不改变授权判定"）。验证：两种形态的结果与 `datagrant.out` 中既有期望一致。
- [x] 7.2 跑 PG 全量回归，确认 `datagrant` 组零差异；期望输出按 LF 规则更新。验证：无与本变更无关的 `regression.diffs`。
- [x] 7.3 对照规格全部需求逐条核对实现与测试。验证：每条需求至少有一个对应用例；`openspec validate identity-context --strict` 通过。结果：15 条需求、46 个场景均有用例。数据角色与受信签发方的增删改查由回归测试 `data_role`、`trusted_issuer` 覆盖；其余需要令牌的场景由 TAP 测试 `src/test/modules/test_identity`（66 项）覆盖。核对中发现并修复了协议应答错位：`J` 消息成功时没有应答、失败时有，客户端会把失败应答当成下一条语句的结果；现在服务端总回 `ReadyForQuery`，`PQsetIdentity()` 等待应答，事务内提交由 libpq 本地拒绝、不中止当前事务（见 design.md D2）。

## Workflow follow-up

- 全量回归通过后提交、`/opsx:archive` 归档，归档后再提交。
- C2（授权接入）在 D1 之外的各项决策确定后另立变更，并同时修改 `data-grant` 规格。
