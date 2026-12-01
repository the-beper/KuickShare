#!/usr/bin/env python3
"""Fail when the environment that holds the Flatpak signing key is not protected.

A job that names a missing environment makes GitHub create it without any protection, and a run that nobody approved can then
read the key. The environment release-signing must keep a required reviewer, deployments limited to selected branches and
tags, and exactly one deployment policy: the tag pattern v*. release.yml runs this in ci-gate, before the CI wait and before an
approval is asked, and again as the first step of sign-flatpak, after the approval and before the key is loaded. Any answer
that is not a clear yes fails: a missing environment, a weakened rule, an API error or an unexpected reply.

can_admins_bypass is not checked on purpose: the maintainer accepts that a repository administrator can deploy without the
reviewer.

Usage: GH_TOKEN=<token> GITHUB_REPOSITORY=<owner>/<name> python3 -I check_signing_env.py

Exit status: 0 protected; 1 missing, weakened or unreadable.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from typing import Callable

ENVIRONMENT = "release-signing"
TAG_PATTERN = "v*"
REPO_RE = re.compile(r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+")


class GitHubError(Exception):
    """gh could not answer, or answered something that is not a JSON object."""


class GitHubNotFound(GitHubError):
    """GitHub answered 404."""


class SigningEnvError(Exception):
    """The signing environment lacks a protection the release needs."""


def gh(*args: str) -> str:
    try:
        done = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=60, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise GitHubError(f"could not run the GitHub CLI: {error}") from error
    if done.returncode != 0:
        detail = (done.stderr or done.stdout or "no output").strip()[:500]
        if "HTTP 404" in detail:
            raise GitHubNotFound(f"gh api failed: {detail}")
        raise GitHubError(f"gh api failed: {detail}")
    return done.stdout


def github_json(runner: Callable[..., str], path: str, what: str) -> dict:
    """The JSON object GitHub answers for path."""
    try:
        value = json.loads(runner("api", path))
    except json.JSONDecodeError as error:
        raise GitHubError(f"GitHub returned something that is not JSON for the {what}: {error}") from error
    if not isinstance(value, dict):
        raise GitHubError(f"GitHub returned something that is not an object for the {what}")
    return value


def nonempty_list(value: object) -> bool:
    return isinstance(value, list) and bool(value)


def check(environment: dict, policies: dict) -> None:
    """Raise SigningEnvError naming every protection that is missing."""
    missing = []

    rules = environment.get("protection_rules")
    if not (isinstance(rules, list) and any(
        isinstance(rule, dict) and rule.get("type") == "required_reviewers" and nonempty_list(rule.get("reviewers"))
        for rule in rules
    )):
        missing.append("a required reviewers rule with at least one reviewer")

    selected = environment.get("deployment_branch_policy")
    if not (isinstance(selected, dict) and selected.get("protected_branches") is False and selected.get("custom_branch_policies") is True):
        missing.append("deployment_branch_policy with protected_branches false and custom_branch_policies true")

    listed = policies.get("branch_policies")
    if not (isinstance(listed, list) and len(listed) == 1 and isinstance(listed[0], dict)
            and listed[0].get("name") == TAG_PATTERN and listed[0].get("type") == "tag"):
        missing.append(f"exactly one deployment policy, the tag pattern {TAG_PATTERN}")

    if missing:
        raise SigningEnvError(f"{ENVIRONMENT} lacks " + "; ".join(missing))


def verify(repo: str, runner: Callable[..., str]) -> None:
    base = f"repos/{repo}/environments/{ENVIRONMENT}"
    environment = github_json(runner, base, "environment")
    policies = github_json(runner, f"{base}/deployment-branch-policies", "deployment branch policies")
    check(environment, policies)


def main() -> int:
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    if not REPO_RE.fullmatch(repo) or ".." in repo:
        print("check-signing-env: GITHUB_REPOSITORY must be <owner>/<name>", file=sys.stderr)
        return 1
    try:
        verify(repo, gh)
    except GitHubNotFound:
        print(f"check-signing-env: {ENVIRONMENT} or its deployment policies do not exist: create the environment as described in "
              "CONTRIBUTING.md, Signing key, Set up environment", file=sys.stderr)
        return 1
    except (GitHubError, SigningEnvError) as error:
        print(f"check-signing-env: {error}", file=sys.stderr)
        return 1
    print(f"check-signing-env: {ENVIRONMENT} has a required reviewer and deploys only from the tags {TAG_PATTERN}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
