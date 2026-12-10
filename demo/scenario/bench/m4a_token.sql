-- M4A 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：郑洁 a10001，dr_audit。测什么：leakproof：遮蔽列上的等值比较。
SELECT count(*) FROM telecom.customer WHERE phone = '15879535063';
