## AI pull request reviews

When you open a pull request, a bot can post one comment with an AI review: a short list of real problems it found (bugs, security issues, broken error handling), or one line saying it found none. It does not comment on style.

It is opt-in, per repository.

### Turn it on

Do any one of these:

- **Topic:** on the repository's main page, click the gear next to **About** and add the topic `ai-review`.
- **File:** add an empty file `.github/ai-review` to the default branch.
- **Ask:** open an issue in [cppalliance/jenkins-ci](https://github.com/cppalliance/jenkins-ci) and we'll add the repository to the list.

To turn it off, undo whichever one you used.

### When it runs

- When a pull request is opened (or marked **Ready for review**), it gets one full review.
- When you push more commits, only the new commits are reviewed, and the bot comments only if it finds a real problem in them. Clean pushes stay quiet.
- Draft PRs are skipped automatically.
- **Request a full review at any time:** add the label `ai-review` to the PR (works on drafts too, and even if the repo hasn't opted in). If the bot has write/triage access it removes the label afterward; otherwise remove and re-add the label to run another full review later.

### Good to know

- The review is advice from a language model, and it can be wrong. A human review still decides.
- The model sees the PR's title, description, diff, and the full text of the changed files. Not the rest of the repository.
- Questions or a bad review? Open an issue in [cppalliance/jenkins-ci](https://github.com/cppalliance/jenkins-ci).
