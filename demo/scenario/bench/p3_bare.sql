-- P3 裸表：江海市月用量与收入按月汇总（新增）
-- 执行者：表属主，不带令牌（按规格不受 Data Grant 约束）。
-- 范围：显式写出 李国强 e10005 的数据范围，与带令牌一侧结果相同。
-- 观察：claim_json 谓词下的大表聚合。
SELECT period, sum(data_mb) AS data_mb, sum(revenue) AS revenue
  FROM telecom.usage_monthly
 WHERE org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104')
 GROUP BY period
 ORDER BY period;
