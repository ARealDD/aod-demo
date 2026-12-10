# Spec Delta

## Purpose

修订身份模型中的信任锚与令牌校验：公钥由外部刷新器落地为本地文件，内核按有效期读取；接入存量 IdP 时可按签发方放宽两个"缺失"校验。

## MODIFIED Requirements

### Requirement: 受信签发方名单

系统 SHALL 提供登记、修改、删除受信签发方的接口，执行者 MUST 是超级用户。每一项 SHALL 包含：`iss`、公钥地址、`aud`、角色 claim 的 key、用户标识 claim 的 key、纳入上下文的 claim 清单、`max_token_lifetime`（秒）、`jwks_ttl`（秒）、`enforce_exp`、`enforce_aud`。`iss` MUST 唯一；用户标识 claim MUST 在纳入清单中；公钥地址 MUST 是本机绝对路径或 `file://` 形式，`http(s)` 地址 MUST 被拒绝。系统 SHALL 提供视图 `pg_trusted_issuers` 列出名单。名单中没有的 `iss` 签发的令牌一律拒绝。

#### Scenario: 登记并查看

- **WHEN** 超级用户登记签发方 `https://idp.example.com`，`aud` 为 `aod`，角色 claim 为 `roles`，用户标识 claim 为 `sub`，纳入清单为 `sub, department, region`，`max_token_lifetime` 为 3600
- **THEN** `pg_trusted_issuers` 中有一行，各字段与登记一致，`jwks_ttl` 为 300，`enforce_exp` 与 `enforce_aud` 为真

#### Scenario: 公钥地址是 http(s)

- **WHEN** 登记时公钥地址为 `https://idp.example.com/jwks`
- **THEN** 报错，提示地址必须是本机文件，由外部刷新器落地，名单不变

#### Scenario: 过渡模式登记

- **WHEN** 登记时 `enforce_exp` 为假
- **THEN** `pg_trusted_issuers` 中该行的 `enforce_exp` 为假，`enforce_aud` 不变

#### Scenario: 用户标识不在纳入清单

- **WHEN** 登记时用户标识 claim 为 `sub`，纳入清单为 `department, region`
- **THEN** 报错，说明用户标识 claim 必须在纳入清单中，名单不变

#### Scenario: iss 重复

- **WHEN** 已登记 `https://idp.example.com` 后再次登记同一个 `iss`
- **THEN** 报错，名单不变

#### Scenario: 非超级用户登记

- **WHEN** 非超级用户调用登记接口
- **THEN** 报错，名单不变

#### Scenario: 删除签发方后其令牌被拒绝

- **GIVEN** 签发方 A 已登记，并且已经为它缓存过公钥
- **WHEN** 删除签发方 A 后提交由 A 签发的令牌
- **THEN** 拒绝；A 的公钥不再从缓存中取用

### Requirement: 令牌校验

每个令牌 SHALL 校验下列各项，任一项不满足即拒绝：签名；`iss` 在受信签发方名单中；当前时间早于 `exp`；存在 `iat`；`exp - iat` 不超过该签发方的 `max_token_lifetime`；令牌带 `nbf` 时，当前时间不早于 `nbf` 减 60 秒。访问令牌 SHALL 还校验 `aud` 含名单中该项的 `aud`（字符串或字符串数组）。签发方的 `enforce_exp` 为假时，缺少 `exp` SHALL 记警告并放行；`enforce_aud` 为假时，访问令牌缺少 `aud` SHALL 记警告并放行。签名、`iss`、claim 类型格式 MUST NOT 因过渡模式放宽。

#### Scenario: 签名不匹配

- **WHEN** 提交用其他密钥签发、其余字段都正确的令牌
- **THEN** 拒绝

#### Scenario: iss 不在名单中

- **WHEN** 提交 `iss` 未登记的令牌
- **THEN** 拒绝

#### Scenario: 已过期

- **WHEN** 提交 `exp` 早于当前时间的令牌
- **THEN** 拒绝

#### Scenario: 缺少 exp

