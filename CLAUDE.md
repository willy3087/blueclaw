# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

Native iOS SwiftUI client for [OpenClaw](https://github.com/priceconsulting/openclaw) gateways. Connects to a self-hosted gateway over a JSON-over-WebSocket protocol, optionally through an in-process SSH tunnel. Requires iOS 18.0+ and Xcode 26.2+ (Swift 6 strict concurrency, zero warnings enforced).

Bundle: `priceconsulting.BlueClaw`. Team: `CSDN779BKK`.

## Build / Test

Development is done in Xcode by opening `BlueClaw.xcodeproj`. SPM dependencies (Citadel, swift-nio, swift-crypto, etc.) resolve automatically. CLI equivalents:

```bash
# Build for simulator
xcodebuild -project BlueClaw.xcodeproj -scheme BlueClaw \
  -destination 'platform=iOS Simulator,name=iPhone 16' build

# Run unit tests (Swift Testing framework, not XCTest)
xcodebuild test -project BlueClaw.xcodeproj -scheme BlueClaw \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -only-testing:BlueClawTests

# Run a single unit test
xcodebuild test ... -only-testing:BlueClawTests/BlueClawTests/example

# UI tests live separately in BlueClawUITests (XCTest-based)
xcodebuild test ... -only-testing:BlueClawUITests
```

Unit tests (`BlueClawTests/`) use the `Testing` framework with `@Test`. UI tests (`BlueClawUITests/`) still use XCTest. The current test suites are scaffolding only — real coverage lives in manual QA.

## Architecture

The app is a four-layer stack. Data flows **Views ↔ ViewModels ↔ Services ↔ Protocol** with `AppState` as the central coordinator held on the SwiftUI environment.

### Protocol layer (`BlueClaw/Protocol/`)

Pure wire types for the OpenClaw gateway. All frames are JSON over WebSocket:

- Requests: `{type:"req", id, method, params}` via `RequestFrame`
- Responses: `{type:"res", id, ok, payload, error}` via `RawFrame`
- Events: `{type:"event", event, payload, seq}` streamed via `RawFrame`

`Methods.swift` lists every supported method string (`agents.list`, `sessions.list`, `chat.send`, `chat.history`, `chat.abort`, `config.get`, `usage.cost`, `status`, `health`, `connect`). `AnyCodable` bridges arbitrary JSON payloads into `[String: Any]` dictionaries — most response parsers pull values out of `payloadDictionary()` rather than decoding strict structs, because the gateway payloads vary (e.g. `sessions.list` may nest under `sessions`, `history`, or be a top-level array). Keep this lenient parsing when adding new methods.

### Services layer (`BlueClaw/Services/`)

Actors and enums that talk to the world. Concurrency-sensitive:

- **`WebSocketService`** (actor): owns `URLSessionWebSocketTask`, maintains a `pendingRequests: [id: continuation]` map, and exposes an `AsyncStream<RawFrame>` of events. Enforces `wss://` for non-local hosts (auto-upgrades `ws://` except for `localhost`/`127.0.0.1`/`[::1]`). The connect flow is two-step: open socket, wait for a `connect.challenge` event containing a nonce, then send `connect` with a signed `DeviceInfo`. The `connect.challenge` event is intercepted inside `handleFrame` and NOT yielded to the event stream.
- **`GatewayClient`** (actor): thin typed wrapper over `WebSocketService.send(...)` per method. Always check `response.ok == true` and throw `BlueClawError.serverError` otherwise.
- **`SSHTunnelService`** (actor): uses Citadel/NIO-SSH to open an SSH connection, then runs a local TCP relay that forwards 127.0.0.1:<ephemeral> → `localhost:18789` on the remote via directTCPIP channels. Returns the local port so `WebSocketService` can connect via `ws://127.0.0.1:<port>` (this is the only "legitimate" `ws://` target in the app).
- **`SSHKeyManager`** / **`HostKeyStore`** / **`KeychainHelper`**: Ed25519 identity key, TOFU host fingerprint store, and gateway tokens, all stored in Keychain with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. Keychain services are namespaced: `priceconsulting.BlueClaw` (tokens + SSH key) and `priceconsulting.BlueClaw.hostkeys` (TOFU fingerprints).
- **`ContentScanner`**: regex-based on-device scan for secrets/PII in outgoing messages. Both `ChatViewModel.send()` and `VoiceViewModel.sendVoiceMessage()` call it and gate the send on user confirmation. Patterns live in a single static array — extend there.
- **`SecurityAuditor`**: runs gateway/transport/data-protection/credential checks and produces an `AuditReport` surfaced in Settings.
- **`VoiceInputService`**: `AVAudioEngine` + `SFSpeechRecognizer` + `AVSpeechSynthesizer`. Plays a silent audio loop to keep the mic alive when the screen locks.

### ViewModels layer (`BlueClaw/ViewModels/`)

All use `@Observable` (Swift 5.9 macro). `AppState` is the app-wide source of truth and also owns transport:

- Holds the shared `GatewayClient` and `SSHTunnelService`, plus a dictionary of per-session `ChatViewModel`s keyed by `sessionKey` (string of form `agent:<id>:<suffix>`).
- Dispatches gateway events in `handleEvent(_:)`: `chat` events route to the matching `ChatViewModel` AND to the active `VoiceViewModel` when it's waiting; `shutdown`/stream-end triggers `startReconnectLoop()`.
- **Three reconnect paths, do not conflate them:**
  - `startReconnectLoop()` — exponential backoff (0.5 × 1.7^n, capped 8s), bails on auth errors, reloads agents/sessions/config on success.
  - `silentReconnect()` — used from `BlueClawApp.onChange(scenePhase)` when returning from background >3s. Re-establishes transport only and preserves `chatViewModels`, `sessions`, etc. Falls back to `startReconnectLoop()` on failure.
  - `startHealthCheckLoop()` — 15s ping with 5s timeout; 3 consecutive failures trigger a reconnect.
- Saves connection parameters to `UserDefaults` (keys: `blueclaw.hostname`, `blueclaw.sshHost`, `blueclaw.sshUser`, `blueclaw.connectionMode`) and the token to Keychain keyed by hostname.

`ConnectionViewModel` drives `ConnectionSetupView`. `ConnectionMode` is `ssh+wss` / `wss` / `ws`. Only `ssh+wss` requires an SSH key + user; `ws` is accepted but never sent to non-local hosts (WebSocketService upgrades it).

`ChatViewModel` owns one session. `handleChatEvent` is the streaming state machine: `.delta` appends to `streamingContent`; `.final` materializes an assistant `ChatMessage`; `.aborted` preserves the partial with `[aborted]`. `currentRunId` is what `abort()` cancels server-side via `chat.abort`.

`VoiceViewModel` shares the same event shape but speaks finals via TTS and, in continuous mode, re-arms recording on completion callback.

### Views layer (`BlueClaw/Views/`)

Root is `ContentView` which switches between `ConnectionSetupView` (disconnected/connecting/error) and `MainTabView` (connected). Tabs: Chat, Voice, Sessions, Settings. `MainTabView.onAppear` calls `appState.resumeOrStartChat()` — it finds the most recent session for the selected agent or creates a new `agent:<id>:<device>-<MMdd-HHmmss>` key.

## Connection / handshake specifics

When adding or changing connect behavior, keep these invariants:

- The gateway uses a v2 challenge-response: server sends `connect.challenge` with a `nonce`, client signs `v2|deviceId|openclaw-ios|node|operator|operator.admin|signedAt|token|nonce` with the Ed25519 private key and returns it in `DeviceInfo`. `deviceId` is the SHA-256 hex of the raw public key. `SSHKeyManager.buildDeviceIdentity` is the single source of truth for this format — do not duplicate.
- Protocol version pinned to `minProtocol = maxProtocol = 3`, role `operator`, scopes `["operator.admin"]`, client id `openclaw-ios`, mode `node`.
- SSH tunnel forwards to remote port `18789` (OpenClaw gateway default).
- TOFU: `HostKeyStore` stores the first-seen fingerprint. `BlueClawError.hostKeyMismatch` must surface to the user for manual resolution — never silently accept a changed key.

## Conventions

- **Strict concurrency.** The codebase compiles cleanly under Swift 6; preserve that. Prefer `actor` for shared mutable state; mark pure value types `nonisolated` where they're `Sendable`; use `@MainActor` for anything touching UIKit/SwiftUI. `Logger` instances are declared `private nonisolated`.
- **Logging.** Use `os.Logger` with subsystem `priceconsulting.BlueClaw` and a per-file category. Wrap dynamic values in `privacy: .public` only when they aren't PII (hostnames, ids, counts) — token values must stay redacted (default).
- **Errors.** All thrown errors across the network boundary should be `BlueClawError`. Use `shortDescription` for user-facing alerts and `technicalDetail` for the expandable detail view.
- **Colors.** Never hardcode `Color(...)` in views — use `AppColors` from `Theme/Colors.swift`.
- **No backwards-compat shims.** This is a private app shipping against the latest OpenClaw protocol. Don't preserve legacy code paths.
