-- M5 带令牌：以登录账号 telecom_app 提交该角色的最终用户令牌。
-- 角色：孙婷 q10001，dr_qa。测什么：按遮蔽列排序取前 10（原始写法可走索引反向扫描；遮蔽后须 NULLS LAST）。
SELECT id, opened_at FROM telecom.ticket ORDER BY opened_at DESC NULLS LAST, id LIMIT 10;
