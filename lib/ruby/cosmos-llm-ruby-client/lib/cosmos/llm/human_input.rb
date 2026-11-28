# frozen_string_literal: true

require 'digest'
require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/approval'
require 'cosmos/llm/tool_task'
require 'cosmos/llm/human_input/answer_check'
require 'cosmos/llm/human_input/response'
require 'cosmos/llm/human_input/answer_cache'
require 'cosmos/llm/human_input/questionnaire'

module Cosmos
  module Llm
    # One question for a person: a tool's approval, or something a tool
    # asks with {HumanInput.ask}.
    #
    # Mirrors +HumanInputRequest+ as proposed for the Rust tool crate
    # (+lib/TODO/20261127-1134-human-input-requests.md+): +id+ names this
    # asking, +key+ the question itself (+id+ when absent), +kind+ picks the
    # widget (+:form+, +:choice+, +:confirmation+, +:oauth_prompt+,
    # +:approval+), +schema+ is a JSON Schema for the answer (+nil+ accepts
    # anything), +scope+ how long an answer stays valid (+:run+,
    # +:conversation+, +:project+), +timeout_ms+ / +on_timeout+ (+:abort+,
    # +:default+, +:skip+) / +default+ what happens when nobody answers, and
    # +detail+ what a frontend shows with the prompt (an approval's
    # {ApprovalRequest}).
    #
    # +call_id+ is a Ruby addition: the tool call that waits on the answer.
    # It is written only when set. A {Chat} acts on +scope+ (its answer
    # cache) and on the timeout ({ChatInput#with_human_input}).
    #
    # @example
    #   q = Cosmos::Llm::HumanInputRequest.choice('c1/1', 'Window or aisle?', %w[window aisle])
    #   q.schema # => { "type" => "string", "enum" => ["window", "aisle"] }
    HumanInputRequest = Data.define(:id, :key, :kind, :prompt, :schema, :scope, :timeout_ms, :on_timeout,
                                    :default, :detail, :call_id) do
      def initialize(id:, prompt:, key: nil, kind: :form, schema: nil, scope: :run, timeout_ms: nil, # rubocop:disable Metrics/ParameterLists
                     on_timeout: :abort, default: nil, detail: nil, call_id: nil)
        kind = HumanInputRequest.enum(kind, HumanInputRequest::KINDS, 'kind')
        super(id: id.to_s, key: key&.to_s, kind: kind, prompt: prompt.to_s, schema: HumanInputRequest.json(schema),
              scope: HumanInputRequest.enum(scope, HumanInputRequest::SCOPES, 'scope'),
              timeout_ms: timeout_ms&.to_i,
              on_timeout: HumanInputRequest.enum(on_timeout, HumanInputRequest::ON_TIMEOUT, 'on_timeout'),
              default: HumanInputRequest.json(default), detail: HumanInputRequest.json(detail),
              call_id: call_id&.to_s)
      end

      # A free-text or form question; the answer matches +schema+.
      #
      # @return [HumanInputRequest]
      def self.form(id, prompt, schema = { 'type' => 'string' }, **rest)
        new(id: id, prompt: prompt, kind: :form, schema: schema, **rest)
      end

      # One of +options+; the answer is one of them, as a String.
      #
      # @return [HumanInputRequest]
      def self.choice(id, prompt, options, **rest)
        options = Array(options).map(&:to_s)
        raise ArgumentError, 'a choice needs at least one option' if options.empty?

        new(id: id, prompt: prompt, kind: :choice, schema: { 'type' => 'string', 'enum' => options }, **rest)
      end

      # A yes/no question; the answer is a boolean.
      #
      # @return [HumanInputRequest]
      def self.confirmation(id, prompt, **rest)
        new(id: id, prompt: prompt, kind: :confirmation, schema: { 'type' => 'boolean' }, **rest)
      end

      # The approval question for a tool call, as the Rust
      # +HumanInputRequest::from_approval+ builds it: a choice of +allow+,
      # +allow_always+, +deny+ or +abort+, keyed +approval:<tool>+, with the
      # request in +detail+. Its id is the call id.
      #
      # @param request [ApprovalRequest]
      # @return [HumanInputRequest]
      def self.from_approval(request)
        new(id: request.call_id, key: "approval:#{request.tool}", kind: :approval, prompt: "Allow #{request.tool}?",
            schema: { 'type' => 'string', 'enum' => %w[allow allow_always deny abort] },
            detail: request.to_h, call_id: request.call_id)
      end

      # @param hash [Hash] string or symbol keys
      # @return [HumanInputRequest]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(id: hash.fetch('id'), prompt: hash.fetch('prompt'), key: hash['key'], kind: hash['kind'] || :form,
            schema: hash['schema'], scope: hash['scope'] || :run, timeout_ms: hash['timeout_ms'],
            on_timeout: hash['on_timeout'] || :abort, default: hash['default'], detail: hash['detail'],
            call_id: hash['call_id'])
      end

      # @api private
      def self.enum(value, allowed, field)
        value = value.to_sym
        raise ArgumentError, "unknown #{field} #{value.inspect}" unless allowed.include?(value)

        value
      end

      # @api private
      def self.json(value) = value.nil? ? nil : JSON.parse(JSON.generate(value)).freeze

      # The key an answer cache matches on: +key+, else +id+.
      #
      # @return [String]
      def cache_key = key || id

      # Sorted-key SHA-256 of {#schema}, as the Rust +schema_digest+: a
      # changed schema is a different question.
      #
      # @return [String] 64 hex characters
      def schema_digest = HumanInput.digest(schema)

      # When nobody answers within +timeout_ms+ of +asked_at_ms+: the time
      # +on_timeout+ applies, or nil without a timeout.
      #
      # @param asked_at_ms [Integer] Unix milliseconds
      # @return [Integer, nil]
      def deadline_ms(asked_at_ms) = timeout_ms && asked_at_ms && (asked_at_ms + timeout_ms)

      # What +on_timeout+ makes of this request once its time is up: a
      # {HumanInputResponse} (+:timeout+) with the default, or with nothing
      # for +:skip+; an {InputError} (+:timed_out+) for +:abort+, or for
      # +:default+ with no default. As the Rust gate settles a timeout.
      #
      # @return [HumanInputResponse, InputError]
      def timed_out
        use_default = on_timeout == :default && !default.nil?
        return HumanInputResponse.new(values: default, responded_by: :timeout) if use_default
        return HumanInputResponse.skipped if on_timeout == :skip

        InputError.new(type: :timed_out, after_ms: timeout_ms.to_i)
      end

      # Whether +other+ asks the same thing: kind, key, prompt and schema.
      #
      # @param other [HumanInputRequest]
      # @return [Boolean]
      def same_question?(other)
        kind == other.kind && key == other.key && prompt == other.prompt && schema_digest == other.schema_digest
      end

      # @return [Boolean]
      def approval? = kind == :approval

      # The {ApprovalRequest} an approval question carries.
      #
      # @return [ApprovalRequest, nil]
      def approval_request = approval? && detail ? ApprovalRequest.from_h(detail) : nil

      # @return [Hash] string keys, in the Rust serde shape
      def to_h
        { 'id' => id, 'key' => key, 'kind' => kind.to_s, 'prompt' => prompt, 'schema' => schema,
          'scope' => scope.to_s, 'timeout_ms' => timeout_ms, 'on_timeout' => on_timeout.to_s, 'default' => default,
          'detail' => detail, 'call_id' => call_id }.reject { |k, v| v.nil? && k != 'schema' }
      end
    end

    HumanInputRequest::KINDS = %i[form choice confirmation oauth_prompt approval].freeze
    HumanInputRequest::SCOPES = %i[run conversation project].freeze
    HumanInputRequest::ON_TIMEOUT = %i[abort default skip].freeze

    # What the person said to a {HumanInputRequest}. Mirrors the Rust
    # +UserAnswer+ (tagged by +type+): +:answered+ with +values+,
    # +:declined+ with an optional +reason+, or +:unavailable+ (nobody can
    # be asked).
    #
    # @example
    #   Cosmos::Llm::UserAnswer.answered('window').to_h # => { "type" => "answered", "values" => "window" }
    UserAnswer = Data.define(:type, :values, :reason) do
      def initialize(type:, values: nil, reason: nil)
        type = type.to_sym
        raise ArgumentError, "unknown answer #{type.inspect}" unless %i[answered declined unavailable].include?(type)

        super(type: type, values: HumanInputRequest.json(values), reason: reason&.to_s)
      end

      # @return [UserAnswer]
      def self.answered(values) = new(type: :answered, values: values)

      # @return [UserAnswer]
      def self.declined(reason = nil) = new(type: :declined, reason: reason)

      # @param hash [Hash]
      # @return [UserAnswer]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(type: hash.fetch('type'), values: hash['values'], reason: hash['reason'])
      end

      # @return [Boolean]
      def answered? = type == :answered

      # What {HumanInput.ask} returns for this answer: the values (a Hash
      # with symbol keys), or nil when declined.
      #
      # @return [Object, nil]
      def value
        return nil unless answered?

        values.is_a?(Hash) ? values.transform_keys(&:to_sym) : values
      end

      # @return [Hash] string keys
      def to_h
        hash = { 'type' => type.to_s }
        hash['values'] = values if type == :answered
        hash['reason'] = reason if reason
        hash
      end
    end

    # Raised by {HumanInput.ask} when a question has no answer yet. In a
    # {Chat} the call pauses on it instead ({Chat#pending_questions}); outside
    # one (a direct +tool.call+) it reaches the caller.
    class InputRequiredError < LocalError
      # @return [Array<HumanInputRequest>] every question the call has
      #   asked so far, the unanswered one last
      attr_reader :requests

      # @return [Hash{String=>HumanInputResponse, InputError}] questions of
      #   this run settled without the person (from the answer cache, say),
      #   by id, for the chat to record
      attr_reader :resolved

      # @param requests [Array<HumanInputRequest>]
      # @param resolved [Hash{String=>HumanInputResponse, InputError}]
      def initialize(requests, resolved: {})
        @requests = requests.freeze
        @resolved = resolved.dup.freeze
        super("tool needs input from the user: #{requests.last&.prompt}")
      end

      # @return [HumanInputRequest] the question that has no answer
      def request = requests.last
    end

    # Asking a person from inside a tool, and checking their answers.
    #
    # A tool that asks is run again from the top once the question is
    # answered, so code before {.ask} must be safe to repeat: ask first,
    # then act. A call's questions are numbered in the order it asks them
    # (+<call id>/1+, +<call id>/2+, ...); on the next run each +ask+ gets
    # the answer recorded for its number, as long as it asks the same
    # question. One that asks something else pauses the call again.
    #
    # A new question may be settled without pausing (in a {Chat}, see
    # {ChatInput#with_human_input}): from the answer cache when the same
    # question (+key+ and schema) was answered before in its +scope+, or with
    # its +default+ when nobody can be asked.
    module HumanInput
      KEY = :cosmos_llm_human_input
      private_constant :KEY

      class << self
        # Runs the block as call +call_id+, with the questions it asked
        # before and what settled them.
        #
        # @param call_id [String]
        # @param questions [Array<HumanInputRequest>]
        # @param answers [Hash{String=>UserAnswer, HumanInputResponse, InputError}]
        #   what settled each question, by id: the person's {UserAnswer}, a
        #   {HumanInputResponse} when it was settled without them (cache,
        #   default, timeout), or an {InputError} when it got no usable
        #   answer (a timeout under +:abort+)
        # @param resolver [Resolver, nil] settles new questions and applies a
        #   default timeout; nil asks every new question
        # @return [Object] the block's value
        def asking(call_id, questions: [], answers: {}, resolver: nil)
          previous = Thread.current[KEY]
          Thread.current[KEY] = Asking.new(call_id.to_s, questions, answers, resolver: resolver)
          yield
        ensure
          Thread.current[KEY] = previous
        end

        # What earlier runs of the current call asked, in order, as recorded
        # in the transcript ({HumanInputRequest#detail} included). A tool that
        # keeps state in a question's +detail+ reads it back here; the
        # answers still come from {.ask}. Empty outside a chat.
        #
        # @return [Array<HumanInputRequest>]
        def recorded = Thread.current[KEY]&.questions || []

        # Asks a person. Returns the recorded answer when there is one:
        # the String for free text or a choice, a boolean for a
        # confirmation, a Hash (symbol keys) for a form, and nil when they
        # declined (or the question was skipped on timeout). Otherwise raises
        # {InputRequiredError}, which a {Chat} turns into a pause; outside one
        # it reaches the caller.
        #
        # @param prompt [String]
        # @param choices [Array, nil] the answer is one of these
        # @param schema [Hash, nil] a JSON Schema for the answer (a form)
        # @param confirm [Boolean] a yes/no question
        # @param options [Hash] +key:+, +scope:+, +timeout_ms:+, +on_timeout:+, +default:+, +detail:+
        # @return [Object, nil]
        # @raise [InputRequiredError]
        # @raise [HumanInputError] when the question timed out under
        #   +on_timeout: :abort+, or nobody can be asked and it has no default
        def ask(prompt, choices: nil, schema: nil, confirm: false, **options)
          kind, found, request = settle(prompt, choices, schema, confirm, options)
          return found.value if kind == :response || found.answered?

          found.type == :unavailable ? unavailable(request).value : nil
        end

        # {.ask}, returning the {HumanInputResponse}: who answered
        # (+responded_by+) as well as what. A decline raises, as in Rust.
        #
        # @return [HumanInputResponse]
        # @raise [InputRequiredError]
        # @raise [HumanInputError] for a decline too (+error.type+ +:declined+)
        def respond(prompt, choices: nil, schema: nil, confirm: false, **options)
          kind, found, request = settle(prompt, choices, schema, confirm, options)
          return found if kind == :response
          return HumanInputResponse.new(values: found.values, responded_by: :user) if found.answered?
          return unavailable(request) if found.type == :unavailable

          raise HumanInputError.new(InputError.new(type: :declined, reason: found.reason), request_id: request.id)
        end

        # Asks the open questions of +questionnaire+ one at a time (each
        # pauses a {Chat} until answered), and returns every answer: +known+
        # plus the new ones. A question declined is left out. Each question
        # is a form keyed +<key_prefix><question id>+, so the answer cache
        # can answer it.
        #
        # @param questionnaire [Questionnaire]
        # @param known [Hash] answers already in hand, by question id
        # @param key_prefix [String]
        # @param options [Hash] +scope:+, +timeout_ms:+, ...
        # @return [Hash{String=>Object}]
        def collect(questionnaire, known = {}, key_prefix: '', **options)
          answers = stringify(known)
          questionnaire.remaining(answers).remaining.each do |q|
            found = respond_or_nil(q.prompt, schema: q.schema || {}, key: "#{key_prefix}#{q.id}", **options)
            answers[q.id] = found.values unless found.nil? || found.values.nil?
          end
          answers
        end

        # Checks +value+ against a question's schema ({AnswerCheck}).
        #
        # @param request [HumanInputRequest]
        # @param value [Object]
        # @return [Object] the value as JSON stores it
        # @raise [ArgumentError] naming what is wrong
        def check_answer(request, value)
          value = JSON.parse(JSON.generate(value))
          problem = AnswerCheck.problem(request.schema, value)
          raise ArgumentError, "answer to #{request.id}: #{problem}" if problem

          value
        end

        # Checks +value+ against +schema+, as the Rust +validate_answer+.
        #
        # @param schema [Object]
        # @param value [Object]
        # @return [String, nil] what is wrong, or nil
        def validate_answer(schema, value) = AnswerCheck.problem(schema, JSON.parse(JSON.generate(value)))

        # Sorted-key JSON, the input of {HumanInputRequest#schema_digest}.
        #
        # @param value [Object]
        # @return [String]
        def canonical_json(value)
          case value
          when Hash
            pairs = value.map { |k, v| [k.to_s, v] }.sort_by(&:first)
            "{#{pairs.map { |k, v| "#{JSON.generate(k)}:#{canonical_json(v)}" }.join(',')}}"
          when Array then "[#{value.map { |v| canonical_json(v) }.join(',')}]"
          else JSON.generate(value)
          end
        end

        # The Rust +schema_digest+ of any JSON value: SHA-256 of
        # {.canonical_json}, as hex.
        #
        # @param value [Object]
        # @return [String]
        def digest(value) = Digest::SHA256.hexdigest(canonical_json(value))

        # Milliseconds since the Unix epoch, the time unit of drafts and
        # timeouts.
        #
        # @return [Integer]
        def now_ms = (Time.now.to_r * 1000).to_i

        # @api private
        def stringify(hash) = JSON.parse(JSON.generate(hash || {}))

        private

        def settle(prompt, choices, schema, confirm, options)
          kinds = [choices, schema, confirm || nil].compact.size
          raise ArgumentError, 'ask takes one of choices:, schema: or confirm: true' if kinds > 1

          context = Thread.current[KEY] || Asking.new(nil, [], {})
          request = context.request(prompt, choices: choices, schema: schema, confirm: confirm, **options)
          [*context.resolve(request), request]
        end

        def respond_or_nil(prompt, **)
          respond(prompt, **)
        rescue HumanInputError => e
          raise unless e.error.type == :declined

          nil
        end

        def unavailable(request)
          return HumanInputResponse.new(values: request.default, responded_by: :default) unless request.default.nil?

          raise HumanInputError.new(InputError.new(type: :unavailable), request_id: request.id)
        end
      end
    end
  end
end

require 'cosmos/llm/human_input/asking'
