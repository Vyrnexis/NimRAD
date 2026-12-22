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
for release tests. Linux CI runs both on the weekly schedule and manual dispatch.
The headless tests default to SDL offscreen video and software rendering.

The warning check compiles the IDE entry point with the sibling nimvcl
checkout selected by `config.nims`. The framework checks its own warnings.
The Linux file watcher suite exercises recursive inotify events by draining
dmon directly, without the IDE's safety poll.
