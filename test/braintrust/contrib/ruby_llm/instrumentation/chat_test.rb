# frozen_string_literal: true

require "test_helper"
require_relative "../integration_helper"
require "braintrust/contrib/ruby_llm/instrumentation/chat"

class Braintrust::Contrib::RubyLLM::Instrumentation::ChatTest < Minitest::Test
  Chat = Braintrust::Contrib::RubyLLM::Instrumentation::Chat

  # --- .included ---

  def test_included_prepends_instance_methods
    base = Class.new
    mock = Minitest::Mock.new
    mock.expect(:include?, false, [Chat::InstanceMethods])
    mock.expect(:prepend, nil, [Chat::InstanceMethods])
    mock.expect(:prepend, nil, [Chat::CompleteTracing])

    base.define_singleton_method(:ancestors) { mock }
    base.define_singleton_method(:prepend) { |mod| mock.prepend(mod) }

    Chat.included(base)

    mock.verify
  end

  def test_included_traces_complete_when_generate_is_not_defined
    base = Class.new { def complete = nil }

    Chat.included(base)

    assert_includes base.ancestors, Chat::CompleteTracing
    refute_includes base.ancestors, Chat::GenerateTracing
  end

  def test_included_traces_generate_when_defined
    base = Class.new do
      def complete = nil

      def generate = nil
    end

    Chat.included(base)

    assert_includes base.ancestors, Chat::GenerateTracing
    refute_includes base.ancestors, Chat::CompleteTracing
  end

  def test_included_skips_prepend_when_already_applied
    base = Class.new do
      include Braintrust::Contrib::RubyLLM::Instrumentation::Chat
    end

    # Should not raise or double-prepend
    Chat.included(base)

    # InstanceMethods should appear only once in ancestors
    count = base.ancestors.count { |a| a == Chat::InstanceMethods }
    assert_equal 1, count
  end

  # --- .applied? ---

  def test_applied_returns_false_when_not_included
    base = Class.new

    refute Chat.applied?(base)
  end

  def test_applied_returns_true_when_included
    base = Class.new do
      include Braintrust::Contrib::RubyLLM::Instrumentation::Chat
    end

    assert Chat.applied?(base)
  end

  # --- streaming output edge cases ---

  def test_streaming_captures_tool_calls_when_chunks_are_empty_and_result_is_present
    rig = setup_otel_test_rig
    tool_call = Struct.new(:id, :name, :arguments).new("call_1", "weather_test", {"location" => "SF"})
    result = Struct.new(:role, :content, :tool_calls, :to_h).new(
      :assistant, nil, {"call_1" => tool_call}, {input_tokens: 20, output_tokens: 5}
    )
    chat = build_fake_streaming_chat(messages: [], chunks: [], result: result, append: result, tracer_provider: rig.tracer_provider)

    chat.generate { |_chunk| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    expected = [{
      "index" => 0,
      "message" => {
        "role" => "assistant",
        "content" => nil,
        "tool_calls" => [{
          "id" => "call_1",
          "type" => "function",
          "function" => {"name" => "weather_test", "arguments" => '{"location":"SF"}'}
        }]
      },
      "finish_reason" => "tool_calls"
    }]
    assert_equal expected, JSON.parse(span.attributes.fetch("braintrust.output_json"))
    metrics = JSON.parse(span.attributes.fetch("braintrust.metrics"))
    assert_equal 20, metrics["prompt_tokens"]
    assert_equal 5, metrics["completion_tokens"]
    refute metrics.key?("time_to_first_token")
  end

  def test_streaming_omits_output_and_metrics_when_chunks_empty_and_result_nil
    rig = setup_otel_test_rig
    chat = build_fake_streaming_chat(messages: [], chunks: [], result: nil, append: nil, tracer_provider: rig.tracer_provider)

    chat.generate { |_chunk| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    refute span.attributes.key?("braintrust.output_json")
    refute span.attributes.key?("braintrust.metrics")
  end

  def test_streaming_reads_tool_calls_from_replaced_last_message
    rig = setup_otel_test_rig
    prior_partial = Struct.new(:role, :content, :tool_calls).new(:assistant, "Partial", {})
    raw_call = Struct.new(:id, :name, :arguments).new("raw_id", "weather_test", {"location" => "SF"})
    reassigned_call = Struct.new(:id, :name, :arguments).new("reassigned_id", "weather_test", {"location" => "SF"})
    result = Struct.new(:role, :content, :tool_calls, :to_h).new(
      :assistant, "Partial resumed", {"raw_id" => raw_call}, {input_tokens: 10, output_tokens: 5}
    )
    replaced = Struct.new(:role, :content, :tool_calls, :to_h).new(
      :assistant, "Partial resumed", {"reassigned_id" => reassigned_call}, {input_tokens: 30, output_tokens: 12}
    )
    chunk = Struct.new(:content).new(" resumed")
    chat = build_fake_streaming_chat(
      messages: [prior_partial],
      chunks: [chunk],
      result: result,
      replace_last: replaced,
      tracer_provider: rig.tracer_provider
    )

    chat.generate { |_c| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    expected = [{
      "index" => 0,
      "message" => {
        "role" => "assistant",
        "content" => "Partial resumed",
        "tool_calls" => [{
          "id" => "reassigned_id",
          "type" => "function",
          "function" => {"name" => "weather_test", "arguments" => '{"location":"SF"}'}
        }]
      },
      "finish_reason" => "tool_calls"
    }]
    assert_equal expected, JSON.parse(span.attributes.fetch("braintrust.output_json"))
    metrics = JSON.parse(span.attributes.fetch("braintrust.metrics"))
    assert_equal 30, metrics["prompt_tokens"]
    assert_equal 12, metrics["completion_tokens"]
  end

  def test_streaming_ignores_stale_last_message_when_messages_not_mutated
    rig = setup_otel_test_rig
    stale_call = Struct.new(:id, :name, :arguments).new("stale_id", "old_tool", {})
    stale_msg = Struct.new(:role, :content, :tool_calls).new(:assistant, nil, {"stale_id" => stale_call})
    new_call = Struct.new(:id, :name, :arguments).new("new_id", "weather_test", {"location" => "SF"})
    result = Struct.new(:role, :content, :tool_calls, :to_h).new(:assistant, nil, {"new_id" => new_call}, {})
    chunk = Struct.new(:content).new(nil)
    chat = build_fake_streaming_chat(
      messages: [stale_msg],
      chunks: [chunk],
      result: result,
      append: nil,
      tracer_provider: rig.tracer_provider
    )

    chat.generate { |_c| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    expected = [{
      "index" => 0,
      "message" => {
        "role" => "assistant",
        "content" => nil,
        "tool_calls" => [{
          "id" => "new_id",
          "type" => "function",
          "function" => {"name" => "weather_test", "arguments" => '{"location":"SF"}'}
        }]
      },
      "finish_reason" => "tool_calls"
    }]
    assert_equal expected, JSON.parse(span.attributes.fetch("braintrust.output_json"))
  end

  def test_streaming_tracks_new_tool_call_message_when_history_is_trimmed
    rig = setup_otel_test_rig
    old_user = Struct.new(:role, :content).new(:user, "Old")
    recent_user = Struct.new(:role, :content).new(:user, "Recent")
    call = Struct.new(:id, :name, :arguments).new("trimmed_call_id", "weather_test", {"location" => "SF"})
    appended = Struct.new(:role, :content, :tool_calls, :to_h).new(:assistant, nil, {"trimmed_call_id" => call}, {})
    result = Struct.new(:role, :content, :tool_calls, :to_h).new(:assistant, "Final", {}, {})
    chat = build_fake_streaming_chat(
      messages: [old_user, recent_user],
      chunks: [Struct.new(:content).new(nil)],
      result: result,
      append: appended,
      trim_first: true,
      tracer_provider: rig.tracer_provider
    )

    chat.generate { |_c| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    output = JSON.parse(span.attributes.fetch("braintrust.output_json"))
    assert_equal "trimmed_call_id", output.dig(0, "message", "tool_calls", 0, "id")
    assert_nil output.dig(0, "message", "content")
  end

  def test_streaming_prefers_result_content_over_raw_chunks
    rig = setup_otel_test_rig
    result = Struct.new(:role, :content, :tool_calls, :to_h).new(:assistant, "Full answer", {}, {})
    chunks = [Struct.new(:content).new("Half an ans"), Struct.new(:content).new("Full answer")]
    chat = build_fake_streaming_chat(
      messages: [],
      chunks: chunks,
      result: result,
      append: result,
      tracer_provider: rig.tracer_provider
    )

    chat.generate { |_c| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    output = JSON.parse(span.attributes.fetch("braintrust.output_json"))
    assert_equal "Full answer", output.dig(0, "message", "content")
  end

  def test_streaming_normalizes_finish_reason
    rig = setup_otel_test_rig
    result = Struct.new(:role, :content, :tool_calls, :finish_reason, :to_h).new(
      :assistant, "Truncated reply", {}, :max_tokens, {}
    )
    chat = build_fake_streaming_chat(
      messages: [],
      chunks: [Struct.new(:content).new("Truncated reply")],
      result: result,
      append: result,
      tracer_provider: rig.tracer_provider
    )

    chat.generate { |_c| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    output = JSON.parse(span.attributes.fetch("braintrust.output_json"))
    assert_equal "length", output.dig(0, "finish_reason")
  end

  def test_streaming_handles_unserializable_tool_call_arguments_without_raising
    rig = setup_otel_test_rig
    call = Struct.new(:id, :name, :arguments).new("call_inf", "weather_test", {"location" => Float::INFINITY})
    result = Struct.new(:role, :content, :tool_calls, :to_h).new(:assistant, nil, {"call_inf" => call}, {})
    chat = build_fake_streaming_chat(
      messages: [],
      chunks: [Struct.new(:content).new(nil)],
      result: result,
      append: result,
      tracer_provider: rig.tracer_provider
    )

    returned = chat.generate { |_c| nil }

    assert_same result, returned
    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    refute_equal OpenTelemetry::Trace::Status::ERROR, span.status.code
    output = JSON.parse(span.attributes.fetch("braintrust.output_json"))
    assert_equal "call_inf", output.dig(0, "message", "tool_calls", 0, "id")
    assert_includes output.dig(0, "message", "tool_calls", 0, "function", "arguments"), "Infinity"
  end

  def test_streaming_preserves_malformed_tool_call_arguments
    rig = setup_otel_test_rig
    malformed_call = Class.new do
      def id = "call_bad"
      def name = "weather_test"
      def arguments = {}
      def malformed_arguments? = true
      def malformed_arguments = '{"location":'
    end.new
    result = Struct.new(:role, :content, :tool_calls, :to_h).new(:assistant, nil, {"call_bad" => malformed_call}, {})
    chat = build_fake_streaming_chat(
      messages: [],
      chunks: [Struct.new(:content).new(nil)],
      result: result,
      append: result,
      tracer_provider: rig.tracer_provider
    )

    chat.generate { |_c| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    output = JSON.parse(span.attributes.fetch("braintrust.output_json"))
    assert_equal '{"location":', output.dig(0, "message", "tool_calls", 0, "function", "arguments")
  end

  def test_streaming_does_not_leak_follow_up_metrics_when_tool_round_omits_usage
    rig = setup_otel_test_rig
    call = Struct.new(:id, :name, :arguments).new("call_1", "weather_test", {"location" => "SF"})
    tool_round_msg = Struct.new(:role, :content, :tool_calls, :to_h).new(:assistant, nil, {"call_1" => call}, {})
    final_answer = Struct.new(:role, :content, :tool_calls, :to_h).new(
      :assistant, "Sunny", {}, {input_tokens: 124, output_tokens: 19}
    )
    chat = build_fake_streaming_chat(
      messages: [],
      chunks: [Struct.new(:content).new(nil)],
      result: final_answer,
      append: tool_round_msg,
      tracer_provider: rig.tracer_provider
    )

    chat.generate { |_c| nil }

    span = rig.drain.find { |s| s.name == "ruby_llm.chat" }
    metrics = JSON.parse(span.attributes.fetch("braintrust.metrics"))
    refute metrics.key?("prompt_tokens")
    refute metrics.key?("completion_tokens")
    refute metrics.key?("tokens")
  end

  private

  def build_fake_streaming_chat(messages:, chunks:, result:, tracer_provider:, append: nil, replace_last: nil, trim_first: false)
    klass = Class.new do
      attr_reader :messages, :model

      def initialize(messages:, chunks:, result:, append:, replace_last:, trim_first:)
        @messages = messages
        @chunks = chunks
        @result = result
        @append = append
        @replace_last = replace_last
        @trim_first = trim_first
        @model = Struct.new(:id).new("gpt-4o-mini")
      end

      def generate(&block)
        @chunks.each { |c| block&.call(c) }
        @messages.shift if @trim_first
        if @replace_last
          @messages[-1] = @replace_last
        elsif @append
          @messages << @append
        end
        @result
      end

      include Braintrust::Contrib::RubyLLM::Instrumentation::Chat
    end

    instance = klass.new(
      messages: messages,
      chunks: chunks,
      result: result,
      append: append,
      replace_last: replace_last,
      trim_first: trim_first
    )
    Braintrust::Contrib::Context.set!(instance, tracer_provider: tracer_provider)
    instance
  end
end

# E2E tests for Chat instrumentation
class Braintrust::Contrib::RubyLLM::Instrumentation::ChatE2ETest < Minitest::Test
  include Braintrust::Contrib::RubyLLM::IntegrationHelper

  def self.supports_tool_calling?
    return false unless defined?(RubyLLM)
    version = Gem.loaded_specs["ruby_llm"]&.version || Gem::Version.new("0.0.0")
    Gem::Version.new("1.9.0") <= version
  end

  # Creates a test tool class and yields it to the block.
  # Uses stub_const to avoid polluting global state.
  def with_weather_test_tool
    tool_class = Class.new(RubyLLM::Tool) do
      description "Get the current weather for a location"

      # ruby_llm 2.0 renamed the `param ..., desc:` DSL to `parameter ..., description:`.
      if respond_to?(:parameter)
        parameter :location, type: :string, description: "The city and state, e.g. San Francisco, CA"
        parameter :unit, type: :string, description: "Temperature unit (celsius or fahrenheit)"
      else
        param :location, type: :string, desc: "The city and state, e.g. San Francisco, CA"
        param :unit, type: :string, desc: "Temperature unit (celsius or fahrenheit)"
      end

      def execute(location:, unit: "fahrenheit")
        {location: location, temperature: 72, unit: unit, conditions: "sunny"}
      end
    end

    Object.stub_const(:WeatherTestTool, tool_class) do
      yield WeatherTestTool
    end
  end

  # Builds a user message carrying an attachment, across ruby_llm versions.
  # 1.x wraps text + attachments in a RubyLLM::Content object; 2.0 removed
  # Content and attaches directly to the message.
  def user_message_with_attachment(text, path)
    if defined?(::RubyLLM::Content)
      content = ::RubyLLM::Content.new(text)
      content.add_attachment(path)
      ::RubyLLM::Message.new(role: :user, content: content)
    else
      ::RubyLLM::Message.new(role: :user, content: text, attachments: [path])
    end
  end

  # Appends a user message carrying an attachment to a chat, across versions.
  def add_user_message_with_attachment(chat, text, path)
    if defined?(::RubyLLM::Content)
      content = ::RubyLLM::Content.new(text)
      content.add_attachment(path)
      chat.add_message(role: :user, content: content)
    else
      chat.add_message(::RubyLLM::Message.new(role: :user, content: text, attachments: [path]))
    end
  end

  def setup
    skip_unless_ruby_llm!
  end

  # --- #complete (non-streaming) ---

  def test_complete_creates_span_with_correct_attributes
    VCR.use_cassette(ruby_llm_cassette("basic_chat")) do
      rig = setup_otel_test_rig

      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini")
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

      response = chat.ask("Say 'test'")

      refute_nil response
      refute_nil response.content
      assert response.content.length > 0

      span = drain_chat_span(rig)

      assert_equal "ruby_llm.chat", span.name

      # Verify braintrust.input_json contains messages
      assert span.attributes.key?("braintrust.input_json")
      input = JSON.parse(span.attributes["braintrust.input_json"])
      assert input.is_a?(Array)
      assert input.length > 0

      # Verify braintrust.output_json contains response
      assert span.attributes.key?("braintrust.output_json")
      output = JSON.parse(span.attributes["braintrust.output_json"])
      refute_nil output

      # Verify braintrust.metadata contains provider and model info
      assert span.attributes.key?("braintrust.metadata")
      metadata = JSON.parse(span.attributes["braintrust.metadata"])
      assert_equal "ruby_llm", metadata["provider"]
      expected_model = (ruby_llm_major >= 2) ? "gpt-4o-mini-2024-07-18" : "gpt-4o-mini"
      assert_equal expected_model, metadata["model"]

      # Verify braintrust.metrics contains token usage
      assert span.attributes.key?("braintrust.metrics")
      metrics = JSON.parse(span.attributes["braintrust.metrics"])
      assert metrics["prompt_tokens"] > 0
      assert metrics["completion_tokens"] > 0
      assert metrics["tokens"] > 0

      # Verify time_to_first_token is present and non-negative
      assert metrics.key?("time_to_first_token"), "Should have time_to_first_token metric"
      assert metrics["time_to_first_token"] >= 0, "time_to_first_token should be non-negative"
    end
  end

  def test_complete_records_model_when_callback_changes_chat_model
    VCR.use_cassette(ruby_llm_cassette("basic_chat")) do
      rig = setup_otel_test_rig
      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini")
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)
      callback = chat.respond_to?(:after_message) ? :after_message : :on_end_message
      chat.public_send(callback) { |message| chat.with_model("gpt-4o") if message.role == :assistant }

      chat.ask("Say 'test'")

      assert_equal "gpt-4o", chat.model.id
      metadata = JSON.parse(drain_chat_span(rig).attributes.fetch("braintrust.metadata"))
      expected_model = (ruby_llm_major >= 2) ? "gpt-4o-mini-2024-07-18" : "gpt-4o-mini"
      assert_equal expected_model, metadata.fetch("model")
      assert_requested(:post, %r{\Ahttps://api\.openai\.com/v1/(chat/completions|responses)\z}) { |request|
        JSON.parse(request.body).fetch("model") == "gpt-4o-mini"
      }
    end
  end

  def test_complete_records_metadata_when_provider_rejects_request
    rig = setup_otel_test_rig
    configure_ruby_llm_for_vcr

    model = "gpt-4o-mini"
    chat = RubyLLM.chat(model: model)
    Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

    stub_request(:post, %r{\Ahttps://api\.openai\.com/v1/(chat/completions|responses)\z}).to_return(
      status: 401,
      headers: {"Content-Type" => "application/json"},
      body: JSON.generate(error: {message: "Invalid API key", type: "invalid_request_error", code: "invalid_api_key"})
    )

    error = assert_raises(RubyLLM::Error) { chat.ask("Say 'test'") }
    assert_includes error.message, "Invalid API key"

    span = drain_chat_span(rig)
    assert_equal OpenTelemetry::Trace::Status::ERROR, span.status.code
    metadata = JSON.parse(span.attributes.fetch("braintrust.metadata"))
    assert_equal model, metadata["model"]
    assert_equal "ruby_llm", metadata["provider"]
  end

  def test_complete_keeps_request_model_when_response_model_is_missing
    skip "RubyLLM 2.x response model" if ruby_llm_major < 2

    rig = setup_otel_test_rig
    configure_ruby_llm_for_vcr

    model = "gpt-4o-mini"
    chat = RubyLLM.chat(model: model)
    Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

    stub_request(:post, "https://api.openai.com/v1/responses").to_return(
      headers: {"Content-Type" => "application/json"},
      body: JSON.generate(status: "completed", output: [{type: "message", role: "assistant", content: [{type: "output_text", text: "Test."}]}])
    )

    response = chat.ask("Say 'test'")

    assert_equal "Test.", response.content
    metadata = JSON.parse(drain_chat_span(rig).attributes.fetch("braintrust.metadata"))
    assert_equal model, metadata.fetch("model")
  end

  # --- #complete (streaming) ---

  def test_streaming_complete_creates_span
    VCR.use_cassette(ruby_llm_cassette("streaming_chat")) do
      rig = setup_otel_test_rig

      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini")
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

      chunks = []
      chat.ask("Count to 3") do |chunk|
        chunks << chunk
      end

      refute_empty chunks

      span = drain_chat_span(rig)

      assert_equal "ruby_llm.chat", span.name

      # Verify input
      assert span.attributes.key?("braintrust.input_json")

      # Verify output was aggregated in OpenAI choice format
      assert span.attributes.key?("braintrust.output_json")
      output = JSON.parse(span.attributes["braintrust.output_json"])
      assert_equal 1, output.length
      assert_equal 0, output.dig(0, "index")
      assert_equal "assistant", output.dig(0, "message", "role")
      assert_equal chunks.map(&:content).join, output.dig(0, "message", "content")
      assert_equal "stop", output.dig(0, "finish_reason")

      # Verify metadata has stream flag
      assert span.attributes.key?("braintrust.metadata")
      metadata = JSON.parse(span.attributes["braintrust.metadata"])
      assert_equal "ruby_llm", metadata["provider"]
      assert_equal true, metadata["stream"]

      # Verify metrics are present
      assert span.attributes.key?("braintrust.metrics"), "Should have metrics attribute"
      metrics = JSON.parse(span.attributes["braintrust.metrics"])

      # Verify time_to_first_token
      assert metrics.key?("time_to_first_token"), "Should have time_to_first_token metric"
      assert metrics["time_to_first_token"] >= 0, "time_to_first_token should be non-negative"

      # Verify token usage metrics
      assert metrics["prompt_tokens"] > 0, "Should have prompt_tokens > 0"
      assert metrics["completion_tokens"] > 0, "Should have completion_tokens > 0"
      assert metrics["tokens"] > 0, "Should have total tokens > 0"
    end
  end

  def test_streaming_tool_calling_records_tool_calls_in_output
    with_weather_test_tool do |tool_class|
      rig = setup_otel_test_rig
      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini").with_tools(tool_class)
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

      replies = if ruby_llm_major >= 2
        [
          openai_responses_tool_call_sse(
            call_id: "call_weather_1",
            name: "weather_test",
            arguments: '{"location":"San Francisco, CA","unit":"fahrenheit"}',
            input_tokens: 74,
            output_tokens: 23
          ),
          openai_responses_text_sse(
            text: "It is 72 degrees and sunny in San Francisco.",
            input_tokens: 124,
            output_tokens: 19
          )
        ]
      else
        [
          openai_chat_completions_tool_call_sse(
            call_id: "call_weather_1",
            name: "weather_test",
            arguments: '{"location":"San Francisco, CA","unit":"fahrenheit"}',
            prompt_tokens: 74,
            completion_tokens: 23
          ),
          openai_chat_completions_text_sse(
            text: "It is 72 degrees and sunny in San Francisco.",
            prompt_tokens: 124,
            completion_tokens: 19
          )
        ]
      end

      calls = 0
      stub_request(:post, %r{\Ahttps://api\.openai\.com/v1/(chat/completions|responses)\z}).to_return do
        calls += 1
        {status: 200, headers: {"Content-Type" => "text/event-stream"}, body: replies.fetch(calls - 1)}
      end

      chunks = []
      response = chat.ask("What's the weather like in San Francisco?") { |chunk| chunks << chunk }

      assert_equal "It is 72 degrees and sunny in San Francisco.", response.content
      refute_empty chunks

      spans = rig.drain
      chat_spans = spans.select { |s| s.name == "ruby_llm.chat" }.sort_by(&:start_timestamp)
      tool_spans = spans.select { |s| s.name == "ruby_llm.tool.weather_test" }

      assert_equal 2, chat_spans.length
      assert_equal 1, tool_spans.length

      ask_span, answer_span = chat_spans
      tool_span = tool_spans.first
      assert_equal true, JSON.parse(ask_span.attributes.fetch("braintrust.metadata"))["stream"]
      assert_equal true, JSON.parse(answer_span.attributes.fetch("braintrust.metadata"))["stream"]

      ask_output = JSON.parse(ask_span.attributes.fetch("braintrust.output_json"))
      assert_equal 1, ask_output.length
      assert_equal 0, ask_output.dig(0, "index")
      assert_equal "assistant", ask_output.dig(0, "message", "role")
      assert_nil ask_output.dig(0, "message", "content")
      assert_equal "tool_calls", ask_output.dig(0, "finish_reason")

      tool_calls = ask_output.dig(0, "message", "tool_calls")
      assert_equal 1, tool_calls.length
      assert_equal tool_span.attributes.fetch("tool.call_id"), tool_calls.dig(0, "id")
      assert_equal "function", tool_calls.dig(0, "type")
      assert_equal "weather_test", tool_calls.dig(0, "function", "name")
      assert_equal({"location" => "San Francisco, CA", "unit" => "fahrenheit"},
        JSON.parse(tool_calls.dig(0, "function", "arguments")))

      ask_metrics = JSON.parse(ask_span.attributes.fetch("braintrust.metrics"))
      assert_equal 74, ask_metrics["prompt_tokens"]
      assert_equal 23, ask_metrics["completion_tokens"]
      assert_equal 97, ask_metrics["tokens"]
      assert ask_metrics["time_to_first_token"] >= 0

      answer_output = JSON.parse(answer_span.attributes.fetch("braintrust.output_json"))
      assert_equal [{
        "index" => 0,
        "message" => {
          "role" => "assistant",
          "content" => "It is 72 degrees and sunny in San Francisco."
        },
        "finish_reason" => "stop"
      }], answer_output

      answer_metrics = JSON.parse(answer_span.attributes.fetch("braintrust.metrics"))
      assert_equal 124, answer_metrics["prompt_tokens"]
      assert_equal 19, answer_metrics["completion_tokens"]
      assert_equal 143, answer_metrics["tokens"]
      assert answer_metrics["time_to_first_token"] >= 0
    end
  end

  def test_ruby_llm_1_streaming_tool_round_without_usage_does_not_copy_answer_tokens
    skip "Requires RubyLLM 1.x recursive streaming" unless ruby_llm_major == 1

    with_weather_test_tool do |tool_class|
      rig = setup_otel_test_rig
      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini").with_tools(tool_class)
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

      first_stream = sse_body([
        {id: "chatcmpl_1", model: "gpt-4o-mini-2024-07-18", choices: [{index: 0, delta: {role: "assistant", tool_calls: [{index: 0, id: "call_no_usage", type: "function", function: {name: "weather_test", arguments: ""}}]}}]},
        {id: "chatcmpl_1", model: "gpt-4o-mini-2024-07-18", choices: [{index: 0, delta: {tool_calls: [{index: 0, function: {arguments: '{"location":"San Francisco, CA","unit":"fahrenheit"}'}}]}}]},
        {id: "chatcmpl_1", model: "gpt-4o-mini-2024-07-18", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
      ])
      second_stream = openai_chat_completions_text_sse(
        text: "It is sunny.",
        prompt_tokens: 124,
        completion_tokens: 19
      )

      calls = 0
      stub_request(:post, "https://api.openai.com/v1/chat/completions").to_return do
        calls += 1
        {status: 200, headers: {"Content-Type" => "text/event-stream"}, body: [first_stream, second_stream].fetch(calls - 1)}
      end

      chat.ask("Weather in SF?") { |_chunk| nil }

      chat_spans = rig.drain.select { |s| s.name == "ruby_llm.chat" }.sort_by(&:start_timestamp)
      assert_equal 2, chat_spans.length
      ask_span, answer_span = chat_spans

      ask_metrics = JSON.parse(ask_span.attributes.fetch("braintrust.metrics"))
      refute ask_metrics.key?("prompt_tokens")
      refute ask_metrics.key?("completion_tokens")
      refute ask_metrics.key?("tokens")

      answer_metrics = JSON.parse(answer_span.attributes.fetch("braintrust.metrics"))
      assert_equal 124, answer_metrics["prompt_tokens"]
      assert_equal 19, answer_metrics["completion_tokens"]
    end
  end

  def test_streaming_tool_calling_preserves_preamble_text_and_multiple_calls
    skip "Requires RubyLLM 2.x Responses API streaming" if ruby_llm_major < 2

    with_weather_test_tool do |tool_class|
      rig = setup_otel_test_rig
      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini").with_tools(tool_class)
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

      first_stream = sse_body([
        {type: "response.output_text.delta", output_index: 0, content_index: 0, delta: "Checking both cities."},
        {type: "response.output_text.done", output_index: 0, content_index: 0, text: "Checking both cities."},
        {type: "response.output_item.added", output_index: 1, item: {type: "function_call", call_id: "call_sf", name: "weather_test"}},
        {type: "response.function_call_arguments.delta", output_index: 1, delta: '{"location":"San Francisco, CA","unit":"fahrenheit"}'},
        {type: "response.output_item.added", output_index: 2, item: {type: "function_call", call_id: "call_syd", name: "weather_test"}},
        {type: "response.function_call_arguments.delta", output_index: 2, delta: '{"location":"Sydney, AU","unit":"celsius"}'},
        {type: "response.completed", response: {model: "gpt-4o-mini-2024-07-18", usage: {input_tokens: 80, output_tokens: 40}}}
      ])
      second_stream = openai_responses_text_sse(
        text: "Both are sunny.",
        input_tokens: 160,
        output_tokens: 10
      )

      calls = 0
      stub_request(:post, "https://api.openai.com/v1/responses").to_return do
        calls += 1
        {status: 200, headers: {"Content-Type" => "text/event-stream"}, body: [first_stream, second_stream].fetch(calls - 1)}
      end

      chat.ask("Weather in SF and Sydney?") { |_chunk| nil }

      spans = rig.drain
      ask_span = spans.select { |s| s.name == "ruby_llm.chat" }.min_by(&:start_timestamp)
      tool_spans = spans.select { |s| s.name == "ruby_llm.tool.weather_test" }.sort_by(&:start_timestamp)

      assert_equal 2, tool_spans.length
      ask_output = JSON.parse(ask_span.attributes.fetch("braintrust.output_json"))
      assert_equal "Checking both cities.", ask_output.dig(0, "message", "content")
      assert_equal "tool_calls", ask_output.dig(0, "finish_reason")

      recorded_calls = ask_output.dig(0, "message", "tool_calls")
      assert_equal tool_spans.map { |s| s.attributes.fetch("tool.call_id") },
        recorded_calls.map { |tc| tc["id"] }
      assert_equal ["weather_test", "weather_test"],
        recorded_calls.map { |tc| tc.dig("function", "name") }
      assert_equal [
        {"location" => "San Francisco, CA", "unit" => "fahrenheit"},
        {"location" => "Sydney, AU", "unit" => "celsius"}
      ], recorded_calls.map { |tc| JSON.parse(tc.dig("function", "arguments")) }

      ask_metrics = JSON.parse(ask_span.attributes.fetch("braintrust.metrics"))
      assert_equal 80, ask_metrics["prompt_tokens"]
      assert_equal 40, ask_metrics["completion_tokens"]
      assert_equal 120, ask_metrics["tokens"]
    end
  end

  # --- Tool calling ---

  def test_ruby_llm_1_records_each_requested_model_during_tool_recursion
    skip "RubyLLM 1.x tool loop" unless ruby_llm_major == 1

    with_weather_test_tool do |tool_class|
      rig = setup_otel_test_rig
      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini").with_tools(tool_class)
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)
      callback = chat.respond_to?(:after_message) ? :after_message : :on_end_message
      chat.public_send(callback) { |message| chat.with_model("gpt-4o") if message.tool_call? }

      endpoint = "https://api.openai.com/v1/chat/completions"
      headers = {"Content-Type" => "application/json"}
      first_request = stub_request(:post, endpoint).with(body: hash_including("model" => "gpt-4o-mini")).to_return(
        headers: headers,
        body: JSON.generate(model: "gpt-4o-mini-2024-07-18", usage: {prompt_tokens: 11, completion_tokens: 3}, choices: [{
          finish_reason: "tool_calls",
          message: {role: "assistant", tool_calls: [{
            id: "call_weather",
            type: "function",
            function: {name: "weather_test", arguments: JSON.generate(location: "San Francisco")}
          }]}
        }])
      )
      follow_up_request = stub_request(:post, endpoint).with(body: hash_including("model" => "gpt-4o")).to_return(
        headers: headers,
        body: JSON.generate(model: "gpt-4o-2024-08-06", usage: {prompt_tokens: 21, completion_tokens: 5}, choices: [{
          finish_reason: "stop",
          message: {role: "assistant", content: "It is sunny in San Francisco."}
        }])
      )

      response = chat.ask("What's the weather like in San Francisco?")

      assert_equal "It is sunny in San Francisco.", response.content
      assert_requested first_request, times: 1
      assert_requested follow_up_request, times: 1

      chat_spans = rig.drain.select { |span| span.name == "ruby_llm.chat" }
      assert_equal 2, chat_spans.length
      first_span = chat_spans.find { |span| span.parent_span_id == OpenTelemetry::Trace::INVALID_SPAN_ID }
      follow_up_span = chat_spans.find { |span| span.parent_span_id == first_span.span_id }
      assert_equal "gpt-4o-mini", JSON.parse(first_span.attributes.fetch("braintrust.metadata")).fetch("model")
      assert_equal "gpt-4o", JSON.parse(follow_up_span.attributes.fetch("braintrust.metadata")).fetch("model")
    end
  end

  def test_tool_calling_creates_chat_and_tool_spans
    skip "Tool calling test requires ruby_llm >= 1.9" unless self.class.supports_tool_calling?

    with_weather_test_tool do |tool_class|
      VCR.use_cassette(ruby_llm_cassette("tool_calling")) do
        rig = setup_otel_test_rig

        configure_ruby_llm_for_vcr

        chat = RubyLLM.chat(model: "gpt-4o-mini")
        Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)
        # with_tools is present in both 1.x and 2.0; 2.0 dropped the singular with_tool.
        chat.with_tools(tool_class)

        response = chat.ask("What's the weather like in San Francisco?")

        refute_nil response
        refute_nil response.content

        # Should have multiple spans: chat + tool + possibly another chat for follow-up
        spans = rig.drain
        assert spans.length >= 2, "Expected at least 2 spans for tool calling (chat + tool)"

        # Find the chat span and tool span
        chat_spans = spans.select { |s| s.name == "ruby_llm.chat" }
        tool_spans = spans.select { |s| s.name.start_with?("ruby_llm.tool.") }

        assert chat_spans.length >= 1, "Expected at least one ruby_llm.chat span"
        assert tool_spans.length >= 1, "Expected at least one ruby_llm.tool.* span"

        # Verify tool span has correct attributes
        tool_span = tool_spans.first
        assert tool_span.attributes.key?("braintrust.span_attributes"), "Tool span should have span_attributes"
        span_attrs = JSON.parse(tool_span.attributes["braintrust.span_attributes"])
        assert_equal "tool", span_attrs["type"]
        assert tool_span.attributes.key?("braintrust.input_json"), "Tool span should have input"
        assert tool_span.attributes.key?("braintrust.output_json"), "Tool span should have output"

        # Verify chat span metadata contains exact tool schema (OpenAI format)
        chat_span = chat_spans.first
        metadata = JSON.parse(chat_span.attributes["braintrust.metadata"])

        expected_tools = [
          {
            "type" => "function",
            "function" => {
              "name" => "weather_test",
              "description" => "Get the current weather for a location",
              "parameters" => {
                "type" => "object",
                "properties" => {
                  "location" => {
                    "type" => "string",
                    "description" => "The city and state, e.g. San Francisco, CA"
                  },
                  "unit" => {
                    "type" => "string",
                    "description" => "Temperature unit (celsius or fahrenheit)"
                  }
                },
                "required" => ["location", "unit"]
              }
            }
          }
        ]
        assert_equal expected_tools, metadata["tools"]
      end
    end
  end

  def test_tool_calling_creates_a_chat_span_per_request
    skip "ruby_llm 1.x nests a chat span per request inside complete()" if ruby_llm_major < 2

    with_weather_test_tool do |tool_class|
      VCR.use_cassette(ruby_llm_cassette("tool_calling")) do
        rig = setup_otel_test_rig

        configure_ruby_llm_for_vcr

        chat = RubyLLM.chat(model: "gpt-4o-mini")
        Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)
        chat.with_tools(tool_class)

        response = chat.ask("What's the weather like in San Francisco?")

        spans = rig.drain
        chat_spans = spans.select { |s| s.name == "ruby_llm.chat" }.sort_by(&:start_timestamp)

        # 2.x runs the whole tool loop inside complete(): one request for the tool call, one for the answer.
        assert_equal 2, chat_spans.length

        tool_call_output, answer_output = chat_spans.map { |s| JSON.parse(s.attributes["braintrust.output_json"]).first }

        assert_equal "tool_calls", tool_call_output["finish_reason"]
        assert_equal "weather_test", tool_call_output.dig("message", "tool_calls", 0, "function", "name")

        assert_equal "stop", answer_output["finish_reason"]
        assert_equal response.content, answer_output.dig("message", "content")

        # Each span carries its own request's usage, as recorded in the cassette.
        metrics = chat_spans.map { |s| JSON.parse(s.attributes["braintrust.metrics"]) }
        assert_equal [74, 124], metrics.map { |m| m["prompt_tokens"] }
        assert_equal [23, 19], metrics.map { |m| m["completion_tokens"] }

        # complete() is a task span parenting the turn's chat and tool spans, so they share one trace.
        complete_span = spans.find { |s| s.name == "ruby_llm.complete" }
        assert_equal "task", JSON.parse(complete_span.attributes["braintrust.span_attributes"])["type"]
        assert_equal response.content, JSON.parse(complete_span.attributes["braintrust.output_json"]).first["content"]
        refute complete_span.attributes.key?("braintrust.metrics"), "Tokens belong on the chat spans only"

        children = spans.reject { |s| s.equal?(complete_span) }
        assert_equal 3, children.length
        assert(children.all? { |s| s.parent_span_id == complete_span.span_id })
      end
    end
  end

  def test_tool_metadata_leaves_the_tool_schema_sent_to_the_provider_intact
    skip "Tool calling test requires ruby_llm >= 1.9" unless self.class.supports_tool_calling?

    with_weather_test_tool do |tool_class|
      configure_ruby_llm_for_vcr
      schema_of = ->(tool) { tool.respond_to?(:parameters_schema) ? tool.parameters_schema : tool.params_schema }
      expected = Marshal.load(Marshal.dump(schema_of.call(tool_class.new)))

      chat = RubyLLM.chat(model: "gpt-4o-mini")
      Braintrust.instrument!(:ruby_llm, target: chat)
      chat.with_tools(tool_class)
      chat.send(:extract_tools_metadata)

      assert_equal expected, schema_of.call(chat.tools.values.first)
      assert_equal expected, schema_of.call(tool_class.new)
    end
  end

  # --- Direct complete() ---

  def test_direct_complete_creates_span
    VCR.use_cassette(ruby_llm_cassette("direct_complete")) do
      rig = setup_otel_test_rig

      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini")
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

      # Simulate ActiveRecord integration: add message directly, then call complete()
      chat.add_message(role: :user, content: "Say 'hello'")
      response = chat.complete

      refute_nil response
      refute_nil response.content
      assert response.content.length > 0

      span = drain_chat_span(rig)

      assert_equal "ruby_llm.chat", span.name

      # Verify braintrust.input_json contains the message we added
      assert span.attributes.key?("braintrust.input_json")
      input = JSON.parse(span.attributes["braintrust.input_json"])
      assert input.is_a?(Array)
      assert input.length > 0
      user_msg = input.find { |m| m["role"] == "user" }
      refute_nil user_msg
      assert_includes user_msg["content"], "hello"
    end
  end

  # --- Idempotency ---

  def test_wrapping_is_idempotent
    VCR.use_cassette(ruby_llm_cassette("basic_chat")) do
      rig = setup_otel_test_rig

      configure_ruby_llm_for_vcr

      chat = RubyLLM.chat(model: "gpt-4o-mini")

      # Wrap twice - should not cause issues
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)
      Braintrust.instrument!(:ruby_llm, target: chat, tracer_provider: rig.tracer_provider)

      response = chat.ask("Say 'test'")

      refute_nil response

      # Drain and verify - should only have ONE chat span (not double-wrapped)
      span = drain_chat_span(rig)

      assert_equal "ruby_llm.chat", span.name
    end
  end

  # --- Class-level instrumentation ---

  def test_class_level_instrumentation_traces_new_instances
    VCR.use_cassette(ruby_llm_cassette("basic_chat")) do
      rig = setup_otel_test_rig

      configure_ruby_llm_for_vcr

      # Set the default tracer provider for class-level instrumentation
      Braintrust::Contrib.init(tracer_provider: rig.tracer_provider)

      # Instrument at the class level (no target)
      Braintrust.instrument!(:ruby_llm)

      # Create a NEW chat instance AFTER class-level instrumentation
      # This instance should automatically be traced without explicit instrumentation
      chat = RubyLLM.chat(model: "gpt-4o-mini")

      # Make a request - should be traced automatically
      response = chat.ask("Say 'test'")

      refute_nil response
      refute_nil response.content

      # Verify span was created (proving class-level instrumentation works)
      span = drain_chat_span(rig)

      assert_equal "ruby_llm.chat", span.name
      assert span.attributes.key?("braintrust.input_json")
      assert span.attributes.key?("braintrust.output_json")
      assert span.attributes.key?("braintrust.metadata")

      metadata = JSON.parse(span.attributes["braintrust.metadata"])
      assert_equal "ruby_llm", metadata["provider"]
      expected_model = (ruby_llm_major >= 2) ? "gpt-4o-mini-2024-07-18" : "gpt-4o-mini"
      assert_equal expected_model, metadata["model"]
    end
  end

  # --- Attachment handling (GitHub issue #71) ---

  # Test for GitHub issue #71: Content object not properly serialized
  # When a message has attachments, RubyLLM returns a Content object instead of a string
  # The SDK should include both text and attachments in the trace
  def test_format_message_for_input_handles_content_object_with_attachments
    skip "RubyLLM gem not available" unless defined?(::RubyLLM)

    with_tmp_file(data: "This is test content") do |tmpfile|
      msg = user_message_with_attachment("Hello, this is the actual text content", tmpfile.path)

      # Create a minimal chat-like object to test the helper method
      chat_class = Class.new do
        include Braintrust::Contrib::RubyLLM::Instrumentation::Chat
      end
      chat = chat_class.new

      # Call the method under test
      result = chat.send(:format_message_for_input, msg)

      # When attachments are present, content should be a multipart array
      assert_equal "user", result["role"]
      assert result["content"].is_a?(Array), "Content should be an array when attachments are present"
      assert_equal 2, result["content"].length, "Content should have text and attachment parts"

      # Verify text part
      text_part = result["content"].find { |p| p["type"] == "text" }
      refute_nil text_part, "Should have a text part"
      assert_equal "Hello, this is the actual text content", text_part["text"]

      # Verify attachment part (OpenAI image_url format)
      attachment_part = result["content"].find { |p| p["type"] == "image_url" }
      refute_nil attachment_part, "Should have an attachment part"
      assert attachment_part["image_url"]["url"].start_with?("data:text/plain;base64,"),
        "Attachment should be a data URL with base64 encoded content"

      # Verify no object references
      refute result.to_s.include?("RubyLLM::Content"),
        "Result should not contain Content object reference"
    end
  end

  # Test for GitHub issue #71: Content object with image attachment
  # Verifies attachments are properly included in traces (similar to braintrust-go-sdk)
  def test_format_message_for_input_handles_image_attachment
    skip "RubyLLM gem not available" unless defined?(::RubyLLM)

    with_png_file do |tmpfile|
      msg = user_message_with_attachment("What's in this image?", tmpfile.path)

      # Create a minimal chat-like object to test the helper method
      chat_class = Class.new do
        include Braintrust::Contrib::RubyLLM::Instrumentation::Chat
      end
      chat = chat_class.new

      # Call the method under test
      result = chat.send(:format_message_for_input, msg)

      # Verify multipart content array is returned
      assert_equal "user", result["role"]
      assert result["content"].is_a?(Array), "Content should be an array when attachments are present"
      assert_equal 2, result["content"].length, "Content should have text and attachment parts"

      # Verify text part
      text_part = result["content"].find { |p| p["type"] == "text" }
      refute_nil text_part, "Should have a text part"
      assert_equal "What's in this image?", text_part["text"]

      # Verify attachment part (OpenAI image_url format)
      attachment_part = result["content"].find { |p| p["type"] == "image_url" }
      refute_nil attachment_part, "Should have an attachment part"
      assert attachment_part["image_url"]["url"].start_with?("data:image/png;base64,"),
        "Attachment should be a data URL with base64 encoded PNG"

      # Verify no object references in the result
      refute result.to_s.include?("RubyLLM::Content"),
        "Result should not contain Content object reference"
      refute result.to_s.include?("RubyLLM::Attachment"),
        "Result should not contain Attachment object reference"
    end
  end

  # Test for GitHub issue #71: build_input_messages works with Content objects
  # Verifies the full flow works end-to-end with attachments
  def test_build_input_messages_handles_content_objects_with_attachments
    skip "RubyLLM gem not available" unless defined?(::RubyLLM)

    with_png_file do |tmpfile|
      # Configure RubyLLM
      ::RubyLLM.configure do |config|
        config.openai_api_key = "test-key"
      end

      # Create a chat instance with a message containing an attachment
      chat = ::RubyLLM.chat(model: "gpt-4o-mini")

      # Add message with image attachment using RubyLLM's API
      add_user_message_with_attachment(chat, "Describe this image", tmpfile.path)

      # Instrument the chat to get access to the helper method
      Braintrust.instrument!(:ruby_llm, target: chat)

      # Call the method under test
      result = chat.send(:build_input_messages)

      # Verify the result
      assert_equal 1, result.length, "Expected one message"
      assert_equal "user", result[0]["role"]

      # Content should be an array with text and attachment parts
      content_parts = result[0]["content"]
      assert content_parts.is_a?(Array), "Content should be an array when attachments are present"
      assert_equal 2, content_parts.length, "Content should have text and attachment parts"

      # Verify text part
      text_part = content_parts.find { |p| p["type"] == "text" }
      refute_nil text_part, "Should have a text part"
      assert_equal "Describe this image", text_part["text"]

      # Verify attachment part (OpenAI image_url format)
      attachment_part = content_parts.find { |p| p["type"] == "image_url" }
      refute_nil attachment_part, "Should have an attachment part"
      assert attachment_part["image_url"]["url"].start_with?("data:image/png;base64,"),
        "Attachment should be a data URL with base64 encoded PNG"

      # Verify no object references
      refute result.to_s.include?("RubyLLM::Content"),
        "Result should not contain Content object reference"
    end
  end

  # --- Frozen hash handling ---

  def test_format_tool_schema_handles_frozen_hash
    skip "RubyLLM gem not available" unless defined?(::RubyLLM)

    # Create a mock tool object with frozen params_schema
    mock_tool = Object.new
    def mock_tool.name
      "test_tool"
    end

    def mock_tool.description
      "A test tool"
    end

    def mock_tool.params_schema
      {
        "type" => "object",
        "properties" => {},
        "required" => [],
        "additionalProperties" => false,
        "strict" => true
      }.freeze
    end

    # Create a minimal chat-like object to test the helper method
    chat_class = Class.new do
      include Braintrust::Contrib::RubyLLM::Instrumentation::Chat
    end
    chat = chat_class.new

    # Test format_tool_schema (via send since it's private)
    result = chat.send(:format_tool_schema, mock_tool, nil)

    # Verify the result is returned (not raising FrozenError)
    refute_nil result
    assert_equal "function", result["type"]
    assert_equal "test_tool", result["function"]["name"]

    # Verify the parameters don't contain RubyLLM-specific fields
    params = result["function"]["parameters"]
    refute params.key?("strict"), "strict should be removed"
    refute params.key?("additionalProperties"), "additionalProperties should be removed"
  end

  private

  def sse_body(events)
    events.map { |event| "data: #{JSON.generate(event)}\n\n" }.join + "data: [DONE]\n\n"
  end

  def openai_responses_tool_call_sse(call_id:, name:, arguments:, input_tokens:, output_tokens:)
    sse_body([
      {type: "response.output_item.added", output_index: 0, item: {type: "function_call", call_id: call_id, name: name}},
      {type: "response.function_call_arguments.delta", output_index: 0, delta: arguments},
      {type: "response.completed", response: {model: "gpt-4o-mini-2024-07-18", usage: {input_tokens: input_tokens, output_tokens: output_tokens}}}
    ])
  end

  def openai_responses_text_sse(text:, input_tokens:, output_tokens:)
    sse_body([
      {type: "response.output_text.delta", output_index: 0, content_index: 0, delta: text},
      {type: "response.output_text.done", output_index: 0, content_index: 0, text: text},
      {type: "response.completed", response: {model: "gpt-4o-mini-2024-07-18", usage: {input_tokens: input_tokens, output_tokens: output_tokens}}}
    ])
  end

  def openai_chat_completions_tool_call_sse(call_id:, name:, arguments:, prompt_tokens:, completion_tokens:)
    sse_body([
      {id: "chatcmpl_1", model: "gpt-4o-mini-2024-07-18", choices: [{index: 0, delta: {role: "assistant", tool_calls: [{index: 0, id: call_id, type: "function", function: {name: name, arguments: ""}}]}}]},
      {id: "chatcmpl_1", model: "gpt-4o-mini-2024-07-18", choices: [{index: 0, delta: {tool_calls: [{index: 0, function: {arguments: arguments}}]}}]},
      {id: "chatcmpl_1", model: "gpt-4o-mini-2024-07-18", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}], usage: {prompt_tokens: prompt_tokens, completion_tokens: completion_tokens}}
    ])
  end

  def openai_chat_completions_text_sse(text:, prompt_tokens:, completion_tokens:)
    sse_body([
      {id: "chatcmpl_2", model: "gpt-4o-mini-2024-07-18", choices: [{index: 0, delta: {role: "assistant", content: text}}]},
      {id: "chatcmpl_2", model: "gpt-4o-mini-2024-07-18", choices: [{index: 0, delta: {}, finish_reason: "stop"}], usage: {prompt_tokens: prompt_tokens, completion_tokens: completion_tokens}}
    ])
  end
end
