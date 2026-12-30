# ANEMLL Agent Host for macOS

[![ANEMLL](https://img.shields.io/badge/ANEMLL-GitHub-blue)](https://github.com/Anemll/anemll_macOS_agent)
[![Hugging Face Models](https://img.shields.io/badge/Hugging%20Face-Core%20AI%20Models-yellow)](https://huggingface.co/anemll/anemll-agent-coreai)
[![License](https://img.shields.io/badge/License-Apache%202.0-green)](LICENSE)

**Fast, private voice control for your Mac.** Open apps, switch tabs and work with documents by voice or keyboard. Speech recognition, screen analysis and planning can all run on your Mac without a cloud account or API key. You can also connect an [OpenAI-compatible API](#what-stays-on-your-mac).

**[Download for Mac](https://huggingface.co/anemll/anemll-agent-coreai/resolve/main/releases/AnemllAgentHost-latest.dmg?download=true)** · [ANEMLL Agent Host website](https://www.anemll.com/agent/) · [Setup guide with screenshots](https://www.anemll.com/agent/#setup) · [Watch the demo (1:16)](https://www.anemll.com/agent/demo.mp4?v=4)

Requires an Apple silicon Mac running macOS 27 or later. The app is signed by Anemll LLC, notarized by Apple and includes ANEMLL Forge.

⭐ If Agent Host saves you time, click **Star** at the top of this page to help other Mac users find it.

## Quick start

1. Open the disk image, drag **AnemllAgentHost.app** into **Applications**, then launch it. Open **Setup & Models…** from the menu bar.
2. In **Permissions**, click **Grant Accessibility**. On macOS 27.3 or later, add Agent Host under **System & App Protection Override**. Follow the [permission guide](#macos-permissions) to enable screen recording and microphone access.
3. Review the model licenses and select **Download & Install**. Choose **Core AI Only** for basic commands or **ANEMLL Forge (Local or LAN)** with Qwen 35B for multi-step tasks. Select **Finish & Open Command Panel**.
4. Hold **⌥Z** (Option-Z), say **“Open Safari”** and release. For continuous listening, press **⌥A** (Option-A). Try **“Scroll down”** or **“Zoom in.”** Say **“mute”** to stop.

### Watch the demo

[<img src="docs/agent-demo.jpg" alt="Play the ANEMLL Agent Host voice control demo" width="640">](https://www.anemll.com/agent/demo.mp4?v=4)

**[Watch the narrated demo (1:16)](https://www.anemll.com/agent/demo.mp4?v=4)** · [Jump to a chapter](https://www.anemll.com/agent/#demo)

See three voice commands in action as the agent saves a document as a PDF, opens it in Preview and closes it.

### Choosing a planner

The app downloads the Core AI pack from Hugging Face and verifies each file against its SHA-256 checksum. For local multi-step planning, use **ANEMLL Forge 0.2.6 or later** on the Mac running Qwen.

> **First launch on an M1 Mac**
>
> After the download, allow about **2–5 minutes** for the Core AI pack to compile models for the Apple Neural Engine (ANE). If you also start Forge locally, its first launch can take **4–8 minutes**. Leave the apps running while they finish. Later launches reuse the cache.
>
> The optional **Jeff** model was especially slow to compile on the M1 Neural Engine. Since build 72, Agent Host prefers the GPU for Jeff on M1 Macs.

| What you want | Choose in setup | What runs where |
|---|---|---|
| Basic commands with the smallest download | **Core AI Only** | Gemma 4 E2B runs on your Mac using the Core AI pack. This mode is limited to basic voice and vision tasks. |
| Full multi-step control on your Mac | **ANEMLL Forge (Local or LAN)** | Choose the bundled server at `127.0.0.1:8081`. Select **Open Forge App** to download the separate Qwen4-35B-A3B IQ2_S weights. |
| A planner on another Mac | **ANEMLL Forge (Local or LAN)** | Enter the address of a Forge server you trust on your network. |
| Your own model endpoint | **Custom OpenAI-Compatible URL API** | Enter a local or hosted endpoint. The app stores API keys in macOS Keychain. |

### macOS permissions

Open **Setup & Models… → Permissions** and click **Grant Accessibility**. Open **System Settings → Privacy & Security**.

**macOS 27.3 or later**

1. Scroll down to **System & App Protection Override**.

   <img src="docs/permissions/control-heading.png" alt="System &amp; App Protection Override in System Settings" width="488">

2. Click **+** at the bottom left of the app list, even if the list is empty. Select **AnemllAgentHost** under **Recently Requested**. If it’s missing, use **Choose App…** to open the file picker. If the picker opens directly, you can skip the menu. Select **Applications → AnemllAgentHost.app** and click **Add**.

   <img src="docs/permissions/add-control.png" alt="The plus button sits to the left of the minus button at the bottom of the list." width="488">

3. [Choose how much access to grant](https://support.apple.com/en-us/149699).
   - **Choose Apps** limits control to apps you select. Add each app you need and choose **Ask First** or **At Any Time** for each. Some desktop-wide commands may be unavailable.
   - **Override System Protections** allows control of your entire Mac, including access to background windows and keystrokes. Choose this only if you trust Agent Host and need that access.

**Is Allow dimmed?** For full control, scroll to the bottom of the warning and review every item. Click **OK** beside each one you accept. Once all items are acknowledged, click **Allow System & App Protection Override**. Authenticate and click **Modify Settings** if prompted.

<img src="docs/permissions/control-granted.png" alt="Example of full control for AnemllAgentHost. Use the Info button on the right to review access." width="488">

**macOS 27.0–27.2** — Open **Device Control and Data Access** and turn on **AnemllAgentHost**. If it’s missing, click **+** and select it in **Applications**. Earlier macOS releases call this setting **Accessibility**. The current Agent Host release requires macOS 27 or later.

**Back in Permissions**

- Click **Grant Screen Recording** so Agent Host can read the screen. In **Screen & System Audio Recording**, enable **AnemllAgentHost** for screen capture. Choose **Quit & Reopen** if prompted.

  <img src="docs/permissions/recording.png" alt="Screen &amp; System Audio Recording enabled for AnemllAgentHost" width="488">

- For voice commands, click **Grant Microphone** and allow access. If you previously declined, enable **AnemllAgentHost** in **Privacy & Security → Microphone**.

  <img src="docs/permissions/microphone.png" alt="Microphone enabled for AnemllAgentHost" width="488">

- Check for **Granted** beside each permission you enabled, then click **Next**.

### What stays on your Mac

For fully local inference, choose **Core AI Only** or run **Forge on this Mac**. Your audio, command text and screen context stay on the Mac during inference. Model downloads and update checks contact Hugging Face. Actions you request in online apps still use those apps’ network connections.

**With a remote planner**, speech recognition stays local. The planner can receive the transcribed command and desktop context such as window titles, control labels and text read from the screen. If local Gemma Vision needs help, a remote vision model may also receive an image of the active window.

For a custom API, **Allow this API as remote Vision fallback** is on by default. Turn it off to keep images local. The planner can still receive text.

### Using the command panel

Agent Host starts transcribing as you speak. Common commands like scrolling and zooming can run immediately without waiting for the planner.

| Task | How |
|---|---|
| Give one command | Hold **⌥Z** (Option-Z), speak and release. The microphone returns to muted. |
| Give several commands | Press **⌥A** (Option-A) and pause between commands. Say **“mute”** or press **⌥A** again to stop listening. |
| Type a command | Choose **Type** in the menu bar, enter the command in **Control computer** and press **Return**. |
| Review or repeat a command | Open **Recent** on the panel or **Settings → Previous Commands**. Choose **Why**, **Edit** or **Retry**. |
| Approve each step | Turn on **Settings → Guided mode**. Answer **yes** or **no** when prompted. |

The agent asks for confirmation before sensitive actions such as quitting an app or sending a message. You can answer by voice. The floating panel leaves keyboard focus in your active app while you speak.

Change either shortcut in the menu bar. Use the panel’s **Planner** menu to start or stop local Forge and check its connection.

### Local models and updates

The host runs native Swift and C with Apple Core AI and requires no Python runtime.

| Core AI model | Purpose | Approximate download |
|---|---|---:|
| Whisper small.en | English speech recognition | 485 MB |
| Gemma 4 E2B + Vision | Screen inspection and basic offline planning | 2.79 GB |
| EmbeddingGemma 2 | Matching requests to apps, controls and menu items | 564 MB |
| Jeff for macOS (optional) | Ranking likely controls | 1.53 GB |

See [model credits and licenses](#acknowledgments--upstream-credits). Use **Check Updates** in the menu bar to check for app and model updates. The updater verifies the app signature and checksums and reuses unchanged model files.

### Diagnostics

Local transcript logging is **off by default**. To include spoken commands in the owner-only diagnostic log, enable **Settings → Log transcripts locally (CC.log)** or launch with `--cc-transcripts`. The log rotates at 1 MiB.

```sh
tail -n 60 -F "$HOME/Library/Logs/AnemllAgentHost/CC.log"
```

---

## From UI automation to voice control

We built the original ANEMLL Agent Host to help us develop software. It let coding agents inspect a running app, operate its controls and check the result on screen. We added speech and a **macOS desktop world model** so you can use those same capabilities directly, by voice or keyboard.

The project brings together several years of ANEMLL research on running models efficiently on Apple silicon. Consider a request like **“Make this a PDF.”**

- **Speech and screen context.** [Whisper](Whisper.md) transcribes your request locally. The [desktop world model](docs/CC-world-model.md) helps the agent work out what “this” refers to by tracking visible windows, tabs and controls across displays and Spaces. If a window is hidden, the agent can remember where it was. It must see the window again before acting on its contents.
- **Matching by meaning.** Our [embeddings work](https://github.com/Anemll/anemll-embeddings) uses EmbeddingGemma 2 to connect your words to controls such as **Export as PDF…**, even if you never said “export.” Gemma 4 E2B Vision can inspect the screen locally when labels alone leave gaps.
- **Fast decisions.** Building on our [System 1 research](https://github.com/Anemll/system1-ane), we adapted Jeff, a small model that ranks likely controls in parallel with the planner. This optional second opinion cannot trigger a click on its own.
- **Multi-step planning.** We optimized Qwen inference in [ANEMLL Forge](https://github.com/Anemll/anemll-forge) so Qwen 35B can plan tasks on your Mac. For example, the planner can choose **Export as PDF…**, then inspect the dialog that opens before deciding what to do next.

## Architecture & Documentation

- [Architecture Overview](docs/CC-architecture.md)
- [Agentic Tool-Calling Loop](docs/CC-agentic-loop.md)
- [Persistent Desktop World Model](docs/CC-world-model.md)
- [Recent Commands & Retry Design](docs/CC-command-history.md)
- [Installer & Model Manager Spec](docs/CC-installer-spec.md)
- [Repository Engineering Rules](AGENTS.md)
- [Native Whisper Notes](Whisper.md) & [Gemma Notes](Gemma/README.md)

---

## Building from Source

Use an **Apple silicon Mac** with **Xcode and the macOS 27 SDK**. This repository includes the [Gemma 4 E2B runtime](AnemllAgentHost/Gemma4Native/) and the Swift tokenizer. You can build Agent Host without a separate Forge checkout or model downloads.

Open `AnemllAgentHost.xcodeproj` in Xcode or run this command from the repository root to sign the app for local testing.

```sh
xcodebuild -project AnemllAgentHost.xcodeproj \
  -scheme AnemllAgentHost -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/CC \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
```

Open `build/CC/Build/Products/Release/AnemllAgentHost.app` and use **Setup & Models** to download the [Core AI models](https://huggingface.co/anemll/anemll-agent-coreai). If Xcode reports `Skipping local Gemma worker`, it skipped an [optional helper](Gemma/README.md#build). The app includes the in-process Gemma runtime.

For local-only testing, omit the development flags `--qwen-test` and `--qwen-m6b`. They enable remote test servers, including for vision requests.

### Packaging a release

To distribute a signed, notarized DMG, use your Developer ID and notary profile. The packaging script can bundle the Forge app for Qwen planning.

```sh
scripts/build-dmg.sh \
  --out build/AnemllAgentHost.dmg \
  --sign "Developer ID Application: <Your Team>" \
  --notarize --keychain-profile <keychain-profile>
```

---

## Optional External MCP / HTTP Bridge (`127.0.0.1:8765`)

> Only needed if you want external coding agents (**Claude Code**, **Codex**, **Pi**, or custom MCP clients) to inspect or operate windows via HTTP/MCP. Local Computer Control does **not** require this bridge.

Expand **External MCP / HTTP Bridge (Optional)** in the menu bar popover to start/stop the localhost server, rotate tokens, install agent skills, or manage scoped client tokens.

### Client Access & Scoped Tokens

Choose **Client access…** when the bridge is running to issue least-privilege tokens per client. Every token can list window IDs, app names, geometry, and pointer positions; grant additional scopes as needed:

| Permission | What the client can do |
| --- | --- |
| **Text, titles and OCR** | Read window titles, inspect accessible controls, and request window OCR |
| **Window images** | Receive inline PNGs of windows (may contain readable private text) |
| **Point, click and scroll** | Operate the virtual Agent pointer in a window (adding Text enables guarded links and field replacement) |

- Scoped clients must supply both `window_id` and `pid` and cannot target the host itself, send system input, capture whole displays, write files, or open arbitrary new pages.
- Stopping/restarting the bridge or rotating the main token revokes all client tokens.
- Mutating REST/MCP input calls accept an optional UUID `request_id` for idempotent retries (in-memory cap: 1,024 keys per credential per session).

### MCP Endpoint

Streamable HTTP JSON-RPC endpoint at `POST http://127.0.0.1:8765/mcp` with `Authorization: Bearer $ANEMLL_TOKEN`:

```bash
curl -s \
  -H "Authorization: Bearer $ANEMLL_TOKEN" \
  -H "Content-Type: application/json" \
  -X POST "http://127.0.0.1:8765/mcp" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
```

### Capture Formats & Coordinates

- **Window OCR (text-only models):** returns recognized text and window-relative `click_x`/`click_y` offsets without encoding a PNG:
  ```json
  {"window_id":123,"pid":456,"ocr":true,"cursor":false,"save_to_file":false,"return_base64":false,"max_dimension":1120,"resize_mode":"scale"}
  ```
- **Inline PNG (vision models):** set `"return_base64":true` and `"save_to_file":false`.
- Global screen points and image pixels both start at the top-left. Pass `capture_id` + `space: "image_pixels"` to map pixel offsets back to window coordinates cleanly.

### Virtual Agent Pointer & Window Inspection

- REST and MCP default to the separate virtual **Agent** cursor (blue arrow badge, click-through, auto-hides after 6 s) without moving your physical mouse.
- Check `GET /health` for `default_pointer == "agent"` and `system_input_allowed == false` before sending input. Physical system input requires both explicit opt-in (**Gear → Allow system input until Stop**) and `"pointer":"system"` on each request.

| REST action | MCP tool | Default behavior |
|---|---|---|
| `POST /inspect_window` | `anemll_inspect_window` | Snapshot visible Accessibility controls (excludes field values & secure fields) |
| `POST /move` | `anemll_move` | Move the blue virtual arrow to `x`, `y` |
| `POST /click` | `anemll_click` | Press accessible control at `x`, `y` |
| `POST /scroll` | `anemll_scroll` | Scroll at `x`, `y` or last agent position |
| `POST /focus` | `anemll_focus_window` | Anchor agent pointer in a window without stealing keyboard focus |
| `POST /click_window` | `anemll_click_window` | Press accessible control in a specific window (supports `link_url`, `expected_role`, `expected_title`) |
| `POST /scroll_window` | `anemll_scroll_window` | Adjust accessible scroll bar in a window (`unit: "fraction"`) |
| `POST /set_text_window` | `anemll_set_text_window` | Replace a supported field’s value (supports `expected_value` guard) |

### Agent Skills & Pi Extension

- **Install Skills** (in the bridge section) or `./install-skill.sh` installs the bundled [ANEMLL skill](AnemllAgentHost/skills/SKILL.md) to `~/.claude/skills/`, `~/.codex/skills/custom/`, and `~/.agents/skills/`.
- `./install-skill.sh --pi` installs the optional [Pi skill & extension](pi/anemll-macos-agent/SKILL.md). For optional remote SSH vision in Pi (`/mac vision WINDOW_ID [question]`), set `ANEMLL_VISION_SSH_HOST` to a trusted host running ANEMLL Forge on loopback port `8099` (override via `ANEMLL_VISION_SSH_PORT`).
- See **[CLAUDE_INSTRUCTIONS.md](CLAUDE_INSTRUCTIONS.md)** for full HTTP / MCP API reference.

### Permissions Reset (Recompile / Stale TCC Cache)

If you recompile with a different signing identity and macOS caches stale permissions, use **Gear (⚙️) → Reset & Restart** to clear TCC entries and re-grant permissions cleanly. Updates signed by the same Developer ID team (`Anemll LLC`) preserve permissions automatically.

---

## Acknowledgments & Upstream Credits

- **Google DeepMind** — [Gemma 4 E2B IT](https://huggingface.co/google/gemma-4-E2B-it) and [EmbeddingGemma 2](https://huggingface.co/google/embeddinggemma-2) (Apache 2.0 / Gemma Terms of Use & Prohibited Use Policy)
- **OpenAI**, **Georgi Gerganov** & contributors — [Whisper small.en](https://github.com/openai/whisper), `ggml`, and `whisper.cpp` (MIT)
- **Qwen Team (Alibaba Cloud)** & **mstrasser** — [Qwen3.5-0.8B](https://huggingface.co/Qwen/Qwen3.5-0.8B) and [Jeff v1.3](https://huggingface.co/mstrasser/jeff-base) (Apache 2.0)
  - **MacPaw Research** — [Screen2AX-Tree](https://huggingface.co/datasets/macpaw-research/Screen2AX-Tree) (Apache 2.0), public macOS accessibility tree dataset used in training the optional Jeff macOS v4 UI control classifier

See [ACKNOWLEDGMENTS.md on Hugging Face](https://huggingface.co/anemll/anemll-agent-coreai/blob/main/ACKNOWLEDGMENTS.md) for full model-level attribution and SHA-256 details.

---

## License & Disclaimer ("AS IS")

Licensed under the **Apache License, Version 2.0** — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

> **DISCLAIMER OF WARRANTY & LIMITATION OF LIABILITY ("AS IS"):**
> THIS SOFTWARE, INSTALLER, AND ALL ASSOCIATED MODEL WEIGHTS ARE PROVIDED STRICTLY **"AS IS"** AND **"AS AVAILABLE"**, WITHOUT WARRANTY, REPRESENTATION, GUARANTEE, OR PROMISE OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING WITHOUT LIMITATION ANY WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE, ACCURACY, SAFETY, OR NON-INFRINGEMENT. TO THE MAXIMUM EXTENT PERMITTED BY APPLICABLE LAW, IN NO EVENT SHALL **ANEMLL LLC** OR ITS CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING DATA LOSS, UNINTENDED DESKTOP ACTIONS, SYSTEM MALFUNCTION, OR COMMERCIAL LOSS) ARISING OUT OF OR IN CONNECTION WITH THE USE OF THIS SOFTWARE OR MODELS. YOU ASSUME ALL RISK AND SOLE RESPONSIBILITY FOR REVIEWING AND AUTHORIZING ALL ACTIONS PERFORMED ON YOUR SYSTEM.

Copyright 2026 ANEMLL LLC.
