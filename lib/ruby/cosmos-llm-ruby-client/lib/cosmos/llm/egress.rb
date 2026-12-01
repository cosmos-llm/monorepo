# frozen_string_literal: true

require 'json'
require 'uri'
require 'cosmos/llm/errors'

module Cosmos
  module Llm
    # Egress policy: which endpoints and models a {Client} may send requests to.
    #
    # A {Policy} is plain data with the Rust client's serde shape, so the same
    # JSON configures both. The client checks it before every request it
    # dispatches (completions, chats, streams, embeddings and model listings)
    # and raises {DeniedError} when the policy says no. Nothing is sent on a
    # denial.
    #
    # The default mode is +:enabled+, which allows everything, so a client
    # with no policy behaves exactly as before.
    #
    # In +:allowlist+ mode a request must pass every check, in this order:
    #
    # 1. its route is not listed in +deny_routes+;
    # 2. the provider's base URL, normalized by {.normalize_base_url}, is in
    #    +base_urls+ (also normalized). A provider whose base URL cannot be
    #    found is denied;
    # 3. when the request names a model, the model is in +models+.
    #
    # An empty list allows nothing: allowlist mode fails closed.
    #
    # @example
    #   policy = Cosmos::Llm::Egress::Policy.allowlist
    #                                        .allow_base_url('https://api.example.com/v1')
    #                                        .allow_model('gpt-4o')
    #   policy.check(:completion, 'https://api.example.com/v1/?x=1#a', 'gpt-4o') # => nil
    #   policy.check(:completion, 'https://api.example.com/v1', 'o3').to_h
    #   # => { "type" => "model_not_allowed", "model" => "o3" }
    module Egress # rubocop:disable Metrics/ModuleLength
      # +:enabled+ allows everything, +:disabled+ nothing, and +:allowlist+
      # only what the policy's lists name.
      MODES = %i[enabled disabled allowlist].freeze

      # The kinds of request checked. +:embedding+ is Ruby-only for now: the
      # Rust client has no embeddings call. +:attachment+ (Ruby-only) is the
      # client fetching an attachment URL itself ({Policy#check_fetch}).
      # +:mcp+ is Ruby-only too: the requests +cosmos-llm-mcp+ sends to an
      # MCP server over HTTP, checked against the server's endpoint URL with
      # no model. +:search+ and +:fetch+ are the Rust tool routes: a web
      # search, checked against the search provider's API root, and a page
      # a tool fetches, checked against the page's origin ({.origin}), so
      # allowlist an origin to allow its pages. The client itself never sends
      # those. +:media+ and +:media_download+ are the Rust routes for media
      # generation jobs ({Media::MediaClient}): +:media+ for submitting,
      # polling and cancelling, checked against the media provider's API
      # root and the model; +:media_download+ for fetching a finished asset,
      # checked against the asset URL's origin ({.url_origin}), since assets
      # are often on a CDN. +:extraction+ is a typed-field extraction
      # request ({Client#extract}), checked against the provider's API root
      # and the model, as the Rust +EgressRoute::Extraction+.
      ROUTES = %i[completion stream models embedding extraction attachment mcp search fetch media
                  media_download].freeze

      # Why a request was denied. {#to_h} gives the Rust tagged shape,
      # e.g. +{ "type" => "base_url_not_allowed", "base_url" => "https://x/v1" }+.
      #
      # - +type+: +:disabled+, +:route_denied+, +:base_url_unknown+,
      #   +:base_url_not_allowed+ or +:model_not_allowed+.
      # - +route+, +base_url+, +model+: set for the types that name one.
      Denial = Data.define(:type, :route, :base_url, :model) do
        def initialize(type:, route: nil, base_url: nil, model: nil)
          super(type: type.to_sym, route: route&.to_sym, base_url: base_url, model: model)
        end

        # @param hash [Hash] string or symbol keys
        # @return [Denial]
        def self.from_h(hash)
          get = ->(k) { hash.fetch(k.to_s) { hash[k] } }
          new(type: get[:type], route: get[:route], base_url: get[:base_url], model: get[:model])
        end

        # @return [Hash] the tagged serde shape
        def to_h
          h = { 'type' => type.to_s }
          h['route'] = route.to_s if route
          h['base_url'] = base_url if base_url
          h['model'] = model if model
          h
        end

        # @return [String] a sentence for error messages
        def to_s
          case type
          when :disabled then 'egress is disabled'
          when :route_denied then "route #{route} is denied"
          when :base_url_unknown then 'provider base URL is unknown'
          when :base_url_not_allowed then "base URL #{base_url} is not allowlisted"
          when :model_not_allowed then "model #{model} is not allowlisted"
          else type.to_s
          end
        end
      end

      # Raised by {Client} when its policy refuses a request. Nothing was
      # sent. Not retryable: the same request meets the same policy.
      class DeniedError < Cosmos::Llm::LocalError
        # @return [String] the provider the request was for
        attr_reader :provider
        # @return [Denial] which check failed
        attr_reader :reason

        # @param provider [String]
        # @param reason [Denial]
        def initialize(provider, reason)
          @provider = provider
          @reason = reason
          super("#{provider} egress denied: #{reason}")
        end
      end

      # Which requests a client may send. See {Egress}.
      #
      # Serde shape (every field optional):
      #
      #   {"mode": "allowlist", "base_urls": ["https://api.openai.com/v1"],
      #    "models": ["gpt-4o"], "deny_routes": ["models"]}
      Policy = Data.define(:mode, :base_urls, :models, :deny_routes) do
        def initialize(mode: :enabled, base_urls: [], models: [], deny_routes: [])
          super(mode: Egress.enum(mode || :enabled, MODES, 'mode'),
                base_urls: Egress.strings(base_urls), models: Egress.strings(models),
                deny_routes: Array(deny_routes).map { |r| Egress.enum(r, ROUTES, 'route') }.freeze)
        end

        # @return [Policy] a policy that allows everything (the default)
        def self.enabled = new

        # @return [Policy] a policy that denies everything
        def self.disabled = new(mode: :disabled)

        # @return [Policy] an allowlist with empty lists, which denies
        #   everything until base URLs and models are added
        def self.allowlist = new(mode: :allowlist)

        # Coerces a policy, its hash shape, or nil (the default policy).
        #
        # @param value [Policy, Hash, nil]
        # @return [Policy]
        def self.coerce(value)
          case value
          when Policy then value
          when Hash then from_h(value)
          when nil then new
          else raise ArgumentError, "not an egress policy: #{value.inspect}"
          end
        end

        # @param hash [Hash] string or symbol keys
        # @return [Policy]
        def self.from_h(hash)
          get = ->(k) { hash.fetch(k.to_s) { hash[k] } }
          new(mode: get[:mode], base_urls: get[:base_urls] || [], models: get[:models] || [],
              deny_routes: get[:deny_routes] || [])
        end

        # @param json [String]
        # @return [Policy]
        def self.from_json(json) = from_h(JSON.parse(json))

        # @return [Hash] the serde shape; empty lists are omitted
        def to_h
          lists = { 'base_urls' => base_urls.dup, 'models' => models.dup, 'deny_routes' => deny_routes.map(&:to_s) }
          { 'mode' => mode.to_s }.merge(lists.reject { |_, list| list.empty? })
        end

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @return [Policy] a copy that also allows +url+
        def allow_base_url(url) = with(base_urls: base_urls + [url])

        # @return [Policy] a copy that also allows +model+
        def allow_model(model) = with(models: models + [model])

        # @return [Policy] a copy that denies +route+ outright
        def deny_route(route) = with(deny_routes: deny_routes + [route])

        # Decides whether a request may be sent.
        #
        # @param route [Symbol] one of {ROUTES}
        # @param base_url [String, nil] the provider's API root, if known
        # @param model [String, nil] the requested model, or nil for requests
        #   that name none (model listings)
        # @return [Denial, nil] the first denial that applies, or nil when allowed
        def check(route, base_url, model)
          case mode
          when :enabled then nil
          when :disabled then Denial.new(type: :disabled)
          else route_denial(route.to_sym) || base_url_denial(base_url) || model_denial(model)
          end
        end

        # @return [Boolean] whether {#check} allows the request
        def allows?(route, base_url, model) = check(route, base_url, model).nil?

        # Decides whether the client may fetch +url+ itself (an attachment
        # the provider cannot fetch). In +:allowlist+ mode the +:attachment+
        # route must not be denied, and the URL, normalized, must be one of
        # +base_urls+ or lie under one (+https://cdn.example.com/assets+
        # allows +https://cdn.example.com/assets/a.png+). Models are not
        # checked.
        #
        # @param url [String]
        # @return [Denial, nil]
        def check_fetch(url)
          case mode
          when :enabled then nil
          when :disabled then Denial.new(type: :disabled)
          else route_denial(:attachment) || fetch_denial(url)
          end
        end

        private

        def route_denial(route)
          Denial.new(type: :route_denied, route: route) if deny_routes.include?(route)
        end

        def base_url_denial(base_url)
          return Denial.new(type: :base_url_unknown) if base_url.nil?

          normalized = Egress.normalize_base_url(base_url)
          return nil if base_urls.any? { |allowed| Egress.normalize_base_url(allowed) == normalized }

          Denial.new(type: :base_url_not_allowed, base_url: normalized)
        end

        def fetch_denial(url)
          normalized = Egress.normalize_base_url(url)
          # A dot segment could climb out of an allowed prefix.
          dotted = normalized.split('/').drop(3).any? { |seg| %w[. ..].include?(seg) || seg.match?(/\A%2e/i) }
          allowed = !dotted && base_urls.any? do |base|
            base = Egress.normalize_base_url(base)
            normalized == base || normalized.start_with?("#{base}/")
          end
          allowed ? nil : Denial.new(type: :base_url_not_allowed, base_url: normalized)
        end

        def model_denial(model)
          return nil if model.nil?

          model = model.to_s.strip
          Denial.new(type: :model_not_allowed, model: model) unless models.any? { |m| m.strip == model }
        end
      end

      # @api private
      # @raise [ArgumentError] for a value not in +allowed+
      def self.enum(value, allowed, what)
        sym = value.to_sym
        return sym if allowed.include?(sym)

        raise ArgumentError, "unknown egress #{what} #{value.inspect} (expected one of #{allowed.join(', ')})"
      end

      # @api private
      def self.strings(values) = Array(values).map { |v| v.to_s.freeze }.freeze

      # Normalizes a base URL for comparison.
      #
      # Trims white space, strips any +#fragment+ and +?query+, strips
      # trailing slashes, and lowercases the scheme and host. The path keeps
      # its case.
      #
      # @param url [String]
      # @return [String]
      # @example
      #   Cosmos::Llm::Egress.normalize_base_url('HTTPS://API.Example.com/v1/?x=1#a')
      #   # => "https://api.example.com/v1"
      def self.normalize_base_url(url)
        s = url.to_s.strip.sub(/[?#].*/m, '').sub(%r{/+\z}, '')
        # Lowercase "scheme://authority", leave the path alone.
        authority = (s.index('://') || -3) + 3
        path_start = s.index('/', authority) || s.length
        s[0...path_start].downcase(:ascii) + s[path_start..]
      end

      # The origin checked for +:media_download+; the same as {.origin}
      # (http and https only, so an asset URL with another scheme is nil and
      # is refused).
      #
      # @param url [String]
      # @return [String, nil]
      # @example
      #   Cosmos::Llm::Egress.url_origin('HTTPS://Cdn.Example.com:443/v/1.mp4?sig=x') # => "https://cdn.example.com"
      #   Cosmos::Llm::Egress.url_origin('not a url') # => nil
      def self.url_origin(url) = origin(url)

      # The API root a provider sends requests to, or nil when it cannot be
      # told (Azure OpenAI, for one, builds its URL per request).
      #
      # Prefers the provider's own +base_url+, then the URL its HTTP client
      # was built with, then its class's +BASE_URL+, so an overridden base URL
      # is what gets checked rather than the default.
      #
      # @param provider [Object] a provider instance
      # @return [String, nil]
      def self.base_url_for(provider)
        return provider.base_url.to_s if provider.respond_to?(:base_url) && provider.base_url

        conn = provider.instance_variable_get(:@conn)
        return conn.base_url.to_s if conn.respond_to?(:base_url) && conn.base_url

        provider.class.const_get(:BASE_URL).to_s if provider.class.const_defined?(:BASE_URL)
      end

      # The origin of +url+ (+scheme://host[:port]+, the port only when it
      # is not the scheme's default), as the Rust +Url::origin+ writes it:
      # what a +:fetch+ check is made against. Userinfo is dropped, so
      # +https://docs.rs@evil.com/+ is +https://evil.com+.
      #
      # @param url [String]
      # @return [String, nil] nil for a URL that does not parse or has no host
      # @example
      #   Cosmos::Llm::Egress.origin('https://DOCS.rs:443/serde?x#y') # => "https://docs.rs"
      def self.origin(url)
        uri = URI.parse(url.to_s.strip)
        return nil unless uri.is_a?(URI::HTTP) && uri.host && !uri.host.empty?

        port = uri.port == uri.default_port ? '' : ":#{uri.port}"
        "#{uri.scheme.downcase}://#{uri.host.downcase}#{port}"
      rescue URI::Error
        nil
      end

      # Checks +policy+ for a page a tool fetches: route +:fetch+, the
      # page's {.origin}, no model. A URL with no origin is checked with no
      # base URL, which an allowlist denies.
      #
      # @param policy [Policy]
      # @param url [String]
      # @return [Denial, nil]
      def self.check_page(policy, url) = policy.check(:fetch, origin(url), nil)

      # Checks +policy+ before the client fetches +url+ itself.
      #
      # @param policy [Policy]
      # @param url [String]
      # @return [void]
      # @raise [DeniedError] (provider +"attachment"+) when the policy refuses
      def self.check_fetch!(policy, url)
        denial = policy.check_fetch(url)
        raise DeniedError.new('attachment', denial) if denial
      end

      # Checks +policy+ for one request to +provider+.
      #
      # @param policy [Policy]
      # @param provider [Object] a provider instance
      # @param route [Symbol]
      # @param model [String, nil]
      # @return [void]
      # @raise [DeniedError] when the policy refuses the request
      def self.check!(policy, provider, route, model)
        return if policy.mode == :enabled

        denial = policy.check(route, base_url_for(provider), model)
        return unless denial

        name = provider.class.respond_to?(:slug) ? provider.class.slug : provider.class.name.to_s
        raise DeniedError.new(name, denial)
      end
    end
  end
end
