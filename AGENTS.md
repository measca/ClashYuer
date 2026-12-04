# ClashYuer Engineering & Architecture Guardrails (`AGENTS.md`)

ClashYuer is an ultra-lightweight native macOS (`macOS 15.0+`, Apple Silicon, Swift 6.2) status-bar client for `Mihomo` with **zero third-party remote Swift dependencies**.

Background `.accessory` idle efficiency (near-zero background CPU and minimal `phys_footprint` RAM when all windows and popovers are closed) is a **first-class architectural invariant**. Every AI agent or contributor modifying this repository MUST follow the rules below. Many of these rules are directly enforced in CI by `Tests/ClashYuerTests/MemoryLifecycleGuardrailTests.swift`.

---

## 1. Target & Module Boundaries

- `Sources/CYaml`: Vendored `libyaml` C target (do not add external YAML dependencies).
- `Sources/ClashYuerHelperProtocol`: Shared `Codable`/`Sendable` XPC wire types, `SafeFileIO`, and TUN IP primitives shared between app and root helper. Keep dependency-free (no AppKit/SwiftUI).
- `Sources/ClashYuerHelperCore` & `Sources/ClashYuerHelper`: Privileged `launchd` helper (`com.clashyuer.helper`) managing `utun` sockets, routing table snapshots, and ownership-aware System Proxy / DNS recovery. Never weaken `HelperCallerAuthenticator` signature/CDHash validation or `SafeFileIO` (`O_NOFOLLOW`, `0700`/`0600`) checks.
- `Sources/ClashYuerKit`: Core runtime, `YAMLCodec` 4-phase override engine, `AppStorage`, `AppState`, `TelemetryStore`, `MemoryReclamation`, and AppKit/SwiftUI UI.
- `Sources/ClashYuer`: Thin executable entry point delegating to `ClashYuerAppRunner`.

---

## 2. Non-Negotiable Memory & UI Lifecycle Rules

### 2.1 SwiftUI Hosting & Popover Lifecycle (`SwiftUIHostLifecycle.swift`)
1. **Never instantiate raw `NSPopover()` outside `ReusablePopoverHostShell` and never use SwiftUI's `.popover(` modifier** (enforced by static test lint):
   - On macOS 26 (Tahoe), destroying and recreating `NSPopover` on each open/close cycle (including SwiftUI `.popover(isPresented:)`) leaks orphaned `NSGlassView` / `RenderBox` `IOSurface` buffers.
   - Conversely, keeping a live `NSHostingController` attached to an ordered-out `_NSPopoverWindow` (even after swapping `rootView` to `EmptyView` or `Color.clear`) retains SwiftUI's `TooltipBridge`, `HoverResponder` closures, `@State` storage, `DisplayList.ViewUpdater.ViewCache`, and `AppState._$observationRegistrar` entries in RAM.
   - Always use `ReusablePopoverHostShell` (or `AnchoredPopoverButton` / `AuxiliaryPopoverController`), which orders out first to avoid blank-frame flashes, swaps `contentViewController` to a reusable 1x1 AppKit-only placeholder `NSViewController`, and sets `hostingController = nil` so ARC destroys 100% of the SwiftUI graph while preserving the outer `NSPopover` shell.
2. **Always tear down standalone window hosts via `SwiftUIHostLifecycle.tearDownWindowContent(of:)`**:
   - Never rely on `window.contentView = nil` alone when closing an `NSWindow`. `FeatureWindowController` flushes `host.rootView = AnyView(EmptyView())` + layout before detaching `contentView` so `NSViewRepresentable.dismantleNSView`, `UndoManager`, and `@Observable` tracking release deterministically.
3. **Do not capture heavy collection-bearing structs inside SwiftUI row closures**:
   - In list/row views (e.g. `ProxyGroupInlineRow`), pass lightweight scalar fields (`groupName`, `selectedNode`, `iconURL`) and resolve the latest collection item inside async action handlers rather than capturing full `ProxyGroup` (`[ProxyNode]`), `[RoutingRule]`, or `[ConnectionItem]` snapshots inside `.onHover` or `Button` closures.

### 2.2 Context Menus & Large Lists (`WindowControls.swift`, `RecycledTableView.swift`)
1. **Never use SwiftUI's `.contextMenu` modifier** (enforced by static test lint):
   - SwiftUI `.contextMenu` creates `ContextMenuResponder <-> AppKitMenuDelegate` retain cycles on macOS. Always use `.nativeContextMenu { ... }` or `AnchoredMenu` from `Sources/ClashYuerKit/UI/Shared/WindowControls.swift`.
