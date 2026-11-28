# frozen_string_literal: true

ENV.delete_if { |key, _| key.start_with?('CLLM', 'DLLM__') }
# No user config file: tests start from the defaults.
ENV['CLLM_CONFIG_FILE'] = ''
require 'bundler/setup'

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'cosmos/llm'

Cosmos::Llm.configuration.clear

# The shared snapshot, without the user's override file.
Cosmos::Llm.model_registry = Cosmos::Llm::ModelRegistry.load(overrides: [])

# Retries back off through this; tests never wait for real.
Cosmos::Llm::Transport.sleeper = ->(_seconds) {}

require 'minitest/autorun'
