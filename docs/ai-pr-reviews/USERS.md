## AI pull request reviews

When you open a pull request, a bot can post one comment with an AI review: a short list of real problems it found (bugs, security issues, broken error handling), or one line saying it found none. It does not comment on style.

It is opt-in, per repository.

### Turn it on

Do any one of these:

- **Topic:** on the repository's main page, click the gear next to **About** and add the topic `ai-review`.
- **File:** add `.github/ai-review`, `.github/ai-review.md`, or `ai-review.md` to the default branch (empty, or containing repository-specific review guidelines — see below).
- **Ask:** open an issue in [cppalliance/jenkins-ci](https://github.com/cppalliance/jenkins-ci) and we'll add the repository to the list.

To turn it off, undo whichever one you used.

### Giving feedback or custom rules

- **On a single PR:** write a normal comment in the PR explaining why a point is intentional or a false positive. Typing a comment does not trigger a run on its own, so there is no back-and-forth chatter — if more commits are pushed later (or you add the `ai-review` label to re-run), the bot reads comments from maintainers, collaborators, and the PR author and avoids repeating dismissed points.
- **Across the whole repository:** put plain-English notes in `.github/ai-review`, `.github/ai-review.md`, or `ai-review.md` on the default branch (for example, *"C++20 standalone without Boost headers"* or *"`detail::frame_pool` is single-threaded; do not flag missing locks"*). Those notes are included on every review in that repository, even if you opted in via the `ai-review` topic.

### When it runs

- When a pull request is opened (or marked **Ready for review**), it gets one full review.
- When you push more commits, only the new commits are reviewed, and the bot comments only if it finds a real problem in them. Clean pushes stay quiet.
- Draft PRs are skipped automatically.
- **Request a full review at any time:** add the label `ai-review` to the PR (works on drafts too, and even if the repo hasn't opted in). If the bot has write/triage access it removes the label afterward; otherwise remove and re-add the label to run another full review later.

### Good to know

- The review is advice from a language model, and it can be wrong. A human review still decides.
- The model sees the PR's title, description, diff, and the full text of the changed files. Not the rest of the repository.
- Questions or a bad review? Open an issue in [cppalliance/jenkins-ci](https://github.com/cppalliance/jenkins-ci).

### Other organizations or accounts

Repositories outside `cppalliance` need an administrator to enable your GitHub account or organization first, and give you a webhook URL in the format:

```text
https://jenkins.cppalliance.org:8443/ai-review-webhook?key=<your_key>
```

Once you have that URL:

1. **Open webhook settings** on GitHub and click **Add webhook**:
   - **Single repository** (personal account or one repo): `https://github.com/<account>/<repo>/settings/hooks` (for example `https://github.com/acme_corp/my-library/settings/hooks`)
   - **Whole GitHub organization:** `https://github.com/organizations/<org>/settings/hooks` (for example `https://github.com/organizations/acme_corp/settings/hooks`)
2. **Fill in the webhook form:**
   - **Payload URL:** paste your `https://jenkins.cppalliance.org:8443/ai-review-webhook?key=...` URL.
   - **Content type:** select **`application/json`** *(important — the default `application/x-www-form-urlencoded` will not work)*.
   - **Secret:** leave blank (the `key` in the URL authenticates the request).
   - **SSL verification:** leave **Enable SSL verification** selected.
   - **Which events would you like to trigger this webhook?** select **Let me select individual events**, uncheck **Pushes**, and check **Pull requests** (only **Pull requests** should be checked).
   - Leave **Active** checked and click **Add webhook**.
3. **Add the `ai-review` topic to each repository you want reviewed:** on the repository's main page (for example `https://github.com/acme_corp/my-library`), click the gear icon next to **About** (top right), type **`ai-review`** into **Topics**, and click **Save changes**.
4. **Private repositories only:** go to `Settings → Collaborators` (`https://github.com/<account>/<repo>/settings/access`) and invite the review bot account with **Read** access so it can read PRs and post comments.

