-- M5 原始：表属主执行同一条 SQL，不遮蔽，结果与带令牌不同。
-- 角色：孙婷 q10001，dr_qa。测什么：按遮蔽列排序取前 10（原始写法可走索引反向扫描；遮蔽后须 NULLS LAST）。
SELECT id, opened_at FROM telecom.ticket ORDER BY opened_at DESC LIMIT 10;
