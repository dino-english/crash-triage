#!/usr/bin/env bash
# md2docx.py 的列表：缩进的子项放进父项的 <li> 里（change crash-card-firebase-windows；周报 🚨 每条下面有次数、走势等几行）
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
conv() { printf '%s\n' "$1" > "$T/a.md"; python3 "$ROOT/bin/md2docx.py" "$T/a.md" | tr -d '\n'; }
h_assert_eq "<ul><li>甲<ul><li>甲一</li><li>甲二</li></ul></li><li>乙</li></ul>" "$(conv '- 甲
  - 甲一
  - 甲二
- 乙')" "子项在父项里，父项之间不混"
h_assert_eq "<ul><li>甲</li><li>乙</li></ul><p>正文</p>" "$(conv '- 甲
- 乙
正文')" "没有缩进的列表与原来一样"
h_summary "md2docx-list"
