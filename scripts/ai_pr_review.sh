#!/usr/bin/env bash
# ai_pr_review.sh - AI review of one GitHub pull request, posted as a PR comment.
# Run by the Jenkins job ai_pr_reviews (jenkinsfiles/ai_pr_reviews_1). Can also be run by hand.
# Docs: docs/ai-pr-reviews/
#
# 1. Skips the PR (exit 78, reason in ./skip_reason.txt) unless the repository is in ORG,
#    has opted in, and the PR is open and not a draft.
# 2. Sends the model: PR title/description + the diff + the FULL contents of the changed
#    files at the PR's head commit, within a size budget. No checkout: everything is read
#    through the GitHub API with `gh`.
# 3. Posts the model's answer as a new PR comment.
#
# Required environment:
#   REPO      owner/name, e.g. cppalliance/capy
#   PR        pull request number
#   POD_URL   base URL of the OpenAI-compatible (vLLM) server
#   API_KEY   bearer token for the server
#   GH_TOKEN  GitHub token able to read the repo and comment on PRs
#
# Optional environment:
#   ORG                only review repositories in this organization (default: any)
#   AI_REVIEW_TOPIC    opt-in: repository topic (default ai-review)
#   AI_REVIEW_FILE     opt-in: file on the default branch (default .github/ai-review)
#   AI_REVIEW_REPOS    opt-in: regex matched against the repository name (default: none)
#   SKIP_OPT_IN        1 = review even if the repository has not opted in
#   MODEL              model name; default: first model listed by /v1/models
#   PROMPT_FILE        system prompt; default: ai_pr_review_prompt.md beside this script
#   MAX_CONTEXT_CHARS  total size of diff + files sent (default 150000, roughly 40-50k tokens)
#   MAX_FILE_CHARS     don't send the full contents of a file bigger than this (default 40000)
#   MAX_TOKENS         cap on the length of the model's reply (default 2000)
#   DRY_RUN            1 = print the review instead of posting it
#
# Exit codes: 0 posted (or printed), 78 skipped on purpose, anything else is an error.

set -euo pipefail

: "${REPO:?set REPO=owner/name}"
: "${PR:?set PR=<number>}"
: "${POD_URL:?set POD_URL}"
: "${API_KEY:?set API_KEY}"
: "${GH_TOKEN:?set GH_TOKEN}"
export GH_TOKEN

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROMPT_FILE=${PROMPT_FILE:-$SCRIPT_DIR/ai_pr_review_prompt.md}
AI_REVIEW_TOPIC=${AI_REVIEW_TOPIC:-ai-review}
AI_REVIEW_FILE=${AI_REVIEW_FILE:-.github/ai-review}
AI_REVIEW_REPOS=${AI_REVIEW_REPOS:-}
MAX_CONTEXT_CHARS=${MAX_CONTEXT_CHARS:-150000}
MAX_FILE_CHARS=${MAX_FILE_CHARS:-40000}
MAX_TOKENS=${MAX_TOKENS:-2000}
BASE_URL=${POD_URL%/}
BASE_URL=${BASE_URL%/v1}

# Files whose full contents are not worth sending (they still appear in the diff).
SKIP_RE='(^|/)(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|Cargo\.lock|go\.sum|poetry\.lock|composer\.lock)$|\.min\.(js|css)$|(^|/)(vendor|third_party|node_modules|dist)/|\.(png|jpe?g|gif|ico|svg|pdf|zip|gz|tgz|bz2|xz|woff2?|ttf|exe|dll|so|a|o)$'

log() { echo "[ai-review $REPO#$PR] $*" >&2; }
skip() { log "skipping: $1"; echo "$1" > skip_reason.txt; exit 78; }

