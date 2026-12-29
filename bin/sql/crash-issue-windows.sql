-- 指定 issue 的 24 小时 / 7 天 / 30 天次数与台数、近 7 天每日次数、集中度（change crash-card-firebase-windows）。
-- 日报、周报的 🚨 / 👀 与台账共用。口径与 Firebase 控制台同一个 issue 页一致：**全部版本**、次数 = 事件数、
-- 台数 = installation_uuid 去重（2026-12-29 逐个对过 Firebase：次数全部相同；台数偶尔差 1，Firebase 的是近似去重）。
--
-- ⛔ 不加版本过滤、不加 is_fatal：issue 由调用方按 id 指定，一个 issue 只有一种错误类型
--    （2026-12-29 实测两端 135 个 issue，混合类型 0 个），再过滤只会让 ANR 类 id 得到假的 0。
-- ⛔ 三个窗口写死，不做成占位符：卡片的列名就叫「24 小时 / 7 天 / 30 天」，窗口变了列名也要跟着变。
--    REALTIME 表分区保留 30 天，30 天已经是这张表能给的上限。
-- 止点 = 查询时刻，随结果返回 until_ms：调用方用它拼 Firebase 时间窗链接，点开看到的就是同一段时间。
--    SQL 文本里不写时刻，冻结缓存（CRASH_REPORT_BQ_CACHE，按 SQL 文本取键）才接得住。
-- 每个传入的 id 都有一行，没有事件的次数为 0；查询失败时没有任何行，调用方据此写「没取到」。
--
-- 集中度取最近的、至少 3 次事件的窗口（fw，单位天），少于 3 次算不出「集中」，fw 为空。
-- 占位符：TABLE = crashlytics 表全名；IDS = 逗号分隔、带双引号的 32 位 issue id；FG_NORM = 前后台归一化表达式（bin/lib/bq.sh）。
WITH e AS (
  SELECT
    issue_id,
    installation_uuid AS u,
    TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), event_timestamp, SECOND) AS age,
    SPLIT(operating_system.display_version, '.')[SAFE_OFFSET(0)] AS os,
    device.model AS model,
    (SELECT ck.value FROM UNNEST(custom_keys) ck WHERE ck.key = 'current_screen' LIMIT 1) AS screen,
    {{FG_NORM}} AS fg
  FROM `{{TABLE}}`
  WHERE issue_id IN ({{IDS}})
    AND event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY)
    AND event_timestamp <= CURRENT_TIMESTAMP()
),
c AS (
  SELECT
    issue_id,
    COUNTIF(age < 86400) AS n24,
    COUNT(DISTINCT IF(age < 86400, u, NULL)) AS u24,
    COUNTIF(age < 7 * 86400) AS n7,
    COUNT(DISTINCT IF(age < 7 * 86400, u, NULL)) AS u7,
    COUNT(*) AS n30,
    COUNT(DISTINCT u) AS u30,
    -- 从旧到新 7 格，每格 24 小时；最后一格就是 n24
    [COUNTIF(DIV(age, 86400) = 6), COUNTIF(DIV(age, 86400) = 5), COUNTIF(DIV(age, 86400) = 4),
     COUNTIF(DIV(age, 86400) = 3), COUNTIF(DIV(age, 86400) = 2), COUNTIF(DIV(age, 86400) = 1),
     COUNTIF(DIV(age, 86400) = 0)] AS daily
  FROM e
  GROUP BY issue_id
),
w AS (
  SELECT *, CASE WHEN n24 >= 3 THEN 1 WHEN n7 >= 3 THEN 7 WHEN n30 >= 3 THEN 30 END AS fw FROM c
),
x AS (
  SELECT e.issue_id, d.k, d.v, COUNT(*) AS n
  FROM e
  JOIN w USING (issue_id)
  CROSS JOIN UNNEST([STRUCT('os' AS k, e.os AS v), ('screen', e.screen), ('model', e.model), ('fg', e.fg)]) AS d
  WHERE e.age < w.fw * 86400 AND d.v IS NOT NULL AND d.v != ''
  GROUP BY e.issue_id, d.k, d.v
),
-- 每个维度只留次数最多的那个值；并列取字典序最小，结果稳定
t AS (
  SELECT issue_id, ARRAY_AGG(STRUCT(k, v, n) ORDER BY k) AS top
  FROM (SELECT issue_id, k, v, n FROM x WHERE TRUE
        QUALIFY ROW_NUMBER() OVER (PARTITION BY issue_id, k ORDER BY n DESC, v) = 1)
  GROUP BY issue_id
)
SELECT
  id AS issue_id,
  UNIX_MILLIS(CURRENT_TIMESTAMP()) AS until_ms,
  IFNULL(w.n24, 0) AS n24, IFNULL(w.u24, 0) AS u24,
  IFNULL(w.n7, 0) AS n7,   IFNULL(w.u7, 0) AS u7,
  IFNULL(w.n30, 0) AS n30, IFNULL(w.u30, 0) AS u30,
  IFNULL(w.daily, [0, 0, 0, 0, 0, 0, 0]) AS daily,
  w.fw AS fw,
  t.top AS top
FROM UNNEST([{{IDS}}]) AS id
LEFT JOIN w ON w.issue_id = id
LEFT JOIN t ON t.issue_id = id
ORDER BY issue_id
