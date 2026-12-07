--
-- 星海通信 · 客户经营分析场景 —— 表结构
--
-- 用法：psql -v ON_ERROR_STOP=1 -f 00_schema.sql
-- 幂等：脚本先删除 telecom、legacy 两个 schema 再重建。
--
-- 设计要点见 demo/scenario-design.md：
--   * 维度表小、事实表大，事实表带 org_id / owner_employee_id / dealer_id
--     三个范围冗余列，便于用一条 Data Grant 服务一类主体；
--   * 有意保留若干“不理想但真实”的结构：无 GIN 的 jsonb 与数组、
--     长文本、低选择度索引、全文本的旧系统导入表，见 30_legacy.sql。
--

\set ON_ERROR_STOP on
\timing off

DROP SCHEMA IF EXISTS telecom CASCADE;
DROP SCHEMA IF EXISTS legacy CASCADE;
CREATE SCHEMA telecom;
CREATE SCHEMA legacy;

SET search_path = telecom, public;

--
-- 组织与人员
--
CREATE TABLE org_unit (
    id          text PRIMARY KEY,
    parent_id   text REFERENCES org_unit(id),
    name        text NOT NULL,
    level       int  NOT NULL CHECK (level BETWEEN 0 AND 2),
    path        text[] NOT NULL,
    city        text,
    created_at  date NOT NULL
);

CREATE TABLE employee (
    id           text PRIMARY KEY,
    name         text NOT NULL,
    org_id       text NOT NULL REFERENCES org_unit(id),
    role_title   text NOT NULL,
    manager_id   text REFERENCES employee(id),
    phone        text,
    hired_at     date NOT NULL,
    status       text NOT NULL DEFAULT '在职'
);

CREATE TABLE dealer (
    id                 text PRIMARY KEY,
    name               text NOT NULL,
    org_id             text NOT NULL REFERENCES org_unit(id),
    type               text NOT NULL,
    contact_name       text,
    settlement_account text,
    status             text NOT NULL DEFAULT '合作中'
);

--
-- 产品
--
CREATE TABLE product (
    id           text PRIMARY KEY,
    name         text NOT NULL,
    category     text NOT NULL,
    monthly_fee  numeric(10,2) NOT NULL,
    cost         numeric(10,2) NOT NULL,
    attrs        jsonb NOT NULL DEFAULT '{}'::jsonb,
    launched_at  date NOT NULL
);

--
-- 客户主档
--
CREATE TABLE customer (
    id                bigint PRIMARY KEY,
    customer_type     text NOT NULL CHECK (customer_type IN ('个人', '政企')),
    name              text NOT NULL,
    id_number         text,
    phone             text,
    address           text,
    city              text NOT NULL,
    org_id            text NOT NULL REFERENCES org_unit(id),
    owner_employee_id text REFERENCES employee(id),
    dealer_id         text REFERENCES dealer(id),
    segment           text NOT NULL,
    value_tier        text NOT NULL,
    credit_score      int,
    status            text NOT NULL DEFAULT '在网',
    tags              text[] NOT NULL DEFAULT '{}',
    profile           jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at        date NOT NULL
);

CREATE TABLE customer_person (
    customer_id  bigint PRIMARY KEY REFERENCES customer(id) ON DELETE CASCADE,
    gender       text,
    birth_date   date,
    occupation   text,
    employer     text
);

CREATE TABLE customer_org (
    customer_id   bigint PRIMARY KEY REFERENCES customer(id) ON DELETE CASCADE,
    industry      text,
    scale         text,
    reg_capital   numeric(14,2),
    contact_name  text,
    contact_phone text
);

CREATE TABLE account_team (
    customer_id  bigint NOT NULL REFERENCES customer(id) ON DELETE CASCADE,
    employee_id  text   NOT NULL REFERENCES employee(id),
    team_role    text   NOT NULL,
    PRIMARY KEY (customer_id, employee_id)
);

--
-- 订购、订单
--
CREATE TABLE subscription (
    id                bigint PRIMARY KEY,
    customer_id       bigint NOT NULL REFERENCES customer(id),
    product_id        text   NOT NULL REFERENCES product(id),
    msisdn            text   NOT NULL,
    status            text   NOT NULL,
    activated_at      date   NOT NULL,
    terminated_at     date,
    org_id            text   NOT NULL REFERENCES org_unit(id),
    owner_employee_id text   REFERENCES employee(id),
    dealer_id         text   REFERENCES dealer(id),
    credit_limit      numeric(10,2),
    arrears           numeric(10,2) NOT NULL DEFAULT 0
);

CREATE TABLE sales_order (
    id                bigint PRIMARY KEY,
    customer_id       bigint NOT NULL REFERENCES customer(id),
    product_id        text   NOT NULL REFERENCES product(id),
    order_type        text   NOT NULL,
    status            text   NOT NULL,
    org_id            text   NOT NULL REFERENCES org_unit(id),
    owner_employee_id text   REFERENCES employee(id),
    dealer_id         text   REFERENCES dealer(id),
    amount            numeric(12,2) NOT NULL,
    discount          numeric(12,2) NOT NULL DEFAULT 0,
    commission        numeric(12,2) NOT NULL DEFAULT 0,
    created_at        timestamp NOT NULL
);

