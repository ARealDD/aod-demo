-- M6B 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：孙婷 q10001，dr_qa。测什么：判别函数在 SELECT 列表（逐行调用）。
SELECT count(*) FILTER (WHERE a) FROM (SELECT is_column_authorized(content) AS a FROM telecom.ticket) t;
