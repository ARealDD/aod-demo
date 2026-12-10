-- P3 带令牌：江海市月用量与收入按月汇总（新增）
-- 执行者：登录账号 telecom_app，提交 李国强 e10005，dr_manager 的最终用户令牌。
-- 范围：不写范围条件，由该角色的 Grant 决定。
-- 观察：claim_json 谓词下的大表聚合。
SELECT period, sum(data_mb) AS data_mb, sum(revenue) AS revenue
  FROM telecom.usage_monthly
 GROUP BY period
 ORDER BY period;
