---
name: agent-review
description: Work with agent-review.nvim, the Neovim plugin the user reviews your changes in. Use it to show the user what you changed (open the side-by-side review at a file and line), to see which file and line the user is looking at in the review, and whenever you receive files from it — a `.git/agent-review/base-<sha>/…` mention (old code the user selected) or a `threads/pr-<n>-….md` mention (a GitHub PR review comment to address).
---

# agent-review.nvim

The user reviews code in Neovim with agent-review.nvim: a tab with the old version (BASE, left) next to the current one (WORKING, right), a file tree, and GitHub PR review. You can drive that review in the user's running Neovim and read what they are looking at.

## The helper script

Run `scripts/agent-review-nvim` from this skill's base directory. Run it from inside the repository you are working on: paths and the repository are taken from your current directory. It prints one line of JSON and exits 1 when `"ok"` is false (the reason is in `"error"`).

| Command | What it does |
| --- | --- |
| `status` (default) | What is open: `open`, `root`, `mode` (`working` = uncommitted changes, `branch` = the whole branch, `rev`), `base`, `current` `{path, line, side}` (`side` is `work` or `base`), `files` `[{path, status, viewed}]`, `pr` `{number, title, url, head, base}` |
| `open [<path>[:<line>]] [--base <rev>]` | Open the review of the uncommitted changes (or against `<rev>`), or move to that file and line in the review that is already open. Focuses the WORKING side. |
| `branch [<path>[:<line>]] [--base <branch>]` | Same, but for everything the branch changed since it left `<branch>` (detected when omitted). Use it after you have committed. |
| `refresh` | Re-read the changes. The plugin normally notices file changes by itself, so this is rarely needed. |
| `close` | Close the review. |
| `servers` | List the Neovim servers the script can see. |

```sh
scripts/agent-review-nvim open src/app.go:42
scripts/agent-review-nvim status
```

Paths can be relative to your current directory or absolute, and must be inside the repository. If you have no uncommitted changes left, `open` falls back to the branch review by itself.

It finds Neovim through `$AGENT_REVIEW_NVIM`, then `$NVIM` (set when you run in Neovim's terminal, e.g. through claudecode.nvim), then a running Neovim whose current directory is this repository. If it cannot find one, tell the user and ask for the address (`:echo v:servername` in Neovim) to pass as `AGENT_REVIEW_NVIM`. Do not start a Neovim yourself.

## When to use it

- **Showing your work.** When you finish changes the user is going to review, or they ask to see them, `open` at the most important change. Mention the other key places as `path:line` in your reply.
- **"This", "here", "the line I'm on".** Run `status` and read `current`. If `side` is `base`, the line number is in the old version of the file, not in the working tree.
- **Before editing a file the user may be reading.** `status` tells you which file is on screen. Editing it is fine (the review updates itself), but say so.

`open`, `branch` and `close` move the user's focus to the review tab. Don't call them in the middle of a task, or more than once per hand-off, unless the user asked. `status` changes nothing and is always safe.

## Files the review sends you

- **`<repo>/.git/agent-review/base-<sha>/<path>` with a line range:** the user selected these lines on the BASE (old) side and sent them with `<C-l>`. It is a read-only snapshot of `<path>` at commit `<sha>`, and the line numbers refer to that snapshot. To change anything, edit `<repo>/<path>` in the working tree, never the snapshot.
- **`…/agent-review/<host>/<owner>/<repo>/threads/pr-<n>-<id>.md` together with a code file:** a GitHub pull request review thread the user wants you to address. Read the markdown first. It says which file and lines the comment is about, and where to make the change:
  - If the PR branch is checked out in one of the user's worktrees, the note names it and the code mention points there. Make the change in that worktree.
  - Otherwise the code mention points into agent-review's own read-only copy of the PR (under its state directory, usually `~/.local/state/agent-review/`). Do not edit that copy: the plugin owns it and it is not the user's branch. Tell the user, and ask before checking the branch out anywhere.
  - "on lines the PR removed" means the comment is about the old code; only the file is mentioned, without line numbers.
  - "on the whole file" means a file-level comment.

  After the fix, summarize what you changed for that comment. Replies and resolving go through the user's review in Neovim; do not post to GitHub yourself unless asked.
