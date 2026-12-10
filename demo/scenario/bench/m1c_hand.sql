-- M1C 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：星联网优 v10001，dr_netopt。测什么：3 个遮蔽列：流量、时长、小区。
SELECT sum(CASE WHEN event_type = '数据' THEN bytes END),
       sum(CASE WHEN event_type = '语音' THEN duration_sec END),
       count(CASE WHEN event_type = '数据' THEN cell_id END)
  FROM telecom.usage_event
 WHERE event_type = '数据' OR event_type = '语音';
