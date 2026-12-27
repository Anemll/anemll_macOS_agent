# Claude Code/Codex Instructions

> **ARCHITECTURAL MANDATE (2026-12-26):** For changes to `AnemllAgentHost` voice control, **STOP adding regex/phrase-specific routes** (`route.editor.local`, `route.browser.local`, verb regexes, syntax lectures). Voice control uses the **Agentic Tool-Calling Loop** (`VoiceAgentLoop.swift`). Read [AGENTS.md](AGENTS.md) and [docs/CC-agentic-loop.md](docs/CC-agentic-loop.md) before modifying any `Voice*.swift`, `PageContext.swift`, or `PanelTabController.swift` files.

This document contains instructions for Claude Code agents to interact with the AnemllAgentHost UI automation server.

## Preconditions

1) The GUI app AnemllAgentHost is running in the logged-in macOS session (menu bar icon visible).
2) In the app UI, both are green:
   - Screen Recording: Allowed
   - Accessibility: Allowed
3) The server is running (UI shows Running) and listening on:
   - http://127.0.0.1:8765
4) You have the Bearer token from the app UI.

Important: The HTTP server is localhost only. Commands must run on the same Mac that is running AnemllAgentHost. If Claude is on another machine, SSH into the target Mac and run curl there.

## MCP endpoint (Xcode / Copilot / other clients)

The server also exposes an MCP JSON-RPC endpoint at:

- `POST http://127.0.0.1:8765/mcp`

Use the `Authorization: Bearer $ANEMLL_TOKEN` header. In build 19, create a token for this client through **Client access…**. Query credentials are limited to legacy owner access for MCP and the debug viewer. Keep tokens out of chat and URLs.

Quick check (list tools):

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/mcp" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | python3 -m json.tool
```

The "Show agent cursor" switch controls the blue arrow. For an app control, prefer `/focus` with a specific window ID and offsets. Build 12 keeps the arrow inside the exposed part of that window and hides it when another window covers its tip. Reserve screen moves for the menu bar, pop-ups or desktop coordinates. `/mouse` confirms the stored position even when the arrow is hidden.

Build 14 shows the window read indicator without changing the stored position. Check `overlay.state` in `/mouse` for visibility. The menu bar icon indicates activity while the target is covered. A verification capture immediately after scrolling preserves the scroll direction on the badge.

## Claude Code permissions (avoid repeated bash prompts)

If Claude Code keeps asking "Allow this bash command?", add a tight allowlist for the harness commands in `.claude/settings.local.json`. This keeps prompts limited to only the UI-automation calls.

Minimal allowlist (paste under `permissions.allow`):

```json
[
  "Bash(export ANEMLL_HOST=*:*)",
  "Bash(export ANEMLL_TOKEN=*:*)",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" \"$ANEMLL_HOST/health\")",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" -X POST \"$ANEMLL_HOST/screenshot\"*)",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" -H \"Content-Type: application/json\" -X POST \"$ANEMLL_HOST/click\" -d * )",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" -H \"Content-Type: application/json\" -X POST \"$ANEMLL_HOST/set_text_window\" -d * )",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" -H \"Content-Type: application/json\" -X POST \"$ANEMLL_HOST/move\" -d * )",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" \"$ANEMLL_HOST/mouse\")",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" \"$ANEMLL_HOST/windows\"*)",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" -H \"Content-Type: application/json\" -X POST \"$ANEMLL_HOST/capture\" -d * )",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" -H \"Content-Type: application/json\" -X POST \"$ANEMLL_HOST/click_window\" -d * )",
  "Bash(curl -s -H \"Authorization: Bearer $ANEMLL_TOKEN\" -H \"Content-Type: application/json\" -X POST \"$ANEMLL_HOST/focus\" -d * )"
]
```

If you prefer auto-allow when sandboxed, add this to your Claude settings and restart Claude Code:

```json
"sandbox": {
  "enabled": true,
  "autoAllowBashIfSandboxed": true
}
```

## Environment setup (one-time per shell)

```sh
export ANEMLL_HOST="http://127.0.0.1:8765"
export ANEMLL_TOKEN="PASTE_TOKEN_FROM_MENU_APP"

