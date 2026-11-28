# frozen_string_literal: true

require 'cosmos/llm/errors'

module Cosmos
  module Llm
    # Run failure classification for the tool loop.
    module Tool
      # One verdict per failed run: what failed, at which stage, who can fix
      # it, and whether trying again could succeed.
      #
      # {.classify_run} is a pure function over the run's events and the
      # error it raised. It returns a {RunFailure}, a data-only IR with the
      # serde shape of the Rust +cosmos_llm_tool::failure::RunFailure+; both
      # implementations run the Rust crate's +tests/fixtures/run_failure.json+.
      #
      # Events are AgentEvents in their serde shape: hashes with a +type+
      # (+turn_started+, +text_delta+, +tool_call_ready+, +tool_finished+,
      # +turn_finished+, +error+, ...), string or symbol keys. {Loop.run}
      # records them when given +events:+.
      #
      # ## Evidence, strongest first
      #
      # 1. **The error.** A specific error class decides the category
      #    (+structured_code+, or +protocol_error+ for unreadable responses).
      #    A generic one may be refined by the provider error pattern table
      #    ({Cosmos::Llm::Failure}); the verdict then says +text_pattern+ and
      #    names the rule.
      # 2. **The final attempt's last +error+ event**, when there is no error.
      # 3. **A failed output contract**: the final attempt's +run_verdict+
      #    says the declared output is missing, untouched, unreadable or the
      #    wrong type ({DeliverableCheck#failed?}). Category
      #    +output_contract+, code +contract.<status>+, domain
      #    +client_product+, not retryable.
      # 4. **Lifecycle signals**: how the final turn ended, or that it did not.
      # 5. **Nothing**: +unknown+, code +agent.terminated_unknown+.
      #
      # ## Attempts and stage
      #
      # An attempt starts at a +turn_started+ whose turn is 1 or not greater
      # than the previous one; only the final attempt is read. Stage, in
      # order: +tool_outstanding+ (a ready call has no result),
      # +post_tool_resume+ (the latest progress was a tool result),
      # +first_token_wait+ (the final turn produced no model output),
      # +mid_stream+.
      #
      # @example
      #   err = Cosmos::Llm::AuthenticationError.new('401 Error: invalid api key')
      #   verdict = Cosmos::Llm::Tool::RunFailures.classify_run([{ 'type' => 'turn_started', 'turn' => 1 }], err)
      #   verdict.category # => :authentication
      #   verdict.stage    # => :first_token_wait
      #   verdict.retryable # => false
      module RunFailures
        # Version of the {RunFailure} envelope.
        RUN_FAILURE_VERSION = 1

        # Version of the classification logic here, as in Rust.
        CLASSIFIER_LOGIC_VERSION = 1

        # {RunFailure} members whose values are enum names, held as symbols
        # spelled as the Rust serde names.
        ENUM_MEMBERS = %i[category stage mechanism domain evidence_level repair_owner user_action].freeze

        # Events that are model output.
        MODEL_OUTPUT = %w[text_delta thinking_delta tool_call_started tool_call_args_delta tool_call_ready].freeze

        # Category → [mechanism, domain, repair owner, user action, retryable].
        PROFILES = {
          context_length: %i[provider_rejection cross_boundary integrator reduce_context] + [false],
          model_not_found: %i[provider_rejection provider_control_plane user choose_another_model] + [false],
          content_filtered: %i[policy_rejection policy_admission user rephrase] + [false],
          invalid_request: %i[provider_rejection client_product integrator fix_request] + [false],
          authentication: %i[provider_rejection client_environment user check_credentials] + [false],
          insufficient_quota: %i[provider_rejection provider_control_plane user add_credits] + [false],
          rate_limit: %i[rate_limited provider_control_plane nobody wait_and_retry] + [true],
          server: %i[provider_unavailable provider_control_plane provider wait_and_retry] + [true],
          empty_output: %i[empty_response cross_boundary provider retry] + [true],
          timeout: %i[timeout cross_boundary nobody retry] + [true],
          network: %i[transport_failure cross_boundary nobody check_network] + [true],
          tool_error: %i[tool_failure client_product tool fix_tool] + [false],
          resource_not_found: %i[provider_rejection client_product integrator fix_request] + [false],
          invalid_response: %i[protocol_error cross_boundary integrator report_bug] + [false],
          streaming: %i[protocol_error cross_boundary integrator report_bug] + [false],
          configuration: %i[misconfiguration client_environment user fix_configuration] + [false],
          cancelled: %i[cancelled client_product nobody none] + [false],
          aborted: %i[user_abort policy_admission nobody none] + [false],
          limit_reached: %i[limit_reached client_product user raise_limit] + [false],
          # The model broke the transcript's framing; a retry would show
          # the same text again.
          output_rejected: %i[protocol_error cross_boundary provider rephrase] + [false],
          # The model said it was done and the file is not there: the
          # request (prompt, tools, contract) needs fixing, not a retry.
          output_contract: %i[deliverable_missing client_product integrator fix_request] + [false]
        }.freeze

        # The fallback profile.
        UNKNOWN_PROFILE = %i[unknown cross_boundary integrator report_bug] + [false]

        # A timeout's mechanism depends on the stage.
        TIMEOUT_MECHANISMS = {
          first_token_wait: :first_token_timeout, mid_stream: :stream_idle_timeout,
          post_tool_resume: :post_tool_resume_timeout, tool_outstanding: :tool_timeout
        }.freeze

        # Turn stops the lifecycle fallback reads: [category, detail].
        STOPS = {
          'interrupted' => [:cancelled, 'the run was interrupted'],
          'aborted' => [:aborted, 'an approval aborted the run'],
          'steps' => [:limit_reached, 'the run hit its step cap'],
          'budget' => [:limit_reached, 'the run hit its budget'],
          'loop_detected' => [:limit_reached, 'the loop guard halted a run that was not making progress'],
          'output_rejected' => [:output_rejected, 'the model wrote a line that would read as another turn'],
          'timed_out' => [:limit_reached, 'the run hit its deadline']
        }.freeze

        # +"{logic}.{table}"+: changes whenever this module's rules or the
        # pattern table change.
        #
        # @return [String]
        def self.classifier_version
          "#{CLASSIFIER_LOGIC_VERSION}.#{Cosmos::Llm::Failure::PatternTable.builtin.version}"
        end

        # @api private
        def self.field(hash, key)
          hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym]
        end

        # @api private
        def self.type_of(event)
          field(event, :type).to_s
        end
      end

      # What a {RunFailure} was based on. Absent fields are omitted from
      # {#to_h}, as in the Rust serde shape.
      FailureEvidence = Data.define(:attempt, :attempt_start, :turn, :error_variant, :http_status,
                                    :retry_after_ms, :pattern_rule, :text_source, :turn_stop) do
        def initialize(attempt: 1, attempt_start: 0, **optional)
          super(attempt: attempt, attempt_start: attempt_start,
                **(members - %i[attempt attempt_start]).to_h { |m| [m, optional[m]] })
        end

        # @param hash [Hash] the serde shape
        # @return [FailureEvidence]
        def self.from_h(hash)
          f = ->(k) { RunFailures.field(hash, k) }
          stop = f.call(:turn_stop)
          new(attempt: f.call(:attempt), attempt_start: f.call(:attempt_start), turn: f.call(:turn),
              error_variant: f.call(:error_variant), http_status: f.call(:http_status),
              retry_after_ms: f.call(:retry_after_ms), pattern_rule: f.call(:pattern_rule),
              text_source: f.call(:text_source)&.to_sym, turn_stop: stop && RunFailures.field(stop, :type)&.to_sym)
        end

        # @return [Hash{String => Object}]
        def to_h
          h = { 'attempt' => attempt, 'attempt_start' => attempt_start }
          %i[turn error_variant http_status retry_after_ms pattern_rule].each do |m|
            h[m.to_s] = public_send(m) unless public_send(m).nil?
          end
          h['text_source'] = text_source.to_s if text_source
          h['turn_stop'] = { 'type' => turn_stop.to_s } if turn_stop
          h
        end
      end

      # The verdict on one failed run; see {RunFailures}.
      #
      # +retryable+ says a retry could plausibly succeed, not that it is safe:
      # whether a tool call or visible output rules one out is for a retry
      # policy to decide from +stage+.
      RunFailure = Data.define(:v, :category, :code, :detail, :stage, :mechanism, :domain, :evidence_level,
                               :evidence, :repair_owner, :retryable, :user_action, :classifier_version) do
        # @param hash [Hash] the serde shape
        # @return [RunFailure]
        def self.from_h(hash)
          new(**members.to_h do |m|
            value = RunFailures.field(hash, m)
            value = FailureEvidence.from_h(value) if m == :evidence
            [m, RunFailures::ENUM_MEMBERS.include?(m) ? value.to_sym : value]
          end)
        end

        # @return [Hash{String => Object}] the serde shape
        def to_h
          {
            'v' => v, 'category' => category.to_s, 'code' => code, 'detail' => detail, 'stage' => stage.to_s,
            'mechanism' => mechanism.to_s, 'domain' => domain.to_s, 'evidence_level' => evidence_level.to_s,
            'evidence' => evidence.to_h, 'repair_owner' => repair_owner.to_s, 'retryable' => retryable,
            'user_action' => user_action.to_s, 'classifier_version' => classifier_version
          }
        end
      end

      # Classifies a failed run; see {RunFailures.classify_run}.
      #
      # @param events [Array<Hash>] AgentEvents in their serde shape
      # @param error [Exception, nil]
      # @return [RunFailure]
      def self.classify_run(events, error = nil)
        RunFailures.classify_run(events, error)
      end

      # The classifier; see the module docs above.
      module RunFailures
        # A partial verdict from one evidence source.
        # @api private
        Finding = Struct.new(:category, :code, :detail, :level, :retryable)

        # What the final attempt's events say, independent of the error.
        # @api private
        Shape = Struct.new(:stage, :turn, :turn_stop, :final_turn_output, :last_error, :last_tool_failed,
                           :deliverable)

        # Classifies a failed run from its events and the error it raised.
        #
        # @param events [Array<Hash>] AgentEvents in their serde shape
        # @param error [Exception, nil]
        # @return [RunFailure]
        def self.classify_run(events, error = nil)
          events = Array(events)
          attempt, start = final_attempt(events)
          shape = shape(events.drop(start))
          evidence = { attempt: attempt, attempt_start: start, turn: shape.turn, turn_stop: shape.turn_stop }
          finding = if error then from_error(error, evidence)
                    elsif shape.last_error then from_error_event(*shape.last_error, evidence)
                    elsif shape.deliverable&.failed? then contract_finding(shape.deliverable)
                    else lifecycle(shape)
                    end
          verdict(finding, shape, FailureEvidence.new(**evidence))
        end

        # @api private
        def self.verdict(finding, shape, evidence)
          mechanism, domain, owner, action, retryable = PROFILES.fetch(finding.category, UNKNOWN_PROFILE)
          mechanism = TIMEOUT_MECHANISMS.fetch(shape.stage) if finding.category == :timeout
          RunFailure.new(
            v: RUN_FAILURE_VERSION, category: finding.category, code: finding.code, detail: finding.detail,
            stage: shape.stage, mechanism: mechanism, domain: domain, evidence_level: finding.level,
            evidence: evidence, repair_owner: owner,
            retryable: finding.retryable.nil? ? retryable : finding.retryable,
            user_action: action, classifier_version: classifier_version
          )
        end

        # @api private
        def self.from_error(error, evidence)
          llm = Cosmos::Llm::Failure
          klass = llm.classify_error(error)
          variant = llm.variant_name(error)
          evidence.merge!(error_variant: variant, http_status: llm.http_status(error),
                          retry_after_ms: llm.retry_after_ms(error))
          return pattern_finding(klass.category, klass.rule, error.message, :error, evidence) if klass.rule

          code = evidence[:http_status] ? "cosmos.#{variant}.#{evidence[:http_status]}" : "cosmos.#{variant}"
          level = %i[invalid_response streaming].include?(klass.category) ? :protocol_error : :structured_code
          Finding.new(klass.category, code, error.message, level, llm.retryable?(error))
        end

        # @api private
        def self.from_error_event(message, retryable, evidence)
          rule = Cosmos::Llm::Failure.classify_text(message)
          return pattern_finding(rule.category, rule.id, message, :error_event, evidence) if rule

          Finding.new(:unknown, 'agent.error', message, :lifecycle_signal, retryable ? true : false)
        end

        # @api private
        def self.pattern_finding(category, rule, detail, source, evidence)
          evidence.merge!(text_source: source, pattern_rule: rule)
          Finding.new(category, "pattern.#{rule}", detail, :text_pattern, nil)
        end

        # A failed output contract.
        # @api private
        def self.contract_finding(check)
          detail = check.detail || "the run did not deliver #{check.path}"
          Finding.new(:output_contract, "contract.#{check.status}", detail, :lifecycle_signal, false)
        end

        # The verdict when there is no error and no error event.
        # @api private
        def self.lifecycle(shape)
          stop = shape.turn_stop&.to_s
          return stop_finding(stop, shape) if stop && stop != 'tool_use'

          if shape.stage == :tool_outstanding
            Finding.new(:unknown, 'lifecycle.tool_outstanding', 'the run ended while a tool call was outstanding',
                        :lifecycle_signal, nil)
          elsif shape.stage == :post_tool_resume && shape.last_tool_failed
            Finding.new(:tool_error, 'lifecycle.tool_error', 'the run ended after a failed tool call',
                        :lifecycle_signal, nil)
          else
            Finding.new(:unknown, 'agent.terminated_unknown', 'the run ended without a recorded cause', :none, nil)
          end
        end

        # @api private
        def self.stop_finding(stop, shape)
          code = "stop.#{stop}"
          category, detail = STOPS[stop]
          return Finding.new(category, code, detail, :lifecycle_signal, nil) if category
          return Finding.new(:empty_output, code, 'the model returned no output', :lifecycle_signal, nil) unless
            shape.final_turn_output

          Finding.new(:unknown, code, 'the run ended normally', :none, nil)
        end

        # The final attempt: +[attempt number, start index]+.
        # @api private
        def self.final_attempt(events)
          attempt = 1
          start = 0
          prev = nil
          events.each_with_index do |event, i|
            next unless type_of(event) == 'turn_started'

            turn = field(event, :turn)
            if turn == 1 || (prev && turn <= prev)
              attempt += 1 unless prev.nil?
              start = i
            end
            prev = turn
          end
          [attempt, start]
        end

        # @api private
        def self.shape(attempt)
          final_turn = attempt.rindex { |e| type_of(e) == 'turn_started' } || 0
          scan = scan(attempt)
          tail = attempt.drop(final_turn)
          output = tail.any? { |e| MODEL_OUTPUT.include?(type_of(e)) }
          first = tail.first
          turn = first && type_of(first) == 'turn_started' ? field(first, :turn) : nil
          stop = tail.reverse.find { |e| type_of(e) == 'turn_finished' }
          stop &&= field(field(stop, :stop) || {}, :type)&.to_sym
          Shape.new(stage(scan, output), turn, stop, output, scan[:last_error], scan[:last_tool_failed],
                    scan[:deliverable])
        end

        # @api private
        def self.stage(scan, output)
          if !scan[:outstanding].empty? then :tool_outstanding
          elsif scan[:last_was_tool_result] then :post_tool_resume
          elsif !output then :first_token_wait
          else :mid_stream
          end
        end

        # The +run_verdict+ event's {DeliverableCheck}, or nil.
        # @api private
        def self.deliverable(event)
          check = field(field(event, :verdict) || {}, :deliverable)
          check && DeliverableCheck.from_h(check)
        end

        # Outstanding calls, the last tool result and the last error event.
        # @api private
        def self.scan(attempt)
          s = { outstanding: [], last_was_tool_result: false, last_tool_failed: false, last_error: nil }
          attempt.each do |event|
            case type_of(event)
            when 'tool_call_ready' then s[:outstanding] |= [field(event, :call_id)]
            when 'tool_finished'
              s[:outstanding].delete(field(event, :call_id))
              s[:last_was_tool_result] = true
              s[:last_tool_failed] = field(field(event, :result) || {}, :is_error) ? true : false
            when 'error' then s[:last_error] = [field(event, :message).to_s, field(event, :retryable)]
            when 'run_verdict' then s[:deliverable] = deliverable(event)
            when *MODEL_OUTPUT then s[:last_was_tool_result] = false
            end
          end
          s
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
