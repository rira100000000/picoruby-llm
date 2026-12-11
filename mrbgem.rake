MRuby::Gem::Specification.new('picoruby-llm') do |spec|
  spec.license = 'MIT'
  spec.author  = 'Your Name'
  spec.summary = 'LLM API client for PicoRuby (OpenAI-compatible / Anthropic)'

  spec.add_dependency 'picoruby-net-http'
  spec.add_dependency 'picoruby-json'

  spec.require_name = 'llm'
end
