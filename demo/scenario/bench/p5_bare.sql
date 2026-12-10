-- P5 裸表：工单内容包含“断网”（原 B4）
-- 执行者：表属主，不带令牌（按规格不受 Data Grant 约束）。
-- 范围：与带令牌一侧相同的查询。
-- 观察：长文本全表扫描加遮蔽。
SELECT count(*) AS tickets
  FROM telecom.ticket
 WHERE content LIKE '%断网%';
