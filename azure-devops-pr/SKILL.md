---
name: azure-devops-pr
description: Use when the user asks to open / create an Azure DevOps pull request for the current branch — runs a deterministic PowerShell script that talks to the REST API directly, detecting the source branch and repository from git, handling UTF-8 (Swedish å/ä/ö) and multi-line descriptions, refusing unpushed branches, and reusing the same .azuredevops.json as the work-item skill
---

# Azure DevOps Pull Request (create)

## When to use

The user wants to open a pull request for the work on the current branch, merging it into
the branch it should integrate with (e.g. `main-api` or `dev`). The script hits the REST API
directly — immune to the `az` CLI's known failures (multi-line/Swedish-character mangling) —
and adds PR-specific safety: it refuses to open a PR for a branch that isn't pushed, and
returns an existing active PR instead of erroring if one already exists.

This is the sibling of `azure-devops-workitem` and shares the same `.azuredevops.json`.

## Prerequisites

1. A `.azuredevops.json` in the repo root (or any ancestor). The same file the work-item
   skill uses; PR creation reads `org`, `project`, `patEnvVar`, and two **optional** keys:
   ```json
   {
     "org": "https://dev.azure.com/<your-org>",
     "project": "<your project>",
     "patEnvVar": "AZURE_DEVOPS_PRECIO_PAT",
     "defaultTargetBranch": "main-api",
     "repository": ""
   }
   ```
   - `defaultTargetBranch` — the branch PRs target unless `-TargetBranch` is passed.
   - `repository` — only needed if the repo name can't be parsed from the `origin` remote
     (leave `""` / omit to auto-detect). The file holds **no secret**; safe to commit.
2. The PAT in the env var named by `patEnvVar`, with **Code (read & write)** scope (Work
   Items read/write too if you link work items):
   ```powershell
   $env:AZURE_DEVOPS_PRECIO_PAT = '<personal access token>'
   ```
3. **The source branch must already be pushed.** The script refuses to create a PR for a
   branch missing from the remote or behind it — push first (`git push -u origin <branch>`).

## How to call

**Always run with `-DryRun` first** to inspect the exact request, then re-run without it to
send. The script is at `$env:USERPROFILE/.claude/skills/azure-devops-pr/azdo-pr.ps1`.

```powershell
$script = "$env:USERPROFILE/.claude/skills/azure-devops-pr/azdo-pr.ps1"

# Preview a PR for the current branch -> target from config (offline; no remote calls)
& $script -Title "..." -Description "<multi-line description>" -DryRun

# Create it (target = defaultTargetBranch from config)
& $script -Title "..." -Description "..."

# Override the target, open as draft, and link two work items
& $script -Title "..." -Description "..." -TargetBranch dev -Draft -WorkItems 3177,3185
```

### Parameters

| Parameter | Notes |
|-----------|-------|
| `-Title` | **Required.** PR title. |
| `-Description` | **Required.** PR description (plain text or markdown; multi-line ok). |
| `-TargetBranch` | Branch to merge into. Defaults to `defaultTargetBranch` from config. |
| `-SourceBranch` | Defaults to the current git branch (`git rev-parse --abbrev-ref HEAD`). |
| `-Repository` | Defaults to the repo parsed from the `origin` remote, then config `repository`. |
| `-WorkItems` | One or more work-item ids to link (e.g. `-WorkItems 123,456`). Best-effort. |
| `-Draft` | Create the PR as a draft. |
| `-Org` / `-Project` / `-PatEnvVar` | Override config when needed. |
| `-Remote` | Git remote to check/parse. Defaults to `origin`. |
| `-ConfigPath` | Explicit config path. Defaults to searching the current dir upward. |
| `-DryRun` | Build and print the request (URL + JSON body, PAT redacted) without sending. |

### Behavior notes

- **Empty string means "not provided."** `-Title`/`-Description` are required and rejected if
  empty. Source/target/repository fall back to their detected/config defaults when omitted.
- **Source must differ from target** — the script errors if they're equal (e.g. you're on the
  target branch).
- **Unpushed / stale branch is a hard error.** The script compares the remote head of the
  source branch (`git ls-remote`) to your local `HEAD`; if the branch is missing on the remote
  or behind local, it stops and tells you to push. It does **not** push for you.
- **Existing PR is returned, not duplicated.** If an active PR already exists for the same
  source → target, the script warns, prints that PR's url, and returns it (`existing = $true`).
- **`-DryRun` is offline.** It resolves the branch/repo locally and prints the plan, but skips
  the push and existing-PR remote checks and sends nothing.
- **Work-item links are best-effort.** They're added as `ArtifactLink` relations on each work
  item after the PR is created; a failed link only warns — it never fails an already-created PR.
- **After a successful create**, the script re-fetches the PR to verify, prints
  `PR <id> : <url>`, and returns an object with `id`, `url`, `title`, `source`, `target`,
  `isDraft`, `status`.
- **UTF-8 is sent as raw bytes** (no BOM), so Swedish characters survive end to end.

## Files

- `azdo-pr.ps1` — the worker.
- `azdo-pr.Tests.ps1` — Pester 5 unit tests (no live API). Run from the skill directory:
  `Invoke-Pester`.
- `.azuredevops.sample.json` — config template (shared shape with the work-item skill).