# Check the target without printing the token.
echo "$ANEMLL_HOST"
```

## 0) Verify you are on the right machine + server

```sh
hostname
lsof -nP -iTCP:8765 -sTCP:LISTEN
```

Expected: AnemllAgentHost is the process listening.

## 1) Health check

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  "$ANEMLL_HOST/health"
```

Expected:

```json
{"ok":true,"version":"0.5.0","default_pointer":"agent","system_input_allowed":false}
```

Before input, verify `default_pointer` is `"agent"` and `system_input_allowed` is `false`. Stop if these fields are missing or differ. Older hosts can move the user's mouse.

On `unauthorized`, verify the intended host and whether the token was revoked or rotated. With `scoped_access:true`, supply both `window_id` and `pid` for window operations. Stop on `scope_denied`. With `input_request_ids:true`, send a separate UUID as `request_id` for each action and retain it for any transport retry of that identical request.

## Operate a covered window

See [Agent pointer](README.md#agent-pointer) for the REST and MCP arguments. Use a verified `window_id` and optional `pid`. Choose the agent pointer for Accessibility actions while the user works in another app. Inspect the target again if an action is unavailable. Never retry with physical input automatically.

## 2) Take a screenshot

This writes a PNG to `/tmp/anemll_last.png` and returns metadata JSON.

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -X POST "$ANEMLL_HOST/screenshot" | python -m json.tool

ls -l /tmp/anemll_last.png
```

Screenshots mark the virtual pointer in blue when available. Use `cursor: false` to hide the marker.

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/screenshot" \
  -d '{"cursor":false}' | python -m json.tool
```

Claude workflow: After calling `/screenshot`, read `/tmp/anemll_last.png` and decide the next action based on the UI state.

## 3) Click at coordinates (x,y)

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/click" \
  -d '{"x":960,"y":540}'
```

Notes:
- Global screen points use Quartz coordinates with a top-left origin on the main display.
- Pass `"space":"image_pixels"` and the returned `screenshot_id` to act on the pixels of a specific screenshot, including crops and scaled images.

Example using screenshot pixel coordinates:

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/click" \
  -d '{"x":520,"y":300,"space":"image_pixels","screenshot_id":"REPLACE_WITH_SCREENSHOT_ID"}'
```

## 4) Replace text in an accessible field

Check the target window and field before replacing the full value. Secure fields and controls without writable values are unsupported.

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/set_text_window" \
  -d '{"window_id":123,"offset_x":160,"offset_y":80,"text":"Hello from Claude Code"}'
```

## 5) Move the agent cursor to screen coordinates

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/move" \
  -d '{"x":960,"y":540}'
```

If you are moving using screenshot pixel coordinates, add `"space":"image_pixels"` like in the click example above.

## 6) Read current mouse position

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  "$ANEMLL_HOST/mouse"
```

The top-level coordinates describe the physical mouse. Read `agent.x` and `agent.y` for the independent cursor. Each includes `image_x` and `image_y` when the point maps into the screenshot.

---

## Window-Based Commands (Recommended)

**Window-based commands are faster and more precise than full-screen operations.** When controlling specific applications, prefer these commands over full-screen screenshot + click workflows.

### 7) List all windows

Returns all visible windows with their IDs, app names, titles, PIDs, and bounds.

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  "$ANEMLL_HOST/windows" | python3 -m json.tool
```

To include off-screen windows:

```sh
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  "$ANEMLL_HOST/windows?on_screen=false"
```

Response fields per window:
- `id` - Window ID (use for precise targeting)
- `app` - Application name (e.g., "Safari", "iPhone Mirroring")
- `title` - Window title (may be empty for some windows)
- `pid` - Process ID
- `bounds` - `{x, y, w, h}` in screen points
- `layer` - Window layer (0 = normal app, higher = system UI)
- `alpha` - Opacity
- `on_screen` - Visibility flag

### 8) Capture a specific window

Captures just one window to `/tmp/anemll_window.png`. **Much faster than full-screen capture.**

**Image size limits for Claude Code:**
- **1120 pixels** - Playwright MCP target (~1.15MP) - most reliable
- **2000 pixels** - safe limit for sessions with many images (>20)
- **8000 pixels** - hard limit

Use `max_dimension` to auto-crop large windows (no scaling, preserves pixel accuracy):

```sh
# By app name (partial match, case-insensitive)
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" \
  -d '{"app": "iPhone Mirroring"}' | python3 -m json.tool

# By window title
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" \
  -d '{"title": "Safari"}'

# By window ID (from /windows response)
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" \
  -d '{"window_id": 1138}'

# By PID
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" \
  -d '{"pid": 82416}'

# Combine filters (app + title for precision)
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" \
  -d '{"app": "Xcode", "title": "HostViewModel"}'

# With auto-trimming for Claude Code (recommended for automation)
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" \
  -d '{"app": "Safari", "max_dimension": "safe"}'
```

**`max_dimension` values:**
| Value | Pixels | Use case |
|-------|--------|----------|
| `"playwright"` or `"claudecode"` | 1120 | **Recommended** - matches Playwright MCP |
| `"safe"` | 2000 | Safe for many-image sessions |
| `"max"` | 8000 | Hard API limit |
| `0` (default) | none | No cropping |
| `1500` (int) | 1500 | Custom value |

**Cursor-aware cropping:** When cropping is needed, the image is cropped (NOT scaled) to keep the cursor visible. Coordinates remain pixel-accurate. If cursor is in the top half, bottom is cropped; if in bottom half, top is cropped (same for left/right).

**Response with cropping:**
```json
{
  "ok": true,
  "w": 1120,
  "h": 900,
  "trimmed": true,
  "original_w": 2688,
  "original_h": 900,
  "trim_x": 784,
  "trim_y": 0
}
```

For manual window clicks on a crop, add `trim_x` and `trim_y` to get the original pixel position. Divide each axis by its original pixels-per-point ratio, using `original_w / bounds.w` and `original_h / bounds.h`. For scaled captures, multiply the output pixel position by `bounds.w / w` and `bounds.h / h` respectively. The OCR fields `click_x` and `click_y` already include the conversion.

### 9) Click inside a specific window

Click at a position relative to a window's top-left corner. **No need to calculate global screen coordinates.**

```sh
# Press at the last position in this window or its center
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/click_window" \
  -d '{"title": "iPhone Mirroring"}'

# Click at specific offset from window's top-left (in points)
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/click_window" \
  -d '{"title": "iPhone Mirroring", "offset_x": 163, "offset_y": 125}'

# Click using app name + offset
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/click_window" \
  -d '{"app": "Safari", "offset_x": 100, "offset_y": 50}'
```

For an image pixel, send the window’s `capture_id`, `window_id`, `space: "image_pixels"` and the pixel offsets. Use OCR click coordinates directly as window points.

For an uncropped 2x image, if you see a button at pixel (326, 250) in the captured image, click at `offset_x: 163, offset_y: 125`.

### 10) Move cursor to position inside a window

Position the blue arrow relative to a window. This does not send hover events, drag, or change the keyboard focus.

```sh
# Move to center of window
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/focus" \
  -d '{"app": "Safari"}'

# Move to specific position within window
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/focus" \
  -d '{"title": "iPhone Mirroring", "offset_x": 163, "offset_y": 200}'
```

### 11) Burst capture (rapid image sequences)

Capture multiple frames rapidly for animation analysis, video scrubbing, or detecting UI transitions.

```sh
# Capture 10 frames at 100ms intervals (10 fps) from a window
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/burst" \
  -d '{"app": "iPhone Mirroring", "count": 10, "interval_ms": 100}'

# Full-screen burst capture (no window targeting)
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/burst" \
  -d '{"count": 5, "interval_ms": 200}'

# With auto-cropping for Claude Code
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/burst" \
  -d '{"app": "Safari", "count": 10, "interval_ms": 100, "max_dimension": "playwright"}'
```

**Parameters:**
| Parameter | Default | Description |
|-----------|---------|-------------|
| `count` | 10 | Number of frames (max 100) |
| `interval_ms` | 100 | Milliseconds between frames (10 to 60,000) |
| `max_dimension` | 0 | Auto-resize frames (see capture options) |
| `resize_mode` | "crop" | "crop" or "scale" |

**Response:**
```json
{
  "ok": true,
  "count": 10,
  "requested": 10,
  "interval_ms": 100,
  "duration_ms": 923,
  "fps": 9.75,
  "frames": [
    {"frame": 0, "path": "/tmp/anemll_burst_<request-id>_0.png", "w": 1120, "h": 900, "ts": 1738000000000},
    {"frame": 1, "path": "/tmp/anemll_burst_<request-id>_1.png", "w": 1120, "h": 900, "ts": 1738000000100},
    ...
  ]
}
```

---

### Window targeting options

All window commands (`/capture`, `/click_window`, `/focus`) accept these identifiers:

| Parameter | Description | Example |
|-----------|-------------|---------|
| `window_id` | Exact window ID from `/windows` | `{"window_id": 1138}` |
| `pid` | Process ID | `{"pid": 82416}` |
| `app` | App name (partial, case-insensitive) | `{"app": "Safari"}` |
| `title` | Window title (partial, case-insensitive) | `{"title": "iPhone Mirroring"}` |

You can combine filters for precision: `{"app": "Xcode", "title": "HostViewModel"}`

Agent input requires exactly one window matching all supplied filters. Prefer the exact `window_id` and `pid`.

---

### Recommended workflow for window automation

**For controlling a specific app (e.g., iPhone Mirroring):**

```sh
# 1) List windows to find target
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" "$ANEMLL_HOST/windows" | python3 -m json.tool

# 2) Capture target window (faster than full screen)
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" -d '{"title": "iPhone Mirroring"}'

# 3) Analyze /tmp/anemll_window.png to find UI elements

# 4) Click inside window using relative coordinates
# (Image pixels / 2 = window points for retina displays)
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/click_window" -d '{"title": "iPhone Mirroring", "offset_x": 163, "offset_y": 125}'

# 5) Capture again to verify result
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" -d '{"title": "iPhone Mirroring"}'
```

This is faster and more reliable than full-screen workflows because:
- Smaller images to capture and analyze
- No coordinate conversion between screen space and image space
- Window position changes don't break automation
- Works even if window is partially occluded

---

### Suggested automation loop (Claude should follow this pattern)

1) POST /screenshot
2) Inspect /tmp/anemll_last.png
3) Decide next action (click, type, etc.)
4) Repeat until goal state is reached
5) After each action, take another screenshot to confirm

