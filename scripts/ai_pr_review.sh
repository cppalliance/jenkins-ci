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
#    If the PR was reviewed before (hidden marker in an earlier comment), only the commits
#    since then are reviewed; see INCREMENTAL_MODE below.
# 3. Posts the model's answer as a new PR comment. Follow-up reviews are posted only if
#    the model found a real problem.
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
#   AI_REVIEW_FILE     opt-in / repo guidelines file on the default branch (default .github/ai-review;
#                      .github/ai-review.md and ai-review.md are also checked automatically)
#   AI_REVIEW_REPOS    opt-in: regex matched against the repository name (default: none)
#   AI_REVIEW_EXTRA_ACCOUNTS  regex of extra GitHub accounts (users/orgs) allowed outside ORG
#                             (repositories still opt in via topic, file, or AI_REVIEW_REPOS)
#   SKIP_OPT_IN        1 = review even if the repository has not opted in
#   MODEL              model name; default: first model listed by /v1/models
#   PROMPT_FILE        system prompt; default: ai_pr_review_prompt.md beside this script
#   MAX_CONTEXT_CHARS  total size of diff + files sent, in characters (default 500000, ~140k tokens)
#   MAX_FILE_CHARS     don't send the full contents of a file bigger than this (default 150000)
#   MAX_TOKENS         runaway guard: cap on everything the model generates, thinking
#                      AND answer (default 128000). 'none' (or empty) sends no cap at all.
#                      The review's length is set by the prompt, not by this.
#   REASONING_EFFORT   'low', 'high' (default), 'xhigh', 'max', 1-100, 'none', or 'default'
#   MODEL_TIMEOUT      seconds to wait for the model's reply (default 1800)
#   BUILD_ACTION       default = normal; full = admin override (bypasses opt-in, draft,
#                      and earlier-review checks; reviews the whole PR and always posts)
#   DRY_RUN            1 = print the review instead of posting it
#
# Exit codes: 0 posted (or printed), 78 skipped on purpose, anything else is an error.

set -euo pipefail

# After a PR has been reviewed once, what happens when new commits are pushed:
#   review = review only the new commits; post a comment only if real problems are found
#   skip   = do nothing; one review per PR
INCREMENTAL_MODE=review

: "${REPO:?set REPO=owner/name}"
: "${PR:?set PR=<number>}"
: "${POD_URL:?set POD_URL}"
: "${API_KEY:?set API_KEY}"
: "${GH_TOKEN:?set GH_TOKEN}"
export GH_TOKEN

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROMPT_FILE=${PROMPT_FILE:-$SCRIPT_DIR/ai_pr_review_prompt.md}
AI_REVIEW_TOPIC=${AI_REVIEW_TOPIC:-ai-review}
AI_REVIEW_LABEL=${AI_REVIEW_LABEL:-ai-review}
AI_REVIEW_FILE=${AI_REVIEW_FILE:-.github/ai-review}
AI_REVIEW_REPOS=${AI_REVIEW_REPOS:-}
AI_REVIEW_EXTRA_ACCOUNTS=${AI_REVIEW_EXTRA_ACCOUNTS:-}
MAX_CONTEXT_CHARS=${MAX_CONTEXT_CHARS:-500000}
MAX_FILE_CHARS=${MAX_FILE_CHARS:-150000}
MODEL_TIMEOUT=${MODEL_TIMEOUT:-1800}
# Default to '75' (same as 'xhigh' on vLLM's 1-100 scale).
REASONING_EFFORT=${REASONING_EFFORT:-75}
[[ $REASONING_EFFORT == default ]] && REASONING_EFFORT=""
BUILD_ACTION=${BUILD_ACTION:-default}
[[ $BUILD_ACTION == default || $BUILD_ACTION == full ]] || { echo "BUILD_ACTION must be default or full" >&2; exit 1; }
MAX_TOKENS=${MAX_TOKENS-128000}  # unset -> 128000; 'none' or empty -> no cap
[[ $MAX_TOKENS == none ]] && MAX_TOKENS=""
[[ -z $MAX_TOKENS || $MAX_TOKENS =~ ^[0-9]+$ ]] || { echo "MAX_TOKENS must be a number, or none" >&2; exit 1; }
if [[ -n $REASONING_EFFORT && ! $REASONING_EFFORT =~ ^(none|low|high|xhigh|max|([1-9]|[1-9][0-9]|100))$ ]]; then
  echo "REASONING_EFFORT must be none, low, high, xhigh, max, 1-100, or default" >&2
  exit 1
fi
BASE_URL=${POD_URL%/}
BASE_URL=${BASE_URL%/v1}

# Files whose full contents are not worth sending (they still appear in the diff).
SKIP_RE='(^|/)(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|Cargo\.lock|go\.sum|poetry\.lock|composer\.lock)$|\.min\.(js|css)$|(^|/)(vendor|third_party|node_modules|dist)/|\.(png|jpe?g|gif|ico|svg|pdf|zip|gz|tgz|bz2|xz|woff2?|ttf|exe|dll|so|a|o)$'

