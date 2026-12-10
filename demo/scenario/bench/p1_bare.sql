-- P1 裸表：本人名下月用量，按月汇总（原 B1）
-- 执行者：表属主，不带令牌（按规格不受 Data Grant 约束）。
-- 范围：显式写出 王建国 e10231 的数据范围，与带令牌一侧结果相同。
-- 观察：小结果集；claim 等值谓词能否走 owner_employee_id 索引。
SELECT period, sum(data_mb) AS data_mb, sum(voice_min) AS voice_min
  FROM telecom.usage_monthly
 WHERE owner_employee_id = 'e10231'
 GROUP BY period
 ORDER BY period;