2. **Use `RecycledTableView` (`NSTableView`) for unbounded or large lists**:
   - Routing rules (10k+ items), Connections, and Logs MUST use AppKit row recycling (`RecycledTableView`), never SwiftUI `List` or eager `ForEach`, and must offload full-array filtering/sorting off `@MainActor`.

### 2.3 Transient Data Ownership & `MemoryReclamation` (`MemoryReclamation.swift`)
1. **Keep `AppState` lean when idle**:
   - While in background `.accessory` mode (popover closed, zero open `FeatureWindow`s), `AppState` must hold only persisted metadata, core run status, and references to cohesive sub-controllers (`telemetry`, `proxySession`, `coreUpgrader`, `subscriptionScheduler`).
   - Heavy runtime payloads (`ProxySessionStore.groups`, routing rules, connection records, filtered log snapshots, process/group icon bitmaps) belong strictly to active UI sessions or self-reclaiming services and must be cleared on close.
2. **Register every in-memory cache with `MemoryReclamation.shared`**:
   - Every cache (`NSCache`, dictionary, image/layout cache) must define hard count/byte caps AND register a cleanup hook via `MemoryReclamation.shared.register(id:handler:)` handling `.popoverClosed`, `.windowClosed(allWindowsClosed:)`, `.coreStopped`, and `.shutdown`.
   - `MemoryReclamation` automatically coalesces `malloc_zone_pressure_relief(nil, 0)` on idle transitions so freed `MALLOC_SMALL` / `MALLOC_LARGE` pages return to XNU instead of inflating long-running `phys_footprint`.
   - Never touch private AppKit caches (`CUICatalog`, `CoreSVG`); rely on public lifecycle teardown and `MemoryReclamation`.

### 2.4 Visibility-Gated Telemetry & Observation Isolation (`TelemetryStore.swift`)
1. **Decouple 1Hz telemetry from `AppState` chrome observation**:
   - Status bar speed rendering updates directly via `telemetry.onTrafficChanged` with pre-rasterized `deviceRGB` `isTemplate` bitmaps (`StatusItemContentView`), never triggering broad SwiftUI view invalidations.
   - `/memory` WebSocket streams ONLY while `isPopoverVisible` (after initial single-sample warmup).
   - `/traffic` WebSocket pauses when `menuDisplay == .iconOnly && !isPopoverVisible`, and `trafficHistory` array copies are skipped while `!isPopoverVisible`.
   - `/logs` WebSocket downgrades `info`/`debug` to `warning` when `LogsWindowView` is closed, batches incoming entries on a 200ms background ring, and trims buffered logs when the window closes.

### 2.5 Bounded Stream/Pipe & Network I/O (`BoundedStreamIO`)
1. **Never instantiate raw `DispatchIO(type: .stream, ...)`** (enforced by static test lint):
   - Unconfigured `DispatchIO` defaults to a `1 MB` `highWater` buffer per channel (`OS_dispatch_operation`). Always create stream channels through `BoundedStreamIO.makeStreamChannel(...)` (`16–32 KB` `highWater`).
2. **Enforce explicit resource bounds everywhere**:
   - Use `URLSessionConfiguration.ephemeral` (`urlCache = nil`, `.reloadIgnoringLocalCacheData`) for loopback REST (`MihomoSession`), subscriptions (`SourceFetcher`), and icons (`GroupIconCache`).
   - Loopback WebSocket streams must use `LoopbackWebSocketClient` over raw `NWConnection(using: .tcp)` sending exact lowercase `Upgrade: websocket` (never `NWProtocolWebSocket`, which hardcodes uppercase `Upgrade: WebSocket` and breaks official `Mihomo` case-sensitive routing) for deterministic `forceCancel()` socket teardown without retaining `CFNetwork` WebSocket pools.

### 2.6 Code Simplicity & Anti-Bloat Guardrails
1. **Default to `internal` visibility in `ClashYuerKit`** (enforced by static test lint):
   - Only `ClashYuerAppRunner` and `ClashYuerAppRunner.main()` are `public` (entry point for `Sources/ClashYuer`). Never add `public` access modifiers or redundant manual memberwise `init` boilerplate to `ClashYuerKit` models, services, or views; move `Codable` conformances to extensions when needed so Swift synthesizes memberwise initializers automatically.
2. **Prefer native Apple frameworks & single-transaction pipelines over custom wheels**:
   - Never hand-roll heavy lexers or parsers when system primitives (`NWConnection`, `CryptoKit`, `Date.ISO8601FormatStyle`, structural bracket/brace checks) suffice.
   - Route subscription, override, and settings candidate validation + disk swap/rollback + running-core sync through unified helpers (`prepareCandidateSyncInputs`, `withSubscriptionBackupRollback`); delete dead/zero-caller methods immediately rather than leaving zombie APIs.
   - Use `state.tr("中文", "English")` / `L10n.tr(language, "中文", "English")` and shared sheet/error modifiers (`sheetUnsavedGuard`, `localErrorAlert`) instead of repeating inline ternary/alert boilerplate.