--
-- 账单、缴费、用量
--
CREATE TABLE bill (
    id                bigint PRIMARY KEY,
    subscription_id   bigint NOT NULL REFERENCES subscription(id),
    org_id            text   NOT NULL REFERENCES org_unit(id),
    owner_employee_id text   REFERENCES employee(id),
    period            date   NOT NULL,
    amount            numeric(10,2) NOT NULL,
    paid_amount       numeric(10,2) NOT NULL DEFAULT 0,
    status            text   NOT NULL,
    due_date          date   NOT NULL
);

CREATE TABLE payment (
    id          bigint PRIMARY KEY,
    bill_id     bigint NOT NULL REFERENCES bill(id),
    org_id      text   NOT NULL REFERENCES org_unit(id),
    amount      numeric(10,2) NOT NULL,
    method      text   NOT NULL,
    account_no  text,
    paid_at     timestamp NOT NULL
);

CREATE TABLE usage_monthly (
    subscription_id   bigint NOT NULL REFERENCES subscription(id),
    org_id            text   NOT NULL REFERENCES org_unit(id),
    owner_employee_id text   REFERENCES employee(id),
    period            date   NOT NULL,
    voice_min         int    NOT NULL,
    data_mb           bigint NOT NULL,
    sms_count         int    NOT NULL,
    revenue           numeric(10,2) NOT NULL,
    PRIMARY KEY (subscription_id, period)
);

CREATE TABLE usage_event (
    id                bigint PRIMARY KEY,
    subscription_id   bigint NOT NULL REFERENCES subscription(id),
    org_id            text   NOT NULL REFERENCES org_unit(id),
    owner_employee_id text   REFERENCES employee(id),
    event_time        timestamp NOT NULL,
    event_type        text NOT NULL,
    duration_sec      int,
    bytes             bigint,
    cell_id           text,
    peer_number       text
);

--
-- 服务与销售过程
--
CREATE TABLE ticket (
    id                   bigint PRIMARY KEY,
    customer_id          bigint NOT NULL REFERENCES customer(id),
    org_id               text   NOT NULL REFERENCES org_unit(id),
    handler_employee_id  text   REFERENCES employee(id),
    category             text   NOT NULL,
    priority             text   NOT NULL,
    status               text   NOT NULL,
    content              text,
    opened_at            timestamp NOT NULL,
    closed_at            timestamp
);

CREATE TABLE sales_lead (
    id                bigint PRIMARY KEY,
    customer_id       bigint REFERENCES customer(id),
    org_id            text   NOT NULL REFERENCES org_unit(id),
    owner_employee_id text   REFERENCES employee(id),
    stage             text   NOT NULL,
    expected_value    numeric(12,2) NOT NULL,
    created_at        date NOT NULL
);

CREATE TABLE sales_target (
    org_id        text NOT NULL REFERENCES org_unit(id),
    employee_id   text REFERENCES employee(id),
    period        date NOT NULL,
    target_amount numeric(14,2) NOT NULL,
    PRIMARY KEY (org_id, employee_id, period)
);

--
-- 指标口径：NL2SQL 语义层
--
CREATE TABLE metric_definition (
    name        text PRIMARY KEY,
    display_name text NOT NULL,
    caliber     text NOT NULL,
    formula     text NOT NULL,
    owner       text NOT NULL
);

--
-- 宽表：演示 SELECT * 与列裁剪的代价
--
CREATE TABLE customer_wide (
    customer_id       bigint PRIMARY KEY,
    name              text,
    customer_type     text,
    city              text,
    org_id            text,
    owner_employee_id text,
    dealer_id         text,
    segment           text,
    value_tier        text,
    credit_score      int,
    phone             text,
    address           text,
    gender            text,
    birth_date        date,
    occupation        text,
    industry          text,
    scale             text,
    subscription_cnt  int,
    active_cnt        int,
    arpu              numeric(10,2),
    data_mb_avg       numeric(14,2),
    voice_min_avg     numeric(10,2),
    bill_total        numeric(14,2),
    arrears_total     numeric(14,2),
    ticket_cnt        int,
    complaint_cnt     int,
    lead_cnt          int,
    last_order_at     timestamp,
    last_ticket_at    timestamp,
    churn_risk        text,
    last_login_days   int,
    preferred_channel text,
    preferred_time    text,
    device_brand      text,
    device_model      text,
    monthly_fee       numeric(10,2),
    product_name      text,
    product_category  text,
    contract_end      date,
    is_family         boolean,
    family_size       int,
    broadband_flag    boolean,
    vip_flag          boolean,
    note_1            text,
    note_2            text,
    note_3            text
);

-- 旧系统导入表：全部 text，无主键、无索引、格式不统一。
-- 用来观察类型转换与全表扫描的代价，详见 30_legacy.sql。
--
CREATE TABLE legacy.bill_import (
    bill_no        text,
    customer_name  text,
    amount_text    text,
    bill_date_text text,
    status_text    text,
    raw_line       text
);

CREATE TABLE legacy.customer_legacy (
    cust_no       text,
    cust_name     text,
    phone_text    text,
    address_text  text,
    owner_code    text,
    org_code      text,
    created_text  text
);

RESET search_path;
