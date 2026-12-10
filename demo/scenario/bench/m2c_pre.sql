-- 由 bench_identity.sh masking 以表属主执行：设置 dr_audit 在 bill 上的城市金额 Grant。
DROP DATA GRANT IF EXISTS audit_bill_o01 ON telecom.bill;
DROP DATA GRANT IF EXISTS audit_bill_o02 ON telecom.bill;
DROP DATA GRANT IF EXISTS audit_bill_o03 ON telecom.bill;
DROP DATA GRANT IF EXISTS audit_bill_o04 ON telecom.bill;
DROP DATA GRANT IF EXISTS audit_bill_o05 ON telecom.bill;
DROP DATA GRANT IF EXISTS audit_bill_o06 ON telecom.bill;
CREATE DATA GRANT audit_bill_o01 AS SELECT (amount, paid_amount)
  ON telecom.bill WHERE (org_id IN ('O-0101', 'O-0102', 'O-0103', 'O-0104')) TO dr_audit;
CREATE DATA GRANT audit_bill_o02 AS SELECT (amount, paid_amount)
  ON telecom.bill WHERE (org_id IN ('O-0201', 'O-0202', 'O-0203', 'O-0204')) TO dr_audit;
CREATE DATA GRANT audit_bill_o03 AS SELECT (amount, paid_amount)
  ON telecom.bill WHERE (org_id IN ('O-0301', 'O-0302', 'O-0303', 'O-0304')) TO dr_audit;
CREATE DATA GRANT audit_bill_o04 AS SELECT (amount, paid_amount)
  ON telecom.bill WHERE (org_id IN ('O-0401', 'O-0402', 'O-0403', 'O-0404')) TO dr_audit;
CREATE DATA GRANT audit_bill_o05 AS SELECT (amount, paid_amount)
  ON telecom.bill WHERE (org_id IN ('O-0501', 'O-0502', 'O-0503', 'O-0504')) TO dr_audit;
CREATE DATA GRANT audit_bill_o06 AS SELECT (amount, paid_amount)
  ON telecom.bill WHERE (org_id IN ('O-0601', 'O-0602', 'O-0603', 'O-0604')) TO dr_audit;
