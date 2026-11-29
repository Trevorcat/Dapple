# Editor composition transition implementation

- [x] Inspect screenshot, layout solver, toolbar/menu, and existing spring transitions; identify the root causes.
- [x] Record the owner's explicit layout and animation requirements.
- [x] Add failing behavior regressions before implementation.
- [x] Anchor more menu to its button and keep it safe-area bounded.
- [x] Reserve chrome space for the fitted photo; use horizontal strength/full-width pad in portrait controls.
- [x] Animate corresponding surfaces continuously between composition layouts, including interruption.
- [x] Run focused and full appropriate tests, static analysis, and ARM64 build.
- [x] Update Dapple Dev and verify actual phone UI without changing owner photo contents.

## Verification evidence

- New regressions: 15 cases, initial red failures observed before implementation; anchor, actual fitted frame, portrait pad, shared elements, interrupt/reverse, strip manipulation, and reduced motion covered.
- Full Flutter suite: 1032 passed, 1 skipped, heavy-tag tests excluded; final log tools/_dl/editor-refinement-final-tests.log.
- Static analysis: no issues. ARM64 debug APK built and Dapple Dev updated with data retained.
- Find N5: observed landscape and portrait photos; default toolbar clears image, portrait has horizontal strip and near-square full-width pad, more menu opens directly below its button. Captured screenshots and transition recording under tools/_dl. Owner photo contents were not changed.
