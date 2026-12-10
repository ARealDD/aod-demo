-- P5 带令牌：工单内容包含“断网”（原 B4）
-- 执行者：登录账号 telecom_app，提交 赵磊 e10031，dr_risk 的最终用户令牌。
-- 范围：与裸表一侧相同的查询；该角色的 Grant 没有行谓词。
-- 观察：长文本全表扫描加遮蔽。
SELECT count(*) AS tickets
  FROM telecom.ticket
 WHERE content LIKE '%断网%';
