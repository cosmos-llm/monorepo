# frozen_string_literal: true

require 'cosmos/llm/tool'
require 'net/http'
require 'uri'

begin
  require 'nokogiri'
  NOKOGIRI_AVAILABLE = true
rescue LoadError
  NOKOGIRI_AVAILABLE = false
end

module Cosmos
  module Llm
    module Tool
      module Preset
        # Web content fetching preset tool
        #
        # Provides functionality to fetch content from URLs with support for
        # HTML to markdown conversion and timeout handling.
        #
        # NOTE: this tool's declared name is +:webfetch+ (one word, no
        # underscore) — not +:web_fetch+. If you dispatch tool calls by
        # looking up a caller-built hash keyed on your own naming (e.g.
        # +{web_fetch: Preset.webfetch}+), the key won't match the name the
        # model is told to call, and dispatch will silently miss every call
        # to this tool. Prefer building the dispatch table from
        # +tool.name => tool+ (or use a Registry, which already keys by
        # +tool.name+) rather than a hand-picked hash key.
        #
        # @example Using the webfetch tool
        #   tool = Cosmos::Llm::Tool::Preset.webfetch
        #   result = tool.call(url: 'https://example.com', format: 'markdown')
        #
        # @return [Cosmos::Llm::Tool::Definition] A webfetch tool, named :webfetch
        def self.webfetch
          Cosmos::Llm::Tool.define(:webfetch, register: false) do
            description 'Fetch content from URLs with format conversion support (text, markdown, html)'

            parameter :url,
                      type: :string,
                      required: true,
                      description: 'The URL to fetch content from'

            parameter :format,
                      type: :string,
                      enum: %w[text markdown html],
                      required: false,
                      description: 'The format to return content in (default: markdown)'

            parameter :timeout,
                      type: :number,
                      required: false,
                      description: 'Optional timeout in seconds (max 120, default: 30)'

            execute do |params|
              url = params[:url]
              format = params.fetch(:format, 'markdown')
              timeout = params.fetch(:timeout, 30).to_i

              # Validate timeout
              timeout = [[timeout, 1].max, 120].min

              begin
                uri = URI.parse(url)
                unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)
                  raise URI::InvalidURIError, "Invalid HTTP URL: #{url}"
                end

                uri = Cosmos::Llm::Tool::Preset.upgrade_to_https(uri)

                # Validate format
                raise ArgumentError, "Unsupported format: #{format}" unless %w[html text markdown].include?(format)

                content, final_uri, content_type = Cosmos::Llm::Tool::Preset.fetch_with_redirects(uri, timeout)

                raise StandardError, 'Failed to fetch content' unless content

                # Convert content based on format
                processed_content = case format
                                    when 'html'
                                      content
                                    when 'text'
                                      Cosmos::Llm::Tool::Preset.html_to_text(content)
                                    when 'markdown'
                                      Cosmos::Llm::Tool::Preset.html_to_markdown(content)
                                    end

                {
                  success: true,
                  url: final_uri.to_s,
                  format: format,
                  content: processed_content,
                  content_type: content_type,
                  size: processed_content.bytesize,
                  fetched_at: Time.now.iso8601
                }
              rescue URI::InvalidURIError => e
                {
                  success: false,
                  error: "Invalid URL: #{e.message}",
                  url: url
                }
              rescue Net::OpenTimeout, Net::ReadTimeout => e
                {
                  success: false,
                  error: "Request timeout: #{e.message}",
                  url: url
                }
              rescue ArgumentError => e
                {
                  success: false,
                  error: e.message,
                  url: url
                }
              rescue StandardError => e
                {
                  success: false,
                  error: e.message,
                  url: url
                }
              end
            end
          end
        end

        # Upgrade an +http+ URI to +https+ (helper method)
        #
        # Assigning +scheme+ on a URI::HTTP keeps it a URI::HTTP, whose default
        # port is 80, so the upgraded URI would render as +https://host:443+.
        # Rebuilding it as a URI::HTTPS keeps the default port implicit. An
        # explicit non-default port is carried over unchanged.
        # @api private
        def self.upgrade_to_https(uri)
          return uri unless uri.scheme == 'http'

          URI::HTTPS.build(
            userinfo: uri.userinfo,
            host: uri.host,
            port: uri.port == 80 ? nil : uri.port,
            path: uri.path,
            query: uri.query,
            fragment: uri.fragment
          )
        end

        # Fetch content with redirect handling (helper method)
        # @api private
        def self.fetch_with_redirects(uri, timeout, max_redirects = 5)
          current_uri = uri
          redirect_count = 0

          while redirect_count <= max_redirects
            http = Net::HTTP.new(current_uri.host, current_uri.port)
            http.use_ssl = (current_uri.scheme == 'https')
            http.open_timeout = timeout
            http.read_timeout = timeout

            request = Net::HTTP::Get.new(current_uri.request_uri)
            request['User-Agent'] = 'Mozilla/5.0 (compatible; cosmos-llm-researcher/1.0)'
            request['Accept'] = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
            request['Accept-Language'] = 'en-US,en;q=0.5'
            response = http.request(request)

            if response.is_a?(Net::HTTPSuccess)
              return [response.body, current_uri, response['content-type']]
            elsif response.is_a?(Net::HTTPRedirection)
              location = response['location']
              return [nil, nil, nil] unless location && !location.strip.empty?

              begin
                new_uri = URI.parse(location)
                new_uri = current_uri.merge(new_uri) if new_uri.relative?
                current_uri = new_uri
                redirect_count += 1
              rescue URI::InvalidURIError
                return [nil, nil, nil]
              end
            else
              return [nil, nil, nil]
            end
          end

          # Too many redirects
          [nil, nil, nil]
        end

        # Convert HTML to plain text (helper method)
        # @api private
        def self.html_to_text(html)
          if NOKOGIRI_AVAILABLE
            doc = Nokogiri::HTML(html)
            doc.text.strip
          else
            # Basic HTML tag removal without nokogiri
            html.gsub(/<[^>]+>/, '').strip
          end
        end

        # Convert HTML to markdown (helper method)
        # @api private
        def self.html_to_markdown(html)
          if NOKOGIRI_AVAILABLE
            doc = Nokogiri::HTML(html)
            content = extract_text_with_formatting(doc)
            content.gsub(/\n{3,}/, "\n\n").strip
          else
            # Basic HTML tag removal without nokogiri
            html.gsub(/<[^>]+>/, '').strip
          end
        end

        # Extract text with markdown formatting (helper method)
        # @api private
        def self.extract_text_with_formatting(node, _level = 0)
          return '' unless node

          case node.name.downcase
          when 'text'
            node.text
          when 'h1'
            "# #{node.text.strip}\n\n"
          when 'h2'
            "## #{node.text.strip}\n\n"
          when 'h3'
            "### #{node.text.strip}\n\n"
          when 'h4'
            "#### #{node.text.strip}\n\n"
          when 'h5'
            "##### #{node.text.strip}\n\n"
          when 'h6'
            "###### #{node.text.strip}\n\n"
          when 'p'
            "#{node.children.map { |child| extract_text_with_formatting(child) }.join}\n\n"
          when 'br'
            "\n"
          when 'strong', 'b'
            "**#{node.children.map { |child| extract_text_with_formatting(child) }.join}**"
          when 'em', 'i'
            "*#{node.children.map { |child| extract_text_with_formatting(child) }.join}*"
          when 'a'
            href = node['href']
            text = node.children.map { |child| extract_text_with_formatting(child) }.join
            "[#{text}](#{href})"
          when 'ul', 'ol'
            list_items = node.css('li').map do |li|
              text = li.children.map { |child| extract_text_with_formatting(child) }.join
              "  - #{text}"
            end
            "#{list_items.join("\n")}\n\n"
          when 'li'
            text = node.children.map { |child| extract_text_with_formatting(child) }.join
            "- #{text}"
          when 'div', 'span', 'section', 'article'
            node.children.map { |child| extract_text_with_formatting(child) }.join
          else
            node.children.map { |child| extract_text_with_formatting(child) }.join
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
