# AnemllAgentHost — App Review Test Information

No sign-in required. The app runs entirely locally with a self-generated Bearer token.

## How to Test

1. Launch AnemllAgentHost — it appears as a menu bar icon (top-right).
2. Click the icon to open the popover UI.
3. Grant Screen Recording and Accessibility permissions via the onboarding wizard.
4. Click "Check Permissions" after each step (both rows should show green checkmarks).
5. Click "Done" — the server starts automatically on 127.0.0.1:8765.
6. The menu bar icon changes from monochrome to full-color when the server is running.

## Basic Functional Test (Terminal)

```bash
export ANEMLL_TOKEN="PASTE_TOKEN_HERE"   # copy from app UI
export ANEMLL_HOST="http://127.0.0.1:8765"

# Health check
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" "$ANEMLL_HOST/health"

# Screenshot
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" -X POST "$ANEMLL_HOST/screenshot"
open /tmp/anemll_last.png

# List windows
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" "$ANEMLL_HOST/windows"

# Capture a window
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/capture" -d '{"app":"Finder"}'
```

## Skills Test (Claude Code / Cursor)

The app installs skill files for Claude Code and Codex. To test the AI integration:

1. Click "Install Skills" in the popover to copy skills to `~/.claude/skills/`, `~/.codex/skills/custom/` and `~/.agents/skills/`.
2. Open a project in Cursor with Claude Code enabled.
3. Ask Claude Code to use the anemll-macos-agent skill (e.g., "take a screenshot", "list windows").
4. Claude Code will call the localhost API using the Bearer token.

## Independent cursor test

Confirm the health response includes `"default_pointer":"agent"` and `"system_input_allowed":false`. Run the following command and move your mouse. The blue Agent arrow should stay at the requested screen point and disappear after six idle seconds.

```bash
curl -s -H "Authorization: Bearer $ANEMLL_TOKEN" -H "Content-Type: application/json" \
  -X POST "$ANEMLL_HOST/move" -d '{"x":320,"y":240,"pointer":"agent"}'
```

For a window test, use `POST /focus` with a window ID and PID from `GET /windows`. Slide a second window over the blue arrow. The badge should stay inside the first window and disappear when the tip is covered. Uncover the point within six seconds to see the arrow return.

On build 14, capture a window with OCR and confirm a Read badge appears without moving either pointer. An accessible scroll should show its direction. Covering the point hides the arrow while the menu bar icon still indicates the action. Check `overlay.state` in `GET /mouse` during the six-second interval.

## Continuous voice session on build 20

On a configured Apple silicon Mac with the local Gemma and Whisper workers and models, choose Type and confirm the microphone stays off. Press Option-A to start a session and grant microphone access when prompted.

1. Say “Open Safari” and pause. After Safari opens, check that the input stays visible, the Listening indicator returns and Safari retains keyboard focus.
2. Ask “What is the capital of France?” without pressing a key. The reply should disappear after the reading interval. Wait at least 50 seconds and ask again.
3. Say “mute” to leave the field open and the microphone off. Click the microphone to resume. Press Option-A while a partial phrase is visible. Confirm the panel closes and the partial phrase never executes.
4. Press Option-A to start again, then hover and click ×. Verify that both the input and listening indicator disappear.

## UI Controls

- Start/Stop: toggles server (green dot = running, red dot = stopped)
- Rotate Token: generates new auth token
- Copy main token copies a hidden credential for 60 seconds and preserves newer clipboard contents
- Client access creates revocable tokens for individual clients. A Text-only client can inspect and read eligible windows while clicks and image capture are denied
- Copy Debug URL creates a separate five-minute viewer link
- Show agent cursor controls desktop visibility. Requests still default to virtual input when the overlay is hidden.
- Install Skills: syncs the Claude Code, Codex and shared skill files
- Gear menu: Restart App, Reset Permissions, Open Privacy Settings
- Quit: terminates the app

## Security

- Localhost only (127.0.0.1), rejects remote connections
- Bearer token auth on every request
- No outbound network connections, no telemetry, no data collection
- Screenshots written to /tmp/ and overwritten each capture
