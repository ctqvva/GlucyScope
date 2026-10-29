# Development and preservation

Before starting work or cleaning up branches, run:

```sh
python3 Tools/repo-audit.py
git fetch origin
gh pr list --state open
```

The audit uses local Git refs and never changes or deletes files. Fetch
first when you need a current comparison with GitHub. It reports dirty or
missing worktrees, detached checkouts, stashes, branches with commits absent
from every remote-tracking branch, and branches not yet included in
`origin/main`. An open PR can legitimately appear as unmerged.

Commit before pausing or handing off work. A branch name without a commit
does not preserve edits. Push the branch before removing its worktree.
Never place the only copy under a temporary directory or build output.

For stacked PRs, merge bottom to top with merge commits, retargeting the
next PR to `main` after each merge. This preserves ancestry, so each next
diff stays reviewable. Check reviews and validation before merging.

Remove a branch only after its tip is included in `origin/main`, or after
preserving it under an explicitly named archive tag that has been pushed.
Do not remove app-owned `refs/t3/` checkpoints. Avoid force-pushes, hard
resets, `git clean`, and deleting worktrees as routine cleanup.

## ICE interop

```sh
JUGGLUCONG_SRC=/path/to/JugglucoNG OUT="$PWD/.build/ngpeer" Tools/interop/build.sh
NGPEER="$PWD/.build/ngpeer/ngpeer" NGPEER_BIND=127.0.0.1 swift test
```

This needs CMake and a C++ compiler for the optional test peer; the app
itself remains dependency-free. The peer uses JugglucoNG's vendored libjuice
and datagram header. Test signaling restores the real CRLF SDP format.
The test covers ICE, START, ASK, DATA, and acknowledgements on loopback.
It does not prove a physical phone connection, public rendezvous operation,
or a TURN relay across networks.

In restricted environments, SwiftPM may need a writable module cache and
permission to run its manifest sandbox or bind loopback sockets. Keep that
environment failure distinct from a compiler or regression failure.
