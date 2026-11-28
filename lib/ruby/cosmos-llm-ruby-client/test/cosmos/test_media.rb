# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require 'cosmos/llm/media/fake_job_backend'

# The tests port the Rust ones assertion for assertion.
# rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/ClassLength

# The media IRs against the Rust goldens and the unit tests in
# cosmos-llm-rust/src/media/*.rs.
class TestMediaIr < Minitest::Test
  M = Cosmos::Llm::Media
  RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust/tests/golden', __dir__)

  def golden(name) = JSON.parse(File.read(File.join(RUST_GOLDEN, "#{name}.json")))

  def video(**more) = M::MediaRequest.new(model: 'wan', kind: :video, prompt: 'A heron lands on a wooden pier', **more)

  def cap(**lists) = M::MediaCapability.new(kind: :video, **lists)

  def test_the_rust_goldens_round_trip
    { 'media_capability' => M::MediaCapability, 'media_snapped' => M::Snapped, 'media_job' => M::Job,
      'media_error_timeout' => M::MediaError, 'wait_options' => M::WaitOptions,
      'prompt_template' => M::PromptTemplate }.each do |name, type|
      assert_equal golden(name), type.from_h(golden(name)).to_h, name
    end
  end

  def test_snapping_produces_the_rust_fixture
    asked = M::MediaRequest.new(model: 'wan-2.5', kind: :video, prompt: 'A heron lands on a wooden pier at dusk',
                                duration_s: 7, size: '1280x720',
                                frame_images: [M::FrameImage.new(frame_type: 'first_frame',
                                                                 url: 'https://example.com/first.png')],
                                params: { 'seed' => 7, 'style' => 'noir' })
    snapped = asked.snap(M::MediaCapability.from_h(golden('media_capability')))
    assert_equal M::Snapped.from_h(golden('media_snapped')), snapped
    assert_equal golden('media_snapped'), snapped.to_h
  end

  def test_model_info_carries_media_like_rust
    info = Cosmos::Llm::ModelInfo.from_h(golden('model_info_media'))
    assert_equal :video, info.media.kind
    assert_equal [5, 10], info.media.supported_durations
    assert info.outputs?('VIDEO')
    refute info.outputs?(:image)
    assert_equal golden('model_info_media')['media'], info.to_h['media']
    assert_equal golden('model_info_media')['modalities'], info.to_h['modalities']
    assert_equal info, Cosmos::Llm::ModelInfo.from_h(info.to_h)
    assert_nil Cosmos::Llm::ModelInfo.new(id: 'chat-model').media
    refute Cosmos::Llm::ModelInfo.new(id: 'chat-model').to_h.key?('media')
    assert_equal [10], info.merge(media: { kind: 'video', supported_durations: [10] }).media.supported_durations
  end

  def test_seven_seconds_against_five_and_ten_snaps_to_five_and_says_so
    snapped = video(duration_s: 7).snap(cap(supported_durations: [5, 10]))
    assert_equal 5, snapped.request.duration_s
    assert_equal [M::Adjustment.new(field: 'duration_s', from: 7, to: 5, reason: :nearest_allowed)],
                 snapped.adjustments
    assert_equal 'duration_s: 7 -> 5 (nearest_allowed)', snapped.adjustments[0].to_s
    assert_equal 5, M.snap_duration(7, [5, 10])
  end

  def test_duration_ties_go_to_the_shorter_and_an_allowed_value_is_untouched
    c = cap(supported_durations: [4, 6, 8])
    assert_equal 4, video(duration_s: 5).snap(c).request.duration_s
    kept = video(duration_s: 8).snap(c)
    assert_equal 8, kept.request.duration_s
    assert_empty kept.adjustments
  end

  def test_an_empty_list_removes_the_knob_and_an_absent_one_keeps_it
    s = video(duration_s: 5).snap(cap(supported_durations: []))
    assert_nil s.request.duration_s
    assert_equal :not_supported, s.adjustments[0].reason
    req = video(duration_s: 7, size: '1024x1024', params: { 'anything' => 1 })
    s = req.snap(cap)
    assert_equal req, s.request
    assert_empty s.adjustments
  end

  def test_a_pixel_resolution_becomes_a_token_by_its_short_side
    c = cap(supported_resolutions: %w[480p 720p 1080p])
    s = video(resolution: '1280x720').snap(c)
    assert_equal '720p', s.request.resolution
    assert_equal :converted_to_resolution, s.adjustments[0].reason
    assert_equal '720p', video(resolution: '900p').snap(c).request.resolution
    s = video(resolution: '1080P').snap(c)
    assert_equal '1080p', s.request.resolution
    assert_equal :normalized, s.adjustments[0].reason
    assert_nil video(resolution: 'cinema').snap(c).request.resolution
  end

  def test_a_size_becomes_a_resolution_for_a_token_only_model
    c = cap(supported_resolutions: %w[720p 1080p])
    s = video(size: '1920x1080').snap(c)
    assert_nil s.request.size
    assert_equal '1080p', s.request.resolution
    assert_equal 2, s.adjustments.size
    s = video(size: '1920x1080', resolution: '720p').snap(c)
    assert_equal '720p', s.request.resolution
    assert_nil s.request.size
  end

  def test_an_unlisted_size_snaps_within_its_orientation
    c = cap(supported_sizes: %w[720x1280 1280x720 1024x1792 1792x1024])
    assert_equal '1024x1792', video(size: '1080x1920').snap(c).request.size
    assert_equal '720x1280', video(size: '1024x1024').snap(c).request.size
    s = video(size: '1280×720').snap(c)
    assert_equal '1280x720', s.request.size
    assert_equal :normalized, s.adjustments[0].reason
  end

  def test_aspect_ratio_snaps_to_the_nearest_ratio
    c = M::MediaCapability.new(kind: :image, supported_aspect_ratios: %w[1:1 16:9 9:16])
    image = ->(ratio) { M::MediaRequest.new(model: 'img', kind: :image, prompt: 'p', aspect_ratio: ratio).snap(c) }
    assert_equal '1:1', image.call('5:4').request.aspect_ratio
    s = image.call('32:18')
    assert_equal '16:9', s.request.aspect_ratio
    assert_equal :normalized, s.adjustments[0].reason
  end

  def test_frames_and_params_are_filtered_then_defaults_fill_in
    c = cap(supported_frame_images: ['first_frame'], allowed_passthrough_parameters: %w[seed watermark],
            defaults: { 'watermark' => false, 'prompt_extend' => true })
    s = video(frame_images: [{ 'frame_type' => 'first_frame', 'url' => 'data:image/png;base64,AA' },
                             { 'frame_type' => 'last_frame', 'url' => 'data:image/png;base64,BB' }],
              params: { 'seed' => 7, 'watermark' => true, 'secret_mode' => 'on' }).snap(c)
    assert_equal 1, s.request.frame_images.size
    assert_equal({ 'prompt_extend' => true, 'seed' => 7, 'watermark' => true }, s.request.params)
    assert_equal %i[not_supported not_allowed default_applied], s.adjustments.map(&:reason)
  end

  def test_reads_an_openrouter_video_model_entry
    entry = { 'id' => 'bytedance/seedance-2.0', 'supported_durations' => [5, '10'],
              'supported_resolutions' => %w[480p 720p 1080p], 'supported_aspect_ratios' => %w[16:9 9:16],
              'supported_frame_images' => [{ 'frame_type' => 'first_frame' }, 'last_frame'],
              'allowed_passthrough_parameters' => ['seed'] }
    id, c = M::MediaCapability.from_openrouter_video(entry)
    assert_equal 'bytedance/seedance-2.0', id
    assert_equal [5, 10], c.supported_durations
    assert_equal %w[first_frame last_frame], c.supported_frame_images
    assert_nil c.supported_sizes
    assert_nil M::MediaCapability.from_openrouter_video({})
  end

  def test_statuses_classify_and_unknowns_stay_unknown
    e = M::MediaError.from_status('submit', 401, 'bad key')
    assert_equal [:open_settings, false], [e.next_step, e.retryable]
    e = M::MediaError.from_status('poll', 503, '', retry_after_ms: 3000)
    assert_equal [:retry_later, true, 3000], [e.next_step, e.retryable, e.retry_after_ms]
    assert_nil e.provider_message
    assert_equal M::Codes::RATE_LIMITED, M::MediaError.from_status('poll', 429, 'slow down').code
    e = M::MediaError.from_status('submit', 418, 'teapot')
    assert_equal [nil, nil, 'teapot'], [e.retryable, e.next_step, e.provider_message]
  end

  def test_a_failed_submit_is_not_proven_retryable
    submit = M::MediaError.transport('submit', 'connection reset', idempotent: false)
    assert_equal [nil, nil], [submit.retryable, submit.next_step]
    refute submit.retryable?
    assert M::MediaError.transport('poll', 'connection reset', idempotent: true).retryable?
  end

  def test_the_code_outranks_the_status
    e = M::MediaError.new(M::Codes::SAFETY_REJECTION, 'refused', subject: :prompt)
    assert_equal :revise_request, e.next_step
    assert_equal :add_credit, M.next_step_for(M::Codes::INSUFFICIENT_CREDIT, 500, true)
    assert_equal :confirm_paid_resubmission, M.next_step_for(M::Codes::WAIVER_UNAVAILABLE, nil, nil)
    assert_equal :retry_later, M.next_step_for('mystery', nil, true)
    assert_nil M.next_step_for(M::Codes::HTTP_STATUS, 400, nil)
  end

  def test_a_timeout_names_the_elapsed_time_last_status_ceiling_and_setting
    e = M::MediaError.poll_timeout('job-1', M::PollTimeout.new(elapsed_ms: 720_000, last_status: :running,
                                                               ceiling_ms: 720_000, setting: 'media.poll_ceiling_ms'))
    ['after 720s', 'last status: running', 'ceiling 720s', 'raise media.poll_ceiling_ms',
     '[next step: retry_later]'].each { |part| assert_includes e.to_s, part }
    assert_equal golden('media_error_timeout')['message'].sub('vid-1', 'job-1'), e.message
    assert_equal '1.5s', M.secs(1500)
  end

  def test_long_provider_messages_are_truncated
    e = M::MediaError.new(M::Codes::JOB_FAILED, 'x', provider_message: M.truncate('a' * 2000))
    assert_equal 501, e.provider_message.length
  end

  def test_jobs_in_flight_are_interrupted_after_a_restart
    jobs = [M::Job.new(id: 'a', provider: 'p', model: 'm', kind: :video, status: :running),
            M::Job.new(id: 'b', provider: 'p', model: 'm', kind: :video, status: :done)]
    out = M.interrupt_in_flight(jobs)
    assert_equal %i[interrupted done], out.map(&:status)
    assert_equal [:retry_later, 'a'], [out[0].error.next_step, out[0].error.job_id]
    assert_equal M::Job.from_h(out[0].to_h), out[0]
    assert(%i[done failed cancelled interrupted].all? { |s| M.terminal?(s) })
  end

  def test_the_first_progress_line_says_accepted
    job = M::Job.new(id: 'j', provider: 'p', model: 'wan', kind: :video)
    assert_includes M::JobProgress.of(job, 0).line, 'accepted'
    p = M::JobProgress.of(job.with(status: :running, progress: 0.4), 12_000)
    assert_equal 'media job j status=running 40% (elapsed 12s)', p.line
  end

  def test_wait_options_default_to_twelve_minutes_and_a_run_deadline_can_lower_them
    assert_equal M::WaitOptions.new, M::WaitOptions.from_h({})
    assert_equal 720_000, M::WaitOptions.new.ceiling_ms
    w = M::WaitOptions.new.bounded_by(90_000, 'deadlines.total_ms')
    assert_equal [90_000, 'deadlines.total_ms'], [w.ceiling_ms, w.setting]
    assert_equal 'media.poll_ceiling_ms', M::WaitOptions.new.bounded_by(3_600_000, 'deadlines.total_ms').setting
  end
