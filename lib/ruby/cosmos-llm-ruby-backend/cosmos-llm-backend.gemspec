# frozen_string_literal: true

require_relative 'lib/cosmos/llm/backend/version'
require_relative 'lib/cosmos/llm/backend/data_files'

Gem::Specification.new do |spec|
  spec.name = 'cosmos-llm-backend'
  spec.version = Cosmos::Llm::Backend::VERSION
  spec.authors = ['Durable Programming Team']
  spec.email = ['djberube@cosmos-llm.com']

  spec.summary = 'Drive installed coding-agent CLIs (Claude Code, Codex, OpenCode, Gemini CLI, pi) described as data'
  spec.description = 'Cosmos-LLM-Backend describes each coding-agent CLI as a BackendSpec of plain data, ' \
                     'shared with the Rust crate. It detects installed CLIs in parallel, probes their ' \
                     'version, login state, optional flags and models, plans the exact command for a turn ' \
                     '(supervised by default), and normalizes each CLI stream into AgentEvents.'
  spec.homepage = 'https://github.com/cosmos-llm/cosmos-llm-backend'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.2.0'

  spec.metadata['allowed_push_host'] = 'https://rubygems.org'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-backend'
  spec.metadata['changelog_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-backend/blob/main/CHANGELOG.md'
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
  # Copies of the Rust crate's data files, written by `rake data:sync` and
  # git-ignored, so they are listed here explicitly. `gem build` fails when
  # one is missing.
  spec.files |= Cosmos::Llm::Backend::DataFiles.gem_files
  spec.bindir = 'exe'
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ['lib']

  # ApprovalRequest, Decision and CancelToken.
  spec.add_dependency 'cosmos-llm', '~> 0.1'

  # Mcp::ToolServer (cosmos/llm/backend/tool_server) serves cosmos-llm-tool
  # definitions; require it only where that gem is installed. The tests also
  # use the cosmos-llm-mcp client and the cosmos-llm-observe redactor.
  spec.add_development_dependency 'cosmos-llm-mcp', '~> 0.1'
  spec.add_development_dependency 'cosmos-llm-observe', '~> 0.1'
  spec.add_development_dependency 'cosmos-llm-tool', '~> 0.1'
  spec.add_development_dependency 'minitest', '~> 5.0'
  spec.add_development_dependency 'rubocop', '~> 1.0'
  spec.add_development_dependency 'yard', '~> 0.9'
end
