# Finding a shot and verifying an edit

**Recommendation.** Start with a read-only Resolve test. Ask for a shot, interrupt with a separate question, then correct the sequence or track. Check whether the host still finds the right frame. Make the first write test a reversible marker in a disposable project.

The Swift host now keeps recent clarifications with the task. The media index and editor connections below are proposed extensions. No live editor integration was used for these measurements.

## Where embeddings help

[Gemini Embedding 2](https://ai.google.dev/gemini-api/docs/embeddings) is available through Google's hosted API. [EmbeddingGemma 2](https://huggingface.co/google/embeddinggemma-2/blob/c3f2237ce16fe33d1bb9dab8692c29c79865bdeb/embedding_gemma2_documentation.md) supports text, images, audio and video in one vector space. Speech is an audio input. The local [ANEMLL packages](https://huggingface.co/anemll/anemll-embeddinggemma-2-ane) tested here expose text, image and audio encoders. The app currently embeds text. It uses separate speech recognition and vision paths.

1. **Keep exact references in Swift.** Track project and sequence identifiers, clip identity, track, timebase, frame offsets, revision and observation time. Treat a spoken correction as an update to one task. Use Whisper for exact words, numbers, timecodes and negations.
2. **Index media in the background.** Start with scene boundaries and sparse timestamps. Associate each sampled frame, timestamped transcript span and short audio window with the same source clip and interval. Store source positions separately from timeline positions. An edit can move a clip or change its speed without changing its source media. Keep embeddings local and scoped to the selected project. Avoid continuous desktop recording.
3. **Retrieve by meaning.** For “the bridge just after the applause”, search frames for the bridge and audio for applause. Evaluate “after” against actual time ranges in the requested sequence. Retrieve from the transcript first for dialogue. Use raw speech as a second query if recognition is weak or the search is visual. Preserve candidates from both searches. Separate model versions and embedding spaces.
4. **Refine and verify.** Inspect nearby frames at finer intervals. Give Jeff a small set of labeled candidates with their track and region. Ask Gemma or the planner to resolve remaining ambiguity. A similarity score alone supplies no permission to edit. If two clips fit, ask which one and keep that choice attached to the goal.

## Editor connection

Discover available tools and their schemas first. Prefer a local read-only adapter that can return project, sequence, selection, clips, timebase and markers. [Premiere UXP](https://developer.adobe.com/premiere/uxp/ppro-reference/classes/project) exposes the active sequence and [marker access](https://developer.adobe.com/premiere/uxp/ppro-reference/classes/markers). Community MCP implementations exist for [Premiere](https://github.com/hetpatel-11/adobe_premiere_pro_mcp) and [Resolve](https://github.com/samuelgursky/davinci-resolve-mcp). Inspect the installed server's actual capabilities, transport and permissions before enabling it.

For a mutation, bind one executor to the live project, sequence, clip and expected frame. Recheck identities and visibility immediately before acting. If a marker write times out, query the marker list at that exact frame before any retry. Record a matching change once. If the result is ambiguous, pause. A second attempt through the GUI could duplicate a successful write. Keep destructive confirmation in the host. Remembered or hidden state can guide discovery only.

## Measurements on Apple M5

The native Swift test used the app's in-process label engine, a warm query and 96 candidate strings. Each cold row introduced fresh, unique labels. The test excludes speech recognition, desktop scanning and planner generation.

| Labels to encode during the request | Calls | Median | p95 |
| --- | ---: | ---: | ---: |
| 0 | 36 | 28.8 ms | 31.7 ms |
| 4 | 12 | 138.3 ms | 157.9 ms |
| 8 | 12 | 231.5 ms | 245.4 ms |

Model initialization took 799 ms in this run. Preparing the first 12 labels took 336 ms. Prefer indexing changed controls before the user finishes speaking. Keep foreground work bounded and report partial coverage when an uncached candidate could not be scored.

The [offline comparison](../Tests/check-multimodal-retrieval.py) used local Core AI and one synthetic US English voice. The text input was the exact script. Only the audio encoder reported full Neural Engine placement in this test. The text and image encoders reported GPU placement.

| Operation | Samples | Median | p95 |
| --- | ---: | ---: | ---: |
| Encode text query | 36 | 31.4 ms | 36.5 ms |
| Encode spoken query | 36 | 67.3 ms | 85.4 ms |
| Encode sample sound | 8 | 119.3 ms | 150.3 ms |
| Encode still image | 16 | 164.6 ms | 187.3 ms |
| Rank 2,048 cached vectors with NumPy | 100 | 0.019 ms | 0.026 ms |

| Correct first result | Exact text | Spoken audio | Equal score average |
| --- | ---: | ---: | ---: |
| Still image | 13/16 | 15/16 | 15/16 |
| Sound effect | 5/8 | 3/8 | 5/8 |
| Editor command | 10/12 | 9/12 | 9/12 |

The samples are small, every query has a target, and the stills are independent demo images. These results do not measure live voice accuracy, video decoding or frame-level localization. Test ambient speech, look-alike clips, absent targets, negation and repeated edits before trusting an automatic choice.

## Multi-turn regression

The [Swift replay](../Tests/TaskContinuityChecks.swift) uses simulated tools and a scripted planner. Two 100-run batches per version were run in alternating order with optimization enabled. Earlier median times were 4.77–4.90 ms for the whole replay with seven failed checks. The updated version took 5.43–5.51 ms with all checks passing. This measures host logic. A live end-to-end test must include prompt prefill, generation, editor response and verification.

For the next benchmark, keep projects and source assets separate across data splits. Score correct project and frame, corrections retained, unnecessary actions, duplicate writes, safe abstentions and time to verified completion. The local AgentNet index found five Resolve tasks on macOS, including 24-step and 38-step examples. Its ten Premiere examples ran on Windows. Use those for planning tests and collect separate macOS evidence for UI behavior.
