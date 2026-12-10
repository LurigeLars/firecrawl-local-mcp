#!/usr/bin/env python3
"""Watch the reviewed upstream Firecrawl pin and propose newer stable tags.

--print-pin-env   validate upstream/firecrawl.json and print shell assignments
                  (single source of truth for the CI workflows).
--open-pr         when a newer stable tag exists, push a mechanical pin bump to
                  deps/firecrawl-<tag>, open it as a draft PR and dispatch its
                  checks. Falls back to the watch issue when the PR cannot be
                  opened. Never merges or deploys.
--sync-issue      issue-only signal (previous behaviour).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PIN_FILE = ROOT / "upstream" / "firecrawl.json"
UPSTREAM = "firecrawl/firecrawl"
ISSUE_TITLE = "Dependency watch: upstream Firecrawl release"
TAG_RE = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
BRANCH_PREFIX = "deps/firecrawl-"
# Non-workflow files that name the pin. Workflows read upstream/firecrawl.json
# instead, because GITHUB_TOKEN may not push workflow-file changes.
PIN_REFERENCES = (
    "upstream/firecrawl.json",
    "security/dependency-pins.test.mjs",
    "security/Dockerfile.playwright-security",
    "security/firecrawl-api-runtime-hotfix.Dockerfile",
)
# Checks to run on the candidate: GITHUB_TOKEN-created PRs do not trigger
# pull_request workflows, so they are dispatched on the branch explicitly.
CANDIDATE_CHECKS = (
    "fork-ci.yml",
    "firecrawl-api-go-smoke.yml",
    "firecrawl-playwright-security-smoke.yml",
)


def token() -> str:
    return os.environ.get("GITHUB_TOKEN", "").strip()


def github_json(path: str, *, method: str = "GET", body: dict | None = None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "firecrawl-local-dependency-watch",
        "X-GitHub-Api-Version": "2022-11-28",
    }
    if token():
        headers["Authorization"] = f"Bearer {token()}"
    req = urllib.request.Request(
        f"https://api.github.com{path}", data=data, method=method, headers=headers
    )
    with urllib.request.urlopen(req, timeout=20) as response:
        raw = response.read()
        return json.loads(raw) if raw else None


def semver(tag: str) -> tuple[int, int, int]:
    match = TAG_RE.fullmatch(tag)
    if not match:
        raise ValueError(f"not a stable Firecrawl tag: {tag}")
    return tuple(int(part) for part in match.groups())


def read_pin() -> dict[str, str]:
    pin = json.loads(PIN_FILE.read_text(encoding="utf-8"))
    repository = str(pin.get("repository") or "")
    tag = str(pin.get("tag") or "")
    commit = str(pin.get("commit") or "")
    if repository != UPSTREAM:
        raise RuntimeError("Unexpected upstream repository in pin file")
    semver(tag)
    if not SHA_RE.fullmatch(commit):
        raise RuntimeError("Invalid upstream commit pin")
    return {"repository": repository, "tag": tag, "commit": commit}


def latest_tag(repository: str) -> tuple[str, str, str]:
    tags = github_json(f"/repos/{repository}/tags?per_page=100")
    candidates = []
    for item in tags:
        tag = str(item.get("name") or "")
        sha = str((item.get("commit") or {}).get("sha") or "")
        if TAG_RE.fullmatch(tag) and SHA_RE.fullmatch(sha):
            candidates.append((semver(tag), tag, sha))
    if not candidates:
        raise RuntimeError("No stable Firecrawl semver tags found")
    _, tag, sha = max(candidates)
    return tag, sha, f"https://github.com/{repository}/releases/tag/{tag}"


def find_issue(repository: str) -> dict | None:
    # Oldest first and paged: the list also holds PRs, so one page of the
    # newest items no longer reaches the long-lived watch issue.
    page = 1
    while True:
        issues = github_json(
            f"/repos/{repository}/issues?state=all&sort=created&direction=asc"
            f"&per_page=100&page={page}"
        )
        for issue in issues:
            if "pull_request" not in issue and issue.get("title") == ISSUE_TITLE:
                return issue
        if len(issues) < 100:
            return None
        page += 1


def sync_issue(repository: str, *, current: str, latest: str, url: str, extra: str = "") -> None:
    issue = find_issue(repository)
    outdated = semver(latest) > semver(current)
    body = (
        "A newer stable upstream Firecrawl tag is available.\n\n"
        f"- reviewed wrapper pin: `{current}`\n"
        f"- latest stable upstream tag: `{latest}`\n"
        f"- upstream: {url}\n\n"
        "Signal only: promotion requires the wrapper's candidate scan, security "
        "gate and regression tests. This watcher never deploys or merges."
        + extra
    )
    if outdated:
        if issue is None:
            github_json(
                f"/repos/{repository}/issues",
                method="POST",
                body={"title": ISSUE_TITLE, "body": body},
            )
        else:
            github_json(
                f"/repos/{repository}/issues/{issue['number']}",
                method="PATCH",
                body={"body": body, "state": "open"},
            )
    elif issue is not None and issue.get("state") == "open":
        github_json(
            f"/repos/{repository}/issues/{issue['number']}",
            method="PATCH",
            body={"body": body + "\n\nStatus: reviewed pin is current.", "state": "closed"},
        )


def close_issue_for_pr(repository: str, pr_url: str) -> None:
    issue = find_issue(repository)
    if issue is None or issue.get("state") != "open":
        return
    github_json(
        f"/repos/{repository}/issues/{issue['number']}/comments",
        method="POST",
        body={"body": f"Tracked by the draft candidate PR {pr_url}; that PR is now the update signal."},
    )
    github_json(
        f"/repos/{repository}/issues/{issue['number']}",
        method="PATCH",
        body={"state": "closed", "state_reason": "not_planned"},
    )


def bump_files(root: Path, *, old_tag: str, old_commit: str, new_tag: str, new_commit: str) -> list[str]:
    changed = []
    for rel in PIN_REFERENCES:
        path = root / rel
        text = path.read_text(encoding="utf-8")
        updated = text.replace(old_commit, new_commit).replace(old_tag, new_tag)
        if updated != text:
            path.write_text(updated, encoding="utf-8")
            changed.append(rel)
    if "upstream/firecrawl.json" not in changed:
        raise RuntimeError("Pin file was not updated")
    return changed


def git(*args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=ROOT, check=True, text=True, capture_output=True
    ).stdout.strip()


def open_bot_prs(repository: str) -> list[dict]:
    pulls = github_json(f"/repos/{repository}/pulls?state=open&per_page=100")
    return [
        pr
        for pr in pulls
        if pr["head"]["ref"].startswith(BRANCH_PREFIX)
        and pr["head"]["repo"]
        and pr["head"]["repo"]["full_name"] == repository
    ]


def dispatch_checks(repository: str, branch: str) -> None:
    for workflow in CANDIDATE_CHECKS:
        try:
            github_json(
                f"/repos/{repository}/actions/workflows/{workflow}/dispatches",
                method="POST",
                body={"ref": branch},
            )
        except urllib.error.HTTPError as exc:
            print(f"::warning::Could not dispatch {workflow}: HTTP {exc.code}")


def approve_pr_runs(repository: str, head_sha: str, *, attempts: int = 9) -> bool:
    """Approve the PR's own pull_request runs, which GitHub holds as
    action_required for PRs opened by GITHUB_TOKEN. The head holds only this
    workflow's pin bump; the workflows themselves are unchanged from main."""
    for _ in range(attempts):
        time.sleep(10)
        runs = github_json(
            f"/repos/{repository}/actions/runs?head_sha={head_sha}&event=pull_request&per_page=100"
        )["workflow_runs"]
        pending = [run for run in runs if run.get("conclusion") == "action_required"]
        if not pending:
            if runs:
                return True  # already running without approval
            continue
        try:
            for run in pending:
                github_json(f"/repos/{repository}/actions/runs/{run['id']}/approve", method="POST", body={})
        except urllib.error.HTTPError as exc:
            print(f"::warning::Could not approve PR checks (HTTP {exc.code}); dispatching instead")
            return False
        print(f"Approved {len(pending)} pull_request runs")
        return True
    print("::warning::No pull_request runs appeared; dispatching checks instead")
    return False


