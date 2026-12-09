## AI pull request reviews: architecture

### The idea

One Jenkins job serves a whole GitHub organization. GitHub tells Jenkins about every pull request in the organization through a single organization webhook; the job decides whether the repository has opted in, asks a language model to review the PR, and posts the answer as one PR comment.

There is nothing to set up per repository, and no GitHub Actions.

```mermaid
flowchart LR
    A[PR opened in any repo of ORG] --> B[GitHub organization webhook]
    B --> C[Jenkins: Generic Webhook Trigger<br/>filters: pull_request, opened/reopened/ready, not draft]
    C --> D[Job ai_pr_reviews<br/>REPO, PR set]
    D --> E{opted in?}
    E -- no --> F[build ends NOT_BUILT]
    E -- yes --> G[fetch PR via GitHub API]
    G --> H[LLM on RunPod<br/>OpenAI-compatible API]
    H --> I[gh pr comment]
```

### Pieces

| Piece | Where | Role |
|---|---|---|
| Organization webhook | GitHub org settings | Sends every pull request event in the org to Jenkins. One webhook covers all repos, including new ones. |
| Job `ai_pr_reviews` | Jenkins, created from `job-setup/job-templates/ai_pr_reviews_1/config.xml` | A plain Pipeline job (not multibranch). Holds the webhook trigger, its filter, and the parameters `ORG`, `REPO`, `PR`, `MODEL`. |
| Jenkinsfile | `jenkinsfiles/ai_pr_reviews_1` | Loaded from this repository at the start of each build. Holds the opt-in settings and size limits. |
| Review script | `scripts/ai_pr_review.sh` | Does the work: opt-in check, gather context, call the model, post the comment. Also runs by hand outside Jenkins. |
| Prompt | `scripts/ai_pr_review_prompt.md` | The instructions given to the model. Plain text; edit it to change what reviews look like. |
| Model | RunPod pod running vLLM, behind nginx with a bearer token | Any server with the OpenAI `/v1/chat/completions` API works (OpenRouter too). |

The existing doc-preview jobs are one multibranch job per repository, using the Remote Jenkinsfile Provider plugin. This job is different on purpose: the work is identical for every repository and needs no build, so one job with the repository as a parameter is simpler. It still reads its Jenkinsfile from this repository, through Jenkins' standard "Pipeline script from SCM" setting.

### One build, step by step

1. **Webhook.** A pull request event arrives at `/generic-webhook-trigger/invoke?token=...`. The token identifies the job. The trigger reads `repository.full_name`, `pull_request.number`, `action`, `pull_request.draft`, and the `X-GitHub-Event` header.
2. **Filter.** Only `pull_request` events with action `opened`, `reopened`, or `ready_for_review`, on non-draft PRs, start a build. Everything else (pushes, comments, the webhook's ping, new commits on a PR) is dropped without creating a build.
3. **Organization check.** The script skips repositories outside `ORG`. This is how the same job moves from the test org to production: change one parameter.
4. **Opt-in check.** The repository is reviewed if any one of these is true:
   - it has the GitHub topic `ai-review`
   - the file `.github/ai-review` exists on its default branch
   - its name matches the regex `AI_REVIEW_REPOS` in the Jenkinsfile

   Otherwise the build ends as `NOT_BUILT` with the reason in the build description.
5. **Context.** Through the GitHub API, with no checkout of the reviewed repository:
   - PR title, author, base branch, description
   - the diff (`gh pr diff`)
   - the full contents of each changed file at the PR's head commit, so the model sees the code around each change, not only the changed lines

   A size budget (`MAX_CONTEXT_CHARS`) keeps this within the model's context window. Lock files, binaries, and files over `MAX_FILE_CHARS` are sent as diff only, and the model is told which files were left out.
6. **Model.** One request to `/v1/chat/completions`: the prompt file as the system message, the context as the user message, `max_tokens` capping the reply.
7. **Comment.** The answer is posted as a new PR comment by the bot account, with a footer naming the model and commit.

### Why no checkout

The model reads code, it doesn't build or run it. The diff plus the full changed files is what a reviewer reads, and fetching them from the API is fast and needs no disk. It also keeps fork PRs safe: nothing from the PR is ever executed on Jenkins.

### Controlling the output

- **Wording and focus:** edit `scripts/ai_pr_review_prompt.md`. It currently asks for real problems only, at most 10 issues, under 500 words.
- **Hard length cap:** `MAX_TOKENS` in the Jenkinsfile.
- **Which repositories:** the three opt-in methods above.
- **When:** the trigger filter in `config.xml`.

All of it is in this repository, so changes are reviewed and versioned like any other code.
