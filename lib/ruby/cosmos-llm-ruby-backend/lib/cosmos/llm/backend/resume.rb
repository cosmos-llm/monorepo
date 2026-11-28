# frozen_string_literal: true

require 'digest'
require 'json'

module Cosmos
  module Llm
    module Backend
      # Why a stored session is not continued, in a fixed order. Mirrors the
      # Rust +Invalidation+:
      #
      # - +:no_record+: nothing is stored for this backend;
      # - +:unsupported+: the backend keeps no session we can continue;
      # - +:backend_changed+: the record belongs to another backend;
      # - +:model_changed+, +:cwd_changed+: they differ from the session's;
      # - +:missing_cursor+: the record has no message cursor;
      # - +:conversation_advanced+: the conversation moved on without this
      #   session (another backend ran in between, or a message was edited
      #   or removed);
      # - +:resume_rejected+: the backend refused to continue the session.
      INVALIDATIONS = %i[no_record unsupported backend_changed model_changed cwd_changed missing_cursor
                         conversation_advanced resume_rejected].freeze

      # The invalidations that abandon a stored session, as opposed to there
      # being none to continue.
      ABANDONING = (INVALIDATIONS - %i[no_record unsupported]).freeze

      # What is stored after a turn on a backend, one per (conversation,
      # backend), to continue its session next turn. Mirrors the Rust
      # +ResumeRecord+ (+tests/golden/resume_record.json+).
      #
      # +last_message_id+ is the id of the last message of the conversation
      # the session has seen (normally the reply to its last turn); without
      # it the session cannot be matched to the conversation, and is not
      # resumed. +stable_prompt_hash+ is the digest of the stable prompt
      # prefix it was given, +last_input_tokens+ the input tokens of its last
      # model call.
      #
      # @example
      #   r = Cosmos::Llm::Backend::ResumeRecord.new(backend: 'claude', session_id: 'sess-1', cwd: '/work')
      #   r.handle_digest.start_with?('sha256:') # => true
      ResumeRecord = Data.define(:backend, :session_id, :model, :cwd, :last_message_id, :stable_prompt_hash,
                                 :last_input_tokens) do
        def initialize(backend:, session_id:, cwd:, model: nil, last_message_id: nil, stable_prompt_hash: nil,
                       last_input_tokens: nil)
          super(backend: backend.to_s, session_id: session_id.to_s, model: model&.to_s, cwd: cwd.to_s,
                last_message_id: last_message_id&.then { Integer(_1) }, stable_prompt_hash: stable_prompt_hash&.to_s,
                last_input_tokens: last_input_tokens&.then { Integer(_1) })
        end

        # @return [ResumeRecord]
        def self.from_h(hash)
          h = Wire.hash(hash, 'resume record')
          new(backend: h.fetch('backend'), session_id: h.fetch('session_id'), model: h['model'], cwd: h.fetch('cwd'),
              last_message_id: h['last_message_id'], stable_prompt_hash: h['stable_prompt_hash'],
              last_input_tokens: h['last_input_tokens'])
        end

        # The session id's digest, for logs.
        #
        # @return [String]
        def handle_digest = Resume.handle_digest(session_id)

        # @return [Hash]
        def to_h
          hash = { 'backend' => backend, 'session_id' => session_id }
          hash['model'] = model if model
          hash['cwd'] = cwd
          hash['last_message_id'] = last_message_id if last_message_id
          hash['stable_prompt_hash'] = stable_prompt_hash if stable_prompt_hash
          hash['last_input_tokens'] = last_input_tokens if last_input_tokens
          hash
        end
      end

      # The conversation as it is now, to compare with a {ResumeRecord}:
      # the backend about to run, its model (nil for its default), the
      # working directory, the id of the last message before the new one,
      # and the stable prompt prefix's digest. Mirrors the Rust
      # +ResumeState+.
      ResumeState = Data.define(:backend, :model, :cwd, :last_message_id, :stable_prompt_hash) do
        def initialize(backend:, cwd:, model: nil, last_message_id: nil, stable_prompt_hash: nil)
          super(backend: backend.to_s, model: model&.to_s, cwd: cwd.to_s,
                last_message_id: last_message_id&.then { Integer(_1) }, stable_prompt_hash: stable_prompt_hash&.to_s)
        end

        # @return [ResumeState]
        def self.from_h(hash)
          h = Wire.hash(hash, 'resume state')
          new(backend: h.fetch('backend'), model: h['model'], cwd: h.fetch('cwd'),
              last_message_id: h['last_message_id'], stable_prompt_hash: h['stable_prompt_hash'])
        end

        # @return [Hash]
        def to_h
          hash = { 'backend' => backend }
          hash['model'] = model if model
          hash['cwd'] = cwd
          hash['last_message_id'] = last_message_id if last_message_id
          hash['stable_prompt_hash'] = stable_prompt_hash if stable_prompt_hash
          hash
        end
      end

      # What {ResumeGuard.evaluate} decided: +:resume+ the stored session,
      # or start +:fresh+ with the full transcript, for every check that
      # failed ({INVALIDATIONS}, in order). Mirrors the Rust +ResumeVerdict+
      # (+tests/golden/resume_verdicts.json+).
      ResumeVerdict = Data.define(:type, :reasons) do
        def initialize(type:, reasons: [])
          type = Wire.enum(type, %i[resume fresh], 'resume verdict')
          reasons = type == :resume ? [] : reasons.map { |r| Wire.enum(r, INVALIDATIONS, 'invalidation') }
          super(type: type, reasons: reasons.freeze)
        end

        # @return [ResumeVerdict]
        def self.resume = new(type: :resume)

        # @param reasons [Array<Symbol>]
        # @return [ResumeVerdict]
        def self.fresh(*reasons) = new(type: :fresh, reasons: reasons.flatten)

        # @return [ResumeVerdict]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'resume verdict')
          new(type: hash.fetch('type'), reasons: hash['reasons'] || [])
        end

        def resume? = type == :resume

        # @return [Hash]
        def to_h = resume? ? { 'type' => 'resume' } : { 'type' => 'fresh', 'reasons' => reasons.map(&:to_s) }
      end

      # Decides whether a stored session may be continued. Mirrors the Rust
      # +ResumeGuard+.
      module ResumeGuard
        module_function

        # Compares the stored record with the conversation now. Every failed
        # check is reported, so diagnostics show all of them. +nil+, +""+
        # and +"default"+ all mean the backend's default model.
        #
        # @param record [ResumeRecord, nil]
        # @param current [ResumeState]
        # @return [ResumeVerdict]
        # @example
        #   B = Cosmos::Llm::Backend
        #   stored = B::ResumeRecord.new(backend: 'claude', session_id: 's1', cwd: '/w', last_message_id: 2)
        #   now = B::ResumeState.new(backend: 'claude', cwd: '/w', last_message_id: 2)
        #   B::ResumeGuard.evaluate(stored, now).resume? # => true
        #   B::ResumeGuard.evaluate(stored, now.with(model: 'opus')).reasons # => [:model_changed]
        def evaluate(record, current)
          return ResumeVerdict.fresh(:no_record) unless record

          reasons = []
          reasons << :backend_changed if record.backend != current.backend
          reasons << :model_changed if Resume.model_key(record.model) != Resume.model_key(current.model)
          reasons << :cwd_changed if record.cwd != current.cwd
          if record.last_message_id.nil?
            reasons << :missing_cursor
          elsif record.last_message_id != current.last_message_id
            reasons << :conversation_advanced
          end
          reasons.empty? ? ResumeVerdict.resume : ResumeVerdict.fresh(reasons)
        end

        # Whether the stable prefix must be sent: always for a fresh
        # session, and for a resumed one only when its digest changed (or
        # either digest is unknown).
        #
        # @return [Boolean]
        def include_stable?(record, current, verdict)
          return true unless verdict.resume? && record

          record.stable_prompt_hash.nil? || current.stable_prompt_hash.nil? ||
            record.stable_prompt_hash != current.stable_prompt_hash
        end
      end

      # How a resume rejection was recognized: +:structured+ (the backend's
      # own signal: Claude Code's error +result+ with no turns and no API
      # time, or an ACP agent that could not load the session), or +:text+
      # (an +error+ event matched +pattern+, one of the spec's
      # +rejected_patterns+). Mirrors the Rust +RejectionSignal+.
      RejectionSignal = Data.define(:type, :pattern) do
        def initialize(type:, pattern: nil)
          super(type: Wire.enum(type, %i[structured text], 'rejection signal'), pattern: pattern&.to_s)
        end

        # @return [RejectionSignal]
        def self.structured = new(type: :structured)

        # @return [RejectionSignal]
        def self.text(pattern) = new(type: :text, pattern: pattern)

        # @return [RejectionSignal]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'rejection signal')
          new(type: hash.fetch('type'), pattern: hash['pattern'])
        end

        # @return [Hash]
        def to_h = type == :text ? { 'type' => 'text', 'pattern' => pattern } : { 'type' => 'structured' }
      end

      # Recognizes a backend refusing to continue a session. Mirrors the
      # Rust +ResumeFailure+.
      module ResumeFailure
        # Events that do not show the model ran.
        NOT_PROGRESS = %w[turn_started turn_finished usage error raw timeline session_reseeded].freeze

        module_function

        # Whether a run that tried to resume (+attempted+) was rejected.
        #
        # A turn that did not try to resume is never a rejection, whatever
        # its text says. Nor is one that produced output: a rejected resume
        # fails before any model call. The structured signal on +outcome+
        # wins; the spec's +rejected_patterns+ are matched,
        # case-insensitively, only against +error+ events.
        #
        # @param spec [BackendSpec]
        # @param attempted [Boolean]
        # @param outcome [RunOutcome]
        # @param events [Array<Hash>]
        # @return [RejectionSignal, nil]
        def detect(spec, attempted, outcome, events)
          return nil if !attempted || outcome.interrupted
          return RejectionSignal.structured if outcome.resume_rejected || outcome.resumed == false
          return nil if events.any? { |e| progress?(e) }

          events.each do |e|
            next unless e['type'] == 'error'

            lower = e['message'].to_s.downcase
            hit = spec.resume.rejected_patterns.find { |p| !p.empty? && lower.include?(p.downcase) }
            return RejectionSignal.text(hit) if hit
          end
          nil
        end

        # Whether an event shows the model ran: anything but turn
        # bookkeeping, usage, errors and debug frames. Unknown types count,
        # so an event this gem does not know never hides output.
        def progress?(event) = !NOT_PROGRESS.include?(event['type'].to_s)
      end

      # The conversation a resumable turn belongs to: what a fresh session
      # needs to catch up. +transcript+ is the model's view of the
      # conversation before the new message (+Cosmos::Llm::Message+s,
      # oldest first), and +last_message_id+ the id of its last message.
      # +stable_prefix+ is sent ahead of everything else, always to a fresh
      # session and to a resumed one when +stable_prompt_hash+ changed.
      # Mirrors the Rust +Conversation+.
      Conversation = Data.define(:transcript, :last_message_id, :stable_prefix, :stable_prompt_hash) do
        def initialize(transcript: [], last_message_id: nil, stable_prefix: nil, stable_prompt_hash: nil)
          super(transcript: transcript.map { |m| Cosmos::Llm::Message.coerce(m) }.freeze,
                last_message_id: last_message_id&.then { Integer(_1) }, stable_prefix: stable_prefix&.to_s,
                stable_prompt_hash: stable_prompt_hash&.to_s)
        end

        # @return [Conversation]
        def self.from_h(hash)
          h = Wire.hash(hash, 'conversation')
          new(transcript: h['transcript'] || [], last_message_id: h['last_message_id'],
              stable_prefix: h['stable_prefix'], stable_prompt_hash: h['stable_prompt_hash'])
        end

        # The state to check a stored record against, for +turn+ on
        # +backend+.
        #
        # @param backend [String]
        # @param turn [Turn]
        # @return [ResumeState]
        def state(backend, turn)
          ResumeState.new(backend: backend, model: Resume.model_key(turn.model), cwd: turn.cwd,
                          last_message_id: last_message_id, stable_prompt_hash: stable_prompt_hash)
        end

        # @return [Hash]
        def to_h
          hash = {}
          hash['transcript'] = transcript.map(&:to_h) unless transcript.empty?
          hash['last_message_id'] = last_message_id if last_message_id
          hash['stable_prefix'] = stable_prefix if stable_prefix
          hash['stable_prompt_hash'] = stable_prompt_hash if stable_prompt_hash
          hash
        end
      end

      # A prompt built for a resumed or a fresh session: its text, and
      # whether the stable prefix and the transcript are in it, and whether
      # a continuation directive was replaced by the last real request.
      ReseedPrompt = Data.define(:text, :stable_sent, :transcript_sent, :continuation_expanded) do
        # @return [Hash]
        def to_h
          { 'text' => text, 'stable_sent' => stable_sent, 'transcript_sent' => transcript_sent,
            'continuation_expanded' => continuation_expanded }
        end
      end

      # What {Resume.run} did about the stored session. Carries the
      # handle's digest, never the handle. Mirrors the Rust +ResumeReport+
      # (+tests/golden/resume_report.json+); +auto_reseeded+ is the
      # diagnostic +resume_auto_reseeded+, and +runs+ is 2 when a CLI's
      # rejected resume was re-run.
      ResumeReport = Data.define(:verdict, :handle, :attempted, :rejection, :auto_reseeded, :transcript_sent,
                                 :stable_sent, :continuation_expanded, :runs) do
        def initialize(verdict:, handle: nil, attempted: false, rejection: nil, auto_reseeded: false,
                       transcript_sent: false, stable_sent: false, continuation_expanded: false, runs: 0)
          rejection = RejectionSignal.from_h(rejection) if rejection.is_a?(Hash)
          super(verdict: verdict.is_a?(ResumeVerdict) ? verdict : ResumeVerdict.from_h(verdict),
                handle: handle&.to_s, attempted: attempted ? true : false, rejection: rejection,
                auto_reseeded: auto_reseeded ? true : false, transcript_sent: transcript_sent ? true : false,
                stable_sent: stable_sent ? true : false, continuation_expanded: continuation_expanded ? true : false,
                runs: Integer(runs))
        end

        # @return [ResumeReport]
        def self.from_h(hash)
          h = Wire.hash(hash, 'resume report')
          new(**h.slice(*(members - [:verdict]).map(&:to_s)).transform_keys(&:to_sym), verdict: h.fetch('verdict'))
        end

        # @return [Hash]
        def to_h
          hash = { 'verdict' => verdict.to_h }
          hash['handle'] = handle if handle
          hash['attempted'] = attempted
          hash['rejection'] = rejection.to_h if rejection
          hash.merge('auto_reseeded' => auto_reseeded, 'transcript_sent' => transcript_sent,
                     'stable_sent' => stable_sent, 'continuation_expanded' => continuation_expanded, 'runs' => runs)
        end
      end

      # What {Resume.run} returns: the run that counts (the re-run, after a
      # rejection), what happened to the stored session, and what to store
      # for next turn (nil to clear the record: the backend gave no session
      # id). The record's +last_message_id+ is unset: set it (+with+) to the
      # id of the last message stored for this turn, or the next turn will
      # start fresh.
      ResumeRun = Data.define(:outcome, :report, :record)

      # Continuing a backend's stored session, and reseeding when that is
      # not safe (lib/TODO/-1130). Mirrors the Rust +resume+ module.
      #
      # 1. {ResumeRecord} is what was stored after the last turn on this
      #    backend.
      # 2. {ResumeGuard.evaluate} compares it with the {ResumeState} now.
      # 3. A fresh turn gets the full transcript ({.reseed_prompt}); a
      #    resumed one gets only the new message, plus the stable prefix if
      #    its digest changed.
      # 4. A resume the backend rejects anyway is caught by
      #    {ResumeFailure.detect}.
      #
      # {.run} does all of it: on a rejection it drops the rejected
      # attempt's events, sends +session_reseeded+, and runs the turn once
      # more, fresh, with the transcript. It never retries twice.
      #
      # Session ids are credentials of a sort, so diagnostics carry only
      # their digest ({.handle_digest}).
      #
      # The transcript is rendered as +<message role="...">+ blocks, never
      # as +## user+ lines: the output-integrity role guard (-1119) reads
      # those as a fabricated turn.
      module Resume
        # Short messages that mean "carry on". Compared after lowercasing
        # and trimming whitespace and trailing ASCII punctuation.
        CONTINUATION_DIRECTIVES = ['continue', 'please continue', 'continue please', 'keep going', 'go on',
                                   'carry on', 'proceed', 'resume', 'go ahead', 'continue where you left off',
                                   'pick up where you left off'].freeze

        # What opens a transcript sent to a session that never saw it.
        TRANSCRIPT_INTRO = 'This conversation began in an earlier session that cannot be continued. ' \
                           'The transcript so far is below; carry on from where it ends.'

        # What replaces a continuation directive in a reseeded prompt.
        CONTINUE_WITH = "Continue working on this request, picking up where the transcript leaves off:\n\n"

        # Trailing whitespace and ASCII punctuation.
        TRAILING = %r{[[:space:]!"\#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~]+\z}

        module_function

        # +sha256:+ and the first 16 hex digits of the id's SHA-256. Logs
        # and diagnostics carry this, never the id.
        #
        # @param id [String]
        # @return [String]
        # @example
        #   Cosmos::Llm::Backend::Resume.handle_digest('abc') # => "sha256:ba7816bf8f01cfea"
        def handle_digest(id) = "sha256:#{Digest::SHA256.hexdigest(id.to_s)[0, 16]}"

        # @return [String, nil] the model, or nil for the backend's default
        def model_key(model) = model.nil? || model.empty? || model == 'default' ? nil : model

        # Whether +text+ is only a continuation directive.
        #
        # @example
        #   Cosmos::Llm::Backend::Resume.continuation?('  Keep going! ') # => true
        def continuation?(text)
          CONTINUATION_DIRECTIVES.include?(text.to_s.strip.sub(TRAILING, '').downcase)
        end

        # The last thing the user really asked: the last user message that
        # is not a tool result, empty, or a continuation directive.
        #
        # @param transcript [Array<Cosmos::Llm::Message>]
        # @return [String, nil]
        def last_real_request(transcript)
          transcript.reverse_each do |m|
            next if m.role != :user || m.tool_result?

            t = m.text
            return t unless t.strip.empty? || continuation?(t)
          end
          nil
        end

        # Builds the prompt for a turn.
        #
        # With +transcript+ set and a non-empty transcript, the conversation
        # is rendered ahead of the new message, and a new message that is
        # only a continuation directive is replaced by the last real
        # request, so it does not land in a session that never saw what it
        # refers to.
        #
        # @param conversation [Conversation]
        # @param prompt [String] the new message
        # @param stable [Boolean] send the stable prefix
        # @param transcript [Boolean] send the transcript
        # @return [ReseedPrompt]
        def reseed_prompt(conversation, prompt, stable:, transcript:)
          parts = []
          prefix = conversation.stable_prefix
          stable_sent = stable && !prefix.nil? && !prefix.strip.empty?
          parts << prefix.rstrip if stable_sent
          transcript_sent = transcript && !conversation.transcript.empty?
          message = prompt
          expanded = false
          if transcript_sent
            parts << "#{TRANSCRIPT_INTRO}\n\n#{render_transcript(conversation.transcript)}"
            request = continuation?(prompt) ? last_real_request(conversation.transcript) : nil
            if request
              message = "#{CONTINUE_WITH}#{request}"
              expanded = true
            end
          end
          parts << message
          ReseedPrompt.new(text: parts.join("\n\n"), stable_sent: stable_sent, transcript_sent: transcript_sent,
                           continuation_expanded: expanded)
        end

        # Renders messages as tagged text for a session that never saw them.
        # Reasoning is left out; tool calls and results are summarized
        # inline.
        #
        # @param messages [Array<Cosmos::Llm::Message>]
        # @return [String]
        def render_transcript(messages)
          out = +"<transcript>\n"
          messages.each do |m|
            body = m.content.filter_map { |b| render_block(b) }
            next if body.empty?

            out << "<message role=\"#{role_of(m)}\">\n#{body.join("\n")}\n</message>\n"
          end
          out << '</transcript>'
        end

        # @api private
        def role_of(message)
          case message.role
          when :system then 'system'
          when :assistant then 'assistant'
          when :user then message.tool_result? ? 'tool' : 'user'
          else 'tool'
          end
        end

        # @api private
        def render_block(block)
          b = Cosmos::Llm::Block
          case block
          when b::Text then block.text.strip.empty? ? nil : block.text
          when b::Image then '[image]'
          when b::ToolUse then "[tool call #{block.name}: #{Normalize.json(block.input)}]"
          when b::ToolResult
            label = block.is_error ? 'tool error' : 'tool result'
            "[#{label}: #{block.content.filter_map { |c| render_block(c) }.join("\n")}]"
          end
        end
      end
    end
  end
end