def pr_body(pin: dict, latest: str, sha: str, url: str, changed: list[str]) -> str:
    files = "\n".join(f"- `{rel}`" for rel in changed)
    return (
        f"Mechanical candidate: upstream Firecrawl `{pin['tag']}` → `{latest}` (`{sha}`).\n\n"
        f"- Release: {url}\n"
        f"- Upstream changes: https://github.com/{UPSTREAM}/compare/{pin['tag']}...{latest}\n\n"
        f"Changed pin references:\n{files}\n\n"
        "Opened by the upstream watch so a new release is not missed. Red checks are "
        "expected when upstream changed its Dockerfiles, Go library or native build: "
        "the wrapper's hotfix Dockerfiles then need manual reconciliation on this branch.\n\n"
        "Draft and never merged automatically: this brings in new external code. "
        "Promotion still needs review of the upstream changes, the candidate image scan, "
        "and the opt-in `rust-browser-integration` label run before any merge or deployment.\n\n"
        "GitHub holds pull_request checks of GITHUB_TOKEN PRs for approval; the "
        "watch approves them (or dispatches "
        + ", ".join(f"`{name}`" for name in CANDIDATE_CHECKS)
        + " when it cannot)."
    )


def open_pr(repository: str, pin: dict, latest: str, sha: str, url: str) -> int:
    branch = f"{BRANCH_PREFIX}{latest}"
    existing = open_bot_prs(repository)
    current = next((pr for pr in existing if pr["head"]["ref"] == branch), None)
    for pr in existing:
        if pr is current:
            continue
        note = f"Superseded by upstream `{latest}`."
        github_json(f"/repos/{repository}/issues/{pr['number']}/comments", method="POST", body={"body": note})
        # The branch is kept: it may hold manual reconciliation work.
        github_json(f"/repos/{repository}/pulls/{pr['number']}", method="PATCH", body={"state": "closed"})
    if current is not None:
        print(f"Candidate PR already open: {current['html_url']}")
        close_issue_for_pr(repository, current["html_url"])
        return 0
    owner = repository.split("/")[0]
    declined = github_json(f"/repos/{repository}/pulls?state=closed&head={owner}:{branch}&per_page=1")
    if declined:
        # A closed candidate for this tag was a decision; wait for the next tag.
        print(f"Candidate for {latest} was closed in {declined[0]['html_url']}; not reopening.")
        return 0

    changed = bump_files(ROOT, old_tag=pin["tag"], old_commit=pin["commit"], new_tag=latest, new_commit=sha)
    git("config", "user.name", "github-actions[bot]")
    git("config", "user.email", "41898282+github-actions[bot]@users.noreply.github.com")
    git("checkout", "-B", branch)
    git("add", *changed)
    git("commit", "-m", f"deps: candidate upstream Firecrawl {latest}")
    git("push", "--force", "origin", f"HEAD:refs/heads/{branch}")

    head_sha = git("rev-parse", "HEAD")

    base = github_json(f"/repos/{repository}")["default_branch"]
    try:
        pr = github_json(
            f"/repos/{repository}/pulls",
            method="POST",
            body={
                "title": f"deps: candidate upstream Firecrawl {latest}",
                "head": branch,
                "base": base,
                "draft": True,
                "body": pr_body(pin, latest, sha, url, changed),
            },
        )
    except urllib.error.HTTPError as exc:
        dispatch_checks(repository, branch)
        compare = f"https://github.com/{repository}/compare/{base}...{branch}"
        sync_issue(
            repository,
            current=pin["tag"],
            latest=latest,
            url=url,
            extra=f"\n\nCandidate branch with checks: {compare}",
        )
        print(
            f"::error::Candidate branch {branch} is pushed and its checks are dispatched, but the "
            f"draft PR could not be opened (HTTP {exc.code}). If GitHub Actions may not create pull "
            "requests, enable Settings > Actions > General > 'Allow GitHub Actions to create and "
            f"approve pull requests', or open it from {compare}"
        )
        return 1
    print(f"Opened {pr['html_url']}")
    if not approve_pr_runs(repository, head_sha):
        dispatch_checks(repository, branch)
    close_issue_for_pr(repository, pr["html_url"])
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--print-pin-env", action="store_true")
    mode.add_argument("--sync-issue", action="store_true")
    mode.add_argument("--open-pr", action="store_true")
    args = parser.parse_args()

    pin = read_pin()
    if args.print_pin_env:
        print(f"FIRECRAWL_TAG={pin['tag']}")
        print(f"FIRECRAWL_COMMIT={pin['commit']}")
        return 0

    latest, sha, url = latest_tag(pin["repository"])
    outdated = semver(latest) > semver(pin["tag"])
    print(
        json.dumps(
            {
                "repository": pin["repository"],
                "current": pin["tag"],
                "commit": pin["commit"],
                "latest": latest,
                "latest_commit": sha,
                "outdated": outdated,
                "latest_url": url,
            },
            indent=2,
            sort_keys=True,
        )
    )

    if args.sync_issue or args.open_pr:
        wrapper_repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
        if not wrapper_repo or not token():
            raise RuntimeError("GITHUB_REPOSITORY and GITHUB_TOKEN are required")
        if args.open_pr and outdated:
            return open_pr(wrapper_repo, pin, latest, sha, url)
        sync_issue(wrapper_repo, current=pin["tag"], latest=latest, url=url)
    return 0


if __name__ == "__main__":
    sys.exit(main())
