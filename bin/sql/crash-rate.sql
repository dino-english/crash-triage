-- 崩溃率 = 崩溃事件数（firebase_crashlytics 分子）/ 会话数（firebase_sessions 分母）。
-- 受影响安装数 = COUNT(DISTINCT installation_uuid)，is_fatal=TRUE 且窗口内（与分子同表同窗口，口径一致）。
--
-- 口径：事件数 / 会话数（非 crash-free 精确口径）。
--
-- **crash-free 会话率一并取出**（2026-08-22 起）：分子是崩溃会话数 `COUNT(DISTINCT firebase_session_id)`，
-- 分母复用同一句里的会话数。**刻意不做 JOIN**：实测 crashlytics 的 session_id 只有 83.9% 能在
-- sessions 表里找到对应会话，JOIN 会让那 16% 的崩溃会话从分子里消失、**高估** crash-free——
-- 而高估是最坏的方向（报告说「99.4% 干净」实际更低）。两表各自按版本过滤即可，不 JOIN 则
-- 失真方向变成**低估**（分子可能含分母外的会话），保守可接受，渲染层标注为「下界估计」。
--
-- ⛔ **crash-free 用户率在 BigQuery 里算不出**：`crashlytics.installation_uuid`（64 字符十六进制）与
-- `sessions.instance_id`（22 字符 base64url）是两个 ID 体系，实测 JOIN 匹配 **0 行**。
-- 全版本的用户率取自 Firebase 接口（bin/fetch-console-stats.py，= 控制台首屏那个数），分版本的没有；
-- 用户率与会话率**不可直接对照**，没有固定的高低关系。
-- 分子分母都用 {{DAYS}} 窗口，保证可比。
-- 受影响安装数（installation_uuid）≠ session_id ≠ user.id：Android 不上报 user.id，
-- session 与 installation 是两套 ID，此处只统计安装维度，不做 crash-free 用户率（缺可靠总用户分母）。
SELECT
  (SELECT COUNT(*)
     FROM `{{TABLE}}`
    WHERE is_fatal = TRUE
      AND application.display_version IN ({{VERSIONS}})
      AND event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY)) AS crash_events,
  (SELECT COUNT(DISTINCT session_id)
     FROM `{{SESSIONS_TABLE}}`
    WHERE application.display_version IN ({{VERSIONS}})
      AND event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY)) AS sessions,
  (SELECT COUNT(DISTINCT installation_uuid)
     FROM `{{TABLE}}`
    WHERE is_fatal = TRUE
      AND application.display_version IN ({{VERSIONS}})
      AND event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY)) AS affected_installs,
  -- crash-free 的分子。**只计致命崩溃**（与行业既有 crash-free 定义一致；ANR 有自己的率）。
  -- 同一会话内崩多次只计一次——这正是它与「事件数/会话数」互补的地方。
  (SELECT COUNT(DISTINCT firebase_session_id)
     FROM `{{TABLE}}`
    WHERE is_fatal = TRUE
      AND firebase_session_id IS NOT NULL AND firebase_session_id != ''
      AND application.display_version IN ({{VERSIONS}})
      AND event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY)) AS crash_sessions,
  -- 受影响**用户**数（change crash-affected-users）。⚠️ **仅 iOS 有值**：实测近 7 天
  -- iOS user.id 非空 1060/1097 = 96.6%，**Android 0/221 = 0%**（客户端不上报该字段）。
  -- 同一份 SQL 双端共用，Android 自然跑出 0；⛔ **不在 SQL 里按平台分叉**——
  -- 渲染层按「该列恒 0 且事件数 > 0」判定为不上报并渲染「— 该端不上报」。
  -- ⛔ 与 affected_installs **不是包含关系，不可相加或相减**：实测 iOS 119 个 user.id 对应
  -- 130 组 (用户, 安装) 配对，单用户最多跨 3 个安装；前台子集出现过 6 安装 / 7 用户
  -- （一台设备多个账号），用户数反而多于安装数。
  -- ⛔ **用户崩溃率做不了**：firebase_sessions 全字段实测无任何用户标识，用户分母不存在。
  -- ⚠️ NULLIF(user.id,'')：覆盖率按「非 NULL 且非空串」实测，只判 NULL 会把空串算成一个用户。
  (SELECT COUNT(DISTINCT NULLIF(user.id, ''))
     FROM `{{TABLE}}`
    WHERE is_fatal = TRUE
      AND application.display_version IN ({{VERSIONS}})
      AND event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY)) AS affected_users
