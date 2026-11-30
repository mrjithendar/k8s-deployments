#!/usr/bin/env python3
"""Checks ci-access.yml and prints it as JSON, for .github/workflows/contabo-k3s-ci-access.yml.

    python contabo-k3s/ci-access-config.py contabo-k3s/ci-access.yml <owner> > ci-access.json

<owner> is the GitHub organization the workflow runs in: the GitHub App token it writes with covers that owner's
repositories only. Errors go to stderr as GitHub annotations, and the exit status is 1.
"""
import json
import re
import sys

import yaml

DNS_LABEL = r"[a-z0-9]([-a-z0-9]*[a-z0-9])?"
# Written by the workflow itself, or reserved by GitHub.
RESERVED = ("CONTABO_K3S_SSH_KEY", "CONTABO_K3S_SSH_HOST", "CONTABO_K3S_CA_DATA")


def problems(config, owner):
    repos = config.get("repositories") if isinstance(config, dict) else None
    if not isinstance(repos, dict) or not repos:
        yield "no repositories"
        return
    for repo, spec in repos.items():
        spec = spec or {}
        if not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9._-]+", repo) or repo.split("/")[0].lower() != owner.lower():
            yield f"{repo}: not a repository of {owner}"
        if not isinstance(spec, dict):
            yield f"{repo}: not a mapping"
            continue
        unknown = sorted(set(spec) - {"rbac", "tokens", "environment"})
        if unknown:
            yield f"{repo}: unknown keys {unknown}"
        for path in spec.get("rbac") or []:
            if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._/-]*", str(path)) or ".." in str(path):
                yield f"{repo}: not a file path: {path}"
        tokens = spec.get("tokens") or {}
        if not isinstance(tokens, dict) or not tokens:
            yield f"{repo}: no tokens"
            continue
        for name, account in tokens.items():
            if not re.fullmatch(r"[A-Z][A-Z0-9_]*", str(name)) or str(name).startswith("GITHUB_") or name in RESERVED:
                yield f"{repo}: not a usable secret name: {name}"
            if not re.fullmatch(f"{DNS_LABEL}/{DNS_LABEL}", str(account)):
                yield f"{repo}: {name} is not <namespace>/<ServiceAccount>: {account}"
        environment = spec.get("environment")
        if environment is not None and not re.fullmatch(r"[A-Za-z0-9._-]+", str(environment)):
            yield f"{repo}: not an environment name: {environment}"


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    path, owner = sys.argv[1], sys.argv[2]
    with open(path, encoding="utf-8") as f:
        config = yaml.safe_load(f) or {}
    errors = list(problems(config, owner))
    for error in errors:
        print(f"::error file={path}::{error}", file=sys.stderr)
    if errors:
        sys.exit(1)
    json.dump(config, sys.stdout)


if __name__ == "__main__":
    main()
