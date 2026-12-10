-- M6A 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：孙婷 q10001，dr_qa。测什么：判别函数在 WHERE（原始一侧无上下文，判别函数恒真，以 WHERE true 作参照）。
SELECT count(*) FROM telecom.ticket WHERE category = '服务';
