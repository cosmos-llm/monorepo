# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # Media generation (lib/TODO/-1137). See {Media}.
    module Media # rubocop:disable Metrics/ModuleLength
      # What a model generates: +:image+, +:video+ or +:audio+.
      KINDS = %i[image video audio].freeze

      # Why {MediaRequest#snap} changed a field, as the Rust +AdjustmentReason+:
      #
      # - +:nearest_allowed+: replaced by the nearest value the model allows;
      # - +:normalized+: respelled to the model's spelling (+1280×720+ to
      #   +1280x720+, +720P+ to +720p+);
      # - +:converted_to_resolution+: a pixel size turned into a resolution
      #   token, for a model that takes tokens;
      # - +:not_supported+: removed, because the model accepts no value there
      #   or this one could not be read;
      # - +:not_allowed+: a passthrough parameter the model does not allow;
      # - +:default_applied+: filled from the model's defaults.
      ADJUSTMENT_REASONS = %i[nearest_allowed normalized converted_to_resolution not_supported not_allowed
                              default_applied].freeze

      # @api private
      # @raise [ArgumentError] for a value not in +allowed+
      def self.enum(value, allowed, what)
        sym = value.to_s.to_sym
        return sym if allowed.include?(sym)

        raise ArgumentError, "unknown media #{what} #{value.inspect} (expected one of #{allowed.join(', ')})"
      end

      # @api private
      def self.json(value) = value.nil? ? nil : JSON.parse(JSON.generate(value))

      # @api private
      # A string-keyed copy of +hash+ with its keys sorted, as a Rust
      # +serde_json::Map+ (a +BTreeMap+) holds it.
      def self.sorted_map(hash)
        (json(hash || {}) || {}).sort.to_h
      end

      # @api private
      def self.get(hash, key) = hash.fetch(key.to_s) { hash[key.to_sym] }

      # @api private
      def self.strings(list) = list&.map(&:to_s)&.freeze

      # What one media model accepts. Field names follow OpenRouter's
      # +GET /videos/models+ listing, and the serde shape is the Rust
      # +MediaCapability+'s.
      #
      # Every list is optional: nil is "not declared" and constrains nothing.
      # An empty list is "accepts none".
      #
      # @example
      #   cap = Cosmos::Llm::Media::MediaCapability.new(kind: :video, supported_durations: [5, 10])
      MediaCapability = Data.define(:kind, :supported_durations, :supported_sizes, :supported_aspect_ratios,
                                    :supported_resolutions, :supported_frame_images,
                                    :allowed_passthrough_parameters, :defaults) do
        # rubocop:disable Metrics/ParameterLists
        def initialize(kind:, supported_durations: nil, supported_sizes: nil, supported_aspect_ratios: nil,
                       supported_resolutions: nil, supported_frame_images: nil, allowed_passthrough_parameters: nil,
                       defaults: {})
          super(kind: Media.enum(kind, KINDS, 'kind'),
                supported_durations: supported_durations&.map { |d| Integer(d) }&.freeze,
                supported_sizes: Media.strings(supported_sizes),
                supported_aspect_ratios: Media.strings(supported_aspect_ratios),
                supported_resolutions: Media.strings(supported_resolutions),
                supported_frame_images: Media.strings(supported_frame_images),
                allowed_passthrough_parameters: Media.strings(allowed_passthrough_parameters),
                defaults: Media.sorted_map(defaults).freeze)
        end
        # rubocop:enable Metrics/ParameterLists

        # @param hash [Hash] string or symbol keys
        # @return [MediaCapability]
        def self.from_h(hash)
          new(**members.to_h { |m| [m, Media.get(hash, m)] }.compact)
        end

        # @param value [MediaCapability, Hash, nil]
        # @return [MediaCapability, nil]
        def self.coerce(value) = value.nil? || value.is_a?(MediaCapability) ? value : from_h(value)

        # Reads one entry of OpenRouter's +GET /videos/models+ listing,
        # leniently: numbers may be strings, and frame image roles may be
        # strings or objects with a +frame_type+ / +type+ field.
        #
        # @param entry [Hash]
        # @return [Array(String, MediaCapability), nil] the model id and its
        #   capability, or nil when the entry has no id
        def self.from_openrouter_video(entry)
          id = entry['id']
          return nil unless id.is_a?(String)

          lists = %w[supported_sizes supported_aspect_ratios supported_resolutions supported_frame_images
                     allowed_passthrough_parameters].to_h { |k| [k.to_sym, openrouter_strings(entry[k])] }
          defaults = entry['default_parameters'].is_a?(Hash) ? entry['default_parameters'] : {}
          [id, new(kind: :video, supported_durations: openrouter_durations(entry['supported_durations']),
                   defaults: defaults, **lists)]
        end

        # @api private
        def self.openrouter_strings(items)
          return nil unless items.is_a?(Array)

          items.filter_map do |v|
            case v
            when String then v
            when Numeric then v.to_s
            when Hash then [v['frame_type'], v['type']].find { |x| x.is_a?(String) }
            end
          end
        end

        # @api private
        def self.openrouter_durations(items)
          return nil unless items.is_a?(Array)

          items.filter_map do |v|
            n = v.is_a?(String) ? Integer(v.strip, 10, exception: false) : v
            n.round if n.is_a?(Numeric) && n.finite? && n >= 0
          end
        end

        # @return [Hash] the serde shape; undeclared lists and empty defaults are left out
        def to_h
          hash = { 'kind' => kind.to_s }
          %i[supported_durations supported_sizes supported_aspect_ratios supported_resolutions
             supported_frame_images allowed_passthrough_parameters].each do |m|
            hash[m.to_s] = public_send(m).dup unless public_send(m).nil?
          end
          hash['defaults'] = defaults.dup unless defaults.empty?
          hash
        end
      end

      # A reference image for one frame of a video. +url+ is an +https:+ URL
      # or a +data:+ URL the caller already resolved.
      FrameImage = Data.define(:frame_type, :url) do
        def initialize(frame_type:, url:)
          super(frame_type: frame_type.to_s, url: url.to_s)
        end

        # @param hash [Hash]
        # @return [FrameImage]
        def self.from_h(hash) = new(frame_type: Media.get(hash, :frame_type), url: Media.get(hash, :url))

        # @return [Hash]
        def to_h = { 'frame_type' => frame_type, 'url' => url }
      end

      # One change {MediaRequest#snap} made. +from+ is nil when the field was
      # added, +to+ nil when it was removed.
      Adjustment = Data.define(:field, :from, :to, :reason) do
        def initialize(field:, reason:, from: nil, to: nil)
          super(field: field.to_s, from: Media.json(from), to: Media.json(to),
                reason: Media.enum(reason, ADJUSTMENT_REASONS, 'adjustment reason'))
        end

        # @param hash [Hash]
        # @return [Adjustment]
        def self.from_h(hash)
          new(field: Media.get(hash, :field), from: Media.get(hash, :from), to: Media.get(hash, :to),
              reason: Media.get(hash, :reason))
        end

        # @return [Hash]
        def to_h
          hash = { 'field' => field }
          hash['from'] = from unless from.nil?
          hash['to'] = to unless to.nil?
          hash.merge('reason' => reason.to_s)
        end

        # @return [String] e.g. +"duration_s: 7 -> 5 (nearest_allowed)"+
        def to_s = "#{field}: #{show(from)} -> #{show(to)} (#{reason})"

        private

        def show(value)
          case value
          when nil then '(none)'
          when String then value
          else JSON.generate(value)
          end
        end
      end

      # The result of {MediaRequest#snap}: the request to send, and every
      # change, in the order made.
      Snapped = Data.define(:request, :adjustments) do
        def initialize(request:, adjustments: [])
          super(request: MediaRequest.coerce(request),
                adjustments: adjustments.map { |a| a.is_a?(Adjustment) ? a : Adjustment.from_h(a) }.freeze)
        end

        # @param hash [Hash]
        # @return [Snapped]
        def self.from_h(hash)
          new(request: Media.get(hash, :request), adjustments: Media.get(hash, :adjustments) || [])
        end

        # @return [Hash]
        def to_h
          hash = { 'request' => request.to_h }
          hash['adjustments'] = adjustments.map(&:to_h) unless adjustments.empty?
          hash
        end
      end

      # A request to generate media, before or after snapping. The serde
      # shape is the Rust +MediaRequest+'s; +params+ are vendor parameters
      # passed through to the provider.
      #
      # @example A 7-second request against a model that takes 5 or 10
      #   cap = Cosmos::Llm::Media::MediaCapability.new(kind: :video, supported_durations: [5, 10])
      #   snapped = Cosmos::Llm::Media::MediaRequest.new(model: 'wan-2.5', kind: :video, prompt: 'A heron',
      #                                                 duration_s: 7).snap(cap)
      #   snapped.request.duration_s      # => 5
      #   snapped.adjustments.first.to_s  # => "duration_s: 7 -> 5 (nearest_allowed)"
      MediaRequest = Data.define(:model, :kind, :prompt, :duration_s, :size, :aspect_ratio, :resolution,
                                 :frame_images, :params) do
        # rubocop:disable Metrics/ParameterLists
        def initialize(model:, kind:, prompt:, duration_s: nil, size: nil, aspect_ratio: nil, resolution: nil,
                       frame_images: [], params: {})
          super(model: model.to_s, kind: Media.enum(kind, KINDS, 'kind'), prompt: prompt.to_s,
                duration_s: duration_s && Integer(duration_s), size: size&.to_s, aspect_ratio: aspect_ratio&.to_s,
                resolution: resolution&.to_s,
                frame_images: frame_images.map { |f| f.is_a?(FrameImage) ? f : FrameImage.from_h(f) }.freeze,
                params: Media.sorted_map(params).freeze)
        end
        # rubocop:enable Metrics/ParameterLists

        # @param hash [Hash]
        # @return [MediaRequest]
        def self.from_h(hash)
          new(**members.to_h { |m| [m, Media.get(hash, m)] }.compact)
        end

        # @param value [MediaRequest, Hash]
        # @return [MediaRequest]
        def self.coerce(value) = value.is_a?(MediaRequest) ? value : from_h(value)

        # @return [Hash] the serde shape
        def to_h # rubocop:disable Metrics/AbcSize
          hash = { 'model' => model, 'kind' => kind.to_s, 'prompt' => prompt }
          %i[duration_s size aspect_ratio resolution].each do |m|
            hash[m.to_s] = public_send(m) unless public_send(m).nil?
          end
          hash['frame_images'] = frame_images.map(&:to_h) unless frame_images.empty?
          hash['params'] = params.dup unless params.empty?
          hash
        end

        # Clamps the request to +capability+ and reports every change. Pure.
        # See {Snap} for the rules.
        #
        # @param capability [MediaCapability]
        # @return [Snapped]
        def snap(capability) = Snap.new(self, capability).call
      end

      # The rules {MediaRequest#snap} applies, a port of the Rust
      # +MediaRequest::snap+. Each exists because a provider answers 400 to a
      # value outside its list:
      #
      # - *Duration* snaps to the nearest allowed value; ties go to the
      #   shorter, which costs less.
      # - *Resolution* is a token like +720p+. A pixel string (+1280x720+)
      #   becomes the token for its short side, then snaps to the nearest
      #   allowed token, ties to the lower.
      # - *Size* is +WxH+. One not listed becomes the nearest listed size by
      #   area with the same orientation, ties to the smaller. A model that
      #   lists resolutions but no sizes gets the size turned into a token.
      # - *Aspect ratio* snaps to the nearest listed ratio.
      # - *Frame images* whose role is not listed are dropped.
      # - *Passthrough parameters* not listed are dropped, then the model's
      #   defaults fill the ones the request left out.
      #
      # A value that cannot be read and is not listed is removed, so the
      # provider applies its own default instead of failing.
      #
      # @api private
      class Snap # rubocop:disable Metrics/ClassLength
        def initialize(request, capability)
          @req = request
          @cap = capability
          @out = request.to_h.transform_keys(&:to_sym).merge(frame_images: request.frame_images,
                                                             params: request.params.dup)
          @adj = []
        end

        def call
          duration
          size_to_resolution
          resolution
          size
          aspect_ratio
          frame_images
          params
          Snapped.new(request: MediaRequest.new(**@out), adjustments: @adj)
        end

        # The nearest allowed duration, ties to the shorter; nil for an empty list.
        def self.duration(want, allowed) = allowed.min_by { |v| [(v - want).abs, v] }

        # Parses +WxH+ (also +W×H+ and +W X H+).
        def self.parse_size(size) # rubocop:disable Metrics/CyclomaticComplexity
          w, h = size.to_s.strip.downcase.tr('×', 'x').split('x', 2).map(&:strip)
          return nil unless w&.match?(/\A\d+\z/) && h&.match?(/\A\d+\z/)

          w = Integer(w, 10)
          h = Integer(h, 10)
          w.positive? && h.positive? ? [w, h] : nil
        end

        # The token for a short side: +{n}p+, or +4k+ for 2160.
        def self.token_for(short_side) = short_side == 2160 ? '4k' : "#{short_side}p"

        NAMED_LINES = { '4k' => 2160, 'uhd' => 2160, '2k' => 1440, 'qhd' => 1440, 'hd' => 720, 'fhd' => 1080 }.freeze

        # The short side a resolution token or pixel string stands for.
        def self.lines(token)
          t = token.to_s.strip.downcase
          dims = parse_size(t)
          return dims.min if dims
          return NAMED_LINES[t] if NAMED_LINES.key?(t)

          digits = t.delete_suffix('p')
          t.end_with?('p') && digits.match?(/\A\d+\z/) ? Integer(digits, 10) : nil
        end

        def self.ratio(text)
          w, h = text.to_s.strip.split(':', 2).map { |x| Float(x.strip, exception: false) }
          w&.positive? && h&.positive? ? w / h : nil
        end

        private

        def adjust(field, from, to, reason) = @adj << Adjustment.new(field: field, from: from, to: to, reason: reason)

        def duration
          allowed = @cap.supported_durations
          want = @req.duration_s
          return unless allowed && want

          @out[:duration_s] = Snap.duration(want, allowed)
          return if @out[:duration_s] == want

          adjust('duration_s', want, @out[:duration_s], @out[:duration_s] ? :nearest_allowed : :not_supported)
        end

        # A model that takes tokens and no pixel sizes gets the size turned
        # into a token. An explicit resolution wins.
        def size_to_resolution
          return unless @cap.supported_sizes.nil? && @cap.supported_resolutions && @out[:size]

          size = @out.delete(:size)
          adjust('size', size, nil, :converted_to_resolution)
          dims = Snap.parse_size(size)
          return unless @out[:resolution].nil? && dims

          @out[:resolution] = Snap.token_for(dims.min)
          adjust('resolution', nil, @out[:resolution], :converted_to_resolution)
        end

        def resolution
          allowed = @cap.supported_resolutions
          want = @out[:resolution]
          return unless allowed && want

          snapped, reason = snap_resolution(want, allowed)
          adjust('resolution', want, snapped, reason) unless snapped == want
          @out[:resolution] = snapped
        end

        def snap_resolution(want, allowed) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
          return [want, :normalized] if allowed.include?(want)

          lines = Snap.lines(want)
          return [nil, :not_supported] unless lines

          n, best = allowed.filter_map { |a| (l = Snap.lines(a)) && [l, a] }.min_by { |l, _| [(l - lines).abs, l] }
          return [nil, :not_supported] unless best
          return [best, :nearest_allowed] unless n == lines

          [best, Snap.parse_size(want) ? :converted_to_resolution : :normalized]
        end

        def size
          allowed = @cap.supported_sizes
          want = @req.size
          return unless allowed && want

          snapped, reason = snap_size(want, allowed)
          adjust('size', want, snapped, reason) unless snapped == want
          @out[:size] = snapped
        end

        def snap_size(want, allowed) # rubocop:disable Metrics
          dims = Snap.parse_size(want)
          return [nil, :not_supported] unless dims

          parsed = allowed.filter_map { |a| (d = Snap.parse_size(a)) && [d, a] }
          exact = parsed.find { |d, _| d == dims }
          return [exact[1], :normalized] if exact

          orientation = ->((w, h)) { w <=> h }
          same = parsed.select { |d, _| orientation.call(d) == orientation.call(dims) }
          area = dims.inject(:*)
          best = (same.empty? ? parsed : same).min_by { |d, _| [(d.inject(:*) - area).abs, d.inject(:*)] }
          best ? [best[1], :nearest_allowed] : [nil, :not_supported]
        end

        def aspect_ratio
          allowed = @cap.supported_aspect_ratios
          want = @req.aspect_ratio
          return unless allowed && want

          snapped, reason = snap_aspect(want, allowed)
          adjust('aspect_ratio', want, snapped, reason) unless snapped == want
          @out[:aspect_ratio] = snapped
        end

        def snap_aspect(want, allowed) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
          exact = allowed.find { |a| a.strip == want.strip }
          return [exact, :normalized] if exact

          r = Snap.ratio(want)
          return [nil, :not_supported] unless r

          d, best = allowed.filter_map do |a|
            (ar = Snap.ratio(a)) && [(Math.log(ar) - Math.log(r)).abs, a]
          end.min_by(&:first)
          return [nil, :not_supported] unless best

          [best, d < 1e-9 ? :normalized : :nearest_allowed]
        end

        def frame_images
          roles = @cap.supported_frame_images
          return unless roles

          @out[:frame_images] = @req.frame_images.each_with_index.filter_map do |frame, i|
            next frame if roles.any? { |r| r.casecmp?(frame.frame_type) }

            adjust("frame_images[#{i}]", frame.frame_type, nil, :not_supported)
            nil
          end
        end

        def params # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
          names = @cap.allowed_passthrough_parameters
          if names
            kept, dropped = @req.params.partition { |key, _| names.include?(key) }
            dropped.each { |key, value| adjust("params.#{key}", value, nil, :not_allowed) }
            @out[:params] = kept.to_h
          end
          @cap.defaults.each do |key, value|
            next if @out[:params].key?(key)

            @out[:params][key] = value
            adjust("params.#{key}", nil, value, :default_applied)
          end
        end
      end

      # The nearest allowed duration, ties to the shorter. nil for an empty list.
      #
      # @param want [Integer] seconds
      # @param allowed [Array<Integer>]
      # @return [Integer, nil]
      # @example
      #   Cosmos::Llm::Media.snap_duration(7, [5, 10]) # => 5
      def self.snap_duration(want, allowed) = Snap.duration(want, allowed)
    end
  end
end