3. **Strict `AppState` boundary & zero pass-through wrappers** (enforced by static test lint):
   - Keep `AppState` as a lean coordinator (`AppState*.swift <= 3` files, `<= 2,300` combined lines, `<= 25` instance stored properties, and zero `extension AppState` outside `AppState*.swift`).
   - Never add pass-through forwarding properties/methods on `AppState`; UI and tests must access domain sub-controllers and stateless services directly (`state.telemetry`, `state.proxySession`, `state.coreUpgrader`, `state.coreManager`, `ConfigPreviewReader`, `OverridesDraftModel`).
   - Never introduce `nonisolated(unsafe)` inside `Sources/ClashYuerKit`; use actor isolation or `Synchronization.Mutex` over `Sendable` handles (`NetworkReachabilityMonitor`).
4. **Hard file-size, extension-split & repository volume budgets** (enforced by static test lint):
   - Every `.swift` file in `Sources/` and `Tests/` MUST stay `<= 1,000` formatted lines (`python3 Scripts/format_swift.py`); only `Sources/ClashYuerKit/Core/YAMLCodec.swift` and `Sources/ClashYuerHelperCore/Network/SystemConfigurationNetworkAdapter.swift` are exempted.
   - Never dodge per-file ceilings by spawning `+Extension.swift` files: `Sources/` must stay `<= 3` `*+*.swift` files and `<= 75` total `.swift` files.
   - Global codebase watermarks: `Sources/` total Swift lines `<= 38,800` and `Tests/` total Swift lines `<= 5,800`. Remove duplicate/dead code before adding volume.
5. **Shared test fixtures & high-SNR tests only** (enforced by static test lint):
   - All mock HTTP/HTTPS/Mihomo servers and fake `mihomo` CLI scripts MUST live in `Tests/ClashYuerTests/Support/TestServers.swift`. Never duplicate `BaseHTTPRequestHandler` or `NWListener(` in other test files.
   - Never add fragile pixel-sampling, `CALayer` opacity-timing, or zombie-API tests; test real domain invariants, security boundaries, and deterministic ARC deallocation (`weak == nil`).

---

## 3. Core Lifecycle & UX Invariants

- **Core failures and validation**:
  - Unchanged subscription refreshes and no-op settings saves must fast-path *before* setting `isCoreLifecycleBusy = true` or spawning `mihomo -t`.
  - Validate candidate configuration and overrides before committing them. If the selected core cannot start or apply its configuration, stop it, restore the network settings owned by ClashYuer, and present a copyable error. Leave a healthy core running when validation rejects a draft or download before it is applied. Preserve data integrity when writes fail.
- **Activation policy & XCTest Dock safety**:
  - Opening the status bar popover, standalone `NSAlert` (`HelperPromptController`), or floating toast HUD (`FloatingToastController`) must keep `NSApp.activationPolicy() == .accessory` (no Dock icon).
  - Opening any `FeatureWindow` in the packaged `.app` switches to `.regular`, and closing the last `FeatureWindow` switches back to `.accessory`.
  - **Never call `NSApp.setActivationPolicy(.regular)` when `AppState.isRunningUnderXCTest` is `true`** (or when `!Bundle.main.bundlePath.hasSuffix(".app")`): on macOS 26, toggling `.regular` on the unbundled `xctest` CLI executable leaves permanent phantom `exec` tiles in `Dock.app`. Always route window policy updates through `WindowManager` (`effectiveActivationPolicy`).

---

## 4. Mandatory Verification Workflow

Before finishing any code change:

1. **Format Swift sources** (if modified):
   ```bash
   python3 Scripts/format_swift.py
   ```
2. **Run full verification suite** (formatting check + all unit, boundary, e2e, and memory guardrail tests):
   ```bash
   ./Scripts/verify.sh
   ```
3. **Add/update lifecycle tests when touching UI, caches, or streams**:
   - Do **not** rely solely on boolean state flags (e.g. `isPresented == false`) to verify UI teardown.
   - Assert real ARC deallocation (`weak` reference `== nil` after `autoreleasepool` + main runloop drain) and verify `MemoryLifecycleGuardrailTests` passes cleanly.
4. **Version sync check** (when touching `ProductIdentity.json`, packaging, or docs):
   ```bash
   python3 Scripts/check_version.py --check
   ```
