-- P2 裸表：江海市账单按月汇总（原 B2）
-- 执行者：表属主，不带令牌（按规格不受 Data Grant 约束）。
-- 范围：显式写出 李国强 e10005 的数据范围，与带令牌一侧结果相同。
-- 观察：claim_json 谓词：失去并行、用不上 org_id 索引。
SELECT period, sum(amount) AS amount, sum(paid_amount) AS paid
  FROM telecom.bill
 WHERE org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104')
 GROUP BY period
 ORDER BY period;
