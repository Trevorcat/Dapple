# Engineering cleanup follow-up — 2026-11-30

Follow-up to the five review findings after `b84beb1`.

- Test CMake now applies the shared warning policy through one helper, preserving
  each target's previous flags. Removed four empty include-directory calls;
  GPU-specific and panorama MSVC policies remain explicit.
- FrameJob contains one FrameSourceSpec, including host-only adapters. Removed
  legacy workingWidth/workingHeight and fallback derivations; migrated GPU,
  video, exact rendering and test adapters to the same source identity contract.
- DappleSession composes FilmMatchState, SessionHint and SessionActivity. Film
  caches and their locks belong to the film owner; no old-field aliases remain.
  Removed global namespace imports from session.h and fixed affected consumers.
  Session remains the C API's coordination/lifetime object, not a claim that
  every remaining session responsibility has disappeared.
- Native schema lives in its own source unit shared by dapple_core and a small
  portable schema generator. Ordinary Flutter tests fail on missing schema;
  CI builds actual native output before analyze/test. No checked-in JSON copy.
- Confirmed a ThreadPool constructor exception-safety defect: when worker creation
  failed after some detached workers started, unwinding freed their owner. The
  resource-admission regression reproduced ASAN heap-use-after-free. Startup now
  retains admitted workers and supports caller-only execution when none start.
  This confirms a real failure path; it does not establish that every historical
  film.c_api crash had the same cause. Removed its unexplained RUN_SERIAL bypass
  after the focused concurrency tests passed. Missing film packs now fail instead
  of silently skipping the actual C API body.

Acceptance:

- ASAN admission tests: 0, 2 and 10 workers; exact-once jobs and task exception
  propagation pass. The original implementation failed the partial-startup case.
- Six Linux CTest cases (film.c_api, film.concurrency, film.pool_exceptions and
  three admission cases), parallel -j8, repeated three times: all pass.
- Standalone film.c_api: 33 checks, zero failures; eight executor cases pass.
- Schema-only build: Linux GCC14 and Windows MSVC; equivalent 90-slider output.
  Missing schema and an altered native default fail the contract test.
- Flutter analyze: zero issues. Complete Flutter tests: 1133 passed, one skipped.
  Fixed two blockers exposed by that run: unordered collection undo persistence,
  and a source-scanning regexp that mistook exportRange for a film trademark.
- Android ARM64 Release build with WERROR enabled passes. Fresh N6 runtime:
  sourceprep passes, focus 87/0, HDR/panorama 182/0.
- Linux full-core runtime build used WERROR=OFF for existing GCC-specific
  warnings; that is not represented as a clean strict GCC build. Android strict
  build and standalone sanitizer checks supply the relevant fresh evidence.

Runtime logs remain under tools/_dl locally. CI configuration is committed;
remote CI status is a separate result after the main push.
