-- M2B 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：郑洁 a10001，dr_audit。测什么：遮蔽条件由 3 条 Grant 的谓词 OR 组成（永久配置）：sum(amount)。
SELECT sum(amount) AS amount FROM telecom.bill;
