# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'pathname'
require 'stringio'
require 'tmpdir'
require 'cosmos/llm/test_helper'

# Small but real file headers, shared by the attachment tests.
module AttachmentFixtures
  L = Cosmos::Llm
  B = L::Block
  M = L::Message
  P = L::Protocols

  PNG = "\x89PNG\r\n\x1A\n\0\0\0\rIHDR\0\0\0\1\0\0\0\1\b\6\0\0\0\x1F\x15\xC4\x89".b
  PDF = "%PDF-1.4\n1 0 obj << >> endobj\ntrailer << >>\n%%EOF\n".b
  MP3 = "ID3\x04\0\0\0\0\0\0\xFF\xFB\x90\x64\0\0\0\0".b
  NOTES = "# Notes\n\nShip it.\n"

  GOLDEN = File.expand_path('../golden/attachments', __dir__)

  # A fetcher that answers from a table instead of the network, and
  # records what it was asked.
  class FakeFetcher
    attr_reader :urls

    def initialize(table) = (@table = table) && (@urls = [])

    def call(url)
      @urls << url
      data, type = @table.fetch(url) { raise L::AttachmentError, "no fixture for #{url}" }
      L::Attachment.new(data: data, mime_type: type, filename: File.basename(url))
    end
  end

  def golden(name) = JSON.parse(File.read(File.join(GOLDEN, "#{name}.json")))

  def as_json(value) = JSON.parse(JSON.generate(value))

  def assert_golden(name, actual)
    path = File.join(GOLDEN, "#{name}.json")
    File.write(path, "#{JSON.pretty_generate(as_json(actual))}\n") if ENV['COSMOS_UPDATE_GOLDEN']

    assert_equal golden(name), as_json(actual), name
  end

  def prepare(protocol, messages, provider:, model: nil, info: nil, fetcher: nil, converters: nil) # rubocop:disable Metrics/ParameterLists
    L::Attachment::Preparer.new(protocol: protocol, provider: provider, model: model, model_info: info,
                                fetcher: fetcher, converters: converters).call(messages)
  end

  def render(protocol, messages, provider:, model:, **)
    request = L::CompletionRequest.new(model: model, messages: prepare(protocol, messages, provider: provider, **))
    protocol.new.render_chat(request, provider: provider)
  end
end

# MIME detection: magic bytes, then the extension, then a text check.
class TestAttachmentMimeType < Minitest::Test
  include AttachmentFixtures
  MT = L::Attachment::MimeType

  def test_sniffs_magic_bytes
    {
      PNG => 'image/png', "\xFF\xD8\xFF\xE0".b => 'image/jpeg', 'GIF89a..' => 'image/gif',
      "RIFF\0\0\0\0WEBPVP8 ".b => 'image/webp', "RIFF\0\0\0\0WAVEfmt ".b => 'audio/wav', PDF => 'application/pdf',
      MP3 => 'audio/mpeg', "\xFF\xFB\x90\x64".b => 'audio/mpeg', 'OggS....' => 'audio/ogg', 'fLaC....' => 'audio/flac',
      "\0\0\0\x18ftypmp42".b => 'video/mp4', "\0\0\0\x18ftypM4A ".b => 'audio/mp4',
      "\0\0\0\x18ftypheic".b => 'image/heic', '<svg xmlns="x"/>' => 'image/svg+xml'
    }.each { |bytes, type| assert_equal type, MT.detect(bytes.b), type }
  end

  def test_extension_decides_for_zip_containers_text_and_unknown_bytes
    assert_equal 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
                 MT.detect("PK\x03\x04rest".b, filename: 'spec.DOCX')
    assert_equal 'text/markdown', MT.detect(NOTES.b, filename: 'notes.md')
    assert_equal 'application/json', MT.detect('{"a":1}'.b, filename: 'a.json')
    assert_equal 'text/plain', MT.detect('just words'.b)
    assert_equal MT::BINARY, MT.detect("\0\1\2\3".b)
    assert_equal 'image/png', MT.detect(PNG, filename: 'mislabelled.jpg'), 'bytes beat a wrong extension'
  end

  def test_normalizes_aliases_and_parameters
    assert_equal 'image/jpeg', MT.normalize('Image/JPG; q=1')
    assert_equal 'audio/mpeg', MT.normalize('audio/mp3')
    assert_equal 'audio/wav', MT.normalize('audio/x-wav')
    assert_nil MT.normalize('')
  end

  def test_predicates_and_modalities
    assert MT.text?('application/vnd.api+json')
    assert MT.text?('application/yaml')
    refute MT.text?('application/pdf')
    assert MT.document?('application/vnd.ms-excel')
    refute MT.image?('image/svg+xml'), 'SVG is text, not a picture the APIs read'
    assert_equal(%w[image pdf audio video], %w[image/png application/pdf audio/ogg video/mp4].map do |t|
      MT.modality(t)
    end)
    assert_nil MT.modality('text/plain')
  end