- **WHEN** 在 `enforce_exp` 为真的签发方下提交没有 `exp` 的令牌
- **THEN** 拒绝

#### Scenario: 过渡模式下缺少 exp

- **WHEN** 在 `enforce_exp` 为假的签发方下提交没有 `exp` 的令牌
- **THEN** 记警告并放行

#### Scenario: 缺少 iat

- **WHEN** 提交没有 `iat` 的令牌
- **THEN** 拒绝

#### Scenario: 有效期超过上限

- **GIVEN** `max_token_lifetime` 为 3600
- **WHEN** 提交 `exp - iat` 为 7200 的令牌
- **THEN** 拒绝

#### Scenario: nbf 在未来

- **WHEN** 提交 `nbf` 比当前时间晚 120 秒的令牌
- **THEN** 拒绝

#### Scenario: nbf 在容差内

- **WHEN** 提交 `nbf` 比当前时间晚 10 秒的令牌
- **THEN** 接受

#### Scenario: 访问令牌的 aud 不符

- **WHEN** 提交 `aud` 与名单中该项不同的访问令牌
- **THEN** 拒绝

#### Scenario: 访问令牌的 aud 是数组

- **WHEN** 提交 `aud` 为包含本库 `aud` 的数组的访问令牌
- **THEN** 接受

#### Scenario: 访问令牌没有 aud

- **WHEN** 在 `enforce_aud` 为真的签发方下提交没有 `aud` 的访问令牌
- **THEN** 拒绝

#### Scenario: 过渡模式下访问令牌没有 aud

- **WHEN** 在 `enforce_aud` 为假的签发方下提交没有 `aud` 的访问令牌
- **THEN** 记警告并放行

#### Scenario: 最终用户令牌的 aud 不参与校验

- **WHEN** 提交访问令牌与 `aud` 不是本库的最终用户令牌，其余各项都正确
- **THEN** 接受，建立上下文

### Requirement: 公钥的获取与缓存

系统 SHALL 按令牌的 `kid` 从缓存中取公钥。缓存没有该 `kid` 时，SHALL 立即重读该签发方的本地公钥文件；缓存的有效期为该签发方的 `jwks_ttl`，自文件 `mtime` 起算，过期后下一次使用前 SHALL 重读。同一签发方在 1 秒内已重读、`kid` 仍未命中时 MUST NOT 再次重读。公钥文件 MUST 由运行数据库服务的操作系统账号（或 root）拥有、MUST NOT 全局可写、大小 MUST NOT 超过 1 MB，否则按获取失败处理。获取失败，或获取到的公钥集合仍不含该 `kid` 时，SHALL 拒绝该令牌；获取失败之后，缓存的公钥 MUST NOT 继续用于接受新提交的令牌。

#### Scenario: 命中缓存

- **WHEN** 提交 `kid` 与已缓存公钥一致的令牌
- **THEN** 接受

#### Scenario: 未命中时重新获取成功

- **GIVEN** 缓存中没有 `kid` 为 k2 的公钥，公钥文件返回包含 k2 的集合
- **WHEN** 提交 `kid` 为 k2 的令牌
- **THEN** 重新获取后接受

#### Scenario: 重新获取失败

- **GIVEN** 公钥文件无法读取
- **WHEN** 提交 `kid` 不在缓存中的令牌
- **THEN** 拒绝；随后提交 `kid` 在旧缓存中的令牌同样拒绝，直到重新获取成功

#### Scenario: 超过有效期后重读

- **GIVEN** 公钥文件已被替换，`jwks_ttl` 已过
- **WHEN** 提交替换后文件中的 `kid` 的令牌
- **THEN** 重读文件后接受，无需先发生未命中

#### Scenario: 文件权限不符

- **GIVEN** 公钥文件全局可写
- **WHEN** 提交需要读取该文件的令牌
- **THEN** 拒绝

#### Scenario: 文件过大

- **GIVEN** 公钥文件超过 1 MB
- **WHEN** 提交需要读取该文件的令牌
- **THEN** 拒绝
