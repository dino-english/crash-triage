-- issue 堆栈页的数据（change add-issue-stack-pages）：每个 issue 一行，给出
--   last = 最近一次崩溃（时间 / 版本 / 机型）；pick = 展示用的那次堆栈（带堆栈的事件里，版本最高的最新一次；ANR 有些事件不带线程）；
--   ev7 / us7 / vers7 = 近 7 天次数 / 安装数 / 版本，⚠️ **全部版本**，与日报「只统计最新 2 个版本」不同口径，页面上写明。
--
-- 事件取批量表 ∪ REALTIME，按 event_id 去重：REALTIME 只留 30 天，只查它会漏掉更早的 issue。
-- pick 按版本而不是按时间取：同一版本里堆栈基本不变，页面只在出现更高版本时才换堆栈，
--   同事在页面上写的评论才不会天天丢失位置。
-- ⛔ 堆栈有三个来源列，三个都取，由渲染层挑：iOS 非致命在 `errors`（官方文档写 error，实际列名带 s），
--   Android 与 iOS 异常在 `exceptions`，ANR / native 崩溃只在 `threads`（crashed 或 blamed 的那条）。
-- ⛔ 不取 user / breadcrumbs / installation_uuid 原值：页面全公司可看，不放用户与设备标识。
WITH raw AS (
  SELECT event_id, issue_id, issue_title, issue_subtitle, error_type, event_timestamp AS t, installation_uuid AS u,
         application.display_version AS v, application.build_version AS b,
         device.manufacturer AS mf, device.model AS md, operating_system.display_version AS os,
         (SELECT value FROM UNNEST(custom_keys) WHERE key = 'current_screen' LIMIT 1) AS screen,
         errors, exceptions, threads
  FROM `{{TABLE}}`
  WHERE event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY) AND issue_id IN ({{IDS}})
  UNION ALL
  SELECT event_id, issue_id, issue_title, issue_subtitle, error_type, event_timestamp, installation_uuid,
         application.display_version, application.build_version,
         device.manufacturer, device.model, operating_system.display_version,
         (SELECT value FROM UNNEST(custom_keys) WHERE key = 'current_screen' LIMIT 1),
         errors, exceptions, threads
  FROM `{{TABLE}}_REALTIME`
  WHERE event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY) AND issue_id IN ({{IDS}})
), e AS (
  SELECT *, IFNULL(SAFE_CAST(SPLIT(v, '.')[SAFE_OFFSET(0)] AS INT64), 0) * 1000000
          + IFNULL(SAFE_CAST(SPLIT(v, '.')[SAFE_OFFSET(1)] AS INT64), 0) * 1000
          + IFNULL(SAFE_CAST(SPLIT(v, '.')[SAFE_OFFSET(2)] AS INT64), 0) AS vk,
         t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY) AS w7,
         EXISTS(SELECT 1 FROM UNNEST(errors) x WHERE ARRAY_LENGTH(x.frames) > 0)
           OR EXISTS(SELECT 1 FROM UNNEST(exceptions) x WHERE ARRAY_LENGTH(x.frames) > 0)
           OR EXISTS(SELECT 1 FROM UNNEST(threads) x WHERE (x.crashed OR x.blamed) AND ARRAY_LENGTH(x.frames) > 0) AS has
  FROM raw
  QUALIFY ROW_NUMBER() OVER (PARTITION BY event_id ORDER BY t) = 1
)
SELECT
  '{{PLAT}}' AS plat, issue_id,
  ARRAY_AGG(STRUCT(issue_title AS title, issue_subtitle AS subtitle, error_type,
                   UNIX_SECONDS(t) AS t, v, b, mf, md, os, screen) ORDER BY t DESC LIMIT 1)[OFFSET(0)] AS last,
  COUNTIF(w7) AS ev7, COUNT(DISTINCT IF(w7, u, NULL)) AS us7,
  STRING_AGG(DISTINCT IF(w7, v, NULL), ' / ') AS vers7,
  ARRAY_AGG(STRUCT(UNIX_SECONDS(t) AS t, v, b, mf, md, os, screen, vk, error_type,
    ARRAY(SELECT AS STRUCT x.title, x.subtitle, x.frames FROM UNNEST(errors) x) AS errors,
    ARRAY(SELECT AS STRUCT x.type, x.exception_message AS msg, x.nested, x.frames FROM UNNEST(exceptions) x) AS exceptions,
    ARRAY(SELECT AS STRUCT x.crashed, x.thread_name, x.signal_name, x.signal_code, x.title, x.subtitle, x.frames
          FROM UNNEST(threads) x WHERE x.crashed OR x.blamed) AS threads
  ) ORDER BY has DESC, vk DESC, t DESC LIMIT 1)[OFFSET(0)] AS pick
FROM e
GROUP BY issue_id
