-- M3A 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：郑洁 a10001，dr_audit。测什么：非 leakproof：遮蔽列上的 LIKE 前缀。
SELECT count(*) FROM telecom.customer
 WHERE CASE WHEN status = '在网' THEN phone END LIKE '138001%';
