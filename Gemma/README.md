# Computer Control with Gemma 4 E2B

Version 0.5.0 (0) uses a floating command field, continuous on-device English voice sessions and short local answers. The native worker uses the 4K Core AI Tree8 decoder and SentencePiece tokenizer from Forge. It has no desktop controls, model server, Pi credentials or network client. The host validates app names and draft text against your original words. The field and voice controls work independently of the HTTP server.

## Qwen 35B test

In the **…** menu, select a **Qwen server** and enable **Qwen 35B test**. M5 runs entirely on this Mac. M6 sends finalized command text and relevant names to your M6 via SSH. While the field is empty and muted, use the blue server menu below the field to change servers. **Off** disables Qwen and cancels any active turn. Settings apply only to this launch.

For a fresh launch with test mode enabled, use `open /path/to/AnemllAgentHost.app --args --qwen-local` for M5 or `--qwen-test` for M6. Append `--command-panel` to show the input without starting a microphone. See [build 22](../docs/CC-build22.md) for data handling and [build 23](../docs/CC-build23.md) for local Forge setup and timing. Validated app commands and local tab reads resume without waiting for Qwen. The line under the field updates separately.

## Try it

1. Check the Gemma folder and the ⌥A switch in the Agent menu. Choose **Type** to open a muted input. Enter “Open Safari” and press Return, or click the arrow.
2. Press **Option-A** or click the mic to listen. Allow **Microphone** when macOS asks. The ANEMLL icon, input level and live transcript indicate listening. Say “Open Safari” and pause for about 0.85 seconds. The host checks the installed app name and verifies that a window comes forward. It pauses audio capture during processing. When **Listening** returns, speak again without pressing a key. The input stays visible.
3. Press **Option-A** again during the session or click **×** to close and discard unfinished speech. Say “mute” or “mute mic”, click Stop or press Escape in the panel to mute and keep the field open. Click the microphone to resume. Typing in the field switches to keyboard input. The arrow runs typed commands only.
4. Ask “What is the capital of France?” and pause for about 1.2 seconds. For native tabs, try “Which tab is active?”, “List tabs” or “Find the tab named Research in the other window”. The host reads tab labels without reading page contents. With the server and agent cursor enabled, the pointer can indicate the start and destination within that window.
5. For a Pi draft, run `./install-skill.sh --pi` once. In a new regular `pi` session or after `/reload`, run `/mac voice`. Keep the editor empty and that tab active. Press Option-A, say “Paste into active Pi command status”, pause, say “over” and pause. Verify the draft and press Enter yourself to submit. Use `/mac voice off` to disconnect. The receiver closes when the session ends.

Only Pi dictation uses a separate final “over” with at least 0.5 seconds of quiet before it and 0.65 seconds after. The word “over” in “look over the changes” stays in the text. For a literal final “over”, finish manually using Return before the silence interval elapses. A silent 45-second recognition window renews automatically. A timeout with unfinished text, a changed final transcript, a failed Pi draft or a microphone fault pauses listening for review. Unrecognized commands show a brief reply and listening resumes. Sleep or a user-session change dismisses the panel.

Responses stay visible for at least four seconds, or two seconds plus one second per three words. Hover over the reply to pause its timer. It passes clicks through. The reply uses the system appearance and a contrasting outline. Displaying a reply never requires screen recording.

Local Gemma questions retain at most two recent exchanges in memory for two minutes or until you close the panel. The worker counts actual input tokens and drops whole older exchanges until the prompt fits 512 tokens or only the current question remains. It reserves 96 tokens for the answer. Each command uses a new prompt with 12 output tokens and no conversation history. Native tab labels are never added to Gemma history. Answers are display-only. No desktop action runs from an answer.

Pi draft delivery requires Accessibility and a terminal that exposes the selected tab's title to macOS. The extension marks the tab with a temporary CC identifier. The agent checks it before listening and again after inference. If the tab changes, the editor is busy or has a draft, the command stops. Try Terminal.app with the custom title visible if the identifier is hidden. The local receiver uses a private, per-session Unix socket under `~/.pi/agent/voice`. It can only insert a single line into an empty editor. It cannot submit, use the clipboard or move the physical cursor.

The app never saves audio or sends speech to a cloud speech provider. For voice input, install the [native Whisper small.en bundle](../Whisper.md). For revoked permissions use the menu beside Listen. Pi treats a submitted draft as normal user input, subject to the selected Pi model and history settings. Disable the shortcut to restore normal Option-A typing.

## Native label matching

Open the **…** menu beside Listen while muted. **Use app, window and terminal tool names** controls automatic vocabulary and the unknown-command screen lookup. **Speech vocabulary…** stores up to 32 comma-separated names locally. Spell a name the way you want it written. Empty the field and save to clear it.