end

# Attachment.from: every kind of source lowers to the right block.
class TestAttachmentFrom < Minitest::Test
  include AttachmentFixtures

  def test_paths_pathnames_and_ios_are_read_now
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, 'shot.png'), PNG)
      File.binwrite(File.join(dir, 'spec.pdf'), PDF)
      File.binwrite(File.join(dir, 'memo.mp3'), MP3)

      image = L::Attachment.from(File.join(dir, 'shot.png'))
      assert_kind_of B::Image, image
      assert_equal B::Source.base64('image/png', [PNG].pack('m0')), image.source

      doc = L::Attachment.from(Pathname(dir).join('spec.pdf'))
      assert_kind_of B::Document, doc
      assert_equal ['application/pdf', 'spec.pdf'], [doc.mime_type, doc.filename]

      File.open(File.join(dir, 'memo.mp3'), 'rb') do |io|
        audio = L::Attachment.from(io)
        assert_kind_of B::Audio, audio
        assert_equal 'audio/mpeg', audio.media_type
      end
    end
  end

  def test_binary_strings_are_bytes_and_other_strings_are_paths
    assert_kind_of B::Image, L::Attachment.from(PNG)
    error = assert_raises(L::AttachmentError) { L::Attachment.from('no/such/file.png') }
    assert_match 'no such file', error.message
    assert_kind_of L::LocalError, error
  end

  def test_an_io_takes_its_type_from_the_name_or_the_caller
    doc = L::Attachment.from(StringIO.new(NOTES), filename: 'notes.md')
    assert_equal ['text/markdown', 'notes.md'], [doc.mime_type, doc.filename]

    csv = L::Attachment.from(StringIO.new("a,b\n1,2\n"), mime_type: 'text/csv')
    assert_equal ['text/csv', 'attachment.csv'], [csv.mime_type, csv.filename]
  end

  def test_data_urls_are_decoded
    doc = L::Attachment.from('data:text/plain;base64,aGVsbG8=')
    assert_equal 'hello', L::Attachment.from_block(doc).data

    image = L::Attachment.from("data:image/png;base64,#{[PNG].pack('m0')}")
    assert_kind_of B::Image, image
  end

  def test_urls_stay_urls_when_the_name_tells_the_type
    doc = L::Attachment.from('https://example.com/docs/spec.pdf?v=2')
    assert_equal B::Source.new(kind: :url, url: 'https://example.com/docs/spec.pdf?v=2', media_type: 'application/pdf'),
                 doc.source
    assert_equal 'spec.pdf', doc.filename

    image = L::Attachment.from(URI('https://example.com/a.webp'))
    assert_kind_of B::Image, image
    assert_equal 'image/webp', image.source.media_type
  end

  def test_a_url_of_unknown_type_is_fetched_or_refused
    error = assert_raises(L::AttachmentError) { L::Attachment.from('https://example.com/render?id=1') }
    assert_match 'pass mime_type:', error.message

    assert_kind_of B::Document, L::Attachment.from('https://example.com/render?id=1', mime_type: 'application/pdf')

    fetcher = FakeFetcher.new('https://example.com/render?id=1' => [PNG, 'application/octet-stream'])
    image = L::Attachment.from('https://example.com/render?id=1', fetcher: fetcher)
    assert_kind_of B::Image, image
    assert_equal :base64, image.source.kind, 'the bytes were sniffed, so they are kept'
  end

  def test_hashes_blocks_and_attachments
    assert_kind_of B::Image, L::Attachment.from({ data: PNG })
    assert_kind_of B::Document, L::Attachment.from({ url: 'https://x.test/a', mime_type: 'application/pdf' })
    assert_equal B::Source.new(kind: :file_id, file_id: 'file-1', media_type: 'application/pdf'),
                 L::Attachment.from({ file_id: 'file-1', mime_type: 'application/pdf' }).source
    block = B::Image.url('https://x.test/a.png')
    assert_same block, L::Attachment.from(block)
    assert_kind_of B::Audio, L::Attachment.from(L::Attachment.new(data: MP3, mime_type: 'audio/mpeg'))
    assert_raises(ArgumentError) { L::Attachment.from({ name: 'x' }) }
    assert_raises(ArgumentError) { L::Attachment.from(42) }
  end

  def test_unknown_bytes_are_refused
    assert_raises(L::AttachmentError) { L::Attachment.from("\0\1\2".b) }
  end

  def test_attachment_round_trips_and_hides_its_bytes
    att = L::Attachment.load(PNG, filename: 'a.png')
    assert_equal att, L::Attachment.from_h(JSON.parse(JSON.generate(att.to_h)))
    assert_includes att.inspect, "[#{PNG.bytesize} bytes]"
    assert att.image?
    assert_equal :image, att.type
  end

  def test_a_document_keeps_its_filename_through_to_h
    doc = L::Attachment.from(PDF, filename: 'spec.pdf')
    assert_equal doc, B.from_h(JSON.parse(JSON.generate(doc.to_h)))
    assert_equal 'spec.pdf', doc.to_h['filename']
  end
