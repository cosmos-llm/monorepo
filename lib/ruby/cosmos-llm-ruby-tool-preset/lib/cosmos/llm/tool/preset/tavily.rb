# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'uri'
require 'cosmos/llm/tool/search'

module Cosmos
  module Llm
    module Tool
      module Preset
        # The Tavily search API as a {Search} provider for {Preset.web_search}
        # (the Rust +TavilyProvider+).
        #
        # With no key, {#search} raises +missing_key+ without making a
        # request. Redirects are not followed, so a request never leaves the
        # base URL the egress policy checked. Errors name what went wrong in
        # the provider's own words, never the response body.
        #
        # @example
        #   tool = Cosmos::Llm::Tool::Preset.web_search(Cosmos::Llm::Tool::Preset::TavilyProvider.from_env)
        class TavilyProvider
          # The provider's name.
          NAME = 'tavily'
          # Where the key is read from.
          ENV_KEY = 'TAVILY_API_KEY'

          # @return [String]
          attr_reader :base_url

          # @param api_key [String, nil] nil or blank means no key
          # @param base_url [String] the API root (a proxy, say)
          # @param timeout [Numeric] seconds
          def initialize(api_key, base_url: 'https://api.tavily.com', timeout: 30)
            @api_key = api_key.to_s.strip.empty? ? nil : api_key
            @base_url = base_url
            @timeout = timeout
          end

          # @return [TavilyProvider] keyed from +TAVILY_API_KEY+
          def self.from_env = new(ENV.fetch(ENV_KEY, nil))

          # @return [String]
          def name = NAME

          # @param request [Search::Request]
          # @return [Search::Results]
          # @raise [Search::Failed]
          def search(request)
            unless @api_key
              raise Search::Failed, Search::Error.new(type: :missing_key, provider: NAME, env: ENV_KEY)
            end

            TavilyProvider.parse_response(request.query, post(request))
          end

          # Lowers a +/search+ response into {Search::Results}: results with
          # no URL are dropped, and a non-blank +answer+ is the summary.
          #
          # @param query [String]
          # @param body [Hash]
          # @return [Search::Results]
          # @raise [Search::Failed] when the response has no results
          def self.parse_response(query, body)
            results = body.is_a?(Hash) ? body['results'] : nil
            raise Search::Failed, failed(nil, 'the response had no results') unless results.is_a?(Array)

            sources = results.select { |r| r.is_a?(Hash) && r['url'].is_a?(String) && !r['url'].empty? }.map do |r|
              Search::Source.new(provider: NAME, title: r['title'].to_s, url: r['url'], snippet: r['content'].to_s)
            end
            answer = body['answer']
            summary = answer.is_a?(String) && !answer.strip.empty? ? Search::Summary.new(text: answer) : nil
            Search::Results.new(query: query, provider: NAME, sources: sources, summary: summary)
          end

          # @api private
          def self.failed(status, message)
            Search::Error.new(type: :provider_failed, provider: NAME, status: status, message: message)
          end

          private

          def post(request)
            response = http_post(request)
            status = response.code.to_i
            raise Search::Failed, TavilyProvider.failed(status, status_message(status)) unless status.between?(200, 299)

            JSON.parse(response.body.to_s)
          rescue JSON::ParserError
            raise Search::Failed, TavilyProvider.failed(status, 'the response was not JSON')
          end

          def http_post(request)
            uri = URI.parse("#{@base_url.to_s.sub(%r{/+\z}, '')}/search")
            Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: @timeout,
                                                read_timeout: @timeout) do |http|
              post = Net::HTTP::Post.new(uri.request_uri, 'Content-Type' => 'application/json',
                                                          'Authorization' => "Bearer #{@api_key}")
              post.body = JSON.generate(query: request.query, max_results: request.max_sources, include_answer: true)
              http.request(post)
            end
          rescue Net::OpenTimeout, Net::ReadTimeout
            raise Search::Failed, TavilyProvider.failed(nil, 'request timed out')
          rescue SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError
            raise Search::Failed, TavilyProvider.failed(nil, 'could not connect')
          end

          def status_message(status)
            case status
            when 401, 403 then 'the API key was rejected'
            when 429 then 'rate limited'
            else 'the provider returned an error'
            end
          end
        end
      end
    end
  end
end