log() { echo "[ai-review $REPO#$PR] $*" >&2; }
skip() { log "skipping: $1"; echo "$1" > skip_reason.txt; exit 78; }
fail() { log "ERROR: $1"; exit 1; }
# Anything that fails without its own handling: say where, then stop. Nothing is posted.
trap 'log "ERROR: unexpected failure at line $LINENO: $BASH_COMMAND"' ERR

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# In a Docker agent $HOME may not exist or be writable; keep gh's config out of it.
export GH_CONFIG_DIR=$WORK/gh-config

# --- 0. Tools ---------------------------------------------------------------
# gh is a single binary. If the agent doesn't have it, fetch the latest release.
if ! command -v gh >/dev/null; then
  bindir=${TMPDIR:-/tmp}/ai-review-bin
  export PATH=$bindir:$PATH
  if ! command -v gh >/dev/null; then
    case $(uname -m) in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch=$(uname -m) ;; esac
    ver=$(curl -fsSL https://api.github.com/repos/cli/cli/releases/latest | jq -r .tag_name) \
      || fail "gh is not installed, and looking up its latest release failed"
    log "gh not found, installing gh ${ver} into $bindir"
    mkdir -p "$bindir"
    curl -fsSL "https://github.com/cli/cli/releases/download/${ver}/gh_${ver#v}_linux_${arch}.tar.gz" \
      | tar -xz -C "$bindir" --strip-components=2 "gh_${ver#v}_linux_${arch}/bin/gh" \
      || fail "gh is not installed, and downloading it failed"
  fi
fi
for tool in gh jq curl perl; do
  command -v "$tool" >/dev/null || fail "$tool is not installed"
done
[[ -r $PROMPT_FILE ]] || fail "cannot read $PROMPT_FILE"

# --- 1. Should this PR be reviewed? -----------------------------------------
owner=${REPO%%/*}
name=${REPO#*/}
extra_account=0
if [[ -n $AI_REVIEW_EXTRA_ACCOUNTS ]]; then
  shopt -s nocasematch
  if [[ $owner =~ $AI_REVIEW_EXTRA_ACCOUNTS ]]; then
    extra_account=1
  fi
  shopt -u nocasematch
fi
if (( ! extra_account )) && [[ -n ${ORG:-} && ${owner,,} != "${ORG,,}" ]]; then
  skip "$REPO is not in organization $ORG"
fi

# Adding the `ai-review` label on a PR requests a fresh full review on demand
# (works even on draft PRs or repos that haven't opted in repo-wide).
if [[ ${ACTION:-} == labeled && ${LABEL:-} == "$AI_REVIEW_LABEL" ]]; then
  log "triggered by PR label '$LABEL': running full review"
  BUILD_ACTION=full
fi

# Candidate repo config/guidelines files on the default branch.
# Any one of them opts the repository in; if non-empty, its contents are also sent
# to the model as repository-wide review guidelines.
AI_REVIEW_FILES=("$AI_REVIEW_FILE")
for alt in .github/ai-review .github/ai-review.md ai-review.md; do
  [[ " ${AI_REVIEW_FILES[*]} " == *" $alt "* ]] || AI_REVIEW_FILES+=("$alt")
done
REPO_GUIDE_PATH=""
find_repo_review_file() {
  local f enc
  for f in "${AI_REVIEW_FILES[@]}"; do
    [[ -n $f ]] || continue
    enc=$(jq -rn --arg p "$f" '$p | split("/") | map(@uri) | join("/")')
    if gh api -H "Accept: application/vnd.github.raw+json" \
         "repos/$REPO/contents/$enc" > "$WORK/repo_guide.raw" 2>/dev/null \
       && ! jq -e 'type == "array" and (.[0] | type == "object" and has("git_url"))' \
            "$WORK/repo_guide.raw" >/dev/null 2>&1; then
      REPO_GUIDE_PATH=$f
      return 0
    fi
  done
  return 1
}

if [[ $BUILD_ACTION == full ]]; then
  log "BUILD_ACTION=full: bypassing opt-in check"
elif [[ ${SKIP_OPT_IN:-0} == 1 ]]; then
  log "opt-in check bypassed (SKIP_OPT_IN=1)"
elif [[ -n $AI_REVIEW_REPOS && $name =~ $AI_REVIEW_REPOS ]]; then
  log "opted in: name matches AI_REVIEW_REPOS"
else
  topics=$(gh api "repos/$REPO" --jq '.topics[]') || fail "could not read repository $REPO from GitHub"
  if grep -qxF "$AI_REVIEW_TOPIC" <<< "$topics"; then
    log "opted in: topic $AI_REVIEW_TOPIC"
  elif find_repo_review_file; then
    log "opted in: file $REPO_GUIDE_PATH"
  else
    skip "$REPO has not opted in"
  fi
fi

gh pr view "$PR" --repo "$REPO" \
  --json title,body,author,baseRefName,headRefOid,isDraft,state > "$WORK/pr.json" \
  || fail "could not read PR $PR from GitHub"
[[ $(jq -r .state "$WORK/pr.json") == OPEN ]] || skip "PR is not open"
if [[ $(jq -r .isDraft "$WORK/pr.json") == true ]]; then
  [[ $BUILD_ACTION == full ]] || skip "PR is a draft"
  log "BUILD_ACTION=full: reviewing draft PR"
fi
HEAD_SHA=$(jq -r .headRefOid "$WORK/pr.json")

# --- 1b. First review, or new commits since an earlier one? -----------------
# Every review comment ends with a hidden marker holding the commit it reviewed.
# Save the full comments JSON too so trusted PR discussion can be included as context
# at zero extra API calls. If comments can't be read, stop rather than risk duplicates.
gh api --paginate "repos/$REPO/issues/$PR/comments" \
  | jq -s 'add // []' > "$WORK/comments.json" \
  || fail "could not read the PR's comments, so can't tell what was already reviewed"
jq -r '.[].body // "" | select(test("<!-- ai-review-sha: [0-9a-f]{40} -->"))
       | capture("<!-- ai-review-sha: (?<s>[0-9a-f]{40}) -->").s' \
  "$WORK/comments.json" > "$WORK/marks"
LAST_SHA=$(tail -n 1 "$WORK/marks")
if [[ $BUILD_ACTION == full && -n $LAST_SHA ]]; then
  log "BUILD_ACTION=full: ignoring the earlier review at ${LAST_SHA:0:7}, reviewing the whole PR as new"
  LAST_SHA=""
fi
SCOPE=full
if [[ -n $LAST_SHA ]]; then
  [[ $LAST_SHA != "$HEAD_SHA" ]] || skip "already reviewed at ${HEAD_SHA:0:7}"
  [[ $INCREMENTAL_MODE == review ]] || skip "already reviewed at ${LAST_SHA:0:7} (INCREMENTAL_MODE=skip)"
  # Review just the new commits, unless history was rewritten (force-push) or a
  # merge commit came in (its diff would include unrelated base-branch changes).
  read -r cmp_status merges < <(gh api "repos/$REPO/compare/$LAST_SHA...$HEAD_SHA" \
    --jq '"\(.status) \([.commits[] | select(.parents | length > 1)] | length)"' 2>/dev/null || echo "error 0")
  if [[ $cmp_status == ahead && $merges == 0 ]]; then
    SCOPE=incremental
  else
    log "since ${LAST_SHA:0:7}: compare=$cmp_status, merge commits=$merges; re-reviewing the whole PR"
  fi
fi
log "scope: $SCOPE${LAST_SHA:+ (previous review at ${LAST_SHA:0:7})}"

set_scope() {
  SCOPE=$1
  if [[ $SCOPE == incremental ]]; then
    FILES_URL="repos/$REPO/compare/$LAST_SHA...$HEAD_SHA"; FILES_JQ='.files[]'
    DIFF_CMD=(gh api -H "Accept: application/vnd.github.diff" "$FILES_URL")
  else
    FILES_URL="repos/$REPO/pulls/$PR/files"; FILES_JQ='.[]'
    DIFF_CMD=(gh pr diff "$PR" --repo "$REPO")
  fi
}

# --- 2. The diff ------------------------------------------------------------
# GitHub refuses very large diffs (over ~20k lines); fall back to stitching
# together the per-file patches.
fetch_diff() {
  "${DIFF_CMD[@]}" > "$WORK/diff" 2>/dev/null && return 0
  log "diff request failed, building diff from per-file patches"
  gh api --paginate "$FILES_URL" \
    --jq "$FILES_JQ"' | "--- a/\(.filename)\n+++ b/\(.filename)\n\(.patch // "(no patch: binary or too large)")"' \
    > "$WORK/diff"
}

set_scope "$SCOPE"
if ! fetch_diff; then
  [[ $SCOPE == incremental ]] || fail "could not get the PR's diff from GitHub"
  log "could not get the diff of the new commits; re-reviewing the whole PR instead"
  set_scope full
  fetch_diff || fail "could not get the PR's diff from GitHub"
fi
[[ -s $WORK/diff ]] || skip "empty diff"

# --- 3. Assemble the context, within the budget -----------------------------
CTX=$WORK/context.txt
pr_author=$(jq -r '.author.login // ""' "$WORK/pr.json")
{
  echo "<pr_title>$(jq -r .title "$WORK/pr.json")</pr_title>"
  echo "<pr_author>$pr_author</pr_author>"
  echo "<base_branch>$(jq -r .baseRefName "$WORK/pr.json")</base_branch>"
  echo "<pr_description>"
  jq -r '(.body // "")[0:5000]' "$WORK/pr.json"
  echo "</pr_description>"
  echo
} > "$CTX"

# Optional repository-wide review guidelines (.github/ai-review, .github/ai-review.md,
# or ai-review.md on the repository's default branch — never from the untrusted PR head).
[[ -n $REPO_GUIDE_PATH ]] || find_repo_review_file || true
if [[ -n $REPO_GUIDE_PATH && -s $WORK/repo_guide.raw ]] \
   && grep -qI . "$WORK/repo_guide.raw" \
   && grep -q '[^[:space:]]' "$WORK/repo_guide.raw"; then
  head -c 10000 "$WORK/repo_guide.raw" > "$WORK/repo_guide.txt"
  guide_chars=$(wc -c < "$WORK/repo_guide.txt")
  log "repo guidelines: $REPO_GUIDE_PATH ($guide_chars chars)"
  {
    echo "<repo_guidelines path=\"$REPO_GUIDE_PATH\">"
    cat "$WORK/repo_guide.txt"
    echo
    echo "</repo_guidelines>"
    echo
  } >> "$CTX"
fi

# Trusted PR discussion from the already-fetched comments (OWNER / MEMBER / COLLABORATOR /
# PR author, plus our own earlier AI reviews so replies like "point #2 is intentional"
# have context; other bots, doc-preview comments, and strangers on public repos are skipped).
jq -r --arg pr_author "$pr_author" --arg bot_user "${GH_USER:-}" --arg scope "$SCOPE" '
  def clean_ai:
    gsub("<!-- ai-review-sha: [0-9a-f]{40} -->"; "") | gsub("^\\s+|\\s+$"; "");
  def safe_tag:
    gsub("</pr_discussion>"; "</pr_discussion_escaped>");
  [ .[]
    | (.body // "") as $b
    | (.user.login // "unknown") as $u
    | (.author_association // "NONE") as $assoc
    | if ($b | test("<!-- ai-review-sha: [0-9a-f]{40} -->")) then
        {role: "previous_ai_review", author: $u, created_at: (.created_at // ""), body: ($b | clean_ai | safe_tag | .[0:2500])}
      elif ((.user.type // "User") != "User")
           or ($u | endswith("[bot]"))
           or ($bot_user != "" and $u == $bot_user)
           or (($b | gsub("\\s+"; "")) == "") then
        empty
      elif ($assoc == "OWNER" or $assoc == "MEMBER" or $assoc == "COLLABORATOR") then
        {role: $assoc, author: $u, created_at: (.created_at // ""), body: ($b | safe_tag | .[0:1500])}
      elif ($pr_author != "" and $u == $pr_author) then
        {role: "PR_AUTHOR", author: $u, created_at: (.created_at // ""), body: ($b | safe_tag | .[0:1500])}
      else
        empty
      end
  ] as $all
  | ([$all[] | select(.role != "previous_ai_review")] | length) as $human_count
  | if ($human_count == 0 and $scope == "full") then
      ""
    else
      ( [$all | to_entries[] | select(.value.role == "previous_ai_review") | .key] | .[:-2] ) as $drop_idx
      | [ $all | to_entries[] | .key as $k | select(($drop_idx | index($k)) == null) | .value ]
      | .[-15:]
      | map("[\(.role) \(.author) \(.created_at)]\n\(.body)")
      | join("\n\n---\n\n")
    end
' "$WORK/comments.json" > "$WORK/discussion.raw"

if grep -q '[^[:space:]]' "$WORK/discussion.raw"; then
  head -c 15000 "$WORK/discussion.raw" > "$WORK/discussion.txt"
  disc_chars=$(wc -c < "$WORK/discussion.txt")
  log "PR discussion context: $disc_chars chars"
  {
    echo "<pr_discussion note=\"existing comments on this PR from maintainers, collaborators, the PR author, and earlier AI reviews\">"
    cat "$WORK/discussion.txt"
    echo
    echo "</pr_discussion>"
    echo
  } >> "$CTX"
fi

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

# Changed files (in the PR, or in the new commits) that still exist.
gh api --paginate "$FILES_URL" \
  --jq "$FILES_JQ"' | select(.status != "removed") | .filename' > "$WORK/files" \
  || fail "could not list the changed files"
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
  for item in "${omitted[@]}"; do
    log "omitted full file: $item"
  done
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
  MODEL=$(curl -fsS --max-time 60 "${AUTH[@]}" "$BASE_URL/v1/models" | jq -r '.data[0].id // empty') \
    || fail "could not reach the model server at $BASE_URL/v1/models (down, starting, or wrong key?)"
  [[ -n $MODEL ]] || fail "the model server lists no models"
fi
log "model: $MODEL"

# Later reviews stay quiet unless there's something to say.
EXTRA=""
if [[ -n $LAST_SHA ]]; then
  EXTRA="This pull request was already reviewed at commit ${LAST_SHA:0:7}."
  if [[ $SCOPE == incremental ]]; then
    EXTRA+=" The diff shows ONLY the commits added since then (${LAST_SHA:0:7}..${HEAD_SHA:0:7}); review those changes. The full files show the current state, for context."
  else
    EXTRA+=" The branch has changed since then (rebased, force-pushed, or merged); the diff is the whole pull request again."
  fi
  EXTRA+=" Report only real problems. If there are none, reply with exactly NO_ISSUES and nothing else."
fi

IS_OPENROUTER=0
[[ $BASE_URL == *openrouter.ai* ]] && IS_OPENROUTER=1

# Run one streaming chat-completions call; sets MODEL_OUTCOME to:
#   ok           - $WORK/answer has non-empty review text
#   loop         - Perl monitor cut off a verbatim repetition loop in reasoning
#   length_empty - model hit max_tokens / --max-model-len while still thinking
#   empty        - model finished with no review text
# Exits 1 immediately on HTTP / network / mid-stream protocol errors.
MODEL_OUTCOME=""
finish=""
usage=""
run_model_request() {
  local eff=$1 max_tok=$2
  rm -f "$WORK/request.json" "$WORK/response.raw" "$WORK/response.json" \
        "$WORK/headers" "$WORK/curl_rc" "$WORK/loop_detected" "$WORK/answer.raw" "$WORK/answer"

  # --rawfile, not --arg: the context can exceed the shell's argument size limit.
  # stream: true keeps Cloudflare (~100s timeout) and nginx proxies alive during thinking.
  # temperature: 1.0, top_p: 0.95 match DeepSeek V4.1's official recipe (low temp makes
  # reasoning models prone to degenerate phrase-repetition loops).
  jq -n --arg model "$MODEL" --arg max "$max_tok" \
        --arg eff "$eff" --argjson openrouter "$IS_OPENROUTER" \
        --rawfile sys "$PROMPT_FILE" --arg extra "$EXTRA" --rawfile ctx "$CTX" \
    '{model: $model, temperature: 1.0, top_p: 0.95, stream: true,
      stream_options: {include_usage: true},
      messages: [{role: "system", content: ($sys + (if $extra == "" then "" else "\n" + $extra end))},
                 {role: "user", content: $ctx}]}
     + (if $max == "" then {} else {max_tokens: ($max | tonumber)} end)
     + (if $eff == "" then {}
        elif $openrouter == 1 then {reasoning: {effort: $eff}}
        elif $eff == "none" then {chat_template_kwargs: {thinking: false, reasoning_effort: "none"}}
        elif ($eff | test("^[0-9]+$")) then {chat_template_kwargs: {thinking: true, reasoning_effort: ($eff | tonumber)}}
        else {chat_template_kwargs: {thinking: true, reasoning_effort: $eff}}
        end)' \
    > "$WORK/request.json"
  log "requesting review (stream: true, reasoning_effort: ${eff:-server-default}, max_tokens: ${max_tok:-none})"

  # Pipe curl's SSE stream through an unbuffered Perl monitor (uses only perl-base
  # IO::Select) so Jenkins Console Output shows live progress AND cuts off runaway
  # repetition loops early instead of burning minutes of GPU time.
  echo 0 > "$WORK/curl_rc"
  {
    curl -sS -N --http1.1 -D "$WORK/headers" --max-time "$MODEL_TIMEOUT" \
      "${AUTH[@]}" -H "Content-Type: application/json" -H "Accept: text/event-stream" \
      --data-binary @"$WORK/request.json" "$BASE_URL/v1/chat/completions" \
      || echo $? > "$WORK/curl_rc"
  } | perl -e '
    use strict;
    use warnings;
    use IO::Select;

    my ($raw_file, $hdr_file, $loop_file, $prefix, $tick_wait, $tick_stream) = @ARGV;
    $tick_wait   ||= 10;
    $tick_stream ||= 5;

    open my $raw, ">", $raw_file or die "open $raw_file: $!";
    binmode $raw;
    select((select($raw), $| = 1)[0]);
    binmode STDIN;
    select STDERR; $| = 1;

    my $sel = IO::Select->new(\*STDIN);
    my $t0 = time();
    my $last_log = $t0;
    my ($total_bytes, $chunks, $r_chars, $c_chars) = (0, 0, 0, 0);
    my ($got_first_chunk, $got_first_content, $got_done, $looped) = (0, 0, 0, 0);
    my ($preview, $r_window, $line_buf) = ("", "", "");

    sub unesc {
      my ($s) = @_;
      $s =~ s/\\n/ /g; $s =~ s/\\r//g; $s =~ s/\\t/ /g;
      $s =~ s/\\"/"/g; $s =~ s/\\\\/\\/g;
      return $s;
    }
    sub http_status_so_far {
      return "" unless -s $hdr_file;
      open my $fh, "<", $hdr_file or return "";
      my $st = "";
      while (<$fh>) { $st = $1 if /^HTTP\/\S+\s+(\d+)/; }
      return $st ? "HTTP $st" : "";
    }

    READ_LOOP: while (1) {
      my @ready = $sel->can_read(1);
      my $now = time();
      if (@ready) {
        my $n = sysread(STDIN, my $buf, 16384);
        last if !defined($n) || $n == 0;
        print $raw $buf;
        $total_bytes += $n;
        $line_buf .= $buf;
        while ($line_buf =~ s/^(.*?)\n//) {
          my $line = $1;
          $line =~ s/\r$//;
          if ($line =~ /^data:\s*\[DONE\]\s*$/) {
            $got_done = 1;
          } elsif ($line =~ /^data:\s*(\{.*\})\s*$/) {
            my $json = $1;
            $chunks++;
            if (!$got_first_chunk) {
              $got_first_chunk = 1;
              my $hs = http_status_so_far();
              printf STDERR "%s +%ds: first stream chunk arrived%s\n",
                $prefix, ($now - $t0), ($hs ? " ($hs)" : "");
              $last_log = $now;
            }
            if ($json =~ /"delta"\s*:\s*\{(.*)$/) {
              my $d = $1;
              if ($d =~ /"reasoning(?:_content)?"\s*:\s*"((?:[^"\\]|\\.)*)"/) {
                my $txt = unesc($1);
                if (length($txt) > 0) {
                  $r_chars += length($txt);
                  $preview = substr($preview . $txt, -120);
                  $r_window = substr($r_window . $txt, -3000);
                  if ($c_chars == 0 && length($r_window) >= 800 && ($chunks % 25 == 0)) {
                    my $needle = substr($r_window, -120);
                    my $reps = () = $r_window =~ /\Q$needle\E/g;
                    if ($reps >= 4) {
                      $looped = 1;
                      if (open(my $lf, ">", $loop_file)) { print $lf "1\n"; close $lf; }
                      (my $p = $needle) =~ s/\s+/ /g;
                      printf STDERR "%s +%ds: detected verbatim repetition loop in reasoning (%dx \"%s\"); aborting thinking stream\n",
                        $prefix, ($now - $t0), $reps, substr($p, 0, 80);
                      last READ_LOOP;
                    }
                  }
                }
              }
              if ($d =~ /"content"\s*:\s*"((?:[^"\\]|\\.)*)"/) {
                my $txt = unesc($1);
                if (length($txt) > 0) {
                  if (!$got_first_content) {
                    $got_first_content = 1;
                    printf STDERR "%s +%ds: reasoning done (~%d chars); model is now writing the review\n",
                      $prefix, ($now - $t0), $r_chars;
                    $last_log = $now;
                  }
                  $c_chars += length($txt);
                  $preview = substr($preview . $txt, -120);
                }
              }
            }
          }
        }
        if ($got_first_chunk && ($now - $last_log) >= $tick_stream) {
          (my $p = $preview) =~ s/\s+/ /g;
          printf STDERR "%s +%ds: streaming — %d chunks, reasoning ~%d chars, answer ~%d chars | ...%s\n",
            $prefix, ($now - $t0), $chunks, $r_chars, $c_chars, $p;
          $last_log = $now;
        }
      } else {
        my $interval = $got_first_chunk ? $tick_stream : $tick_wait;
        if (($now - $last_log) >= $interval) {
          my $hs = http_status_so_far();
          printf STDERR "%s +%ds: waiting for bytes from pod (%d bytes received%s)...\n",
            $prefix, ($now - $t0), $total_bytes, ($hs ? ", $hs" : " — prefill/queue");
          $last_log = $now;
        }
      }
    }
    close $raw;
    if ($got_first_chunk) {
      my $state = $looped ? "aborted-loop" : ($got_done ? "[DONE]" : "incomplete");
      printf STDERR "%s +%ds: stream closed (%s, %d chunks, reasoning ~%d chars, answer ~%d chars, %d raw bytes)\n",
        $prefix, (time() - $t0), $state, $chunks, $r_chars, $c_chars, $total_bytes;
    }
  ' "$WORK/response.raw" "$WORK/headers" "$WORK/loop_detected" "[ai-review $REPO#$PR]" "${STREAM_WAIT_LOG_SECS:-10}" "${STREAM_PROGRESS_SECS:-5}"

  if [[ -f $WORK/loop_detected ]]; then
    MODEL_OUTCOME=loop
    return 0
  fi

  local curl_rc status
  curl_rc=$(cat "$WORK/curl_rc")
  status=$(perl -ne '$c = $1 if /^HTTP\/\S+\s+(\d+)/; END { print $c || "000" }' "$WORK/headers" 2>/dev/null || echo "000")
  if [[ $status != 200 ]]; then
    log "model request to $BASE_URL failed with HTTP ${status:-000} (curl exit $curl_rc):"
    [[ ${status:-000} != 000 ]] || log "  (no response: server unreachable, or no reply within MODEL_TIMEOUT=${MODEL_TIMEOUT}s)"
    [[ ${status:-000} != 400 ]] || log "  (400 often means the request didn't fit --max-model-len: lower MAX_CONTEXT_CHARS or MAX_TOKENS)"
    [[ ${status:-000} != 524 ]] || log "  (524 = Cloudflare ~100s timeout waiting for the first byte; pod may be queued/overloaded or cold)"
    if [[ -f $WORK/response.raw ]]; then head -c 2000 "$WORK/response.raw" >&2; echo >&2; fi
    exit 1
  fi

  # Reassemble SSE stream (`data: {...}` lines ending in `data: [DONE]`) into a single
  # response.json matching the standard non-streaming shape, so all checks below stay simple.
  if grep -q '^data:' "$WORK/response.raw"; then
    perl -ne 'print $1, "\n" if /^data:\s*(\{.*\})\r?$/' "$WORK/response.raw" |
    jq -n '
      reduce inputs as $c (
        {parts: [], reasoning_len: 0, reasoning_tail: "", finish_reason: null, usage: null, error: null};
        if $c.error != null then .error = $c.error
        else
          ($c.choices[0]?.delta?.content // "") as $dc |
          ($c.choices[0]?.delta?.reasoning // $c.choices[0]?.delta?.reasoning_content // "") as $dr |
          (if ($dc | length) > 0 then .parts += [$dc] else . end) |
          .reasoning_len += ($dr | length) |
          (if ($dr | length) > 0 then .reasoning_tail = ((.reasoning_tail + $dr) | .[-3000:]) else . end) |
          (if ($c.choices[0]?.finish_reason // null) != null then .finish_reason = $c.choices[0].finish_reason else . end) |
          (if $c.usage != null then .usage = $c.usage else . end)
        end
      ) |
      {
        error: .error,
        choices: [{
          message: {
            content: (.parts | join("")),
            reasoning: .reasoning_tail
          },
          finish_reason: .finish_reason
        }],
        usage: .usage,
        reasoning_chars: .reasoning_len
      }
    ' > "$WORK/response.json" \
      || { log "failed to parse streamed SSE chunks; tail of raw stream:"; tail -c 2000 "$WORK/response.raw" >&2; echo >&2; exit 1; }

    if jq -e '.error != null' "$WORK/response.json" >/dev/null; then
      log "model stream returned an error:"
      jq -c '.error' "$WORK/response.json" >&2
      exit 1
    fi
    if (( curl_rc != 0 )) || ! grep -Eq '^data:[[:space:]]*\[DONE\][[:space:]]*$' "$WORK/response.raw"; then
      log "ERROR: model stream was cut off before [DONE] (curl exit $curl_rc, MODEL_TIMEOUT=${MODEL_TIMEOUT}s). Nothing was posted."
      tail -c 2000 "$WORK/response.raw" >&2; echo >&2
      exit 1
    fi
  else
    if (( curl_rc != 0 )); then
      log "ERROR: model response was interrupted (curl exit $curl_rc). Nothing was posted."
      exit 1
    fi
    cp "$WORK/response.raw" "$WORK/response.json"
  fi

  jq -r '.choices[0].message.content // ""' "$WORK/response.json" > "$WORK/answer.raw" \
    || { log "model response is not the expected JSON:"; head -c 2000 "$WORK/response.json" >&2; echo >&2; exit 1; }
  perl -0pe 's/<think>.*?<\/think>\s*//sg; s/^.*?<\/think>\s*//s; s/<think>.*//s' "$WORK/answer.raw" > "$WORK/answer"

  finish=$(jq -r '.choices[0].finish_reason // "unknown"' "$WORK/response.json")
  usage=$(jq -r '"prompt \(.usage.prompt_tokens // "?"), completion \(.usage.completion_tokens // "?")"
    + (if .usage.completion_tokens_details.reasoning_tokens then
         " (reasoning \(.usage.completion_tokens_details.reasoning_tokens))" else "" end)
    + ", reasoning returned: "
    + (if ((.choices[0].message.reasoning_content // .choices[0].message.reasoning // "") | length) > 0
       then "yes" else "no" end)' "$WORK/response.json")
  log "finish_reason: $finish; tokens: $usage"

  if grep -q '[^[:space:]]' "$WORK/answer"; then
    MODEL_OUTCOME=ok
  elif [[ $finish == length ]]; then
    MODEL_OUTCOME=length_empty
  else
    MODEL_OUTCOME=empty
  fi
}

run_model_request "$REASONING_EFFORT" "$MAX_TOKENS"
if [[ $MODEL_OUTCOME != ok && $REASONING_EFFORT != 1 && $REASONING_EFFORT != none ]]; then
  # Retry with minimal thinking (effort=1 on vLLM, 'low' on OpenRouter) rather than thinking=false:
  # on DeepSeek V4.1, thinking=false puts vLLM's parser in CONTENT mode, so if the model still
  # writes a scratchpad before </think>, vLLM leaks that scratchpad into message.content!
  # Keeping thinking=true at effort=1 keeps vLLM's parser stripping everything before </think>.
  fallback_eff=1
  (( IS_OPENROUTER == 1 )) && fallback_eff=low
  log "thinking mode ended without an answer ($MODEL_OUTCOME); retrying once with minimal thinking (REASONING_EFFORT=$fallback_eff)..."
  run_model_request "$fallback_eff" 64000
fi

# An empty review is never a valid result: fail the build, post nothing.
if [[ $MODEL_OUTCOME != ok ]]; then
  log "ERROR: the model returned no review text. Nothing was posted."
  log "  finish_reason: $finish; tokens: $usage"
  case $finish in
    length)
      if [[ -n $MAX_TOKENS ]]; then
        log "  Likely cause: it used all of MAX_TOKENS ($MAX_TOKENS) before writing the answer, probably thinking. Raise MAX_TOKENS in the Jenkinsfile."
      else
        log "  Likely cause: thinking filled the entire remaining --max-model-len context window before writing an answer."
      fi
      ;;
    stop)   log "  Likely cause: the model chose to say nothing. Check the prompt, and that the server's reasoning parser isn't swallowing the answer." ;;
    *)      log "  Likely cause: unexpected server response; see below." ;;
  esac
  if [[ -f $WORK/response.json ]]; then
    log "  Start of the raw response:"; head -c 2000 "$WORK/response.json" >&2; echo >&2
    if jq -e '(.choices[0].message.reasoning_content // .choices[0].message.reasoning // "") | length > 0' \
         "$WORK/response.json" >/dev/null 2>&1; then
      log "  End of the model's reasoning (repeating paragraphs here = a loop):"
      jq -r '(.choices[0].message.reasoning_content // .choices[0].message.reasoning) | .[-3000:]' \
        "$WORK/response.json" >&2; echo >&2
    fi
  fi
  exit 1
fi

if [[ -n $LAST_SHA ]] && grep -q NO_ISSUES "$WORK/answer" && (( $(wc -w < "$WORK/answer") <= 3 )); then
  skip "no new problems in ${LAST_SHA:0:7}..${HEAD_SHA:0:7}"
fi

# --- 5. Post it -------------------------------------------------------------
# If more commits arrived while the model was working, a newer build will handle them.
if now_sha=$(gh pr view "$PR" --repo "$REPO" --json headRefOid --jq .headRefOid); then
  [[ $now_sha == "$HEAD_SHA" ]] || skip "superseded by newer commit ${now_sha:0:7}"
else
  log "could not re-check the PR's head commit; posting anyway"
fi

{
  if [[ $SCOPE == incremental ]]; then
    echo "### AI review of new commits (${LAST_SHA:0:7}..${HEAD_SHA:0:7})"
  else
    echo "### AI review"
  fi
  echo
  head -c 60000 "$WORK/answer"
  echo
  if [[ $finish == length ]]; then echo; echo "_(this review is incomplete: the model hit its output limit, MAX_TOKENS)_"; fi
  echo
  echo "---"
  echo "<sub>Automated review by \`$MODEL\` at ${HEAD_SHA:0:7}. Saw the diff plus full contents of $included of $total_files changed files. It can be wrong.</sub>"
  echo "<!-- ai-review-sha: $HEAD_SHA -->"
} > "$WORK/comment.md"

if [[ ${DRY_RUN:-0} == 1 ]]; then
  cat "$WORK/comment.md"
  exit 0
fi

# Always a NEW comment. (Don't use --edit-last: the same bot account posts the
# doc-preview comments, and --edit-last would overwrite one of those.)
gh pr comment "$PR" --repo "$REPO" --body-file "$WORK/comment.md" \
  || fail "could not post the comment (does the bot token have access to $REPO?)"
log "posted"

# If triggered by adding the PR label, try to remove the label so it can be added
# again later. Best-effort only: if the bot only has Read access on this repo,
# removal will fail with 403 and users can remove/re-add the label manually.
if [[ ${ACTION:-} == labeled && -n ${LABEL:-} ]]; then
  enc_label=$(jq -rn --arg l "$LABEL" '$l | @uri')
  if gh api -X DELETE "repos/$REPO/issues/$PR/labels/$enc_label" >/dev/null 2>&1; then
    log "removed label '$LABEL' from PR"
  else
    log "note: could not remove label '$LABEL' (bot may lack Write/Triage access; remove and re-add manually to re-trigger)"
  fi
fi
