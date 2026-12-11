## AI pull request reviews: admin runbook

How it works: [ARCHITECTURE.md](ARCHITECTURE.md). For users: [USERS.md](USERS.md).

### One-time setup

1. **Plugin.** Install **Generic Webhook Trigger** (Manage Jenkins → Plugins).

2. **Credentials** (Manage Jenkins → Credentials, kind *Secret text*):

   | ID | Value |
   |---|---|
   | `ai-pr-reviews-webhook-token` | A random string, e.g. `openssl rand -hex 20`. Also goes in the webhook URL. |
   | `ai-pr-reviews-pod-url` | Base URL of the model server, e.g. `https://<pod>.proxy.runpod.net` (with or without `/v1`). |
   | `ai-pr-reviews-pod-key` | The bearer token nginx expects. |

   The job also uses the existing `github-cppalliance-bot` (username + token) to read PRs and post comments.

3. **Job.** The Jenkinsfile and scripts are read from `cppalliance/jenkins-ci` `master`, so merge them first. Then, on the Jenkins server:
   ```bash
   cd job-setup
   ./create-ai-job.sh                      # ORG defaults to openshift2
   ```
   To test from a fork before merging: `JENKINS_CI_REPO=sdarwin/jenkins-ci JENKINS_CI_BRANCH=testing ./create-ai-job.sh`, and later change the repository and branch under the job's Configure → Pipeline.

4. **Webhook.** In the GitHub organization: Settings → Webhooks → Add webhook.
   - Payload URL: `https://jenkins2.cppalliance.org:8443/generic-webhook-trigger/invoke?token=<the token from step 2>`
   - Content type: **application/json** (the default, form-urlencoded, will not work)
   - Secret: leave empty (the token in the URL is what authenticates)
   - Events: **Let me select individual events** → only **Pull requests**

5. **Test.** In the test org, add the `ai-review` topic to a repository and open a PR. A build named `#N org/repo#PR` should appear within seconds, and a comment shortly after.

### Going live

1. Job → Configure → change the `ORG` parameter's default from `openshift2` to `cppalliance`. Save.
2. Add the same webhook (step 4) to the `cppalliance` organization.
3. Remove the webhook from the test org, or leave it; its events are now skipped by the `ORG` check.

### Day-to-day