**Native EmbeddingGemma label matching** defaults on when both the helper and weights are available. To test, ask “Make it bigger” in a window exposing Zoom In and Zoom Out through Accessibility. The separate native process ranks up to 32 short labels. Gemma receives the request and up to three candidates. A suggested control is never pressed. See the [data flow and limits](../docs/CC-architecture.md#version-050-build-0-on-macos).

The optional native helper uses the ANEMLL EmbeddingGemma 2 export under `~/.anemll-embeddings/ane`. Keep `host/tokenizer.model`, `host/embed_tokens.safetensors` and the full `text_embeds_s320/text_embeds_s320.aimodel` package together. Set `CC_NATIVE_INDEX=NO` at build time to omit the helper. Normal builds need no Python or LiteRT for retrieval.

## Page context and speech

Native Whisper streams partial transcripts for feedback and local read-only preparation. Only the final recognition can request a verified action. For “What is this page about?”, local Gemma receives bounded visible static text and the page title. Link targets come from the active web area. Addresses and raw page text are excluded from remote model requests. “Go there” rechecks the remembered link against the current document.

## Following a reference

“Other window” requires precisely two identifiable visible windows in the same front app. If two tabs were presented and one is selected, “Point to the other one” rechecks the identities and selection. This reference expires after two minutes. The label cache can reuse a complete foreground scan for up to 350 ms when the observer is available and the app, focus and geometry agree. Background reads and follow-ups scan again. Tab labels never enter Gemma’s request.

The **Switch tab** button appears for a unique, eligible native tab in the front window. The button rechecks focus, group, window, title and selection, sends a single Accessibility press and verifies the resulting selection. If verified, **Switch back** can restore the prior tab. A clear spoken request can switch directly. An uncertain request can offer a four-second confirmation. An app with custom tab controls or an ambiguous window can support inspection while leaving the button unavailable.

For the tab interpreter Gemma receives the user's words and one flag indicating whether a previous two-tab result is relevant. The host supplies that hint only for relative references. No screen pixels, observed titles or window identifiers enter the prompt. The reply is limited to 24 tokens. The host checks the proposed scope and title against the original input. Every new worker request has a unique ID. Cancellation can interrupt generation between batches. Loading an uncached model can still take much longer. The native text worker receives no audio. A final recognition revision that changes the command or draft requires review, even after manual finish.

## Build

The host uses Swift and Core AI for both native Whisper and Forge. Place the English speech bundle under `~/Library/Application Support/AnemllAgentHost/WhisperSmallEN`. The local worker requires no Python environment.

Use Apple silicon, macOS 27 and its Xcode SDK. Place the Forge E2B checkout next to this repository, or set the Xcode build setting `ANEMLL_FORGE_ROOT`. The checkout must contain the native Gemma sources in `research/qwen4/ios_qwen4_verify/GemmaE2B` and `coreai/swift_bridge/CoreAIBridge.swift`. Some experimental Forge checkouts have these files only in the working tree. The build reads those sources and the static SentencePiece dependency. It does not download anything or change Forge.

If the dependency has not yet been built, prepare it explicitly using Forge's pinned build script. This step requires CMake and downloads the SentencePiece source.

```sh
forge=../anemll-forge-gemma-e2b/research/qwen4/ios_qwen4_verify/GemmaE2B
mkdir -p "$forge/build/deps"
bash "$forge/tokenizer.sh" "$forge/build/deps"
```

Use `ANEMLL_SENTENCEPIECE_DEPS` to point at an alternate dependencies folder. Build in Xcode or run the following from this repository.

```sh
xcodebuild -project AnemllAgentHost.xcodeproj -scheme AnemllAgentHost \
  -configuration Debug -derivedDataPath build/CC \
  -destination 'platform=macOS,arch=arm64' CC_GEMMA=YES build
```

The normal build automatically includes the worker when dependencies are available. `CC_GEMMA=YES` makes missing dependencies a build failure. `CC_GEMMA=NO` skips the worker. The worker has its own macOS 27 deployment target so the original desktop API can still build for older Macs.

Weights stay outside the app. The default folder is `~/Library/Application Support/AnemllAgentHost/ForgeE2B`. The previous standalone export folder is supported if the new folder is missing. Set `FORGE_E2B_BUNDLE` before the first launch or choose the folder in the menu. It must contain `tree8.aimodel`, `drafter.aimodel`, `tokenizer.model` and the short bundle's lookup arrays. Cold compilation may take a minute or more. After retries for a Core AI nilError the worker requests one rebuild of the failing short-model cache entry. The worker exits after two idle minutes.

## Checks

```sh
Tests/run-voice-checks.sh
Tests/run-voice-checks.sh build/CC/Build/Products/Debug/AnemllAgentHost.app/Contents/Helpers/AgentGemma
Tests/run-native-index-checks.sh
Tests/run-native-panel-index-checks.sh build/CC/Build/Products/Debug/AnemllAgentHost.app
Tests/run-panel-checks.sh
python3 Tests/check-pi-voice.py
node --test Tests/pi-*.test.mjs
```

The panel check opens a temporary test window and uses the signed worker. These checks use synthetic audio levels, synthetic brightness samples, test transcripts and a disposable Pi terminal. No microphone audio is captured or Pi prompt submitted. To test shortcut registration before the host runs, compile `AnemllAgentHost/Voice*.swift` with `Tests/VoiceShortcutChecks.swift` using `xcrun swiftc -swift-version 5` and run the result. It sends its own Carbon event handler test messages.
