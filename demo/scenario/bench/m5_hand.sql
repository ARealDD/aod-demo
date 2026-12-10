-- M5 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：孙婷 q10001，dr_qa。测什么：按遮蔽列排序取前 10（原始写法可走索引反向扫描；遮蔽后须 NULLS LAST）。
SELECT id, CASE WHEN category = '服务' THEN opened_at END AS opened_at
  FROM telecom.ticket
 ORDER BY 2 DESC NULLS LAST, id
 LIMIT 10;
