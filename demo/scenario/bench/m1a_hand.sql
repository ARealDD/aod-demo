-- M1A 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：星联网优 v10001，dr_netopt。测什么：只有行过滤：usage_event 计数。
SELECT count(*) FROM telecom.usage_event
 WHERE event_type = '数据' OR event_type = '语音';
