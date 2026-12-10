-- M1B 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：星联网优 v10001，dr_netopt。测什么：1 个遮蔽列：sum(bytes)。
SELECT sum(bytes) FROM telecom.usage_event;
