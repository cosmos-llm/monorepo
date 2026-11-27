# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Tool
      # Runs the Rust crates' shared loop-guard and shell-effect fixtures and
      # golden files, so both implementations agree case by case.
      class TestLoopGuardFixtures < Minitest::Test
        def fixture
          @fixture ||= RustCrate.json(:tool, 'tests/fixtures/loop_guard.json')
        end

        def test_signatures_match
          assert_equal 1, fixture['v']
          fixture['signatures'].each do |c|
            sig = CallSignature.of(c['tool'], c['input'])
            assert_equal c['key'], sig.key, c.inspect
            assert_equal c['display'], sig.display, c.inspect
          end
        end

        def test_scenarios_fire_as_expected
          fixture['scenarios'].each do |scenario|
            guard = LoopGuard.new(LoopPolicy.from_h(scenario['policy']))
            fired = []
            at = 0
            scenario['calls'].each do |c|
              obs = CallObservation.of(c['tool'], c['input'], effect: c['effect'], failed: c['failed'])
              c.fetch('times', 1).times do
                at += 1
                detection = guard.observe(obs)
                fired << [at, detection.to_h] if detection
              end
            end
            expected = scenario['expect'].map { |e| [e['at'], LoopDetection.from_h(e['detection']).to_h] }
            assert_equal expected, fired, scenario['name']
          end
        end

        def test_shell_effect_fixture
          shell = RustCrate.json(:coding_tools, 'tests/fixtures/shell_effect.json')
          assert_equal 1, shell['v']
          wrong = { 'read_only' => :read_only, 'unknown' => :unknown }.flat_map do |key, want|
            shell[key].filter_map do |cmd|
              got = ShellEffect.command_effect(cmd)
              "#{cmd.inspect}: got #{got}, want #{want}" unless got == want
            end
          end
          assert_empty wrong, wrong.join("\n")
        end

        def test_loop_policy_golden_round_trips
          json = RustCrate.json(:tool, 'tests/golden/loop_policy.json')
          policy = LoopPolicy.from_h(json)
          assert_equal :halt, policy.mode
          assert_equal 3, policy.repeat_warn
          assert_equal json, policy.to_h
        end

        def test_loop_detection_golden_round_trips
          json = RustCrate.json(:tool, 'tests/golden/loop_detection.json')
          assert_equal(json, json.map { |h| LoopDetection.from_h(h).to_h })
        end

        def test_agent_event_golden_loop_events_parse
          events = RustCrate.json(:tool, 'tests/golden/agent_event.json')
          loops = events.select { |e| %w[loop_warned loop_halted].include?(e['type']) }
          assert_equal(%w[loop_warned loop_halted], loops.map { |e| e['type'] })
          loops.each { |e| assert_equal e['detection'], LoopDetection.from_h(e['detection']).to_h }
        end
      end

      class TestLoopGuard < Minitest::Test
        def bash(cmd, effect: :unknown, failed: true)
          CallObservation.of('bash', { 'command' => cmd }, effect: effect, failed: failed)
        end

        def test_symbol_and_string_keys_give_one_signature
          assert_equal CallSignature.of(:bash, { command: 'ls' }), CallSignature.of('bash', { 'command' => 'ls' })
          assert_equal CallSignature.of(:t, { b: 1, a: 2 }), CallSignature.of('t', { 'a' => 2, 'b' => 1 })
        end

        def test_tracking_is_capped
          guard = LoopGuard.new(:halt)
          (LoopGuard::MAX_TRACKED + 10).times { |i| guard.observe(bash("c#{i}", effect: :read_only)) }
          assert_equal LoopGuard::MAX_TRACKED, guard.tracked
          assert_equal 0, guard.failures_of(bash('c0').signature)
          assert_equal 1, guard.failures_of(bash("c#{LoopGuard::MAX_TRACKED + 9}").signature)
        end

        def test_policy_coercion
          assert_equal LoopPolicy.new, LoopPolicy.coerce(nil)
          assert_equal :off, LoopPolicy.coerce(false).mode
          assert_equal :halt, LoopPolicy.coerce('halt').mode
          assert_equal 2, LoopPolicy.coerce(repeat_warn: 2).repeat_warn
          assert_raises(ArgumentError) { LoopPolicy.new(mode: :loud) }
        end

        def test_reminder_names_the_call
          d = LoopDetection.new(trigger: :repeated_failure, action: :warn, count: 4, tool: 'bash',
                                call: 'bash: cargo test')
          assert_includes d.reminder, 'cargo test'
          assert_includes d.reminder, '4 times'
        end

        def test_effect_coercion
          assert_equal :read_only, Tool.effect('read_only')
          assert_equal :unknown, Tool.effect(nil)
          assert_raises(ArgumentError) { Tool.effect(:sideways) }
        end

        def test_definition_effect
          plain = Definition.new(:x)
          assert_equal :unknown, plain.call_effect({})
          refute plain.to_h.key?(:effect)

          read = Definition.new(:read) { effect :read_only }
          assert_equal :read_only, read.call_effect({})
          assert_equal :read_only, read.to_h[:effect]

          sh = Definition.new(:sh) { effect { |input| ShellEffect.command_effect(input['command']) } }
          assert_equal :read_only, sh.call_effect({ 'command' => 'cat a' })
          assert_equal :unknown, sh.call_effect({ 'command' => 'rm a' })
        end

        def test_shell_effect_rejects_non_strings
          assert_equal :unknown, ShellEffect.command_effect(nil)
          assert_equal :read_only, ShellEffect.command_effect("cat a\ncat b")
          assert_equal :unknown, ShellEffect.command_effect("cat a\nrm b")
          assert_equal :unknown, ShellEffect.command_effect('cat <<EOF')
          assert_equal :unknown, ShellEffect.command_effect('ls # comment')
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