# --- 0. Tools ---------------------------------------------------------------
# gh is a single binary. If the agent doesn't have it, fetch the latest release.
if ! command -v gh >/dev/null; then
  case $(uname -m) in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch=$(uname -m) ;; esac
  ver=$(curl -fsSL https://api.github.com/repos/cli/cli/releases/latest | jq -r .tag_name)
  log "gh not found, installing gh ${ver} into ~/.local/bin"
  mkdir -p ~/.local/bin
  curl -fsSL "https://github.com/cli/cli/releases/download/${ver}/gh_${ver#v}_linux_${arch}.tar.gz" \
    | tar -xz -C ~/.local/bin --strip-components=2 "gh_${ver#v}_linux_${arch}/bin/gh"
  export PATH=~/.local/bin:$PATH
fi
for tool in gh jq curl perl; do
  command -v "$tool" >/dev/null || { log "$tool is not installed"; exit 1; }
done
[[ -r $PROMPT_FILE ]] || { log "cannot read $PROMPT_FILE"; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# --- 1. Should this PR be reviewed? -----------------------------------------
owner=${REPO%%/*}
name=${REPO#*/}
if [[ -n ${ORG:-} && ${owner,,} != "${ORG,,}" ]]; then
  skip "$REPO is not in organization $ORG"
fi

topics=$(gh api "repos/$REPO" --jq '.topics[]')
if [[ ${SKIP_OPT_IN:-0} == 1 ]]; then
  log "opt-in check bypassed (SKIP_OPT_IN=1)"
elif [[ -n $AI_REVIEW_REPOS && $name =~ $AI_REVIEW_REPOS ]]; then
  log "opted in: name matches AI_REVIEW_REPOS"
elif grep -qxF "$AI_REVIEW_TOPIC" <<< "$topics"; then
  log "opted in: topic $AI_REVIEW_TOPIC"
elif gh api "repos/$REPO/contents/$AI_REVIEW_FILE" --silent 2>/dev/null; then
  log "opted in: file $AI_REVIEW_FILE"
else
  skip "$REPO has not opted in"
fi

gh pr view "$PR" --repo "$REPO" \
  --json title,body,author,baseRefName,headRefOid,isDraft,state > "$WORK/pr.json"
[[ $(jq -r .state "$WORK/pr.json") == OPEN ]] || skip "PR is not open"
[[ $(jq -r .isDraft "$WORK/pr.json") == false ]] || skip "PR is a draft"
HEAD_SHA=$(jq -r .headRefOid "$WORK/pr.json")

# --- 2. The diff ------------------------------------------------------------
# gh pr diff fails on very large PRs (GitHub refuses diffs over ~20k lines);
# fall back to stitching together the per-file patches from the files API.
if ! gh pr diff "$PR" --repo "$REPO" > "$WORK/diff" 2>/dev/null; then
  log "gh pr diff failed, building diff from per-file patches"
  gh api --paginate "repos/$REPO/pulls/$PR/files" \
    --jq '.[] | "--- a/\(.filename)\n+++ b/\(.filename)\n\(.patch // "(no patch: binary or too large)")"' \
    > "$WORK/diff"
fi
[[ -s $WORK/diff ]] || skip "empty diff"

# --- 3. Assemble the context, within the budget -----------------------------
CTX=$WORK/context.txt
{
  echo "<pr_title>$(jq -r .title "$WORK/pr.json")</pr_title>"
  echo "<pr_author>$(jq -r .author.login "$WORK/pr.json")</pr_author>"
  echo "<base_branch>$(jq -r .baseRefName "$WORK/pr.json")</base_branch>"
  echo "<pr_description>"
  jq -r '.body // ""' "$WORK/pr.json" | head -c 5000
  echo "</pr_description>"
  echo
} > "$CTX"

budget=$(( MAX_CONTEXT_CHARS - $(wc -c < "$CTX") ))
diff_size=$(wc -c < "$WORK/diff")
{
  echo "<diff>"
  if (( diff_size > budget )); then
    head -c "$budget" "$WORK/diff"
    echo
    echo "[diff truncated: $diff_size characters, only the first $budget shown]"
  else
    cat "$WORK/diff"
  fi
  echo "</diff>"
  echo
} >> "$CTX"
budget=$(( MAX_CONTEXT_CHARS - $(wc -c < "$CTX") ))

# Changed files that still exist after the PR.
gh api --paginate "repos/$REPO/pulls/$PR/files" \
  --jq '.[] | select(.status != "removed") | .filename' > "$WORK/files"
total_files=$(wc -l < "$WORK/files")
included=0
omitted=()

while IFS= read -r path; do
  if [[ $path =~ $SKIP_RE ]]; then omitted+=("$path (generated/binary)"); continue; fi
  enc=$(jq -rn --arg p "$path" '$p | split("/") | map(@uri) | join("/")')
  if ! gh api -H "Accept: application/vnd.github.raw+json" \
       "repos/$REPO/contents/$enc?ref=$HEAD_SHA" > "$WORK/file" 2>/dev/null; then
    omitted+=("$path (could not fetch)"); continue
  fi
  if [[ -s $WORK/file ]] && ! grep -qI . "$WORK/file"; then
    omitted+=("$path (binary)"); continue
  fi
  size=$(wc -c < "$WORK/file")
  if (( size > MAX_FILE_CHARS )); then omitted+=("$path (too large: $size chars)"); continue; fi
  if (( size + 200 > budget )); then omitted+=("$path (over budget)"); continue; fi
  {
    echo "<file path=\"$path\" note=\"full contents after the PR\">"
    cat "$WORK/file"
    echo "</file>"
    echo
  } >> "$CTX"
  budget=$(( MAX_CONTEXT_CHARS - $(wc -c < "$CTX") ))
  included=$(( included + 1 ))
done < "$WORK/files"

if (( ${#omitted[@]} )); then
  {
    echo "<files_not_included reason=\"only their diff is shown\">"
    printf '%s\n' "${omitted[@]}"
    echo "</files_not_included>"
  } >> "$CTX"
fi
log "context: $(wc -c < "$CTX") chars, full contents of $included of $total_files changed files"

# --- 4. Ask the model -------------------------------------------------------
AUTH=(-H "Authorization: Bearer $API_KEY")
if [[ -z ${MODEL:-} ]]; then
  MODEL=$(curl -fsS "${AUTH[@]}" "$BASE_URL/v1/models" | jq -r '.data[0].id')
fi
log "model: $MODEL"

# --rawfile, not --arg: the context can exceed the shell's argument size limit.
jq -n --arg model "$MODEL" --argjson max "$MAX_TOKENS" \
      --rawfile sys "$PROMPT_FILE" --rawfile ctx "$CTX" \
  '{model: $model, max_tokens: $max, temperature: 0.2,
    messages: [{role: "system", content: $sys}, {role: "user", content: $ctx}]}' \
  > "$WORK/request.json"

status=$(curl -sS -o "$WORK/response.json" -w '%{http_code}' --max-time 900 \
  "${AUTH[@]}" -H "Content-Type: application/json" \
  --data-binary @"$WORK/request.json" "$BASE_URL/v1/chat/completions")
if [[ $status != 200 ]]; then
  log "model request failed with HTTP $status:"; head -c 2000 "$WORK/response.json" >&2; echo >&2
  exit 1
fi

# Drop any inline <think>...</think> reasoning; keep the answer.
jq -r '.choices[0].message.content // ""' "$WORK/response.json" \
  | perl -0pe 's/<think>.*?<\/think>\s*//s' > "$WORK/answer"
if [[ ! -s $WORK/answer ]]; then
  log "model returned an empty answer:"; head -c 2000 "$WORK/response.json" >&2; echo >&2
  exit 1
fi
finish=$(jq -r '.choices[0].finish_reason // ""' "$WORK/response.json")

# --- 5. Post it -------------------------------------------------------------
{
  echo "### AI review"
  echo
  head -c 60000 "$WORK/answer"
  echo
  if [[ $finish == length ]]; then echo; echo "_(reply was cut off at the length limit)_"; fi
  echo
  echo "---"
  echo "<sub>Automated review by \`$MODEL\` at ${HEAD_SHA:0:7}. Saw the diff plus full contents of $included of $total_files changed files. It can be wrong.</sub>"
} > "$WORK/comment.md"

if [[ ${DRY_RUN:-0} == 1 ]]; then
  cat "$WORK/comment.md"
  exit 0
fi

# Always a NEW comment. (Don't use --edit-last: the same bot account posts the
# doc-preview comments, and --edit-last would overwrite one of those.)
gh pr comment "$PR" --repo "$REPO" --body-file "$WORK/comment.md"
log "posted"
