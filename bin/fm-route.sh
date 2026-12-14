#!/usr/bin/env bash
# fm-route.sh - deterministic class -> (harness, model, effort) from
# config/crew-dispatch.json, filtered by one quota-axi snapshot.
#
#   fm-route.sh <class> [--json] [--exclude-provider <id>] [--snapshot <file>]
#
# Optional rule field `class` labels a rule for this deterministic path. Rules
# without `class` are still used by firstmate's judgment resolver; this script
# never guesses which rule matches. If no rule carries the requested class, it
# falls back to the top-level `default` profile list.
#
# The candidate order is the rule's `use` order. bin/fm-quota-choose.sh applies
# the quota gates; this script only selects the class and reports the winning
# profile. Unknown or unmeasured quota is refused, never treated as unlimited.
#
# Exit: 0 route printed; 1 no quota-eligible candidate; 2 usage/config error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
FILE="$CONFIG_DIR/crew-dispatch.json"

usage() {
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
}

class=
json=0
exclude_provider=
snapshot=
while [ $# -gt 0 ]; do
  case "$1" in
    --json) json=1 ;;
    --exclude-provider) shift; exclude_provider=${1:-} ;;
    --snapshot) shift; snapshot=${1:-} ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "fm-route: unknown option $1" >&2; exit 2 ;;
    *) [ -z "$class" ] || { echo "fm-route: one class only" >&2; exit 2; }; class=$1 ;;
  esac
  shift
done
[ -n "$class" ] || { usage >&2; exit 2; }
[ -f "$FILE" ] || { echo "fm-route: no $FILE" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "fm-route: jq required" >&2; exit 2; }

rows=$(jq -r --arg c "$class" '
  ([.rules[]? | select((.class? // "") == $c)] | first) as $r
  | (if $r != null then $r.use
     elif has("default") then .default
     else empty end)
  | (if type == "array" then . else [.] end)
  | .[]
  | [.harness, (.model // ""), (.effort // ""),
      (.provider // (if .harness == "claude" or .harness == "codex" or .harness == "agy"
                     or .harness == "grok" or .harness == "kimi" or .harness == "cursor"
                     or .harness == "muse" then .harness else "" end)),
      ($r.why // "")]
  | join("\u001f")
' "$FILE" 2>/dev/null) || { echo "fm-route: malformed $FILE" >&2; exit 2; }
[ -n "$rows" ] || { echo "fm-route: no rule or default for class '$class'" >&2; exit 2; }

if [ -z "$snapshot" ]; then
  if [ -n "${QUOTA_AXI_SNAPSHOT:-}" ]; then
    snapshot=$QUOTA_AXI_SNAPSHOT
  else
    snapshot=$(mktemp "${TMPDIR:-/tmp}/fm-route-quota.XXXXXX") || exit 2
    trap 'rm -f "$snapshot"' EXIT
    quota-axi --json --max-age 15m --no-credential-refresh >"$snapshot" 2>/dev/null \
      || { echo "fm-route: quota-axi failed" >&2; exit 2; }
  fi
fi

candidates=()
meta=()
while IFS=$'\x1f' read -r h m e p why; do
  [ -n "$h" ] || continue
  if [ -n "$exclude_provider" ] && [ "$p" = "$exclude_provider" ]; then continue; fi
  candidates+=("$h:$m")
  meta+=("$h"$'\x1f'"$m"$'\x1f'"$e"$'\x1f'"$p"$'\x1f'"$why")
done <<<"$rows"

[ ${#candidates[@]} -gt 0 ] || { echo "fm-route: every candidate was excluded" >&2; exit 2; }

args=()
for c in "${candidates[@]}"; do args+=(--candidate "$c"); done
errf=$(mktemp "${TMPDIR:-/tmp}/fm-route-err.XXXXXX") || exit 2
if chosen=$("$SCRIPT_DIR/fm-quota-choose.sh" --snapshot "$snapshot" "${args[@]}" 2>"$errf"); then
  :
else
  rc=$?
  if [ "$rc" -eq 2 ]; then
    echo "fm-route: quota helper failed: $(tr '\n' ' ' <"$errf")" >&2
    rm -f "$errf"
    exit 2
  fi
  chosen="none"
fi
rm -f "$errf"
if [ "$chosen" = "none" ]; then
  [ "$json" = 1 ] && jq -n --arg class "$class" '{class:$class,eligible:false}'
  echo "fm-route: no quota-eligible candidate for '$class'" >&2
  exit 1
fi
read -r ch cm <<<"$chosen"

hit=
for row in "${meta[@]}"; do
  IFS=$'\x1f' read -r h m e p why <<<"$row"
  if [ "$h" = "$ch" ] && { [ "$m" = "$cm" ] || [ -z "$m" ]; }; then
    hit="$h"$'\x1f'"$m"$'\x1f'"$e"$'\x1f'"$p"$'\x1f'"$why"
    break
  fi
done
[ -n "$hit" ] || { echo "fm-route: chooser returned an unknown profile ($ch $cm)" >&2; exit 2; }
IFS=$'\x1f' read -r h m e p why <<<"$hit"

if [ "$json" = 1 ]; then
  jq -n --arg class "$class" --arg harness "$h" --arg model "$m" \
    --arg effort "$e" --arg provider "$p" --arg why "$why" \
    '{class:$class,eligible:true,harness:$harness,model:$model,effort:$effort,provider:$provider,why:$why}'
else
  printf '%s\t%s\t%s\t%s\t%s\n' "$class" "$h" "$m" "$e" "$p"
fi
