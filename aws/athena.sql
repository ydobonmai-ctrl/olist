-- =====================================================================
-- Olist DW를 AWS(S3 + Athena)로 옮겨, MySQL 결과와 같은 숫자가 나오는지 검증한다.
--
-- 구조
--   s3://<버킷>/raw/<테이블>/*.csv      원천 CSV 그대로 (RAW)
--   s3://<버킷>/curated/<테이블>/       타입을 정리한 Parquet (STAGING 역할, CTAS로 생성)
--   v_kpi_overall / v_kpi_monthly       MySQL 30_metrics.sql 과 같은 정의의 지표 뷰
--
-- 사용법: (버킷 이름 반영 완료) Athena 쿼리 편집기에서
--         [1] → [2] → [3] → [4] 순서로 블록마다 실행한다. (Athena는 한 번에 한 문장씩 실행)
-- 비용: Athena는 읽은 데이터 1TB당 약 $5. 이 데이터(약 43MB)는 전부 읽어도 1센트 미만.
-- =====================================================================


-- [1] 데이터베이스 -----------------------------------------------------
CREATE DATABASE IF NOT EXISTS olist;


-- [2] RAW: S3의 CSV를 그대로 읽는 외부 테이블 (모든 열은 문자열) ---------
CREATE EXTERNAL TABLE IF NOT EXISTS olist.raw_orders (
  order_id string, customer_id string, order_status string,
  order_purchase_timestamp string, order_approved_at string,
  order_delivered_carrier_date string, order_delivered_customer_date string,
  order_estimated_delivery_date string)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.OpenCSVSerde'
LOCATION 's3://kjm-olist-dw-2026-602773119405-ap-southeast-2-an/raw/orders/'
TBLPROPERTIES ('skip.header.line.count'='1');

CREATE EXTERNAL TABLE IF NOT EXISTS olist.raw_order_items (
  order_id string, order_item_id string, product_id string, seller_id string,
  shipping_limit_date string, price string, freight_value string)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.OpenCSVSerde'
LOCATION 's3://kjm-olist-dw-2026-602773119405-ap-southeast-2-an/raw/order_items/'
TBLPROPERTIES ('skip.header.line.count'='1');

CREATE EXTERNAL TABLE IF NOT EXISTS olist.raw_customers (
  customer_id string, customer_unique_id string, customer_zip_code_prefix string,
  customer_city string, customer_state string)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.OpenCSVSerde'
LOCATION 's3://kjm-olist-dw-2026-602773119405-ap-southeast-2-an/raw/customers/'
TBLPROPERTIES ('skip.header.line.count'='1');

CREATE EXTERNAL TABLE IF NOT EXISTS olist.raw_sellers (
  seller_id string, seller_zip_code_prefix string, seller_city string, seller_state string)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.OpenCSVSerde'
LOCATION 's3://kjm-olist-dw-2026-602773119405-ap-southeast-2-an/raw/sellers/'
TBLPROPERTIES ('skip.header.line.count'='1');

CREATE EXTERNAL TABLE IF NOT EXISTS olist.raw_products (
  product_id string, product_category_name string, product_name_lenght string,
  product_description_lenght string, product_photos_qty string, product_weight_g string,
  product_length_cm string, product_height_cm string, product_width_cm string)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.OpenCSVSerde'
LOCATION 's3://kjm-olist-dw-2026-602773119405-ap-southeast-2-an/raw/products/'
TBLPROPERTIES ('skip.header.line.count'='1');

CREATE EXTERNAL TABLE IF NOT EXISTS olist.raw_category_translation (
  product_category_name string, product_category_name_english string)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.OpenCSVSerde'
LOCATION 's3://kjm-olist-dw-2026-602773119405-ap-southeast-2-an/raw/category_translation/'
TBLPROPERTIES ('skip.header.line.count'='1');

-- RAW 행 수 확인 (원천 CSV 행 수와 대조: orders 99,441 / order_items 112,650)
SELECT 'orders' AS t, COUNT(*) AS n FROM olist.raw_orders
UNION ALL SELECT 'order_items', COUNT(*) FROM olist.raw_order_items
UNION ALL SELECT 'customers', COUNT(*) FROM olist.raw_customers
UNION ALL SELECT 'sellers', COUNT(*) FROM olist.raw_sellers
UNION ALL SELECT 'products', COUNT(*) FROM olist.raw_products;


-- [3] CURATED: 타입을 정리해 Parquet으로 저장 (CTAS) ---------------------
-- CSV를 매번 읽는 대신 열 기반 Parquet으로 바꿔 두면, 쿼리가 필요한 열만 읽어 비용·속도가 줄어든다.
CREATE TABLE olist.orders
WITH (format = 'PARQUET', external_location = 's3://kjm-olist-dw-2026-602773119405-ap-southeast-2-an/curated/orders/') AS
SELECT
  order_id, customer_id, order_status,
  CAST(NULLIF(order_purchase_timestamp, '') AS timestamp)      AS purchased_at,
  CAST(NULLIF(order_delivered_customer_date, '') AS timestamp) AS delivered_customer_at,
  CAST(NULLIF(order_estimated_delivery_date, '') AS timestamp) AS estimated_delivery_at
FROM olist.raw_orders;

CREATE TABLE olist.order_items
WITH (format = 'PARQUET', external_location = 's3://kjm-olist-dw-2026-602773119405-ap-southeast-2-an/curated/order_items/') AS
SELECT
  order_id, CAST(order_item_id AS integer) AS order_item_id, product_id, seller_id,
  CAST(price AS decimal(12,2)) AS price, CAST(freight_value AS decimal(12,2)) AS freight_value
FROM olist.raw_order_items;


-- [4] 지표 뷰: MySQL sql/30_metrics.sql 과 같은 정의 ----------------------
--   대상: order_status = 'delivered' / 매출 = 상품가 + 배송비
--   지연: 실제 도착 > 예상 도착. 도착일이 비어 있으면 지연 아님(0)
CREATE OR REPLACE VIEW olist.v_delivered_orders AS
SELECT
  order_id,
  date_format(purchased_at, '%Y-%m') AS ym,
  CASE WHEN delivered_customer_at IS NULL THEN 0
       WHEN delivered_customer_at > estimated_delivery_at THEN 1 ELSE 0 END AS is_late
FROM olist.orders
WHERE order_status = 'delivered';

CREATE OR REPLACE VIEW olist.v_delivered_items AS
SELECT i.order_id, o.ym, o.is_late, i.price + i.freight_value AS item_revenue
FROM olist.order_items i
JOIN olist.v_delivered_orders o ON o.order_id = i.order_id;

-- 전체 KPI (MySQL·pandas 기준값: revenue 15,419,773.75 / orders 96,478 / late_ratio_order 0.081117 / late_ratio_item 0.079077)
SELECT
  (SELECT SUM(item_revenue) FROM olist.v_delivered_items)          AS revenue,
  (SELECT COUNT(*) FROM olist.v_delivered_orders)                  AS orders,
  (SELECT AVG(CAST(is_late AS double)) FROM olist.v_delivered_orders) AS late_ratio_order,
  (SELECT AVG(CAST(is_late AS double)) FROM olist.v_delivered_items)  AS late_ratio_item;

-- 월별 KPI (MySQL 결과: 23개월)
SELECT ym, SUM(item_revenue) AS revenue, COUNT(DISTINCT order_id) AS orders,
       AVG(CAST(is_late AS double)) AS late_ratio_item
FROM olist.v_delivered_items
GROUP BY ym
ORDER BY ym;
