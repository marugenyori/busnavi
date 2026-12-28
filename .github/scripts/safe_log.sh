#!/bin/bash
# ログから結果とエラーだけを取り出し、開発者名・メールアドレス・Team ID のような文字を伏せて出す
f="$1"
[ -f "$f" ] || exit 0
grep -E "error:|warning: .*(sign|provision)|\*\* (ARCHIVE|EXPORT|BUILD) (SUCCEEDED|FAILED) \*\*|Upload succeeded|Uploaded|EXPORT SUCCEEDED" "$f" \
  | sed -E \
      -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<メール>/g' \
      -e 's/(Apple (Development|Distribution)|iPhone (Developer|Distribution))[^"(]*/\1: <名前>/g' \
      -e 's/\b[A-Z0-9]{10}\b/<ID>/g' \
      -e 's#/Users/[^/ ]+#/Users/<runner>#g' \
  | sort -u | head -60
