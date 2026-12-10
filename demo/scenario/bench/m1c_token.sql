-- M1C 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：星联网优 v10001，dr_netopt。测什么：3 个遮蔽列：流量、时长、小区。
SELECT sum(bytes), sum(duration_sec), count(cell_id) FROM telecom.usage_event;