end

# Golden request bodies: the same attachments lowered per protocol.
class TestAttachmentGoldens < Minitest::Test
  include AttachmentFixtures

  CASES = {
    'chat_completions' => [P::ChatCompletions, 'gpt-4o', 'openai'],
    'anthropic_messages' => [P::AnthropicMessages, 'claude-sonnet-4-6', 'anthropic'],
    'gemini' => [P::Gemini, 'gemini-2.5-flash', 'google']
  }.freeze

  def attachments(audio: true)
    list = [L::Attachment.from(PNG, filename: 'shot.png'), L::Attachment.from(PDF, filename: 'spec.pdf')]
    list << L::Attachment.from(MP3, filename: 'memo.mp3') if audio
    list << L::Attachment.from(NOTES.b, filename: 'notes.md')
    list
  end

  def messages(audio: true) = [M.user([*attachments(audio: audio), 'Summarize these.'])]

  CASES.each do |name, (klass, model, provider)|
    define_method("test_#{name}_lowers_png_pdf_mp3_and_text") do
      audio = klass != P::AnthropicMessages
      assert_golden("#{name}_request", render(klass, messages(audio: audio), provider: provider, model: model))
    end

    define_method("test_#{name}_lowers_attachments_by_url") do
      msgs = [M.user([L::Attachment.from('https://cdn.example.com/a/shot.png'),
                      L::Attachment.from('https://cdn.example.com/a/spec.pdf'), 'Compare.'])]
      fetcher = FakeFetcher.new('https://cdn.example.com/a/spec.pdf' => [PDF, 'application/pdf'])
      body = render(klass, msgs, provider: provider, model: model, fetcher: fetcher)

      assert_golden("#{name}_url_request", body)
      expected = klass == P::ChatCompletions ? ['https://cdn.example.com/a/spec.pdf'] : []
      assert_equal expected, fetcher.urls, 'only a URL the API cannot take is fetched'
    end
  end

  def test_anthropic_refuses_audio_and_does_not_drop_it
    error = assert_raises(L::UnsupportedAttachmentError) do
      render(P::AnthropicMessages, [M.user([L::Attachment.from(MP3), 'hi'])], provider: 'anthropic', model: 'm')
    end
    assert_equal ['audio/mpeg', 'anthropic'], [error.mime_type, error.provider]
    assert_kind_of L::InvalidRequestError, error
    assert_equal :invalid_request, L::Failure.classify_error(error).category
  end

  def test_each_protocol_refuses_what_it_cannot_carry
    office = L::Attachment.from("PK\x03\x04x".b, filename: 'a.docx')
    video = L::Attachment.from("\0\0\0\x18ftypmp42".b)
    ogg = L::Attachment.from('OggS....'.b)
    { P::ChatCompletions => [office, video, ogg], P::AnthropicMessages => [office, video, ogg],
      P::Gemini => [office] }.each do |klass, blocks|
      blocks.each do |blk|
        assert_raises(L::UnsupportedAttachmentError, "#{klass.label} #{blk.media_type}") do
          render(klass, [M.user([blk])], provider: 'p', model: 'm')
        end
      end
    end
    assert render(P::Gemini, [M.user([video, ogg])], provider: 'google', model: 'm')
  end

  def test_rendering_without_the_pass_still_refuses
    assert_raises(L::UnsupportedAttachmentError) do
      P::ChatCompletions.render([M.user([B::Audio.new(source: B::Source.base64('audio/ogg', 'T2dnUw=='))])])
    end
    assert_raises(L::UnsupportedAttachmentError) do
      P::AnthropicMessages.render([M.user([B::Image.base64('image/tiff', 'x')])])
    end
  end

  def test_chat_completions_names_inline_files
    body = render(P::ChatCompletions, [M.user([L::Attachment.from(PDF, filename: 'spec.pdf')])], provider: 'openai',
                                                                                                 model: 'gpt-4o')
    assert_equal({ 'file_data' => "data:application/pdf;base64,#{[PDF].pack('m0')}", 'filename' => 'spec.pdf' },
                 body['messages'][0]['content'][0]['file'])
  end
