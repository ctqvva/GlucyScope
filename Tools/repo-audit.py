#!/usr/bin/env python3
"""Read-only inventory of work that could be lost during repository cleanup."""
import argparse
from pathlib import Path
import subprocess


def git(*args, cwd=None):
    result = subprocess.run(["git", *args], cwd=cwd, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(result.stderr.strip())
    return result.stdout.rstrip("\n")


def audit(base):
    root = git("rev-parse", "--show-toplevel")
    git("rev-parse", "--verify", base)
    issues = 0
    print(f"Worktrees (base: {base}; local refs only):")
    for block in git("worktree", "list", "--porcelain").split("\n\n"):
        fields = dict(line.partition(" ")[::2] for line in block.splitlines())
        path = fields.get("worktree")
        if not path:
            continue
        branch = fields.get("branch", "DETACHED").removeprefix("refs/heads/")
        print(f"  {path} [{branch}]")
        if not Path(path).is_dir():
            print("    MISSING: preserve its ref before pruning")
            issues += 1
            continue
        if "detached" in fields:
            print("    DETACHED: give work a named branch before cleanup")
            issues += 1
        status = git("status", "--short", "--untracked-files=all", cwd=path)
        if status:
            print("    UNCOMMITTED:\n" + "\n".join("      " + line for line in status.splitlines()))
            issues += 1

    print("Branches:")
    for branch in git("for-each-ref", "refs/heads", "--format=%(refname:short)", cwd=root).splitlines():
        sha = git("rev-parse", "--short", branch, cwd=root)
        local_only = int(git("rev-list", "--count", branch, "--not", "--remotes", cwd=root))
        unmerged = int(git("rev-list", "--count", f"{base}..{branch}", cwd=root))
        notes = []
        if local_only:
            notes.append(f"LOCAL ONLY: {local_only} commits")
        if unmerged:
            notes.append(f"UNMERGED: {unmerged} commits")
        print(f"  {branch} {sha}: {', '.join(notes) if notes else 'preserved on remote; included in base'}")
        issues += bool(notes)

    stashes = git("stash", "list", cwd=root)
    if stashes:
        print("Stashes (commit and push before cleanup):\n" + stashes)
        issues += 1
    print(f"{issues} items need attention." if issues else "No unpublished branch commits, dirty worktrees, or stashes found.")
    return bool(issues)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="origin/main")
    args = parser.parse_args()
    try:
        raise SystemExit(audit(args.base))
    except RuntimeError as error:
        parser.exit(2, f"repo-audit: {error}\n")
