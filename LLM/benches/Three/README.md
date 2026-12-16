# Three.js scene bench

The same prompt, sent to different models, one subdirectory per model. Each
directory holds a fully self-contained `index.html` generated from the prompt
below, so results can be compared later — opened side by side in a browser, or
read as source.

## The prompt

Verbatim, sent as the only user message:

> Build an interactive 3D scene using Three.js depicting a vibrant theme park on a tropical island surrounded by the sea. Include OrbitControls so I can freely rotate, zoom, and pan around the island. Populate the park with a winding roller coaster (with a moving coaster train), a spinning Ferris wheel, colorful booths/tents, pathways, and trees. Add animated ocean waves, warm sunlight with soft shadows, and a bright sky.

Notes on conditions, for reproducibility:

- The prompt above is the creative task only. The harness message that carries
  it also tells the model where to store the result
  (`store in LLM/benches/Three/$model-name-used-on-llama.cpp-endpoint`); that
  sentence is plumbing, not part of the prompt.
- The model is reached through a fixed harness (qwen-code CLI against the
  model's OpenAI-compatible endpoint, default system prompt). Keep the harness
  constant across models or the comparison measures the harness, not the model.
- The model name used for the directory comes from the serving endpoint, not
  guesswork: `curl -s http://<host>:8080/v1/models` -> `"model": "<name>"`.

## Layout

    LLM/benches/Three/
    ├── README.md
    └── <model-name>/        # one dir per model, named as the endpoint reports it
        └── index.html       # self-contained: opens from file://, works offline

Self-contained means the libraries are inlined in the HTML (no CDN, no
external assets), so entries stay openable years later without network access.

## Entries

| Directory | Model | Server | Date |
|---|---|---|---|
| `Qwen4-35B-A3B-Q8_0-MTP/` | Qwen4-35B-A3B-Q8_0-MTP (Q8_0 + Q8_0 MTP head) | llama.cpp b1-9a576d6 @ 192.168.100.8:8080 | 2026-12-16 |

Each `index.html` is self-describing: a provenance comment at the top of the
body records the exact prompt, the model, and the llama.cpp `build_info`
(read live from `GET /props`), and the on-screen credit line shows the same.
A directory copied elsewhere keeps its provenance.

## Running and comparing

Open any `index.html` directly in a browser, or serve the whole bench:

    python3 -m http.server 8000 --bind 0.0.0.0 --directory LLM/benches/Three

then browse to `http://<host>:8000/<model-dir>/`.

## Comparison checklist

Requested features, per scene:

- [ ] island surrounded by sea
- [ ] OrbitControls: rotate, zoom, pan
- [ ] winding roller coaster with a *moving* train
- [ ] spinning Ferris wheel
- [ ] colorful booths/tents
- [ ] pathways
- [ ] trees
- [ ] animated ocean waves
- [ ] warm sunlight with soft shadows
- [ ] bright sky

Beyond the checklist: console errors on load, frame rate, how faithfully the
scene matches the prompt, code readability, and whether the model needed
follow-up prompts to fix breakage (record any such fixes in the entry table).

## Adding an entry

1. Point the harness at the model's endpoint, send the prompt verbatim, and
   save the result as `<model-name>/index.html` (self-contained preferred).
2. Add a row to the table above.
3. Put the provenance comment (prompt, model, server build) at the top of the
   HTML body.