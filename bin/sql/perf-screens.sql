-- 页面渲染性能：慢帧率 / 冻结帧率 / 停留时长
-- 样本量阈值 20 用于滤掉长尾页面（样本太少时比率不可信）
-- ⚠️ 按慢帧率排序后截前 {{LIMIT}} 条：要找「冻结最差页」就不能只取前 10——2026-12-30 实测 Android 冻结最差的
--    CustomTabMainActivity（5.79%）不在慢帧前 10 里。日报取全部再各排各的，周报仍取 10。
SELECT
  REPLACE(event_name, '_st_', '')                                              AS screen,
  COUNT(*)                                                                     AS samples,
  ROUND(AVG(trace_info.screen_info.slow_frame_ratio)   * 100, 1)               AS slow_pct,
  ROUND(AVG(trace_info.screen_info.frozen_frame_ratio) * 100, 2)               AS frozen_pct,
  ROUND(APPROX_QUANTILES(trace_info.duration_us, 100)[OFFSET(50)] / 1e6, 1)    AS p50_dwell_s
FROM `{{TABLE}}`
WHERE event_type = 'SCREEN_TRACE'
  AND app_display_version IN ({{VERSIONS}})
  -- 完整日闭区间（change crash-data-completeness）：⛔ 不再锚在跑批时刻——
  -- 表每天只灌到 06:59 UTC，锚在跑批时刻会把最后那 7 小时（固定是东亚上午）掺进窗口。
  AND DATE(event_timestamp) BETWEEN '{{LCD_START}}' AND '{{LCD_END}}'
  -- 分区裁剪：性能表按导入日分区，上一行裁不掉分区；导入日 − 事件日实测恒在 −1～+3 天，下界留 2 天、不设上界
  -- （docs/CLAUDE-架构与数据口径.md「性能表分区裁剪」）
  AND _PARTITIONDATE >= DATE_SUB(DATE '{{LCD_START}}', INTERVAL 2 DAY)
GROUP BY screen
HAVING samples >= 20
ORDER BY slow_pct DESC
LIMIT {{LIMIT}}
