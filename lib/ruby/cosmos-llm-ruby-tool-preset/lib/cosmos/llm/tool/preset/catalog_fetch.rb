# frozen_string_literal: true

require 'cosmos/llm/tool'
require 'cosmos/llm/context'

module Cosmos
  module Llm
    module Tool
      module Preset
        # The +catalog_fetch+ tool over one or more +Context::Catalog+s
        # (Rust's +catalog_fetch_tool+, 1103).
        #
        # The model names a catalog and an entry id. Both are looked up in
        # the catalogs first, and only the entry's own +body+ ref is ever
        # read, so a path from the model never reaches the filesystem. An
        # unknown catalog or id is an error listing the valid names, so the
        # model can correct itself. +catalog+ may be left out when there is
        # exactly one catalog.
        #
        # Pair it with the index sections from +Catalog#lower+ for a run with
        # tools ({.offer} does both for a chat).
        #
        # @example
        #   catalog = Context::Catalog.new(name: 'palettes')
        #                             .with_entry(Context::CatalogEntry.new(id: 'dusk', label: 'Muted purples',
        #                                                                   body: Context::BodyRef.inline('#2b2d42')))
        #   tool = Preset.catalog_fetch([catalog])
        #   tool.call(id: 'dusk') # => { catalog: "palettes", id: "dusk", label: "Muted purples", content: "#2b2d42" }
        class CatalogFetch < Base
          tool_name Context::Catalogs::FETCH_TOOL
          effect :read_only
          idempotent
          string :catalog, description: 'The catalog name. May be omitted when there is only one catalog.'
          string :id, required: true, description: 'The entry id, as listed in the index'

          rescue_from Context::CatalogError, with: :refuse

          # @return [Array<Context::Catalog>]
          attr_reader :catalogs

          # @param catalogs [Array<Context::Catalog>, Context::Catalog]
          # @param bodies [Object] where non-inline bodies are read from (see
          #   +Context::BodySources.coerce+: a Hash of store keys, a virtual
          #   filesystem or store, a Proc, or an Array of these)
          def initialize(catalogs, bodies: nil)
            super()
            @catalogs = Array(catalogs).freeze
            @bodies = Context::BodySources.coerce(bodies)
            description("Read one catalog entry in full by id. Catalogs: #{names.join(', ')}. " \
                        "The index in the system prompt lists each catalog's ids.")
          end

          # @return [Array<String>] the catalog names
          def names
            catalogs.map(&:name)
          end

          # @return [Hash]
          def execute(id:, catalog: nil)
            found = find_catalog(catalog)
            return found if found.is_a?(Hash)

            entry = found.entry(id)
            { catalog: found.name, id: entry.id, label: entry.label, content: found.fetch(id, @bodies) }
          end

          # Offers +catalogs+ to a +Cosmos::Llm::Chat+: their index sections
          # go into the system prompt of every request
          # (+Chat#with_extra_instructions+, under +:catalogs+) and the
          # +catalog_fetch+ tool is added. Empty catalogs add nothing, and no
          # non-empty catalog removes an index added before.
          #
          # @param chat [Cosmos::Llm::Chat]
          # @param catalogs [Array<Context::Catalog>]
          # @param bodies [Object] see {#initialize}
          # @return [Cosmos::Llm::Chat]
          def self.offer(chat, catalogs, bodies: nil)
            catalogs = Array(catalogs).reject(&:empty?)
            return chat.with_extra_instructions(:catalogs, nil) if catalogs.empty?

            index = catalogs.flat_map { |c| c.lower(Context::RunProfile.with_tools).sections }
                            .map(&:rendered).join("\n\n")
            chat.with_extra_instructions(:catalogs, index).with_tool(new(catalogs, bodies: bodies))
          end

          private

          def find_catalog(name)
            name = name.to_s
            return catalogs.find { |c| c.name == name } || refusal("no catalog #{name.inspect}") unless name.empty?

            catalogs.length == 1 ? catalogs.first : refusal('catalog is required')
          end

          def refusal(reason)
            { error: "#{reason}; valid catalogs: #{names.join(', ')}" }
          end

          def refuse(error)
            { error: error.message }
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