end

# Prompt templates, against the Rust template.rs tests.
class TestMediaTemplates < Minitest::Test
  M = Cosmos::Llm::Media

  def template(prompt)
    M::PromptTemplate.new(id: 't', surface: :video, title: 'T', prompt: prompt,
                          source: { repo: 'repo', license: 'MIT' })
  end

  def test_slots_parse_in_order_and_dedupe
    t = template('{argument name="a" default="1"} and {argument default="x" name="b"} then {argument name="a"}')
    assert_equal [M::Slot.new(name: 'a', default: '1'), M::Slot.new(name: 'b', default: 'x')], t.slots
    assert_equal '1 and x then 1', t.render
  end

  def test_a_slot_without_a_default_needs_an_argument
    t = template('A slow dolly shot of {argument name="place"} at night')
    assert_equal :missing_argument, assert_raises(M::TemplateError) { t.render }.type
    typo = assert_raises(M::TemplateError) { t.render('plcae' => 'Lisbon') }
    assert_equal({ 'type' => 'unknown_argument', 'name' => 'plcae' }, typo.to_h)
    assert_equal 'A slow dolly shot of Lisbon at night', t.render(place: 'Lisbon')
  end

  def test_braces_inside_quotes_and_lookalike_words_are_text
    t = template('{argumentative} tone, {argument name="x" default="a}b"} done')
    assert_equal '{argumentative} tone, a}b done', t.render
  end

  def test_malformed_slots_are_rejected_with_their_byte_offset
    ['{argument name="x"', '{argument default="x"}', '{argument name=x}', '{argument color="x"}'].each do |slot|
      err = assert_raises(M::TemplateError) { template("twenty-plus characters #{slot}").validate }
      assert_equal [:bad_slot, 23], [err.type, err.fields['offset']], slot
    end
    err = assert_raises(M::TemplateError) { template('é twenty-plus characters {argument}').validate }
    assert_equal 26, err.fields['offset'], 'offsets count bytes, as in Rust'
  end

  def test_validation_rejects_short_prompts_and_the_wrong_surface
    err = assert_raises(M::TemplateError) { template('too short').validate }
    assert_equal({ 'type' => 'prompt_too_short', 'chars' => 9, 'min' => 20 }, err.to_h)
    t = template('A long enough prompt for a video clip')
    err = assert_raises(M::TemplateError) { t.validate(surface: :image) }
    assert_equal({ 'type' => 'wrong_surface', 'expected' => 'image', 'found' => 'video' }, err.to_h)
    assert_equal :id_mismatch, assert_raises(M::TemplateError) { t.validate(file_stem: 'other') }.type
    unsourced = t.with(source: M::TemplateSource.new(repo: 'r', license: ' '))
    assert_equal :missing_source, assert_raises(M::TemplateError) { unsourced.validate }.type
    assert_nil t.validate(surface: :video, file_stem: 't')
  end

  def test_attribution_credits_the_author_when_known
    t = template('A long enough prompt for a video clip')
    assert_equal '"T" from repo, MIT', t.attribution
    assert_equal '"T" from repo by Ada, MIT', t.with(source: t.source.with(author: 'Ada')).attribution
  end

  def test_load_templates_keeps_good_files_and_reports_bad_ones
    Dir.mktmpdir do |root|
      write = lambda do |rel, body|
        FileUtils.mkdir_p(File.dirname(File.join(root, rel)))
        File.write(File.join(root, rel), body)
      end
      good = lambda do |id, surface, title|
        JSON.generate('id' => id, 'surface' => surface, 'title' => title,
                      'prompt' => 'A long enough prompt with a {argument name="x" default="y"}',
                      'source' => { 'repo' => 'r', 'license' => 'MIT' })
      end
      write.call('image/b.json', good.call('b', 'image', 'Bravo'))
      write.call('image/a.json', good.call('a', 'image', 'Alpha'))
      write.call('video/v.json', good.call('v', 'video', 'Aardvark'))
      write.call('video/wrong.json', good.call('wrong', 'image', 'Misfiled'))
      write.call('video/broken.json', '{')
      write.call('video/notes.txt', 'ignored')
      scan = M.load_templates(root)
      assert_equal %w[Alpha Bravo Aardvark], scan.templates.map(&:title)
      assert_equal(%i[unreadable wrong_surface], scan.rejected.map { |r| r.reason.type })
    end
  end
