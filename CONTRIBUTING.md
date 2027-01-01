# Contributing

Thanks for your interest in improving kiosk-monitor.

## How to Contribute

1. Fork the repo and create a topic branch.
2. Keep PRs small and focused; one change per PR.
3. Run local checks before pushing:
   - `bash -n kiosk-monitor.sh kiosk-monitor.conf.sample kiosk-monitor.bash-completion contrib/*.sh tests/*.sh` — syntax
   - `shellcheck -x -S warning kiosk-monitor.sh kiosk-monitor.bash-completion contrib/*.sh tests/*.sh` — lint (zero findings expected at warning+ level)
   - `./tests/run.sh` — bash test harness (all offline; requires `python3`)
4. Keep docs (`README.md`, `kiosk-monitor.conf.sample`, `docs/`, `CHANGELOG.md`) in sync with behaviour visible to users.
5. GitHub Actions runs the same checks (plus embedded Python syntax validation); ensure they pass before requesting review.

## Test harness

The `tests/` directory contains a minimal bash test harness — pure bash,
no BATS / pytest / external runners, and zero live network dependencies. Two patterns:

- **Pure-function tests** extract individual helpers from
  `kiosk-monitor.sh` via `load_function NAME` and call them in the test
  shell. The script's main flow never runs.
- **Integration tests** invoke the script as a subprocess via
  `run_kiosk ...` and inspect captured stdout/stderr/exit.

Add a new test by creating `tests/test_<area>.sh` (`chmod +x`), sourcing
`tests/lib.sh`, and using the `assert_*` helpers. Each test file
prints a per-file summary and exits non-zero on first failure;
`tests/run.sh` aggregates per-file results across the whole directory.

```bash
./tests/run.sh                       # all tests, summary-only
VERBOSE=1 ./tests/run.sh             # show every PASS line
./tests/run.sh test_url_*.sh         # subset (passes globs through)
```

Verified on macOS arm64 (workstation) and Raspberry Pi 5 aarch64 / Raspberry Pi OS trixie (production target): 21 test files, 1,458 assertions as of v6.19.0.

## Reporting Issues & Discussions

- **Bugs / feature requests**: Open an issue using the issue templates (include `kiosk-monitor --version`, `sudo kiosk-monitor --doctor`, and `kiosk-monitor --status`).
- **Setup questions & Show-and-Tell**: Start a thread in [GitHub Discussions](https://github.com/extremeshok/kiosk-monitor/discussions).

## Security

Please do not file public issues for vulnerabilities. See `SECURITY.md`.
