# frozen_string_literal: true

require 'cosmos/llm/media/capability'
require 'cosmos/llm/media/error'
require 'cosmos/llm/media/job'
require 'cosmos/llm/media/template'

module Cosmos
  module Llm
    # Media generation: capability snapping, async jobs, failures with next
    # steps, and prompt templates (lib/TODO/-1137). The Ruby half of the Rust
    # +cosmos_llm::media+ module; every IR has its serde shape and
    # round-trips the Rust goldens.
    #
    # The data half loads with the client, because {ModelInfo#media} carries
    # a {MediaCapability}:
    #
    # - {MediaCapability}, {MediaRequest}, and the pure {MediaRequest#snap},
    #   which clamps a request to what a model accepts and reports each
    #   {Adjustment}.
    # - {Job}, {JobProgress}, {WaitOptions}, and {Media.interrupt_in_flight}
    #   for jobs reloaded after a restart.
    # - {MediaError}, with a +subject+, an optional +retryable+ and an
    #   optional +next_step+, where nil means "not proven".
    # - {PromptTemplate}, with inline slots and license attribution, and
    #   {Media.load_templates}.
    #
    # The runtime, like the Rust +media+ feature, is a separate require:
    # +require 'cosmos/llm/media/client'+ gives {MediaClient} (egress-checked
    # submit that is never retried, a wait that reports progress at once and
    # follows +Retry-After+, downloads that send credentials only to the
    # provider's own origin) and the {JobBackend} contract;
    # +cosmos/llm/media/fake_job_backend+ adds the network-free
    # {FakeJobBackend}. There is no real provider backend in Ruby yet.
    #
    # @example
    #   require 'cosmos/llm/media/fake_job_backend'
    #   fake = Cosmos::Llm::Media::FakeJobBackend.new('fake', 'https://media.fake/v1')
    #                                            .then(Cosmos::Llm::Media::FakeJobBackend.done('https://cdn.fake/clip.mp4'))
    #                                            .with_asset('https://cdn.fake/clip.mp4', 'mp4 bytes')
    #   client = Cosmos::Llm::Media::MediaClient.new(fake)
    #   cap = Cosmos::Llm::Media::MediaCapability.new(kind: :video, supported_durations: [5, 10])
    #   request = Cosmos::Llm::Media::MediaRequest.new(model: 'wan-2.5', kind: :video, prompt: 'A heron', duration_s: 7)
    #   sub = client.submit(request, capability: cap)
    #   sub.request.duration_s # => 5
    #   job = client.wait(sub.job) { |p| warn p.line }
    #   client.download_all(job).first.bytes # => "mp4 bytes"
    module Media
    end
  end
end
