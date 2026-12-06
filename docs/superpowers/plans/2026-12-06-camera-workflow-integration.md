# Camera Workflow Integration Implementation Plan

> **For agentic workers:** Use executing-plans with focused implementation subagents. Steps use checkboxes for tracking. User approved the design and implementation in chat; continue without an additional approval gate.

**Goal:** Integrate camera connection, automatic photo reception and live view into Dapple's existing workflow, fixing the reported FTP regression.

**Architecture:** Keep AppState's receiver/ingest and SonyConnection's device ownership; add a verified camera-route seam and shared live-view state. Reuse Dapple's connection card, sheets, tokens, icons and photo navigation. No network switch as a default; existing receiver credentials remain stable.

**Tech Stack:** Flutter/Dart, existing Android/iOS transport adapters, actual Android/alpha7R V verification.

### Task 1: Receiver lifecycle and real-network configuration (root)

Files: `app/lib/state/sony_connection.dart`, small changes in `app/lib/state/app_state.dart`, `app/lib/services/sony/sony_controller.dart`, `sony_protocol.dart`, `sony_liveview.dart`; focused Sony connection/network/FTP tests.

- [x] Read phone state without exposing secrets; confirm persisted receiver disabled and changed hotspot subnet.
- [ ] Add failing regressions for temporary pause preserving the receive preference, an already usable network skipping AP writes, source-address changes updating FTP and unchanged credentials being reused.
- [ ] Read camera UUID through the proven BLE protocol; validate discovery identity and report the actual local socket address.
- [ ] Implement connectAndReceive and explicit receive toggling without nesting incompatible busy guards; ensure resume uses current verified addressing.
- [ ] Verify standalone FTP reception first, then FTP while entering/exiting live view; capture a true remaining camera-mode incompatibility rather than guessing.

### Task 2: Connection card, device sheet and icon integration (focused UI agent)

Files: `app/lib/screens/home/conn_card.dart`, `camera_flow.dart`, `sony_setup_page.dart`, `app/lib/widgets/icons.dart`; `camera_flow_test.dart`, `sony_setup_page_test.dart` and focused home tests.

- [ ] Write failing cases for a compact unified card, non-native-state construction during build, truthful connection/receive/view states and existing selection/USB behavior.
- [ ] Use existing controls and tokens; connect action is direct, management is a bottom sheet; preserve safe server-slot confirmation in details.
- [ ] Add only the needed viewfinder glyph to DI and use DIcon for back/more/close.
- [ ] Verify typography, dark/light, short/folded layouts and accessibility labels through targeted widgets.

### Task 3: Viewfinder and photo return flow (focused UI agent)

Files: `app/lib/screens/home/sony_viewfinder_page.dart`, its tests. Coordinate constructor changes with Task 2; no native or state-file edits.

- [ ] Write failing cases for shared live-view phase, image decode before streaming, stop/dispose retaining reception and recent-photo navigation.
- [ ] Apply existing Dapple stage/top-bar/button language; keep network/protocol fields in details.
- [ ] Read received photos from AppState, open the existing viewer/editor; do not create a separate gallery or imply unsupported shutter controls.
- [ ] Preserve immediate cancellation and old-attempt isolation; run targeted layout/widget tests.

### Task 4: Review, validation and delivery

- [ ] Focused peer review of FTP/live-view coexistence and lifecycle; fix concrete issues.
- [ ] Root run related Flutter tests/analyze and default Android build; native checks if native code changes.
- [ ] One bounded device session: enable reception, verify a real new upload/import, start live view without breaking reception, stop/reopen and verify receiver state; ask the user only for the required physical shot.
- [ ] Record evidence and remaining iOS/hotspot limits; keep REA/Sony artifacts and private device data ignored. Integrate tested commits into main and overwrite the phone app as already authorized.

