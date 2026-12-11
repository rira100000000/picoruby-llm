# Picotest tests. Run from a picoruby checkout with this gem placed
# under mrbgems/ (submodule or symlink), same as picoruby-funicular:
#
#   rake test:gems:picoruby[picoruby-llm]
#
# The HTTP transport (Client#post_json) is stubbed via a subclass, so no
# network is needed. Request building and Digger-based extraction are
# exercised against canned responses.

class FakeResponse
  attr_reader :code, :body

  def initialize(code, body)
    @code = code
    @body = body
  end
end

class LLMTestClient < LLM::Client
  attr_reader :captured
  attr_accessor :fake

  private

  def post_json(host, path, headers, body)
    @captured = {host: host, path: path, headers: headers, body: body}
    @fake
  end
end

class LLMTest < Picotest::Test
  OPENAI_BODY = '{"id":"x","choices":[{"index":0,"message":{"role":"assistant","content":"Hello from OpenAI"},"finish_reason":"stop"}],"usage":{"total_tokens":10}}'
  ANTHROPIC_BODY = '{"id":"m","content":[{"type":"text","text":"Hello from Claude"}],"stop_reason":"end_turn"}'
  ERROR_BODY = '{"error":{"message":"Invalid API key","type":"auth"}}'

  def build_client(opts, code, body)
    c = LLMTestClient.new(opts)
    c.fake = FakeResponse.new(code, body)
    c
  end

  def test_openai_chat
    c = build_client(
      {provider: :openai, api_key: "sk-test", model: "gpt-4o-mini", system: "Be brief.", max_tokens: 64},
      "200", OPENAI_BODY
    )
    reply = c.chat("Hi")
    assert_equal "Hello from OpenAI", reply
    assert_equal "Bearer sk-test", c.captured[:headers]["Authorization"]
    assert_equal "api.openai.com", c.captured[:host]
    assert_equal "/v1/chat/completions", c.captured[:path]
    req = JSON.parse(c.captured[:body])
    assert_equal "system", req["messages"][0]["role"]
    assert_equal "Be brief.", req["messages"][0]["content"]
    assert_equal({"role" => "user", "content" => "Hi"}, req["messages"][1])
    # history keeps the assistant reply
    assert_equal 2, c.messages.size
  end

  def test_anthropic_ask
    a = build_client(
      {provider: :anthropic, api_key: "ak", model: "claude-haiku-4-5", system: "Be brief."},
      "200", ANTHROPIC_BODY
    )
    reply = a.ask("Hi")
    assert_equal "Hello from Claude", reply
    assert_equal "ak", a.captured[:headers]["x-api-key"]
    req = JSON.parse(a.captured[:body])
    # system goes top-level, never into messages
    assert_equal "Be brief.", req["system"]
    req["messages"].each do |m|
      assert m["role"] != "system"
    end
    assert_equal 256, req["max_tokens"]
    # ask() is stateless
    assert_equal 0, a.messages.size
  end

  def test_history_trimming
    t = build_client(
      {provider: :openai, api_key: "k", model: "m", max_history: 4},
      "200", OPENAI_BODY
    )
    5.times { |i| t.chat("msg#{i}") }
    # size may be below the limit once "assistant"-first items are trimmed
    assert t.messages.size <= 4
    roles = []
    t.messages.each { |m| roles << m[0] }
    assert_equal "user", roles[0]
    sent = JSON.parse(t.captured[:body])["messages"]
    # no system prompt set here, so the request must start with a user turn
    assert_equal "user", sent[0]["role"]
  end

  def test_api_error
    e = build_client({provider: :openai, api_key: "bad", model: "m"}, "401", ERROR_BODY)
    begin
      e.chat("Hi")
      assert false
    rescue LLM::APIError => ex
      assert_equal "Invalid API key", ex.message
      assert_equal 401, ex.status
    end
  end

  def test_custom_host
    o = build_client(
      {provider: :openai, api_key: "x", model: "llama3", host: "my-gateway.local"},
      "200", OPENAI_BODY
    )
    o.ask("Hi")
    assert_equal "my-gateway.local", o.captured[:host]
  end

  def test_gemini_openai_compat
    g = build_client(
      {provider: :gemini, api_key: "gk", model: "gemini-2.5-flash"},
      "200", OPENAI_BODY
    )
    reply = g.ask("Hi")
    assert_equal "Hello from OpenAI", reply
    assert_equal "generativelanguage.googleapis.com", g.captured[:host]
    assert_equal "/v1beta/openai/chat/completions", g.captured[:path]
    assert_equal "Bearer gk", g.captured[:headers]["Authorization"]
  end

  def test_unknown_provider
    assert_raise(LLM::Error) do
      LLM::Client.new({provider: :nope, api_key: "k", model: "m"})
    end
  end
end
