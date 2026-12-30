-- 单个版本在多个时间窗里的性能平台值，一次扫描全取（change crash-card-health-windows）。每个窗口一行。
--
-- 用在两处：日报、周报健康度的「最近完整日 / 30 天」两列；日报「性能比上一版变差」的 3 天比较。
-- ⛔ 判灯窗口（7 天）的值不从这里取，取各版本的窗口值（perf-traces / perf-platform-frames / perf-network）——
--    同一个数在卡片、告警、文档里只能有一个来源，APPROX_QUANTILES 重算一次就可能差几毫秒。
-- {{WINS}} = 窗口天数清单（如 1,3,30），都以 {{LCD_END}} 为最后一天；{{LCD_START}} 由调用方按最长的窗口算好。
-- 算法与上面三份逐项相同：启动 = _app_start 的 P95；慢帧 / 冻结 = 全部 SCREEN_TRACE 的比率均值；
-- 接口错误率 = 窗口内请求 ≥50 次、P95 最慢的 10 个自家接口合计。改那三份时这里要一起改。
WITH b AS (
  SELECT
    event_type, event_name,
    DATE_DIFF(DATE '{{LCD_END}}', DATE(event_timestamp), DAY)  AS age,
    trace_info.duration_us                                     AS dur_us,
    trace_info.screen_info.slow_frame_ratio                    AS slow,
    trace_info.screen_info.frozen_frame_ratio                  AS frozen,
    network_info.response_completed_time_us                    AS net_us,
    network_info.response_code                                 AS code
  FROM `{{TABLE}}`
  WHERE app_display_version IN ({{VERSIONS}})
    AND DATE(event_timestamp) BETWEEN '{{LCD_START}}' AND '{{LCD_END}}'
    -- 分区裁剪：与其他性能查询同一条下界（docs/CLAUDE-架构与数据口径.md「性能表分区裁剪」）
    AND _PARTITIONDATE >= DATE_SUB(DATE '{{LCD_START}}', INTERVAL 2 DAY)
    AND ((event_type = 'DURATION_TRACE' AND event_name = '_app_start')
         OR event_type = 'SCREEN_TRACE'
         OR (event_type = 'NETWORK_REQUEST' AND event_name LIKE '%dinoenglish%'))
),
w AS (SELECT win, b.* FROM (SELECT DISTINCT win FROM UNNEST([{{WINS}}]) AS win) JOIN b ON b.age < win),
main AS (
  SELECT
    win,
    COUNTIF(event_type = 'DURATION_TRACE')                                                                 AS start_n,
    ROUND(APPROX_QUANTILES(IF(event_type = 'DURATION_TRACE', dur_us, NULL), 100)[OFFSET(95)] / 1000, 0)    AS p95_ms,
    COUNTIF(event_type = 'SCREEN_TRACE')                                                                   AS frames_n,
    ROUND(AVG(IF(event_type = 'SCREEN_TRACE', slow, NULL))   * 100, 1)                                     AS slow_pct,
    ROUND(AVG(IF(event_type = 'SCREEN_TRACE', frozen, NULL)) * 100, 2)                                     AS frozen_pct
  FROM w GROUP BY win
),
ep AS (
  SELECT win, event_name, COUNT(*) AS n, COUNTIF(code >= 400) AS errors,
         ROUND(APPROX_QUANTILES(net_us, 100)[OFFSET(95)] / 1000, 0) AS p95_ms
  FROM w WHERE event_type = 'NETWORK_REQUEST'
  GROUP BY win, event_name
  HAVING n >= 50
  QUALIFY ROW_NUMBER() OVER (PARTITION BY win ORDER BY p95_ms DESC) <= 10
),
net AS (SELECT win, ROUND(SUM(errors) / SUM(n) * 100, 2) AS net_err_pct FROM ep GROUP BY win)
SELECT win, start_n, p95_ms, frames_n, slow_pct, frozen_pct, net_err_pct
FROM main LEFT JOIN net USING (win)
ORDER BY win
