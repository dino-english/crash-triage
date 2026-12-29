#!/usr/bin/env bash
# 日报文档 XML 里的 **粗体** 要换成 <b>：XML 不认星号，会原样显示（2026-12-29，「一、汇总」的 **iOS** 行）
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
D="$ROOT/bin/crash-daily.sh"
eval "$(grep -E '^(xesc|xbold)\(\) ' "$D")"
BLK="$(awk '/^    printf .<h1>一、汇总<\/h1>/ {on=1} on && /<h2>影响多少人/ {exit} on {print}' "$D")"
h_assert_contains "$BLK" "verdict_line" "取到生产那段代码"
verdict_line() { [ "$1" = ios ] && printf -- '- **iOS** 2.0 vs 1.9：⚠️ 变差 a<b\n' || printf -- '- **Android** 2.0：无上一版可比\n'; }
IOS_V1=2.0 IOS_V2=1.9 AND_V1=2.0 AND_V2="" CF_ALL_LINE='**全版本** iOS 99%' VERSION_NOTES_MD='- ⚠️ **iOS 2.0**：说明\n'
sum_xml() { eval "$BLK"; }
OUT="$(h_run sum_xml)"
h_assert_eq '<h1>一、汇总</h1>
<p>⚠️ <b>iOS 2.0</b>：说明</p>
<p><b>iOS</b> 2.0 vs 1.9：<span text-color="red">⚠️ 变差</span> a&lt;b</p>
<p><b>Android</b> 2.0：无上一版可比</p>
<p><b>全版本</b> iOS 99%</p>' "$OUT" "版本注记、结论行、全版本行都换了，转义和上色不变"
h_summary "xml-bold"