end

# The converter chain, and the model registry's modalities.
class TestAttachmentConverters < Minitest::Test
  include AttachmentFixtures

  def office = L::Attachment.from("PK\x03\x04x".b, filename: 'plan.docx')

  def test_text_is_wrapped_in_a_file_tag_with_its_closing_tag_escaped
    doc = L::Attachment.from('a </file> b'.b, filename: 'x"y.txt')
    text = prepare(P::AnthropicMessages, [M.user([doc])], provider: 'anthropic')[0].content[0]

    assert_equal "<file name=\"x&quot;y.txt\" mime_type=\"text/plain\">\na <\\/file> b\n</file>", text.text
  end

  def test_the_chain_falls_through_to_the_next_converter
    calls = []
    table = {
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document' => [
        ->(_) { calls << :exact && nil }
      ],
      'application/*' => [->(att) { calls << :family && "converted #{att.filename}" }],
      '*' => [->(_) { calls << :any && 'never' }]
    }
    out = prepare(P::ChatCompletions, [M.user([office])], provider: 'openai', converters: table)

    assert_equal [B::Text.new(text: 'converted plan.docx')], out[0].content
    assert_equal %i[exact family], calls
  end

  def test_a_converter_may_return_a_text_block
    table = { '*' => [->(_) { B::Text.new(text: 'from block') }] }
    out = prepare(P::Gemini, [M.user([office])], provider: 'google', converters: table)

    assert_equal 'from block', out[0].content[0].text
  end

  def test_no_converter_means_unsupported
    error = assert_raises(L::UnsupportedAttachmentError) do
      prepare(P::Gemini, [M.user([office])], provider: 'google', converters: { '*' => [->(_) {}] })
    end
    assert_match 'no attachment converter', error.message
  end

  def test_the_configured_table_is_used_and_reset
    Cosmos::Llm.configuration.attachment_converters['application/*'] = [->(_) { 'configured' }]
    out = prepare(P::Gemini, [M.user([office])], provider: 'google')
    assert_equal 'configured', out[0].content[0].text
  ensure
    Cosmos::Llm.configuration.attachment_converters = nil
  end

  def test_a_model_without_the_modality_converts_or_refuses
    info = L::ModelInfo.new(id: 'text-only', provider: 'openai', modalities: { input: %w[text] })
    image = L::Attachment.from(PNG)
    error = assert_raises(L::UnsupportedAttachmentError) do
      prepare(P::ChatCompletions, [M.user([image])], provider: 'openai', model: 'text-only', info: info)
    end
    assert_equal 'text-only', error.model
    assert_match 'inputs as text', error.message

    ocr = { 'image/*' => [->(_) { 'OCR: hello' }] }
    out = prepare(P::ChatCompletions, [M.user([image])], provider: 'openai', model: 'text-only', info: info,
                                                         converters: ocr)
    assert_equal 'OCR: hello', out[0].content[0].text

    vision = info.merge(modalities: { input: %w[text image] })
    assert_same image, prepare(P::ChatCompletions, [M.user([image])], provider: 'openai', info: vision)[0].content[0]
  end

  def test_tool_results_are_prepared_too
    result = M.tool_result('c1', ['notes', L::Attachment.from(NOTES.b, filename: 'n.md')])
    out = prepare(P::Gemini, [result], provider: 'google')[0].content[0]

    assert_equal [B::Text, B::Text], out.content.map(&:class)
  end

  def test_untouched_messages_are_the_same_objects
    msgs = [M.user('hi'), M.user([L::Attachment.from(PNG)])]
    out = prepare(P::AnthropicMessages, msgs, provider: 'anthropic')

    msgs.zip(out).each { |a, b| assert_same a, b }
  end