end

# MediaClient over the scripted FakeJobBackend, on a fake clock, against
# cosmos-llm-rust/tests/media.rs.
class TestMediaClient < Minitest::Test
  M = Cosmos::Llm::Media
  Egress = Cosmos::Llm::Egress
  BASE = 'https://media.fake/v1'

  # Monotonic milliseconds that move only when the client sleeps.
  class Clock
    attr_reader :now, :sleeps

    def initialize
      @now = 0
      @sleeps = []
    end

    def call = @now

    def sleep(msec)
      @sleeps << msec
      @now += msec
    end
  end

  def setup
    @clock = Clock.new
  end

  def request = M::MediaRequest.new(model: 'wan-2.5', kind: :video, prompt: 'A heron lands on a wooden pier')

  def client(fake, **)
    M::MediaClient.new(fake, retry_policy: { max_attempts: 3, initial_backoff_ms: 1000, jitter: 'none' },
                             clock: @clock, sleeper: @clock.method(:sleep), **)
  end

  def fake = M::FakeJobBackend.new('fake', BASE)

  def every(secs, **) = M::WaitOptions.new(poll_interval_ms: secs * 1000, **)

  def test_submit_snaps_and_reports_then_wait_and_download_finish
    out = M::MediaOutput.new(url: 'https://cdn.other.example/clip.mp4', mime: 'video/mp4')
    c = client(fake.then(M::FakeJobBackend.status(progress: 0.25)).then(M::FakeJobBackend.done(out))
                   .with_asset(out.url, 'mp4'))
    sub = c.submit(request.with(duration_s: 7), capability: { kind: 'video', supported_durations: [5, 10] })
    assert_equal 5, sub.request.duration_s
    assert_equal 1, sub.adjustments.size
    assert_equal 5, c.backend.submits[0].duration_s

    lines = []
    job = c.wait(sub.job, every(5)) { |p| lines << p }
    assert_equal :done, job.status
    assert_equal 10_000, @clock.now
    assert_equal 3, lines.size
    assert_equal 0, lines[0].elapsed_ms, 'the first line goes out before any poll'
    assert_includes lines[0].line, 'accepted'
    assert_in_delta 0.25, lines[1].progress

    files = c.download_all(job)
    assert_equal [M::Download.new(bytes: 'mp4', mime: 'video/mp4')], files
  end

  def test_waiting_past_the_ceiling_names_elapsed_time_last_status_and_setting
    c = client(fake)
    job = c.submit(request).job
    err = assert_raises(M::MediaError) do
      c.wait(job, every(5, ceiling_ms: 60_000, setting: 'media.openrouter.poll_ceiling_ms'))
    end
    assert_equal 60_000, @clock.now
    assert_equal M::Codes::POLL_TIMEOUT, err.code
    assert_equal M::PollTimeout.new(elapsed_ms: 60_000, last_status: :running, ceiling_ms: 60_000,
                                    setting: 'media.openrouter.poll_ceiling_ms'), err.timeout
    ['after 60s', 'last status: running', 'ceiling 60s', 'raise media.openrouter.poll_ceiling_ms'].each do |part|
      assert_includes err.to_s, part
    end
    assert_equal :retry_later, err.next_step
    assert_equal 12, c.backend.polls
  end

  def test_a_poll_that_returns_past_the_ceiling_ends_the_wait
    slow = fake
    clock = @clock
    slow.define_singleton_method(:poll) do |job|
      clock.sleep(40_000)
      M::PollUpdate.new(job: job.with(status: :running))
    end
    c = client(slow)
    err = assert_raises(M::MediaError) { c.wait(c.submit(request).job, every(5, ceiling_ms: 30_000)) }
    assert_equal M::Codes::POLL_TIMEOUT, err.code
    assert_equal :queued, err.timeout.last_status
  end

  def test_polling_follows_retry_after
    c = client(fake.then(M::FakeJobBackend.status(retry_after_ms: 30_000))
                   .then(M::FakeJobBackend.done('https://cdn.x/a.png')))
    c.wait(c.submit(request).job, every(5))
    assert_equal 35_000, @clock.now, '5s to the first poll, then the 30s the provider asked for'
    assert_equal 2, c.backend.polls
  end

  def test_retryable_poll_errors_are_retried_and_others_end_the_wait
    flaky = M::MediaError.from_status('poll', 503, 'busy', retry_after_ms: 7000)
    c = client(fake.then(M::FakeJobBackend.error(flaky)).then(M::FakeJobBackend.error(flaky))
                   .then(M::FakeJobBackend.done('https://cdn.x/a.png')))
    c.wait(c.submit(request).job, every(5))
    assert_equal 19_000, @clock.now, '5s, then the 7s Retry-After twice'

    c = client(fake.then(M::FakeJobBackend.error(M::MediaError.from_status('poll', 401, 'bad key'))))
    err = assert_raises(M::MediaError) { c.wait(c.submit(request).job, every(5)) }
    assert_equal [:open_settings, 'job-1', 1], [err.next_step, err.job_id, c.backend.polls]
  end

  def test_retries_run_out
    flaky = M::MediaError.transport('poll', 'reset', idempotent: true)
    c = client(3.times.reduce(fake) { |f, _| f.then(M::FakeJobBackend.error(flaky)) })
    err = assert_raises(M::MediaError) { c.wait(c.submit(request).job, every(5)) }
    assert_equal M::Codes::TRANSPORT, err.code
    assert_equal 3, c.backend.polls
  end

  def test_a_failed_job_raises_its_own_error
    refused = M::MediaError.new(M::Codes::SAFETY_REJECTION, 'refused', subject: :prompt)
    c = client(fake.then(M::FakeJobBackend.failed(refused)))
    err = assert_raises(M::MediaError) { c.wait(c.submit(request).job, every(5)) }
    assert_equal [:revise_request, 'job-1'], [err.next_step, err.job_id]

    c = client(fake.then(M::FakeJobBackend.done))
    assert_equal M::Codes::NO_OUTPUT, assert_raises(M::MediaError) { c.wait(c.submit(request).job, every(5)) }.code
  end

  def test_cancelling_stops_the_wait_not_the_job
    token = Cosmos::Llm::CancelToken.new
    clock = @clock
    c = M::MediaClient.new(fake, clock: clock, sleeper: lambda { |ms|
      clock.sleep(ms)
      token.cancel if clock.now >= 12_000
    })
    job = c.submit(request).job
    err = assert_raises(M::MediaError) { c.wait(job, every(5), cancel: token) }
    assert_equal M::Codes::CANCELLED, err.code
    assert_equal 0, c.backend.cancels
    assert_equal :cancelled, c.cancel(job).status
    assert_equal 1, c.backend.cancels
  end

  def test_submit_is_never_retried
    c = client(fake.failing_submit(M::MediaError.from_status('submit', 503, 'busy')))
    err = assert_raises(M::MediaError) { c.submit(request) }
    assert_equal true, err.retryable
    assert_equal 1, c.backend.submits.size
  end

  def test_a_capability_for_another_kind_is_refused_before_sending
    c = client(fake)
    err = assert_raises(M::MediaError) { c.submit(request, capability: M::MediaCapability.new(kind: :image)) }
    assert_equal [M::Codes::KIND_MISMATCH, :switch_model], [err.code, err.next_step]
    assert_empty c.backend.submits
  end

  def test_egress_is_checked_for_the_api_and_for_each_download_origin
    policy = Egress::Policy.allowlist.allow_base_url(BASE).allow_model('wan-2.5').allow_base_url('https://media.fake')
    c = client(fake.with_asset('https://media.fake/v1/jobs/job-1/content', 'ok'), egress_policy: policy)
    denied = assert_raises(M::MediaError) { c.submit(M::MediaRequest.new(model: 'veo-3', kind: :video, prompt: 'p')) }
    assert_equal [M::Codes::EGRESS_DENIED, :open_settings], [denied.code, denied.next_step]
    assert_empty c.backend.submits

    c.submit(request)
    c.download(M::MediaOutput.new(url: 'https://media.fake/v1/jobs/job-1/content'))
    err = assert_raises(M::MediaError) { c.download(M::MediaOutput.new(url: 'https://cdn.elsewhere.example/a.mp4')) }
    assert_equal M::Codes::EGRESS_DENIED, err.code
    assert_equal 1, c.backend.downloads.size

    no_downloads = client(fake, egress_policy: Egress::Policy.allowlist.deny_route(:media_download))
    err = assert_raises(M::MediaError) { no_downloads.download(M::MediaOutput.new(url: 'https://media.fake/x')) }
    assert_includes err.message, 'media_download'
  end

  def test_the_current_context_policy_applies_too
    context = Cosmos::Llm.context(name: 'tenant') { |config| config.egress_policy = Egress::Policy.disabled }
    c = client(fake)
    context.use do
      assert_equal M::Codes::EGRESS_DENIED, assert_raises(M::MediaError) { c.submit(request) }.code
    end
    assert_equal 'job-1', c.submit(request).job.id
  end

  def test_downloading_from_a_non_provider_host_sends_no_credentials
    c = client(fake.with_asset('https://cdn.other.example/a.mp4', 'a').with_asset("#{BASE}/files/b.mp4", 'b'))
    c.download(M::MediaOutput.new(url: 'https://cdn.other.example/a.mp4'))
    c.download(M::MediaOutput.new(url: "#{BASE}/files/b.mp4"))
    assert_equal [false, true], c.backend.downloads.map(&:authorized)
    refute M.attach_auth?('https://openrouter.ai.evil.example/x', 'https://openrouter.ai/api/v1')
    refute M.attach_auth?('https://openrouter.ai/x', nil)
  end

  def test_a_missing_asset_is_not_retried
    c = client(fake)
    err = assert_raises(M::MediaError) { c.download(M::MediaOutput.new(url: 'https://cdn.x/none.mp4')) }
    assert_equal 404, err.status
    assert_equal 1, c.backend.downloads.size
  end

  def test_a_run_deadline_shorter_than_the_ceiling_is_the_one_named
    c = client(fake)
    err = assert_raises(M::MediaError) do
      c.wait(c.submit(request).job, every(5).bounded_by(20_000, 'deadlines.total_ms'))
    end
    assert_includes err.to_s, 'raise deadlines.total_ms'
    assert_equal 20_000, err.timeout.ceiling_ms
  end

  def test_a_poll_url_off_the_provider_origin_is_checked_by_its_own_origin
    c = client(fake, egress_policy: Egress::Policy.allowlist.allow_base_url(BASE).allow_model('wan-2.5'))
    job = c.submit(request).job
    assert_equal M::Codes::POLL_TIMEOUT, assert_raises(M::MediaError) { c.wait(job, every(5, ceiling_ms: 5000)) }.code
    assert_equal 1, c.backend.polls

    elsewhere = M::Job.new(id: 'j', provider: 'fake', model: 'wan-2.5', kind: :video,
                           poll_url: 'https://tracker.elsewhere.example/jobs/j')
    err = assert_raises(M::MediaError) { c.wait(elsewhere, every(5)) }
    assert_equal [M::Codes::EGRESS_DENIED, 'j'], [err.code, err.job_id]
    assert_equal 1, c.backend.polls
  end

  def test_url_origin
    assert_equal 'https://cdn.example.com', Egress.url_origin('HTTPS://Cdn.Example.com:443/v/1.mp4?sig=x')
    assert_equal 'http://127.0.0.1:8080', Egress.url_origin('http://127.0.0.1:8080/a')
    assert_nil Egress.url_origin('not a url')
  end
end
# rubocop:enable Metrics/AbcSize, Metrics/MethodLength, Metrics/ClassLength
