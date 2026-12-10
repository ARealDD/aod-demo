-- M1A 原始：表属主执行同一条 SQL，不遮蔽，结果与带令牌不同。
-- 角色：星联网优 v10001，dr_netopt。测什么：只有行过滤：usage_event 计数。
SELECT count(*) FROM telecom.usage_event;
