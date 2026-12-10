-- M4B 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：孙婷 q10001，dr_qa。测什么：leakproof：遮蔽列上的范围条件。
SELECT count(*) FROM telecom.ticket WHERE opened_at >= '2025-11-25';