end

# The provider runs the pass, with the registry and assume_model_exists,
# before anything is sent.
class TestAttachmentProvider < Minitest::Test
  include AttachmentFixtures

  def setup
    @saved = Cosmos::Llm.model_registry
    Cosmos::Llm.model_registry = L::ModelRegistry.new(
      [L::ModelInfo.new(id: 'blind-1', provider: 'anthropic', context_window: 1000, modalities: { input: %w[text] })]
    )
  end

  def teardown
    Cosmos::Llm.model_registry = @saved
  end

  # The body the provider would send; the hook stops it before any HTTP.
  def body_for(client, messages)
    catch(:body) do
      client.reply({ messages: messages }, before_send: ->(body) { throw :body, body })
      flunk 'the request was sent'
    end
  end

  def test_the_registry_refuses_an_image_for_a_blind_model
    client = L::Client.new(:anthropic, api_key: 'k', model: 'blind-1')
    error = assert_raises(L::UnsupportedAttachmentError) { body_for(client, [M.user([L::Attachment.from(PNG)])]) }
    assert_equal %w[anthropic blind-1], [error.provider, error.model]
  end

  def test_assume_model_exists_skips_the_registry
    client = L::Client.new(:anthropic, api_key: 'k', model: 'blind-1', assume_model_exists: true)
    body = body_for(client, [M.user([L::Attachment.from(PNG), 'what is it?'])])

    assert_equal 'image', body['messages'][0]['content'][0]['type']
  end

  def test_the_client_fetches_under_its_egress_policy
    policy = L::Egress::Policy.allowlist.allow_base_url('https://api.openai.com/v1').allow_model('gpt-4o')
    client = L::Client.new(:openai, api_key: 'k', model: 'gpt-4o', egress_policy: policy)
    msgs = [M.user([L::Attachment.from('https://files.example.com/spec.pdf')])]

    error = assert_raises(L::Egress::DeniedError) { body_for(client, msgs) }
    assert_equal :base_url_not_allowed, error.reason.type
  end
end

