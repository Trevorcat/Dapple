# Editor composition and continuous layout transitions

The owner requested these changes after reviewing the Find N5 installation on 2026-11-28. This supersedes older rules allowing editor chrome to overlap the fitted photo.

## Required behavior

- The more menu belongs to its actual button: open beside/below that button with a small gap, clamped within safe bounds and scrollable on short windows. Its position must not depend on the photo bottom or category dock.
- At default/minimum zoom, the complete photo is visible without any toolbar button covering it. Reserve a toolbar band and fit the image in the remaining area, reclaiming unused space below when possible. User-initiated enlargement may extend behind chrome.
- Keep the landscape workbench's successful proportions and its lower control surfaces. For portrait compositions, use a horizontal strength strip and give the pad the full available width; avoid a narrow, vertically stretched pad.
- Switching composition continuously moves and resizes the photo viewport and corresponding control surfaces. Preserve aspect ratio in rendered image content. A crossfade between two whole layouts is insufficient.
- Retargeting a transition starts at its current visible geometry. Preserve active category, edit values, and local selection; respect reduced motion.
- Remain adaptive to window constraints, safe areas, font scale, hand side, and fold posture. Do not restore the removed floating shortcut cluster.

## Verification

Use regression tests to check menu/anchor distance, toolbar separation from the actual fitted image, portrait strip orientation and usable pad width, and geometry at intermediate and interrupted transitions. Retain coverage of narrow phones, inner screens, short landscape windows, and fold features. Build and update Dapple Dev without clearing data, then inspect actual phone screenshots and exercise the more button. Never delete owner photos during verification.
