## Summary
<!-- Briefly describe what this PR changes and why. -->

## Verification
- [ ] `bash -n kiosk-monitor.sh kiosk-monitor.conf.sample kiosk-monitor.bash-completion tests/*.sh`
- [ ] `shellcheck -x -S warning kiosk-monitor.sh kiosk-monitor.bash-completion tests/*.sh`
- [ ] `./tests/run.sh` passes locally
- [ ] Docs (`README.md`, `kiosk-monitor.conf.sample`, `CHANGELOG.md`) updated if user-facing behaviour changed