# Fetching: egress per URL and per redirect, size caps, content types.
class TestAttachmentFetcher < Minitest::Test
  include AttachmentFixtures

  def fetcher(policy: nil, max_bytes: L::Attachment::Fetcher::MAX_BYTES, &stubs)
    adapter = Faraday::Adapter::Test::Stubs.new(&stubs)
    L::Attachment::Fetcher.new(policy: policy, max_bytes: max_bytes,
                               connection: ->(_) { Faraday.new { |f| f.adapter(:test, adapter) } })
  end

  def test_fetches_bytes_with_the_reply_type
    f = fetcher { |s| s.get('https://cdn.test/a') { [200, { 'Content-Type' => 'image/png; x=1' }, PNG] } }
    att = f.call('https://cdn.test/a')

    assert_equal ['image/png', PNG, 'a'], [att.mime_type, att.data, att.filename]
  end

  def test_sniffs_when_the_reply_says_octet_stream
    f = fetcher { |s| s.get('https://cdn.test/x.bin') { [200, { 'Content-Type' => 'application/octet-stream' }, PDF] } }
    assert_equal 'application/pdf', f.call('https://cdn.test/x.bin').mime_type
  end

  def test_each_redirect_is_checked_against_the_policy
    policy = L::Egress::Policy.allowlist.allow_base_url('https://cdn.test/assets')
    f = fetcher(policy: policy) do |s|
      s.get('https://cdn.test/assets/a.png') { [302, { 'Location' => 'https://evil.test/a.png' }, ''] }
    end
    error = assert_raises(L::Egress::DeniedError) { f.call('https://cdn.test/assets/a.png') }
    assert_equal 'https://evil.test/a.png', error.reason.base_url
  end

  def test_redirects_within_the_policy_are_followed
    policy = L::Egress::Policy.allowlist.allow_base_url('https://cdn.test/assets')
    f = fetcher(policy: policy) do |s|
      s.get('https://cdn.test/assets/a.png') { [301, { 'Location' => '/assets/b.png' }, ''] }
      s.get('https://cdn.test/assets/b.png') { [200, { 'Content-Type' => 'image/png' }, PNG] }
    end
    assert_equal 'b.png', f.call('https://cdn.test/assets/a.png').filename
  end

  def test_failures_and_oversized_bodies_raise
    f = fetcher(max_bytes: 10) do |s|
      s.get('https://cdn.test/missing') { [404, {}, 'nope'] }
      s.get('https://cdn.test/big') { [200, { 'Content-Type' => 'image/png' }, PNG] }
    end
    assert_match 'HTTP 404', assert_raises(L::AttachmentError) { f.call('https://cdn.test/missing') }.message
    assert_match 'limit', assert_raises(L::AttachmentError) { f.call('https://cdn.test/big') }.message
    assert_raises(L::AttachmentError) { f.call('file:///etc/passwd') }
  end

  def test_fetch_policy_rules
    policy = L::Egress::Policy.allowlist.allow_base_url('https://cdn.test/assets/')

    assert_nil policy.check_fetch('https://CDN.test/assets/a.png')
    assert_nil policy.check_fetch('https://cdn.test/assets')
    refute_nil policy.check_fetch('https://cdn.test/assets-private/a.png')
    refute_nil policy.check_fetch('https://cdn.test/assets/../secret')
    refute_nil policy.check_fetch('https://cdn.test.evil.test/assets/a.png')
    assert_equal :route_denied, policy.deny_route(:attachment).check_fetch('https://cdn.test/assets/a').type
    assert_equal :disabled, L::Egress::Policy.disabled.check_fetch('https://x').type
    assert_nil L::Egress::Policy.enabled.check_fetch('https://anywhere.test/x')
  end
end

