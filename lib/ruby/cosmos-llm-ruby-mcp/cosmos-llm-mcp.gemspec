# frozen_string_literal: true

require_relative 'lib/cosmos/llm/mcp/version'

Gem::Specification.new do |spec|
  spec.name = 'cosmos-llm-mcp'
  spec.version = Cosmos::Llm::MCP::VERSION
  spec.authors = ['Durable Programming Team']
  spec.email = ['djberube@cosmos-llm.com']

  spec.summary = 'An MCP client that offers Model Context Protocol server tools to cosmos-llm chats'
  spec.description = 'Cosmos-LLM-MCP connects to Model Context Protocol servers over stdio or Streamable HTTP, ' \
                     'lists their tools and offers them as cosmos-llm-tool definitions, with approvals for ' \
                     'destructive tools, untrusted-content fencing of results, and outage backoff.'
  spec.homepage = 'https://github.com/cosmos-llm/cosmos-llm-mcp'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.2.0'

  spec.metadata['allowed_push_host'] = 'https://rubygems.org'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-mcp'
  spec.metadata['changelog_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-mcp/blob/main/CHANGELOG.md'
  spec.metadata['rubygems_mfa_required'] = 'true'

  excluded = %w[bin/ test/ spec/ features/ .git .circleci appveyor]
  spec.files = Dir.chdir(__dir__) do
    if system('git rev-parse --git-dir > /dev/null 2>&1')
      `git ls-files -z`.split("\x0").reject do |f|
        (File.expand_path(f) == __FILE__) || f.start_with?(*excluded)
      end
    else
      Dir.glob('**/*', File::FNM_DOTMATCH).reject do |f|
        File.directory?(f) || (File.expand_path(f) == __FILE__) || f.start_with?(*excluded)
      end
    end
  end
  spec.require_paths = ['lib']

  spec.add_dependency 'cosmos-llm', '~> 0.1'
  spec.add_dependency 'cosmos-llm-tool', '~> 0.1'

  spec.add_development_dependency 'minitest', '~> 5.0'
  spec.add_development_dependency 'rubocop', '~> 1.0'
  spec.add_development_dependency 'yard', '~> 0.9'
end
