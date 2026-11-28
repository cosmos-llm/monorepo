# frozen_string_literal: true

require_relative 'lib/cosmos/llm/memory/version'
require_relative 'lib/cosmos/llm/memory/data_files'

Gem::Specification.new do |spec|
  spec.name = 'cosmos-llm-memory'
  spec.version = Cosmos::Llm::Memory::VERSION
  spec.authors = ['Durable Programming Team']
  spec.email = ['djberube@cosmos-llm.com']

  spec.summary = 'Typed, file-backed memory for LLM prompts, switched on and off by a markdown index'
  spec.description = 'Cosmos-LLM-Memory keeps facts that persist across conversations as markdown files with ' \
                     'front matter, in the layout Claude Code memory folders use. A MEMORY.md index decides ' \
                     'which facts are active; active memory renders as a memory section of a PromptPlan. ' \
                     'An extractor proposes new facts from chat turns through a predict signature. ' \
                     'The IRs and file format match the Rust crate byte for byte.'
  spec.homepage = 'https://github.com/cosmos-llm/cosmos-llm-memory'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.2.0'

  spec.metadata['allowed_push_host'] = 'https://rubygems.org'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-memory'
  spec.metadata['changelog_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-memory/blob/main/CHANGELOG.md'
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
  spec.files |= Cosmos::Llm::Memory::DataFiles.gem_files
  spec.bindir = 'exe'
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ['lib']

  spec.add_dependency 'cosmos-llm', '~> 0.1'
  spec.add_dependency 'cosmos-llm-context', '~> 0.1'
  spec.add_dependency 'cosmos-llm-evaluate', '~> 0.1'
  spec.add_dependency 'cosmos-llm-observe', '~> 0.1'
  spec.add_dependency 'cosmos-llm-predict', '~> 0.1'
  spec.add_dependency 'cosmos-llm-signature', '~> 0.1'
  spec.add_dependency 'cosmos-llm-tool', '~> 0.1'
  spec.add_dependency 'cosmos-llm-virtual-filesystem', '~> 0.1'

  spec.add_development_dependency 'minitest', '~> 5.0'
  spec.add_development_dependency 'rubocop', '~> 1.0'
  spec.add_development_dependency 'yard', '~> 0.9'
end
