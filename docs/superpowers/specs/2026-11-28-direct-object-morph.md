# Direct object morph and unified editor motion

Owner correction after physical Find N5 review: the previous two-phase movement takes an unnecessary bent path; separate portrait cards add an unwanted seam; the photo has no outer margin; a photo-column-limited toolbar leaves an empty top-right block. Passing rectangle tests did not establish smooth real-device motion.

## Accepted requirements for this revision

- One global safe-area toolbar across the window, with trailing actions at the window's right margin. The fitted photo remains clear below it.
- Portrait photo keeps at least 16 dp outer breathing room and a deliberate gap to its side controls; mirror correctly for either hand.
- Portrait controls read as one continuous surface, without two touching rounded cards, duplicate borders, or shadows at the internal join. Keep the horizontal strength strip and broad, near-square pad.
- Corresponding objects retain identity and travel directly from their current source bounds to target bounds. Interpolate both axes and size with a single shared progress value. No axis staging, waypoint, or histogram disappearance introduced to hide crossings.
- Retarget from the current visible position. Keep image content at its actual aspect ratio. Do not recreate interactive controls or turn a transition into a whole-layout crossfade.
- Editor layout, paging and zoom settling share explicit motion tokens and a consistent non-bouncing character. Respect reduced motion. Preserve natural finger-driven panning/fling behavior.
- Avoid repeated expensive content rendering and native viewport/detail feedback during a pure geometry transition. Verify real-device build/raster timing in a performance build, rather than inferring smoothness from screenshots or debug-mode geometry tests.

## Evidence required

Failing then passing regressions for direct interpolation, object identity, margins, one portrait surface, full-window toolbar and non-overshooting settling. Appropriate existing editor/local tests remain valid. Final static analysis, full non-heavy Flutter suite, ARM64 profile build and data-preserving Dapple Dev update. Inspect endpoint screenshots and an actual transition recording; report timing evidence with its scope and limits.

## Final verification (Find N5)

- Full non-heavy Flutter suite: 1044 passed, 1 skipped; static analysis reports no issues. ARM64 profile APK built and Dapple Dev updated without clearing data.
- Endpoint screenshots confirm full-window toolbar, actual 16dp photo margins, a continuous portrait sidebar, horizontal strength and broad pad. Actual keyed pad/strip rectangles use the same endpoint interpolation progress; paging and zoom settle are monotonic and reuse image children.
- Separate, unrecorded timing run after warming the same landscape/portrait pair: 16 layout windows, 541 sampled frames, UI P95 1.37ms, raster P95 9.17ms. Five frames exceeded 11.11ms and three exceeded 16.67ms; maximum phase cost was 33.33ms. Metrics correlate actual raster-finish wall timestamps with motion markers, rather than callback delivery time.
- The preceding blur-enabled run measured 547 frames, UI P95 1.60ms, raster P95 9.86ms, thirteen frames over 11.11ms and one over 16.67ms. These are limited repeated-device samples with real photo processing, not a universal frame-rate guarantee or proof that every outlier improved.
- An additional 60.16ms UI frame was observed around a photo switch outside the layout window. Read-only review did not establish its cause; synchronous attach/commit candidates were not changed without evidence. Occasional long frames remain an open performance limitation.
- Final screenshots and a separate recording are under tools/_dl/dapple-direct-portrait-final.png and tools/_dl/dapple-direct-motion-final.mp4. Recording is separate from timing measurement.
