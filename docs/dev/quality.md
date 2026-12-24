# Compiler and test checks

On Linux x86-64 with Nim 2.4.4 and the project dependencies installed, run
`python3 scripts/check_warnings.py`. The compiler reads the project's strict
definitions, effects and style settings. The checker fails on compiler errors
and reports any module whose warning count increases in a category. It counts
one occurrence per file, line, column and category across compiler runs.
Moving a warning within a module or replacing one with another in the same
category can leave the count unchanged. Review the compiler output as well.

After fixing warnings, run `python3 scripts/check_warnings.py --update`,
review the diff in `scripts/warnings.txt`, and commit the reductions with
the fix. Review any compiler upgrade separately, including both the workflow
pin and the version check. Vendored sources and external dependencies are
outside the baseline.

Run `bash scripts/test.sh` for debug tests and `bash scripts/test.sh -d:release`
for release tests. `TEST_SHARD=1/4` runs one part of four, as CI does.

CI runs the debug tests on Linux and Windows for every pull request. A push to
`main` only builds and checks warnings, and a tag runs nothing, so merge a branch
that is up to date and tag what its pull request tested. The weekly run adds the
Linux release tests and macOS. To try one platform on a branch:
`gh workflow run ci.yml --ref <branch> -f platform=macos` (or `windows`, `linux`,
`all`; `-f release=true` adds the Linux release tests).

The headless tests default to SDL offscreen video and software rendering.

The warning check compiles the IDE entry point with the sibling nimvcl
checkout selected by `config.nims`. The framework checks its own warnings.
The Linux file watcher suite exercises recursive inotify events by draining
dmon directly, without the IDE's safety poll.