# Chat#ask(text, with:) through the real loop, answered by stub_replies.
class TestChatAttachments < Minitest::Test
  include AttachmentFixtures
  include Cosmos::Llm::TestHelper

  def test_ask_with_attachments_puts_them_before_the_text
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'shot.png')
      File.binwrite(path, PNG)
      stub_replies('A red pixel.') do
        chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'k')
        reply = chat.ask('What is this?', with: [path, 'https://example.com/spec.pdf'])

        assert_equal 'A red pixel.', reply.text
        sent = scripted_replies.requests.last.messages.last
        assert_equal [B::Image, B::Document, B::Text], sent.content.map(&:class)
        assert_equal 'What is this?', sent.text

        saved = L::Chat.from_h(JSON.parse(chat.to_json), api_key: 'k')
        assert_equal chat.messages, saved.messages, 'attachments survive to_h / from_h'
      end
    end
  end

  def test_ask_later_with_one_attachment
    stub_replies('ok') do
      chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6', api_key: 'k')
      chat.ask_later('Read it', with: { data: PDF, filename: 'spec.pdf' })

      assert_equal(%w[document text], chat.messages.last.content.map { |b| b.to_h['type'] })
      chat.complete
    end
  end

  def test_a_url_of_unknown_type_is_fetched_through_the_client
    chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'k',
                            egress_policy: L::Egress::Policy.allowlist)
    error = assert_raises(L::Egress::DeniedError) { chat.ask('Look', with: 'https://example.com/render?id=1') }
    assert_equal 'attachment', error.provider
    assert_empty chat.messages, 'nothing is added when an attachment fails'
  end
end

# Images, documents and audio returned by tools, per protocol.
class TestToolResultAttachments < Minitest::Test
  include AttachmentFixtures

  def calls = M.assistant([B::ToolUse.new(id: 'c1', name: 'shot'), B::ToolUse.new(id: 'c2', name: 'clock')])

  def results
    [M.tool_result('c1', ['screen', L::Attachment.from(PNG)]), M.tool_result('c2', 'noon'), M.user('Go on.')]
  end

  def test_gemini_sends_result_media_after_the_function_responses
    contents = as_json(render(P::Gemini, [M.user('look'), calls, *results], provider: 'google', model: 'g'))['contents']
    turn = contents.last

    assert_equal 'user', turn['role']
    assert_equal([%w[functionResponse shot], %w[functionResponse clock]],
                 turn['parts'].first(2).map { |p| ['functionResponse', p.dig('functionResponse', 'name')] })
    assert_equal "screen\n#{P::Gemini::MEDIA_NOTE}", turn['parts'][0].dig('functionResponse', 'response', 'result')
    assert_equal 'image/png', turn['parts'][2].dig('inlineData', 'mimeType')
    assert_equal({ 'text' => 'Go on.' }, turn['parts'][3])
    assert_equal 3, contents.size, 'the media joins the responses turn'
  end

  def test_chat_completions_moves_audio_too
    msg = M.tool_result('c1', ['recorded', L::Attachment.from(MP3)])
    tool, user = P::ChatCompletions.render([msg])

    assert_equal "recorded\n#{P::ChatCompletions::FILE_NOTE}", tool['content']
    assert_equal 'input_audio', user['content'][1]['type']
  end

  def test_anthropic_keeps_images_and_documents_inside_the_result
    msg = M.tool_result('c1', ['two files', L::Attachment.from(PNG), L::Attachment.from(PDF)])
    content = P::AnthropicMessages.render([msg])['messages'][0]['content'][0]['content']

    assert_equal(%w[text image document], content.map { |b| b['type'] })
  end
end

# Gemini's legacy hash path no longer drops content blocks it does not know.
class TestGeminiLegacyAttachments < Minitest::Test
  include AttachmentFixtures

  def parts(content)
    request = L::CompletionRequest.from_options(model: 'g', messages: [{ role: 'user', content: content }])
    P::Gemini.new.render_chat(request)[:contents][0][:parts]
  end

  def test_anthropic_and_openai_image_hashes_are_lowered
    data = [PNG].pack('m0')
    assert_equal [{ 'inlineData' => { 'mimeType' => 'image/png', 'data' => data } }],
                 parts([{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: data } }])
    assert_equal [{ 'inlineData' => { 'mimeType' => 'image/png', 'data' => data } }],
                 parts([{ type: 'image_url', image_url: { url: "data:image/png;base64,#{data}" } }])
  end

  def test_an_unknown_block_raises_instead_of_becoming_empty_text
    assert_raises(L::UnsupportedAttachmentError) { parts([{ type: 'input_audio', input_audio: { data: 'x' } }]) }
  end
end
