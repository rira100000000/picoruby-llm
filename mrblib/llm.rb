#
# LLM client for PicoRuby
#
# Design notes (microcontroller constraints):
# - No streaming: picoruby-net-http buffers whole responses (v1 limitation)
# - Response extraction uses JSON::Digger to avoid materializing the full
#   response as Ruby objects on a tiny heap
# - Conversation history is bounded (max_history) to prevent heap exhaustion
# - No keyword arguments (mruby/c compatibility); a single options Hash instead
#
require 'net/http'
require 'json'

module LLM
  class Error < StandardError; end
  class APIError < Error
    attr_reader :status, :body
    def initialize(message, status = nil, body = nil)
      super(message)
      @status = status
      @body = body
    end
  end

  # ----------------------------------------------------------------------
  # Bounded conversation history.
  # Keeps at most `limit` non-system messages, dropping oldest first.
  # ----------------------------------------------------------------------
  class Messages
    attr_reader :system

    def initialize(limit = 6, system = nil)
      @limit = limit
      @system = system
      @items = [] # [[role, content], ...] -- arrays are cheaper than hashes
    end

    def add(role, content)
      @items << [role, content]
      # drop oldest turns beyond limit (keep pairs aligned)
      while @items.size > @limit
        @items.shift
      end
      # API requires the first message to be a user turn
      while @items.size > 0 && @items[0][0] == "assistant"
        @items.shift
      end
      self
    end

    def clear
      @items = []
    end

    def size
      @items.size
    end

    def each(&block)
      @items.each(&block)
    end

    # -> Array of {"role"=>..,"content"=>..} for JSON.generate
    def to_a(include_system)
      result = []
      if include_system && @system
        result << {"role" => "system", "content" => @system}
      end
      @items.each do |item|
        result << {"role" => item[0], "content" => item[1]}
      end
      result
    end
  end

  # ----------------------------------------------------------------------
  # Provider adapters. Each knows: default host, path, headers, request
  # body shape, and where the reply text lives in the response JSON.
  # ----------------------------------------------------------------------
  class Provider
    def initialize(opts)
      @opts = opts
    end

    def host
      @opts[:host] || default_host
    end
  end

  # OpenAI and OpenAI-compatible endpoints (Ollama, LM Studio, OpenRouter,
  # Gemini-compat, etc.) -- pass opts[:host] / opts[:path] to override.
  class OpenAIProvider < Provider
    def default_host
      "api.openai.com"
    end

    def path
      @opts[:path] || "/v1/chat/completions"
    end

    def headers
      {
        "Content-Type"  => "application/json",
        "Authorization" => "Bearer #{@opts[:api_key]}"
      }
    end

    def build_body(messages, opts)
      body = {
        "model"    => opts[:model],
        "messages" => messages.to_a(true)
      }
      body["max_tokens"]  = opts[:max_tokens]  if opts[:max_tokens]
      body["temperature"] = opts[:temperature] if opts[:temperature]
      JSON.generate(body)
    end

    def extract_reply(json)
      JSON::Digger.new(json).dig("choices", 0, "message", "content").parse
    end

    def extract_error(json)
      JSON::Digger.new(json).dig("error", "message").parse
    rescue => e
      nil
    end
  end

  # Gemini via its OpenAI-compatible endpoint -- same request/response
  # shape as OpenAIProvider, only the default host/path differ.
  class GeminiProvider < OpenAIProvider
    def default_host
      "generativelanguage.googleapis.com"
    end

    def path
      @opts[:path] || "/v1beta/openai/chat/completions"
    end
  end

  class AnthropicProvider < Provider
    def default_host
      "api.anthropic.com"
    end

    def path
      @opts[:path] || "/v1/messages"
    end

    def headers
      {
        "Content-Type"      => "application/json",
        "x-api-key"         => @opts[:api_key].to_s,
        "anthropic-version" => "2023-06-01"
      }
    end

    def build_body(messages, opts)
      body = {
        "model"      => opts[:model],
        "max_tokens" => opts[:max_tokens] || 256,
        "messages"   => messages.to_a(false) # system goes top-level
      }
      body["system"]      = messages.system    if messages.system
      body["temperature"] = opts[:temperature] if opts[:temperature]
      JSON.generate(body)
    end

    def extract_reply(json)
      JSON::Digger.new(json).dig("content", 0, "text").parse
    end

    def extract_error(json)
      JSON::Digger.new(json).dig("error", "message").parse
    rescue => e
      nil
    end
  end

  # ----------------------------------------------------------------------
  # Client
  #
  #   llm = LLM::Client.new(
  #     provider: :anthropic,          # :openai / :anthropic / :gemini (default :openai)
  #     api_key:  "...",
  #     model:    "claude-haiku-4-5",
  #     system:   "You answer in one short sentence.",
  #     max_tokens:  128,
  #     max_history: 6,                # bounded memory
  #     host: nil, path: nil,          # override for compatible endpoints
  #     insecure: false                # true => skip TLS verify (dev only!)
  #   )
  #   llm.chat("Hi")  # stateful (history)
  #   llm.ask("Hi")   # stateless one-shot
  # ----------------------------------------------------------------------
  class Client
    attr_reader :messages

    PROVIDERS = {
      openai:    OpenAIProvider,
      anthropic: AnthropicProvider,
      gemini:    GeminiProvider
    }

    def initialize(opts = {})
      @opts = opts
      klass = PROVIDERS[opts[:provider] || :openai]
      raise Error, "Unknown provider: #{opts[:provider]}" unless klass
      @provider = klass.new(opts)
      @messages = Messages.new(opts[:max_history] || 6, opts[:system])
    end

    # Stateful chat: appends to bounded history
    def chat(text)
      @messages.add("user", text)
      reply = complete(@messages)
      @messages.add("assistant", reply)
      reply
    end

    # Stateless one-shot (no history kept, minimal heap)
    def ask(text)
      msgs = Messages.new(1, @opts[:system])
      msgs.add("user", text)
      complete(msgs)
    end

    def reset
      @messages.clear
    end

    private

    def complete(messages)
      body = @provider.build_body(messages, @opts)
      response = post_json(@provider.host, @provider.path, @provider.headers, body)
      status = response.code.to_i
      if status < 200 || 300 <= status
        msg = @provider.extract_error(response.body.to_s) || "HTTP #{status}"
        raise APIError.new(msg, status, response.body)
      end
      @provider.extract_reply(response.body.to_s)
    end

    # Isolated for testability and future transport swaps
    def post_json(host, path, headers, body)
      http = Net::HTTP.new(host, 443)
      http.use_ssl = true
      if @opts[:insecure]
        http.verify_mode = SSLContext::VERIFY_NONE
      elsif @opts[:ca_file]
        http.ca_file = @opts[:ca_file]
      end
      result = nil
      http.start do |h|
        result = h.post(path, body, headers)
      end
      result
    end
  end
end
