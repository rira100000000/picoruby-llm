# picoruby-llm

LLM API client for PicoRuby. Talks to OpenAI-compatible endpoints and
Anthropic's Messages API from microcontrollers (Raspberry Pi Pico W /
Pico 2 W, ESP32) over HTTPS.

## Usage

```ruby
require 'llm'

llm = LLM::Client.new(
  provider: :anthropic,            # :openai (default) / :anthropic / :gemini
  api_key:  File.read("/home/key.txt").chomp,
  model:    "claude-haiku-4-5",
  system:   "Answer in one short Japanese sentence.",
  max_tokens:  128,
  max_history: 6                   # bounded conversation memory
)

puts llm.chat("Hello!")            # stateful: keeps trimmed history
puts llm.ask("One-shot question")  # stateless: minimal heap usage
llm.reset                          # clear history
```

OpenAI-compatible local/proxy endpoints (Ollama, LM Studio, gateways):

```ruby
llm = LLM::Client.new(
  provider: :openai,
  host: "my-gateway.local",        # overrides api.openai.com
  api_key: "none",
  model: "llama3"
)
```

Gemini (uses Google's OpenAI-compatible endpoint, so request/response
handling is shared with the `:openai` provider):

```ruby
llm = LLM::Client.new(
  provider: :gemini,
  api_key:  gemini_api_key,
  model:    "gemini-2.5-flash"
)
```

## Design decisions (microcontroller constraints)

- **No streaming (v1).** `picoruby-net-http` buffers full responses before
  parsing, so SSE is not reachable from this layer yet. Keep `max_tokens`
  small; a Pico W heap after TLS is ~100KB.
- **`JSON::Digger` for extraction.** Responses are never fully parsed into
  Ruby objects; only `choices.0.message.content` (OpenAI) or
  `content.0.text` (Anthropic) is materialized. Error messages are dug
  out the same way.
- **Bounded history.** `LLM::Messages` drops oldest turns beyond
  `max_history`, so long conversations cannot exhaust the heap.
- **No keyword arguments.** A single options Hash keeps mruby/c happy.
- **TLS.** `VERIFY_PEER` by default; pass `ca_file:` with a root cert on
  the device filesystem, or `insecure: true` for development only.

## Testing

Tests are written with [picotest](https://github.com/picoruby/picoruby/tree/master/mrbgems/picoruby-picotest),
the standard test framework for picoruby mrbgems. Place this gem under a
[picoruby](https://github.com/picoruby/picoruby) checkout's `mrbgems/`
directory (submodule or symlink, same as picoruby-funicular) and run:

```
rake test:gems:picoruby[picoruby-llm]
```

The tests stub only the HTTP transport (`Client#post_json`), verifying
request shapes for all providers, Digger extraction, history trimming,
and error handling — no network or broker required.

## Roadmap

- [ ] Device verification on Pico 2 W (TLS handshake heap headroom)
- [x] `picotest` tests for in-repo CI
- [ ] Tool use / function calling -> dispatch to GPIO/I2C handlers
- [ ] Streaming once a chunk-yielding read lands in picoruby-net-http
