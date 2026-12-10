# Proposal

## Why

C4（库内信任锚与令牌校验）已经具备签发方登记、严格验签与按 `kid` 取键，但取键这一环还不可运维：内核只读本机文件，没有有效期；密钥轮换只能靠 `kid` 未命中被动触发；严格校验一步到位，没有过渡期。实际接入公司 IdP 时，这三项会立刻碰到。

本变更是 C4 的收尾：把取键做成有明确契约的机制，并补上过渡模式与两个校验细节。

## What Changes

- **取键只读本地文件，由外部刷新器落地（临时方案，后续可能支持 `http(s)`）**：签发方登记时只接受本机路径或 `file://`；`http(s)` 地址直接拒绝，并提示由外部刷新器把 JWKS 写到本地。文件要求原子替换、属主为运行数据库服务的操作系统账号、大小上限 1 MB。
- **密钥缓存带有效期**：每个签发方一个 `jwks_ttl`（默认 300 秒）。超过有效期时在下次使用时重读文件；`kid` 未命中时立即重读，并有 1 秒负缓存防止重复读取。读取失败时清空该签发方的缓存并拒绝新令牌（E20 不变）。
- **过渡模式**：每个签发方两个开关 `enforce_exp`、`enforce_aud`，默认打开。关闭时，对应 claim 缺失只记 WARNING 并放行；签名、`iss`、`kid` 与格式仍严格。
- **校验细节**：令牌带 `nbf` 时校验，允许 60 秒时钟偏差；`aud` 接受字符串或字符串数组。

需要 initdb：`pg_trusted_issuer` 增加三列，登记与修改签发方的函数增加参数。

## Capabilities

### New Capabilities

（无。）

### Modified Capabilities

- `identity`：受信签发方名单增加三个设置与公钥地址形式；令牌校验增加 `nbf`、`aud` 数组与过渡模式；公钥的获取与缓存改写为"本地文件 + 有效期"。

## Impact

- 系统表与函数：`src/include/catalog/pg_trusted_issuer.h`、`pg_proc.dat`、`system_views.sql`、`catversion.h`。
- 取键与校验：`src/backend/commands/identity.c`（`read_key_source`、`get_issuer_key`、`verify_token`）。
- 测试：`test_identity` 增加 TTL、文件替换、负缓存、过渡模式、`nbf`、`aud` 数组用例；`trusted_issuer` 回归按新参数调整。
- 运维：需要一个把 JWKS 原子写到本地文件的刷新器；刷新频率建议小于 `jwks_ttl`。内核不联网，代理与证书信任不在本变更范围。