- **Opt a repo in by name:** edit `AI_REVIEW_REPOS` in `jenkinsfiles/ai_pr_reviews_1`, merge. Takes effect on the next build.
- **Allow an external GitHub account (outside `ORG`):**
  1. Add the account name to `AI_REVIEW_EXTRA_ACCOUNTS` in `jenkinsfiles/ai_pr_reviews_1` (e.g. `'^(anarthal|acme_corp)$'`), merge.
  2. On the Jenkins server, install the nginx vhost once (`./job-setup/install-jenkins-vhost.sh`), then in `/etc/nginx/secrets/ai-review-tokens.conf` set `$ai_review_jenkins_token` to the real `ai-pr-reviews-webhook-token` value and add a generated per-user key (`openssl rand -hex 20`) under `$ai_review_client`, followed by `sudo nginx -t && sudo systemctl reload nginx`.
  3. Send the user their `https://jenkins.cppalliance.org:8443/ai-review-webhook?key=<their_key>` URL plus [USERS.md#other-organizations-or-accounts](USERS.md#other-organizations-or-accounts) for setup steps (webhook + `ai-review` topic; plus Read access for the bot on private repos). To revoke a key later, delete its line in `/etc/nginx/secrets/ai-review-tokens.conf` and reload nginx.
- **Change the prompt:** edit `scripts/ai_pr_review_prompt.md` for global rules, or put repo-specific notes in `.github/ai-review`, `.github/ai-review.md`, or `ai-review.md` on that repository's default branch.
- **Re-run a review (or force one on any open PR):** either add the `ai-review` label on the PR in GitHub, or in Jenkins go to job → Build with Parameters → set `REPO` (e.g. `cppalliance/capy`) and `PR`. With `BUILD_ACTION=default` it behaves like a normal webhook build (requires opt-in, skips drafts, skips already-reviewed commits). With `BUILD_ACTION=full` (or the `ai-review` label) it bypasses opt-in, allows draft PRs, ignores earlier review markers, and posts a fresh full review. After a label-triggered review, the script tries to remove the `ai-review` label on a best-effort basis (succeeds if the bot has Triage/Write access; logs a note and still succeeds if the bot only has Read access).
- **One review per PR only:** set `INCREMENTAL_MODE=skip` at the top of `scripts/ai_pr_review.sh`.
- **Change the model:** set the `MODEL` parameter default, or leave it empty to use whatever the pod serves. To use OpenRouter instead of the pod, set the pod-url credential to `https://openrouter.ai/api`, the pod-key to an OpenRouter key, and `MODEL` to an OpenRouter model id.

### Debugging

**No build appeared.**
- GitHub → org Settings → Webhooks → the webhook → **Recent Deliveries**. Each delivery shows the response from Jenkins:
  - `"triggered": true` → a build was queued.
  - `"triggered": false` with a regexp message → the filter dropped it. Expected for anything that is not opened / reopened / ready_for_review / synchronize on a non-draft PR.
  - 404 or "did not match any job" → wrong token in the URL, or the credential ID differs from `ai-pr-reviews-webhook-token`.
  - Connection error → GitHub can't reach `jenkins2.cppalliance.org:8443`.
  - Empty variables → content type is not `application/json`.
- **Redeliver** on any delivery replays it. That's the quickest test loop.

**Build ended `NOT_BUILT`.** On purpose; the build description says why: not opted in, other org, draft, closed, already reviewed at this commit, no new problems in the new commits, or superseded by a newer commit. The console log shows which opt-in check matched and the scope (`full` or `incremental`).

**Build failed.** An email goes to jenkins@cppalliance.org. In the console log:
- `model request to ... failed with HTTP 401` → pod key wrong. `502/504` or `000` → pod down, still starting, or timed out. `524` → Cloudflare's ~100s first-byte timeout (requests stream SSE so long reasoning never hits 524 once tokens start flowing; a 524 now means prefill itself was queued behind heavy load).
- `HTTP 400` mentioning context length or `max_model_len` → lower `MAX_CONTEXT_CHARS` in the Jenkinsfile. About 3.5 characters per token for code; leave room for `MAX_TOKENS`.
- `gh: ... HTTP 403` / rate limit → the bot token lacks access or is rate limited.
- `the model returned no review text` → nothing was posted. The log shows `finish_reason` and token counts, with a likely cause. `finish_reason: length` means the model used all of `MAX_TOKENS` (usually thinking) before answering: raise `MAX_TOKENS`. An empty review is always treated as an error.
- Every build logs `finish_reason` and token usage (prompt, completion, reasoning) right after the model call, so you can see how close reviews come to `MAX_TOKENS`.

**Run it by hand** (outside Jenkins, prints instead of posting):
```bash
REPO=openshift2/somerepo PR=12 POD_URL=https://... API_KEY=... GH_TOKEN=$(gh auth token) \
  SKIP_OPT_IN=1 DRY_RUN=1 ./scripts/ai_pr_review.sh
```

### Fiddly bits

- **Don't add `triggers {}`, `parameters {}`, or `options { buildDiscarder(...) }` to the Jenkinsfile.** Declarative pipelines write those into the job configuration on each run, replacing the webhook trigger and parameters from `config.xml`. Wrapper options like `timeout` are fine.
- **The trigger lives in config.xml**, so it works from the first webhook. If the job is ever recreated from the GUI, re-check the Generic Webhook Trigger section against the template.
- **The bot always posts a new comment.** It never edits: the same bot account posts doc-preview comments, and editing "the last comment" could overwrite one of those.
- **New commits (`synchronize`) are in the trigger filter.** Jobs created before this was added need it added by hand: Configure → Generic Webhook Trigger → Optional filter → Expression: `^pull_request (opened|reopened|ready_for_review|synchronize) false$`.
- **Follow-ups depend on the hidden marker** at the end of each review comment. Reviews posted before the marker existed don't count, so the next event on such a PR does a full review once.
- **A model that ignores `NO_ISSUES`** and writes "Looks good!" will post on every push. The check is: the answer contains `NO_ISSUES` and is at most 3 words. If a model is chatty, tighten the wording in the script's `EXTRA` text.
- **Skipped builds are cheap but visible.** Every non-draft PR opened anywhere in the org creates a short `NOT_BUILT` build. The job keeps the last 1000 builds / 90 days. If that's too cluttered, the topic check could move into the trigger filter (the payload includes `repository.topics`), so non-opted-in repos create no build at all.
- **`gh` on the agent.** If the `jenkinspool1` agent has no `gh`, the script downloads the latest release into `~/.local/bin` on first use.
- **Prompt injection.** PR text and code are untrusted. The prompt tells the model to treat them as data, and the job's only power is posting one comment, so the worst case is an odd comment.
