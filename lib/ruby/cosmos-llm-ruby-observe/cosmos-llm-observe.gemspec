# frozen_string_literal: true

require_relative 'lib/cosmos/llm/observe/version'
require_relative 'lib/cosmos/llm/observe/data_files'

Gem::Specification.new do |spec|
  spec.name = 'cosmos-llm-observe'
  spec.version = Cosmos::Llm::Observe::VERSION
  spec.authors = ['Durable Programming Team']
  spec.email = ['djberube@cosmos-llm.com']

  spec.summary = 'Secret and PII redaction, fail-closed tool payload policy, and trace exporters for LLM traces'
  spec.description = 'Cosmos-LLM-Observe replaces secrets and PII in text with [REDACTED:<kind>] placeholders ' \
                     'using ordered rules shared with the Rust crate, and decides per tool whether its payloads ' \
                     'pass, are masked, or are dropped before anything is logged or exported.'
  spec.homepage = 'https://github.com/cosmos-llm/cosmos-llm-observe'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.2.0'

  spec.metadata['allowed_push_host'] = 'https://rubygems.org'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-observe'
  spec.metadata['changelog_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-observe/blob/main/CHANGELOG.md'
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
  spec.files |= Cosmos::Llm::Observe::DataFiles.gem_files
  spec.bindir = 'exe'
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ['lib']

  spec.add_development_dependency 'minitest', '~> 5.0'
  spec.add_development_dependency 'rubocop', '~> 1.0'
  spec.add_development_dependency 'yard', '~> 0.9'
end
