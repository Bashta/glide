## What this changes

<!-- One or two sentences. Link the issue it fixes, if any: Fixes #123 -->

## Why

## How it was tested

<!-- Unit tests added or changed, and for app-side changes what you tried in the running app
(macOS version, provider and model, app you controlled). -->

## Checklist

- [ ] `swift build` succeeds with no new warnings
- [ ] `swift test` passes
- [ ] New FreefallCore behavior has tests; tests make no network calls and contain no real keys
- [ ] No API key, token or personal data is printed, logged, committed or visible in screenshots
- [ ] Safety behavior (confirmations, risk gate, password fields) is unchanged, or the change is explained above
- [ ] README, `docs/` and `CHANGELOG.md` are updated where users or contributors would notice
