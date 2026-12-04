# Engine test cases

One JSON file per case in `tests/<engine>/`; add or edit files, no code to change. Run them with
`kata engines [engine] test` (or `./scripts/test.ps1 -Engine <engine> [-Case name] [-BinaryDir dir]`).

A case starts the server with the command this machine's Dojo generated for `model` (so the model must be
configured and downloaded here), with only the engine binary replaced, sends one request and checks the answer.

| Key | Meaning |
| --- | --- |
| `name` | Shown in the result table; also what `-Case` filters on |
| `model` | A model id of Dojo (a key of `models` in `generated/llama-swap.yaml`) |
| `loadTimeoutSeconds` | Optional, how long the server may take to be ready (default 300) |
| `request.path`, `request.body` | The `POST` sent to the server |
| `expect.status` | HTTP status (default 200) |
| `expect.maxSeconds` | How long the answer may take (default 600) |
| `expect.minBytes` | Smallest acceptable answer, for audio or other binary answers |
| `expect.field` | A path in the JSON answer, such as `choices.0.message.content`; it must not be empty |
| `expect.contains`, `expect.minLength` | Checks on that field |

```json
{
  "name": "chat",
  "model": "qwen3.8-27b",
  "request": { "path": "/v1/chat/completions", "body": { "messages": [{ "role": "user", "content": "2+2?" }] } },
  "expect": { "field": "choices.0.message.content", "contains": "4", "maxSeconds": 120 }
}
```

The binary tested is the Kata build of the adopted tag recorded by `build`, else the install of that tag in Dojo.
Nothing runs while Dojo has a model loaded (`-Force` overrides). Server logs and answers are in
`_work/test/logs/`; times are shown next to those of the previously tested tag.
