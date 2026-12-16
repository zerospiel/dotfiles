#!/usr/bin/env bash
# claude code status line: session, tokens, plan limits
# input: session json on stdin, see https://code.claude.com/docs/en/statusline
set -euo pipefail

input=$(cat)
transcript=$(jq -r '.transcript_path // empty' <<<"$input")

# token usage per transcript file; one api request spans several entries, so dedupe by request id
usage='[]'
if [[ -f $transcript ]]; then
  shopt -s nullglob
  agents=("${transcript%.jsonl}"/subagents/agent-*.jsonl)
  usage=$(jq -cn '
    [inputs | select(.type == "assistant" and .message.usage != null)
      | {f: input_filename, k: (.requestId // .message.id), u: .message.usage}]
    | unique_by([.f, .k]) | group_by(.f)
    | map({f: .[0].f, u: (map(.u) | {
        in: (map(.input_tokens // 0) | add),
        cr: (map(.cache_read_input_tokens // 0) | add),
        cw: (map(.cache_creation_input_tokens // 0) | add),
        out: (map(.output_tokens // 0) | add)})})' "$transcript" "${agents[@]}")
fi

# settings files that can set the auto-compact window, lowest precedence first
project=$(jq -r '.workspace.project_dir // empty' <<<"$input")
files=()
for f in ~/.claude/settings.json "$project/.claude/settings.json" "$project/.claude/settings.local.json"; do
  if [[ -f $f ]]; then
    files+=("$f")
  fi
done
settings='[]'
if ((${#files[@]})); then
  settings=$(jq -cn '[inputs]' "${files[@]}" 2>/dev/null || echo '[]')
fi

# plan limits only arrive with a reply, so keep the last ones and show them as stale after a start or resume;
# they are account-wide, so any session can refresh them
cache=${XDG_CACHE_HOME:-$HOME/.cache}/claude-statusline/rate_limits.json
limits=$(jq -c '.rate_limits // empty' <<<"$input")
stale=false
if [[ -n $limits ]]; then
  { mkdir -p "${cache%/*}" && printf '%s\n' "$limits" >"$cache.$$" && mv "$cache.$$" "$cache"; } 2>/dev/null || true
elif [[ -f $cache ]]; then
  limits=$(jq -c . "$cache" 2>/dev/null || true)
  stale=true
fi

# working dir and git branch, like PS1; short commit hash when detached
dir=$(jq -r '.workspace.current_dir // .cwd // empty' <<<"$input")
branch=''
if [[ -d $dir ]]; then
  branch=$(git -C "$dir" symbolic-ref --short -q HEAD 2>/dev/null || git -C "$dir" rev-parse --short -q HEAD 2>/dev/null || true)
fi

jq -r --argjson now "$(date +%s)" --argjson usage "$usage" --argjson settings "$settings" --arg main "$transcript" \
  --argjson limits "${limits:-null}" --argjson stale "$stale" --arg dir "${dir##*/}" --arg branch "$branch" '
  def h: if . == null then "-"
    elif . >= 1e9 then "\(. / 1e8 | floor / 10)G"
    elif . >= 1e6 then "\(. / 1e5 | floor / 10)M"
    elif . >= 1e3 then "\(. / 1e2 | floor / 10)k"
    else "\(.)" end;
  def pct: if . == null then "-" else "\(floor)%" end;
  def warn: if . == null then ""
    elif . >= 90 then "\u001b[31m" elif . >= 70 then "\u001b[33m" else "" end;
  def paint($p): ($p | warn) as $c | if $c == "" then . else "\($c)\(.)\u001b[0m" end;
  def mins_left: if . == null then "?" else ((. - $now) / 60 | floor | if . < 0 then 0 else . end | "\(.)m") end;
  def sum: {in: (map(.in) | add // 0), cr: (map(.cr) | add // 0), cw: (map(.cw) | add // 0), out: (map(.out) | add // 0)};
  def total: .in + .cr + .cw + .out;
  # the auto-compact window is not passed in, and used_percentage is relative to the model maximum,
  # so resolve the window like claude code does: env var, then per-model and global keys by file precedence;
  # "auto" is 400k on 1m models (per the docs); the --autocompact flag is not visible here
  def compact_window($id):
    .context_window_size as $max
    | (($ENV.CLAUDE_CODE_AUTO_COMPACT_WINDOW // "" | tonumber?)
      // (reduce $settings[] as $s (null; $s.modelSettings[$id].autoCompactWindow // $s.autoCompactWindow // .))) as $w
    | if $max == null then null
      elif $w == null or $w == "auto" then (if $max >= 1e6 then 4e5 else $max end)
      else [$w, $max] | min end;
  # a cached window that has reset since tells nothing, so drop it
  def limit($name; $fmt): if . == null or ($stale and (.resets_at // 0) <= $now) then empty
    else .used_percentage as $p
      | "\(if $stale then "~" else "" end)\($name) \($p | pct)/100% ↻ \(.resets_at | strflocaltime($fmt))" | paint($p) end;

  ($usage | map(select(.f == $main) | .u)) as $m
  | ($usage | map(select(.f != $main) | .u)) as $a
  | ($m + $a | sum) as $all
  | .context_window as $cw
  | (.model.id // "" | sub("\\[1m\\]$"; "")) as $id
  | [
      ([
        (if $dir == "" then empty else "\u001b[38;5;5m\($dir)\u001b[0m"
          + (if $branch == "" then "" else " \u001b[38;5;14m(\($branch))\u001b[0m" end) end),
        .model.display_name,
        (.effort.level // empty),
        (if .fast_mode then "fast" else empty end),
        ($cw | compact_window($id) as $w | (.total_input_tokens // 0) as $t
          | (if ($w // 0) > 0 then $t * 100 / $w else null end) as $p
          | "ctx \($p | pct) \($t | h)/\($w | h)"
          + (if $w != null and $w < .context_window_size then " (max: \(.context_window_size | h))" else "" end)
          | paint($p)),
        (.prompt_cache // null
          | if . == null then empty
            elif .warm then "cache \(.ttl) \(.expires_at | mins_left) left, hit \(if .hit_ratio == null then null else .hit_ratio * 100 end | pct)"
              + (if (.misses // 0) > 0 then ", \(.misses) miss" else "" end)
            else "cache cold" end)
      ] | join(" · ")),
      (if ($all | total) == 0 then empty else
        "tokens \($all | total | h)"
        + (if ($a | length) > 0 then " = main \($m | sum | total | h) + agents \($a | sum | total | h)" else "" end)
        + " · in \($all.in | h) · cache r \($all.cr | h) w \($all.cw | h) · out \($all.out | h)" end),
      ([
        ($limits.five_hour // null | limit("5h"; "%H:%M")),
        ($limits.seven_day // null | limit("7d"; "%a %H:%M")),
        (.cost.total_cost_usd // null | if . == null then empty else "≈$\(. * 100 | round / 100) api" end)
      ] | if length == 0 then empty else join(" · ") end)
    ] | .[]' <<<"$input"
