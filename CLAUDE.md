@AGENTS.md

## Claude Code notes

- To add a module, use the `new-module` skill in `.claude/skills/`.
- Never commit `Config/Local.xcconfig`, `Vendor/` or anything under `build.noindex/`.
- The app may already be running from `/Applications` (installed with `make install`); the
  Debug build uses the same socket path, so quit one before testing Claude Code hooks with the
  other.
