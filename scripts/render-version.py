#!/usr/bin/env python3
"""Render gitops/apps/orders-api/rollout.yaml for a given release.

The image is the same binary for every version on purpose, pinned to an
immutable sha-<commit> tag that this script never touches. What changes is the
APP_VERSION/FAIL_RATE env vars: the pod template changes, so the ReplicaSet
hash changes and Argo Rollouts sees a new revision, and the canary can be made
to misbehave deterministically, without rebuilding anything.

(orders-gitops also rewrote the image tag to v1/v2/v3, locally built tags that
GHCR does not have. Dropped in phase 2.)

Usage: render-version.py <app_version> <fail_rate> [path-to-rollout.yaml]
Prints the rendered manifest on stdout.
"""
import re
import sys

app_version, fail_rate = sys.argv[1], sys.argv[2]
path = sys.argv[3] if len(sys.argv) > 3 else "gitops/apps/orders-api/rollout.yaml"

with open(path, encoding="utf-8") as fh:
    text = fh.read()


def set_env(doc: str, name: str, value: str) -> str:
    pattern = rf"(?m)^(\s*- name: {name}\n\s*value: )\"[^\"]*\"$"
    new_doc, count = re.subn(pattern, rf'\g<1>"{value}"', doc)
    if count != 1:
        raise SystemExit(f"expected exactly one '{name}' env var, found {count}")
    return new_doc


text = set_env(text, "APP_VERSION", app_version)
text = set_env(text, "FAIL_RATE", fail_rate)

sys.stdout.write(text)
