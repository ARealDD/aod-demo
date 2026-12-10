-- M3B 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：郑洁 a10001，dr_audit。测什么：非 leakproof：遮蔽列上的 IS NULL。
SELECT count(*) FROM telecom.customer WHERE phone IS NULL;
