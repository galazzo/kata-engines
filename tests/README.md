# Engine test cases

One JSON file per case in `tests/<engine>/`; add or edit files, no code to change. Run them with
`kata engines [engine] test` (or `./scripts/test.ps1 -Engine <engine> [-Case name] [-BinaryDir dir]`).

A case does not name a fixed model: every machine has different models. It describes the model it needs
(`select`), and runs on a model installed in this machine's Dojo that fits: its preferred `model` when installed,
else the first one that fits. The server is started with the command Dojo generated for that model, with only the
engine binary replaced; one request is sent and the answer checked.

A case no installed model fits is **skipped**, with a message that says what to install (`needs`); that is not a
failure. When no case of the engine can run, `test.ps1` exits with 7 ("nothing was tested", the CLI shows
`no test model`) so nothing is published untested: install such a model in Dojo and run the test again.

| Key | Meaning |
| --- | --- |
| `name` | Shown in the result table; also what `-Case` filters on |
| `model` | Optional, the preferred Dojo model id (a key of `models` in `generated/llama-swap.yaml`) |
| `needs` | The model the case needs, in words, shown when none is installed |
| `select.runs` | The program the model must run (default: the binary of the engine; llama-swap: any) |
| `select.in`, `select.out` | Capabilities the model must have, such as `text`, `image`, `audio` |
| `select.match`, `select.exclude` | Regex the model must / must not match, on its command and, for a server started with `--config`, that config (such as an audio.cpp `task`) |
| `loadTimeoutSeconds` | Optional, how long the server may take to be ready (default 300) |
| `request.path`, `request.body` | The `POST` sent to the server; `{model}` in the body becomes the chosen model id |
| `expect.status` | HTTP status (default 200) |
| `expect.maxSeconds` | How long the answer may take (default 600) |
| `expect.minBytes` | Smallest acceptable answer, for audio or other binary answers |
| `expect.field` | A path in the JSON answer, such as `choices.0.message.content`; it must not be empty |
| `expect.contains`, `expect.minLength` | Checks on that field |

```json
{
  "name": "chat",
  "model": "qwen3.8-27b",
  "needs": "a chat model (LLM, GGUF) served by llama.cpp",
  "select": { "out": "text", "exclude": "--embedding|--reranking" },
  "request": { "path": "/v1/chat/completions", "body": { "messages": [{ "role": "user", "content": "2+2?" }] } },
  "expect": { "field": "choices.0.message.content", "contains": "4", "maxSeconds": 120 }
}
```

The binary tested is the Kata build of the adopted tag recorded by `build`, else the install of that tag in Dojo.
Nothing runs while Dojo has a model loaded (`-Force` overrides). Server logs and answers are in
`_work/test/logs/`; times are shown next to those of the previously tested tag.
