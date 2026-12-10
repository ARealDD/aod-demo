-- M6A 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：孙婷 q10001，dr_qa。测什么：判别函数在 WHERE（原始一侧无上下文，判别函数恒真，以 WHERE true 作参照）。
SELECT count(*) FROM telecom.ticket WHERE is_column_authorized(content);
