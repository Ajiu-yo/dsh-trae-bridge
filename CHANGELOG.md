# Changelog

## 1.0.1 — 2026-12-05

- Fix `EA_PS_FAILED: "true"`: PowerShell's `-or` returns a boolean (unlike JS), so the
  paste-verification error was always reported as `true`. Failures now return the last
  screenshot as evidence.
- Calibration point self-heals: try the stored point first, then scan four points inside
  the composer rectangle; save whichever verifies.

## 1.0.0 — 2026-12-05

- Minimal rewrite: 4 tools (`status / submit / wait / diff`), one PowerShell automation
  script, one composer switch, one runtime skill.
- Removed the multi-agent registry, onboarding flow, floating HUD, resident controller,
  and dev buttons.
- First verified end-to-end delegation: submit → file on disk in 3 s, `wait` settled in
  11.4 s, acceptance by file content and only-one-file-changed.

## Earlier iterations (removed in the rewrite)

0.1–0.9 added a multi-IDE registry, first-run onboarding, an agent picker, a progress
HUD, a fuzzy name matcher, and a resident PowerShell controller. They were removed
because the core success rate had never been measured and the presentation layer kept
growing; the postmortem in `docs/` records what was learned.