Example loop skeleton:

```sh
# 1) screenshot
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" -X POST "$ANEMLL_HOST/screenshot" >/dev/null

# 2) (Claude analyzes /tmp/anemll_last.png)

# 3) action
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/click" -d '{"x":200,"y":150}' >/dev/null

# 4) screenshot again
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" -X POST "$ANEMLL_HOST/screenshot" >/dev/null
```

## Troubleshooting

**Connection refused / no reply (curl exit code 7):**
- The AnemllAgentHost app is not running or the server is not started.
- Fix:
  - Look for the AnemllAgentHost icon in the macOS menu bar (top-right of screen).
  - Click the icon and ensure the server shows "Running" (green indicator).
  - If the app is not in the menu bar, launch it from Applications or Xcode.
  - Click "Start" button in the app UI if the server is stopped.

**`{"error":"unauthorized"}` response:**
- The bearer token has changed or doesn't match.
- Tokens rotate when the app restarts or when "Rotate Token" is clicked.
- Fix:
  - Ask the user to provide the current token from the AnemllAgentHost menu bar app UI.
  - The token is displayed under "Bearer Token:" in the app popover.
  - Re-export with the new token:

```sh
export ANEMLL_TOKEN="NEW_TOKEN_FROM_UI"
```

- Confirm process listening:

```sh
lsof -nP -iTCP:8765 -sTCP:LISTEN
```

**`screenCaptureNotAllowed` error:**
- Screen Recording permission not granted to the GUI app.
- Fix:
  - System Settings -> Privacy and Security -> Screen and System Audio Recording -> enable AnemllAgentHost
  - Quit and relaunch app

**An Accessibility action fails**
- Accessibility permission missing (or target app blocks automation).
- Fix:
  - System Settings -> Privacy and Security -> Accessibility -> enable AnemllAgentHost
  - Quit and relaunch app

## Safety constraints (Claude must follow)

- Only interact with apps/windows you explicitly intend to test.
- Prefer small, reversible actions.
- After any action that changes state, immediately take a screenshot to confirm.
- Do not type secrets into UI fields unless explicitly instructed.

## Optional

If you want, add a small CLI wrapper (e.g., `ui.sh`) so Claude calls `ui shot`, `ui click 100 200`, `ui type "hi"` instead of raw curl.
