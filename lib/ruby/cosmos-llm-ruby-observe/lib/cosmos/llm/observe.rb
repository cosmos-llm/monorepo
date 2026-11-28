# frozen_string_literal: true

require 'json'

require_relative 'observe/version'
require_relative 'observe/data_files'
require_relative 'observe/rules'
require_relative 'observe/redactor'
require_relative 'observe/payload'
require_relative 'observe/events'
require_relative 'observe/agent_events'
require_relative 'observe/ag_ui'
require_relative 'observe/export'
require_relative 'observe/export/jsonl'
require_relative 'observe/export/memory'
require_relative 'observe/export/shadow'
require_relative 'observe/export/langfuse'
require_relative 'observe/feedback'
require_relative 'observe/trace'
require_relative 'observe/transcript'
require_relative 'observe/objects'
require_relative 'observe/record'
require_relative 'observe/recorder'
require_relative 'observe/crystallize'

module Cosmos
  module Llm
    # Redaction for anything that leaves the process as a log, trace or export.
    #
    # - {Redactor} replaces secrets and PII in text with +[REDACTED:<kind>]+
    #   placeholders, using ordered rules from a data file ({RuleSet}). It
    #   reports per-kind counts for audit, and redacting twice changes nothing.
    # - {PayloadPolicy} decides, per tool name, whether a tool's input and
    #   output pass, are masked, or are dropped. The default is to drop, and
    #   dropped payloads never echo the tool's name.
    # - {EventRedactor} applies both to the +(kind, payload)+ events of
    #   +Cosmos::Llm::Tool::Loop+, and {AgentEventRedactor} to its +events:+
    #   log (the Rust +AgentEvent+ shape).
    #
    # Trace export (lib/TODO/-1125), the Ruby half of the crate's +export+:
    #
    # - {TraceBuilder} turns a run's events into redacted {TraceEvent}s with
    #   stable ids ({Observe.event_id}, byte-identical to Rust's), in an
    #   {ExportBatch}, which only redacting paths build.
    # - Exporters ({JsonlExporter}, {MemoryExporter}, {Langfuse::Exporter}
    #   over a host transport, {Shadow} for a migration) return one
    #   {Delivery} per event and never raise into the run; {DeliveryState}
    #   keeps them from sending an id twice. {ExportHub} fans out, and can
    #   subscribe to the instrumentation bus ({BusTrace}).
    # - {Feedback} is a score event and a {FeedbackLabel}; {Transcript} a
    #   readable JSONL transcript.
    #
    # Eval records (lib/TODO/-1114): {EvalRecord}, built only by
    # {RecordBuilder} and {EvalRecorder}, which mask everything; bodies are
    # {ObjectRef}s into a content-addressed {ObjectStore}. Run
    # crystallization (lib/TODO/-1115): {SourcePacket} and
    # {Crystallize.from_run}, a masked, capped packet for proposals.
    #
    # The rules and the shared fixtures belong to the Rust crate
    # +cosmos-llm-observe+ ({RUST_CRATE_DIR}); this gem reads the same rules
    # file in a checkout of the repository, and the copy a packaged gem ships
    # otherwise ({DataFiles}), so the two implementations cannot drift apart.
    #
    # @example
    #   text, counts = Cosmos::Llm::Observe.redact('key sk-lf-0123456789abcdef0123')
    #   text   # => "key [REDACTED:langfuse]"
    #   counts # => { "langfuse" => 1 }
    module Observe
      # The Rust crate that owns the canonical rules file and fixtures.
      RUST_CRATE_DIR = DataFiles::RUST_CRATE_DIR

      # The built-in rules file: the canonical one in the Rust crate, else
      # the gem's copy.
      BUILTIN_RULES_PATH = DataFiles.path('redaction_rules.json')

      # Redacts +text+ with the built-in rules.
      #
      # @param text [String]
      # @return [Array(String, Hash{String => Integer})] the redacted text and per-kind counts
      def self.redact(text)
        Redactor.builtin.redact(text)
      end

      # Redacts +text+ and masks home-directory paths with the built-in rules.
      #
      # @param text [String]
      # @return [Array(String, Hash{String => Integer})]
      def self.mask(text)
        Redactor.builtin.mask(text)
      end

      # Strips leading and trailing Unicode white space, as Rust's +str::trim+
      # does. +String#strip+ only knows ASCII white space.
      #
      # @api private
      # @param text [String]
      # @return [String]
      def self.trim(text)
        text.to_s.sub(/\A\p{White_Space}+/, '').sub(/\p{White_Space}+\z/, '')
      end
    end
  end
end
