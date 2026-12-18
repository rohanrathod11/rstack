#!/usr/bin/env bash
# gemini-build.sh [options] <worktree> <brief-file>
# Runs ONE Gemini builder headless through the Antigravity CLI (agy) inside a git worktree. File edits are accepted;
# commands run only when the program is on the allow list, and a refused command ends the run with exit status 0.
# The wrapper puts its run rules above the brief (the allowed programs, the report file and a resume rule) and starts
# the run again until the report has a "## Result" section or the attempt cap is reached. It checks the Gemini quota
# before each run. The caller reads the diff, runs the tests, pushes and opens the draft PR.
# Exit status: 0 done, 1 stopped (cap reached or a run failed in a way a restart cannot fix), 2 refused to run
# (a bad argument or setup, or a quota it cannot read), 75 Gemini quota under the floor.
set -uo pipefail

usage() {
  cat <<'EOF'
Usage: gemini-build.sh [options] <worktree> <brief-file>
  --out <dir>              run folder for the report, prompt and output of each run
                           (default ~/.agent-runs/<worktree name>)
  --model <id>             a model id from `agy models` (default: the CLI's own default)
  --attempts <n>           most runs for this run folder (default 4)
  --timeout <seconds>      time limit for one run (default 3600)
  --quota-floor <percent>  hold when the Gemini quota left is under this (default 15; 0 skips the check)
  --allow-script <path>    also allow this program or script, by absolute path (repeatable)
Set AGY to the CLI's path when agy is not on PATH.
EOF
  exit "$1"
}
stop() { local code=$1; shift; printf 'gemini-build: STOP %s\n' "$*" >&2; exit "$code"; }

for argument in "$@"; do
  case $argument in
    --dangerously-skip-permissions*) stop 2 'never pass --dangerously-skip-permissions: the builder runs only allow-listed commands' ;;
  esac
done
if env | grep -qi 'dangerously[-_]skip[-_]permissions'; then
  stop 2 'the environment mentions dangerously-skip-permissions; unset it first'
fi

out='' model='' attempts=4 timeout=3600 floor=15
scripts=()
positional=()
while (( $# > 0 )); do
  case $1 in
    -h|--help) usage 0 ;;
    --out|--model|--attempts|--timeout|--quota-floor|--allow-script)
      (( $# >= 2 )) || usage 2 >&2
      case $1 in
        --out) out=$2 ;;
        --model) model=$2 ;;
        --attempts) attempts=$2 ;;
        --timeout) timeout=$2 ;;
        --quota-floor) floor=$2 ;;
        --allow-script) scripts+=("$2") ;;
      esac
      shift 2
      ;;
    -*) usage 2 >&2 ;;
    *) positional+=("$1"); shift ;;
  esac
