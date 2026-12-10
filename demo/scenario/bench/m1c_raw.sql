-- M1C 原始：表属主执行同一条 SQL，不遮蔽，结果与带令牌不同。
-- 角色：星联网优 v10001，dr_netopt。测什么：3 个遮蔽列：流量、时长、小区。
SELECT sum(bytes), sum(duration_sec), count(cell_id) FROM telecom.usage_event;
