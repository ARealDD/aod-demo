-- M6A 原始：表属主执行同一条 SQL，不遮蔽，结果与带令牌不同。
-- 角色：孙婷 q10001，dr_qa。测什么：判别函数在 WHERE（原始一侧无上下文，判别函数恒真，以 WHERE true 作参照）。
SELECT count(*) FROM telecom.ticket WHERE true;