done
(( ${#positional[@]} == 2 )) || usage 2 >&2
[[ $attempts =~ ^[1-9][0-9]*$ ]] || stop 2 '--attempts needs a positive integer'
[[ $timeout =~ ^[1-9][0-9]*$ ]] || stop 2 '--timeout needs a positive number of seconds'
[[ $floor =~ ^([0-9]|[1-9][0-9]|100)$ ]] || stop 2 '--quota-floor needs a percentage from 0 to 100'

worktree=${positional[0]}
brief=${positional[1]}
[[ -e $worktree/.git ]] || stop 2 "$worktree is not a git worktree"
[[ -f $worktree/.git ]] || stop 2 "$worktree looks like a main checkout, not a worktree; make one with git worktree add"
worktree=$(cd -P -- "$worktree" && pwd) || stop 2 "cannot open $worktree"
[[ -f $brief && -r $brief ]] || stop 2 "cannot read the brief $brief"
for script in ${scripts[@]+"${scripts[@]}"}; do
  [[ $script == /* ]] || stop 2 "--allow-script needs an absolute path, because a rule by name does not match a call by path: $script"
  [[ $script != *[[:space:]]* ]] || stop 2 "--allow-script needs a path without spaces: $script"
  [[ -f $script && -x $script ]] || stop 2 "--allow-script $script is not an executable file"
done

agy=${AGY:-$(command -v agy || true)}
[[ -n $agy && -f $agy && -x $agy ]] || stop 2 'agy is not on PATH; install the Antigravity CLI or set AGY to its path'
agy=$(cd -P -- "$(dirname -- "$agy")" && pwd)/${agy##*/}
command -v jq >/dev/null || stop 2 'jq is missing'

out=${out:-$HOME/.agent-runs/${worktree##*/}}
mkdir -p -- "$out" || stop 2 "cannot create $out"
out=$(cd -P -- "$out" && pwd)
report=$out/REPORT.md

# git for commits, the rest for reading. Edits go through the builder's file tools.
programs=(git ls pwd cd cat head tail wc sort uniq cut tr diff grep rg find sed awk stat echo date basename dirname mkdir)
settings=$(printf '%s\n' "${programs[@]}" ${scripts[@]+"${scripts[@]}"} |
  jq -Rnc '{toolPermission: "request-review", permissions: {allow: [inputs | "command(\(.))"]}}') ||
  stop 2 'cannot build the session settings'
names=$(printf '%s, ' "${programs[@]}")
extra=
if (( ${#scripts[@]} > 0 )); then
  extra=$(printf '%s, ' "${scripts[@]}")
  extra=" Also these, called by this exact full path: ${extra%, }."
fi
{
  printf '# Run rules from the launcher\n\n'
  printf 'Read these before the brief below. They hold for every run of this task.\n\n'
  printf '1. Commands: you may run only these programs: %s.%s Any other program is refused, and a refused command ends your run without an error. Read and edit files with your file tools.\n' \
    "${names%, }" "$extra"
  printf '2. Report: log each step in %s as you go. End it with a section headed "## Result": what you built, the files you changed, each command you ran with its result, what is not done and why, and any open question. The task is not finished until that section exists.\n' \
    "$report"
  printf '3. Resume: if %s already exists, an earlier run was cut off. Read it, check `git status` and `git log`, and continue from where it stopped. Do not start over.\n\n' \
    "$report"
  printf '# Brief\n\n'
  cat -- "$brief"
} > "$out/prompt.md" || stop 2 "cannot write $out/prompt.md"

[[ -s $out/start-head ]] || git -C "$worktree" rev-parse --verify -q 'HEAD^{commit}' > "$out/start-head" 2>/dev/null
start=$(cat -- "$out/start-head" 2>/dev/null)
model_args=()
[[ -z $model ]] || model_args=(--model "$model")

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$out/run.log"; }
has_result() { grep -q '^## Result' "$report" 2>/dev/null; }
count=0
for file in "$out"/attempt-*.json; do
  [[ -e $file ]] && count=$((count + 1))
done
code=none
transcript=unknown
finish() {
  local state=$1 status=$2 result=no commits=unknown line
  shift 2
  (( $# == 0 )) || printf 'gemini-build: STOP %s\n' "$*" >&2
  has_result && result=yes
  [[ -z $start ]] || commits=$(git -C "$worktree" rev-list --count "$start..HEAD" 2>/dev/null) || commits=unknown
  line="gemini-build state=$state attempts=$count exit=$code commits=$commits result=$result report=$report transcript=$transcript"
  log "$line"
  printf '%s\n' "$line"
  exit "$status"
}

has_result && finish 'done' 0
while (( count < attempts )); do
  if (( floor > 0 )); then
    left=$("$agy" usage --json < /dev/null 2>/dev/null | jq -r '
      [.command.data.groups[]? | select(.name | test("gemini"; "i")) | .buckets[]? | .remaining_fraction | numbers]
      | if length > 0 then min * 100 + 0.5 | floor else empty end') || left=
    [[ -n $left ]] || finish stopped 2 "cannot read the Gemini quota from agy usage; pass --quota-floor 0 to skip the check"
    (( left >= floor )) || finish held 75 "the Gemini quota left is $left%, under the floor of $floor%"
  fi
  count=$((count + 1))
  log "attempt $count start"
  (
    cd -- "$worktree" || exit 2
    exec env -u AWS_PROFILE -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
      -u AZURE_CLIENT_SECRET -u GH_TOKEN -u GITHUB_TOKEN \
      -u OPENAI_API_KEY -u ANTHROPIC_API_KEY -u OPENROUTER_API_KEY -u NPM_TOKEN \
      AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
      "$agy" -p "$(cat -- "$out/prompt.md")" --mode accept-edits ${model_args[@]+"${model_args[@]}"} \
      --disable-slash-commands --output-format json --print-timeout "${timeout}s" \
      --add-dir "$out" --log-file "$out/attempt-$count.log" --settings "$settings"
  ) < /dev/null > "$out/attempt-$count.json" 2> "$out/attempt-$count.err"
  code=$?
  conversation=$(jq -r '.conversation_id // empty' "$out/attempt-$count.json" 2>/dev/null)
  if [[ $conversation =~ ^[A-Za-z0-9-]+$ ]]; then
    transcript=$HOME/.gemini/antigravity-cli/brain/$conversation/.system_generated/logs/transcript.jsonl
  else
    transcript=unknown
  fi
  log "attempt $count exit $code transcript $transcript"
  has_result && finish 'done' 0
  case $code in
    0|3) ;;
    *) finish stopped 1 "agy exited $code, which a restart will not fix; see $out/attempt-$count.err" ;;
  esac
done
finish stopped 1 "$count attempts without a \"## Result\" section in $report; raise --attempts to continue"
