# frozen_string_literal: true

require_relative 'lib/cosmos/llm/version'
require_relative 'lib/cosmos/llm/data_files'

Gem::Specification.new do |spec|
  spec.name = 'cosmos-llm'
  spec.version = Cosmos::Llm::VERSION
  spec.authors = ['Cosmos LLM Team']
  spec.email = ['djberube@durableprogramming.com']

  spec.summary = 'A Ruby gem providing access to LLM APIs from various vendors'
  spec.description = 'Cosmos-LLM is a unified interface for interacting with multiple Large Language Model APIs, simplifying integration of AI capabilities into Ruby applications. Part of the Cosmos LLM series. Enterprise support available from Durable Programming.'
  spec.homepage = 'https://github.com/cosmos-llm/cosmos-llm-ruby'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.2.0'

  spec.metadata['allowed_push_host'] = 'https://rubygems.org'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-ruby'
  spec.metadata['changelog_uri'] = 'https://github.com/cosmos-llm/cosmos-llm-ruby/blob/main/CHANGELOG.md'

  spec.files = Dir.chdir(__dir__) do
    if system('git rev-parse --git-dir > /dev/null 2>&1')
      `git ls-files -z`.split("\x0").reject do |f|
        (File.expand_path(f) == __FILE__) || f.start_with?(*%w[bin/ test/ spec/ features/ .git .circleci appveyor])
      end
    else
      Dir.glob('**/*', File::FNM_DOTMATCH).reject do |f|
        File.directory?(f) || (File.expand_path(f) == __FILE__) || f.start_with?(*%w[bin/ test/ spec/ features/ .git .circleci appveyor])
      end
    end
  end
  # Copies of the Rust crate's data files, written by `rake data:sync` and
  # git-ignored, so they are listed here explicitly. `gem build` fails when
  # one is missing.
  spec.files |= Cosmos::Llm::DataFiles.gem_files
  spec.bindir = 'exe'
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ['lib']

  spec.add_dependency 'event_stream_parser', '~> 1.0', '>= 1.0.0'
  spec.add_dependency 'faraday', '>= 1.0', '< 3.0'
  spec.add_dependency 'highline', '~> 3.1', '>= 3.1.0'
  spec.add_dependency 'json', '~> 2.6', '>= 2.6.0'
  spec.add_dependency 'ostruct', '~> 0.6.0'
  spec.add_dependency 'thor', '~> 1.3', '>= 1.3.0'
  spec.add_dependency 'zeitwerk', '~> 2.6', '>= 2.6.0'

  spec.add_development_dependency 'dotenv', '~> 2.8'
  spec.add_development_dependency 'minitest', '~> 5.0'
  spec.add_development_dependency 'mocha', '~> 2.1'
  spec.add_development_dependency 'rubocop', '~> 1.0'
  spec.add_development_dependency 'vcr', '~> 6.0'
  spec.add_development_dependency 'yard', '~> 0.9'
end
