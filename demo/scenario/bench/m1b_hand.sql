-- M1B 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：星联网优 v10001，dr_netopt。测什么：1 个遮蔽列：sum(bytes)。
SELECT sum(CASE WHEN event_type = '数据' THEN bytes END)
  FROM telecom.usage_event
 WHERE event_type = '数据' OR event_type = '语音';
