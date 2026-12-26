#!/bin/sh
# Fails when static/.well-known/security.txt expires within 60 days, or has no date
# that can be read. A file that has expired tells finders not to use it. How to renew
# it is in the README, "Renewing security.txt".
#   sh security-txt.sh [file]
set -eu
file=${1:-$(cd "$(dirname "$0")/.." && pwd)/static/.well-known/security.txt}
expires=$(sed -n 's/^Expires: *//p' "$file" | tr -d '\r')
# An empty date would be read as today.
if [ -z "$expires" ] || ! until=$(date -u -d "$expires" +%s 2>/dev/null); then
  echo "$file has no Expires date that can be read" >&2
  exit 1
fi
days=$(((until - $(date -u +%s)) / 86400))
if [ "$days" -lt 60 ]; then
  echo "security.txt expires in $days days ($expires): renew it, see the README, \"Renewing security.txt\"" >&2
  exit 1
fi
echo "security.txt is valid for $days more days"
