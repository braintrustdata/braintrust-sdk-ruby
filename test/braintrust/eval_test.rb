# frozen_string_literal: true

require "securerandom"
require "test_helper"
require "braintrust/eval"

class Braintrust::EvalTest < Minitest::Test
  def setup
    @rig = setup_otel_test_rig
  end

  def test_eval_scorer_helper
    suppress_logs do
      # Test Eval.scorer helper method
      scorer = Braintrust::Eval.scorer("test_scorer") do |input, expected, output|
        (output == expected) ? 1.0 : 0.0
      end

      assert_equal "test_scorer", scorer.name
      assert_kind_of Braintrust::Scorer, scorer
    end
  end

  def test_eval_run_basic
    VCR.use_cassette("eval/run_basic") do
      api = get_integration_test_api

      task = ->(input:) { input.upcase }
      scorer = Braintrust::Scorer.new("exact") do |expected:, output:|
        (output == expected) ? 1.0 : 0.0
      end

      result = Braintrust::Eval.run(
        project: "ruby-sdk-test",
        experiment: "test-ruby-sdk-basic",
        cases: [
          {input: "hello", expected: "HELLO"},
          {input: "world", expected: "WORLD"}
        ],
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert_instance_of Braintrust::Eval::Result, result
      assert result.success?
      assert_equal [], result.errors
      assert result.duration > 0
    end
  end

  def test_eval_run_with_task_error
    VCR.use_cassette("eval/run_task_error") do
      api = get_integration_test_api

      task = ->(input:) {
        raise "Task failed!" if input == "bad"
        input.upcase
      }

      scorer = Braintrust::Scorer.new("exact") do |expected:, output:|
        (output == expected) ? 1.0 : 0.0
      end

      result = Braintrust::Eval.run(
        project: "ruby-sdk-test",
        experiment: "test-ruby-sdk-task-error",
        cases: [
          {input: "good", expected: "GOOD"},
          {input: "bad", expected: "BAD"}
        ],
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert result.failed?
      assert_equal 1, result.errors.length
      assert_match(/Task failed/, result.errors[0])
    end
  end

  def test_eval_run_with_scorer_error
    VCR.use_cassette("eval/run_scorer_error") do
      api = get_integration_test_api

      task = ->(input:) { input.upcase }

      scorer = Braintrust::Scorer.new("failing_scorer") do |input:, expected:, output:|
        raise "Scorer failed!" if input == "bad"
        1.0
      end

      result = Braintrust::Eval.run(
        project: "ruby-sdk-test",
        experiment: "test-ruby-sdk-scorer-error",
        cases: [
          {input: "good", expected: "GOOD"},
          {input: "bad", expected: "BAD"}
        ],
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert result.failed?
      assert_equal 1, result.errors.length
      assert_match(/Scorers failed/, result.errors[0])
    end
  end

  def test_eval_scorer_error_records_exception_event
    # Test that scorer errors are recorded as exception events on spans
    rig = setup_otel_test_rig

    task = ->(input:) { input.upcase }
    good_scorer = Braintrust::Scorer.new("good") { |**| 1.0 }
    failing_scorer = Braintrust::Scorer.new("failing") do |input:, **|
      raise "Intentional error" if input == "bad"
      1.0
    end

    # Use run_test_eval helper to avoid API calls in tests
    run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-error-events",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [{input: "bad", expected: "BAD"}],
      task: task,
      scorers: [good_scorer, failing_scorer],
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )

    spans = rig.drain
    score_spans = spans.select { |s| ["good", "failing"].include?(s.name) }

    # Each scorer gets its own span
    assert_equal 2, score_spans.length

    # Find the failing scorer's span (has exception event)
    failing_span = score_spans.find { |s| s.events&.any? { |e| e.name == "exception" } }
    assert failing_span, "Expected failing scorer span with exception event"

    exception_event = failing_span.events.find { |e| e.name == "exception" }
    assert_equal "ScorerError", exception_event.attributes["exception.type"]
    assert_match(/Intentional error/, exception_event.attributes["exception.message"])
    assert exception_event.attributes["exception.stacktrace"], "Expected stacktrace in exception event"

    # Verify good scorer span has its score
    good_span = score_spans.find { |s| s.attributes["braintrust.scores"]&.include?("good") }
    assert good_span, "Expected good scorer span"
    scores = JSON.parse(good_span.attributes["braintrust.scores"])
    assert_equal 1.0, scores["good"]
  end

  def test_eval_run_with_multiple_scorers
    VCR.use_cassette("eval/run_multiple_scorers") do
      api = get_integration_test_api

      task = ->(input:) { input.upcase }

      scorer1 = Braintrust::Scorer.new("exact") do |expected:, output:|
        (output == expected) ? 1.0 : 0.0
      end

      scorer2 = Braintrust::Scorer.new("length") do |expected:, output:|
        (output.length == expected.length) ? 1.0 : 0.0
      end

      result = Braintrust::Eval.run(
        project: "ruby-sdk-test",
        experiment: "test-ruby-sdk-multiple-scorers",
        cases: [
          {input: "hello", expected: "HELLO"}
        ],
        task: task,
        scorers: [scorer1, scorer2],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert result.success?
    end
  end

  def test_eval_run_with_callable_task
    VCR.use_cassette("eval/run_callable_task") do
      api = get_integration_test_api

      callable_task = Class.new do
        def call(input:)
          input.reverse
        end
      end.new

      scorer = Braintrust::Scorer.new("exact") do |expected:, output:|
        (output == expected) ? 1.0 : 0.0
      end

      result = Braintrust::Eval.run(
        project: "ruby-sdk-test",
        experiment: "test-ruby-sdk-callable-task",
        cases: [
          {input: "hello", expected: "olleh"}
        ],
        task: callable_task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert result.success?
    end
  end

  def test_eval_run_validates_required_params
    # Test that run validates required parameters (no API call needed)
    error = assert_raises(ArgumentError) do
      Braintrust::Eval.run
      # Missing required params
    end

    # Ruby's keyword arg validation or our custom validation
    assert_match(/required|missing keyword/i, error.message)
  end

  def test_eval_run_validates_task_callable
    # Test that task must be callable (no API call needed)
    # Note: Validation happens before API is used, so we can pass nil
    error = assert_raises(ArgumentError) do
      Braintrust::Eval.run(
        project: "test",
        experiment: "test",
        cases: [],
        task: "not callable",  # String is not callable
        scorers: []
      )
    end

    assert_match(/task.*callable/i, error.message)
  end

  def test_eval_run_with_method_scorer
    VCR.use_cassette("eval/run_method_scorer") do
      api = get_integration_test_api

      task = ->(input:) { input.upcase }
      # Use a lambda instead of nested method
      test_method_scorer = ->(expected:, output:) { (output == expected) ? 1.0 : 0.0 }

      result = Braintrust::Eval.run(
        project: "ruby-sdk-test",
        experiment: "test-ruby-sdk-method-scorer",
        cases: [
          {input: "hello", expected: "HELLO"}
        ],
        task: task,
        scorers: [test_method_scorer],  # Pass lambda directly
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert result.success?
    end
  end

  def test_eval_task_error_records_exception_on_task_span
    # Test that task errors are recorded as exception events on the TASK span (not eval span)
    rig = setup_otel_test_rig

    task = ->(input:) {
      raise "Task intentionally failed" if input == "bad"
      input.upcase
    }
    scorer = Braintrust::Scorer.new("good") { |**| 1.0 }

    # Use run_test_eval helper to avoid API calls in tests
    run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-task-error",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [{input: "bad", expected: "BAD"}],
      task: task,
      scorers: [scorer],
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )

    spans = rig.drain
    task_span = spans.find { |s| s.name == "task" }
    eval_span = spans.find { |s| s.name == "eval" }

    # Task span should exist and have exception event (added by OpenTelemetry)
    assert task_span, "Expected task span"
    assert task_span.events, "Expected task span to have events"

    exception_event = task_span.events.find { |e| e.name == "exception" }
    assert exception_event, "Expected exception event on task span"
    assert_equal "RuntimeError", exception_event.attributes["exception.type"]
    assert_match(/Task intentionally failed/, exception_event.attributes["exception.message"])
    assert exception_event.attributes["exception.stacktrace"], "Expected stacktrace in exception event"

    # Eval span should also have error status
    assert eval_span, "Expected eval span"
    assert_equal OpenTelemetry::Trace::Status::ERROR, eval_span.status.code
  end

  def test_eval_run_with_tracing
    VCR.use_cassette("eval/run_with_tracing") do
      # Set up test rig for capturing spans (includes Braintrust processor)
      rig = setup_otel_test_rig

      # Initialize and login
      api = get_integration_test_api

      task = ->(input:) { input.upcase }
      scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

      result = Braintrust::Eval.run(
        project: "ruby-sdk-test",
        experiment: "test-ruby-sdk-tracing",
        cases: [{input: "hello", expected: "HELLO"}],
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: rig.tracer_provider,
        quiet: true
      )

      assert result.success?

      # Verify spans were created
      spans = rig.drain

      # Should have: 1 eval span, 1 task span, 1 score span (one per scorer)
      assert_equal 3, spans.length

      eval_span = spans.find { |s| s.name == "eval" }
      task_span = spans.find { |s| s.name == "task" }
      score_span = spans.find { |s| s.name == "exact" }

      assert eval_span, "Expected eval span"
      assert task_span, "Expected task span"
      assert score_span, "Expected score span"

      # Verify eval span attributes
      assert eval_span.attributes["braintrust.parent"]
      assert_match(/experiment_id:[0-9a-f-]{36}/, eval_span.attributes["braintrust.parent"])
      input_json = JSON.parse(eval_span.attributes["braintrust.input_json"])
      assert_equal "hello", input_json
      output_json = JSON.parse(eval_span.attributes["braintrust.output_json"])
      assert_equal "HELLO", output_json

      # Verify task span
      assert task_span.attributes["braintrust.span_attributes"]
      assert_includes task_span.attributes["braintrust.span_attributes"], "task"
      assert_equal "HELLO", JSON.parse(task_span.attributes["braintrust.expected_json"])

      # Verify score span has scorer-specific attributes
      assert score_span.attributes["braintrust.scores"]
      assert_includes score_span.attributes["braintrust.scores"], "exact"
      span_attrs = JSON.parse(score_span.attributes["braintrust.span_attributes"])
      assert_equal "score", span_attrs["type"]
      assert_equal "exact", span_attrs["name"]
      assert_equal "scorer", span_attrs["purpose"]

      # Verify experiment result has permalink in correct format
      assert result.permalink.include?("object_type=experiment"), "Result permalink should be experiment URL"
      assert result.permalink.include?("object_id="), "Result permalink should have experiment ID"

      # Verify eval span has correct parent for experiment
      parent_attr = eval_span.attributes["braintrust.parent"]
      assert parent_attr.start_with?("experiment_id:"), "Eval span should have experiment_id parent"
    end
  end

  # Test dataset integration: dataset as string (same project as experiment)
  def test_eval_run_with_dataset_string
    VCR.use_cassette("eval/dataset_string") do
      api = get_integration_test_api

      # Create a test dataset with records
      project_name = "ruby-sdk-test"
      dataset_name = "test-ruby-sdk-dataset-string"

      # Create dataset
      result = api.datasets.create(
        name: dataset_name,
        project_name: project_name,
        description: "Test dataset for eval integration"
      )
      dataset_id = result["dataset"]["id"]

      # Insert test records
      api.datasets.insert(
        id: dataset_id,
        events: [
          {input: "hello", expected: "HELLO"},
          {input: "world", expected: "WORLD"}
        ]
      )

      # Run eval with dataset as string (should use same project)
      task = ->(input:) { input.upcase }
      scorer = Braintrust::Scorer.new("exact") do |expected:, output:|
        (output == expected) ? 1.0 : 0.0
      end

      eval_result = Braintrust::Eval.run(
        project: project_name,
        experiment: "test-ruby-sdk-exp-dataset-string",
        dataset: dataset_name,  # String - should fetch from same project
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert_instance_of Braintrust::Eval::Result, eval_result
      assert eval_result.success?
      assert_equal [], eval_result.errors
      assert eval_result.duration > 0
    end
  end

  # Test dataset integration: dataset as hash with name + project
  def test_eval_run_with_dataset_hash_name_project
    VCR.use_cassette("eval/dataset_hash_name_project") do
      api = get_integration_test_api

      # Create a test dataset
      project_name = "ruby-sdk-test"
      dataset_name = "test-ruby-sdk-dataset-hash"

      result = api.datasets.create(
        name: dataset_name,
        project_name: project_name
      )
      dataset_id = result["dataset"]["id"]

      # Insert test records
      api.datasets.insert(
        id: dataset_id,
        events: [{input: "test", expected: "TEST"}]
      )

      # Run eval with dataset as hash with explicit name + project
      task = ->(input:) { input.upcase }
      scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

      eval_result = Braintrust::Eval.run(
        project: project_name,
        experiment: "test-ruby-sdk-exp-hash",
        dataset: {name: dataset_name, project: project_name},
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert eval_result.success?
    end
  end

  # Test dataset integration: dataset as hash with id
  def test_eval_run_with_dataset_hash_id
    VCR.use_cassette("eval/dataset_hash_id") do
      api = get_integration_test_api

      # Create a test dataset
      project_name = "ruby-sdk-test"
      dataset_name = "test-ruby-sdk-dataset-id"

      result = api.datasets.create(
        name: dataset_name,
        project_name: project_name
      )
      dataset_id = result["dataset"]["id"]

      # Insert test records
      api.datasets.insert(
        id: dataset_id,
        events: [{input: "test", expected: "TEST"}]
      )

      # Run eval with dataset as hash with id
      task = ->(input:) { input.upcase }
      scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

      eval_result = Braintrust::Eval.run(
        project: project_name,
        experiment: "test-ruby-sdk-exp-id",
        dataset: {id: dataset_id},  # By ID only
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert eval_result.success?
    end
  end

  # Test dataset integration: dataset with limit option
  def test_eval_run_with_dataset_limit
    VCR.use_cassette("eval/dataset_limit") do
      api = get_integration_test_api

      # Create a test dataset with multiple records
      project_name = "ruby-sdk-test"
      dataset_name = "test-ruby-sdk-dataset-limit"

      result = api.datasets.create(
        name: dataset_name,
        project_name: project_name
      )
      dataset_id = result["dataset"]["id"]

      # Insert 5 test records
      api.datasets.insert(
        id: dataset_id,
        events: [
          {input: "one", expected: "ONE"},
          {input: "two", expected: "TWO"},
          {input: "three", expected: "THREE"},
          {input: "four", expected: "FOUR"},
          {input: "five", expected: "FIVE"}
        ]
      )

      # Track how many cases were executed
      executed_count = 0
      task = ->(input:) {
        executed_count += 1
        input.upcase
      }
      scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

      # Run eval with limit of 2
      eval_result = Braintrust::Eval.run(
        project: project_name,
        experiment: "test-ruby-sdk-exp-limit",
        dataset: {name: dataset_name, project: project_name, limit: 2},
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      assert eval_result.success?
      assert_equal 2, executed_count, "Should have executed exactly 2 cases"
    end
  end

  # Test dataset integration: error when both dataset and cases provided
  def test_eval_run_with_both_dataset_and_cases_errors
    VCR.use_cassette("eval/run_both_dataset_and_cases_error") do
      api = get_integration_test_api

      task = ->(input:) { input.upcase }
      scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

      # Try to provide both dataset and cases - should raise error
      error = assert_raises(ArgumentError) do
        Braintrust::Eval.run(
          project: "ruby-sdk-test",
          experiment: "test-error",
          dataset: "some-dataset",
          cases: [{input: "test"}],
          task: task,
          scorers: [scorer],
          state: api.state,
          tracer_provider: @rig.tracer_provider
        )
      end

      assert_match(/mutually exclusive/i, error.message)
    end
  end

  # ============================================
  # Parallelism tests
  # ============================================

  def test_eval_run_with_parallelism_executes_all_cases
    rig = setup_otel_test_rig

    executed = Queue.new
    task = ->(input:) {
      executed << input
      input.upcase
    }
    scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

    result = run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-parallel",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [
        {input: "a", expected: "A"},
        {input: "b", expected: "B"},
        {input: "c", expected: "C"},
        {input: "d", expected: "D"}
      ],
      task: task,
      scorers: [scorer],
      parallelism: 3,
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )

    assert result.success?
    assert_equal 4, executed.size

    # Verify all inputs were processed
    executed_inputs = [].tap { |a| a << executed.pop until executed.empty? }
    assert_equal %w[a b c d].sort, executed_inputs.sort
  end

  def test_eval_run_parallelism_1_matches_sequential
    rig = setup_otel_test_rig

    order = []
    mutex = Mutex.new
    task = ->(input:) {
      mutex.synchronize { order << input }
      input.upcase
    }
    scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

    result = run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-sequential",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [
        {input: "a", expected: "A"},
        {input: "b", expected: "B"},
        {input: "c", expected: "C"}
      ],
      task: task,
      scorers: [scorer],
      parallelism: 1,
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )

    assert result.success?
    # With parallelism 1, order should be preserved
    assert_equal %w[a b c], order
  end

  def test_eval_run_parallel_collects_errors_from_threads
    rig = setup_otel_test_rig

    task = ->(input:) {
      raise "intentional failure" if input == "bad"
      input.upcase
    }
    scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

    result = run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-parallel-errors",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [
        {input: "good1", expected: "GOOD1"},
        {input: "bad", expected: "BAD"},
        {input: "good2", expected: "GOOD2"}
      ],
      task: task,
      scorers: [scorer],
      parallelism: 3,
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )

    assert result.failed?
    assert_equal 1, result.errors.length
    assert_match(/intentional failure/, result.errors.first)
  end

  def test_eval_run_parallelism_exceeds_max_raises
    rig = setup_otel_test_rig

    task = ->(input:) { input.upcase }
    scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

    max_parallelism = Braintrust::Eval::Runner::MAX_PARALLELISM
    error = assert_raises(ArgumentError) do
      run_test_eval(
        experiment_id: "test-exp-123",
        experiment_name: "test-invalid",
        project_id: "test-proj-123",
        project_name: "test-project",
        cases: [{input: "test", expected: "TEST"}],
        task: task,
        scorers: [scorer],
        parallelism: max_parallelism + 1,
        state: rig.state,
        tracer_provider: rig.tracer_provider
      )
    end
    assert_match(/cannot exceed #{max_parallelism}/, error.message)
  end

  def test_eval_run_invalid_parallelism_falls_back_to_sequential
    rig = setup_otel_test_rig

    order = []
    mutex = Mutex.new
    task = ->(input:) {
      mutex.synchronize { order << input }
      input.upcase
    }
    scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

    # Test parallelism: 0 falls back to sequential
    order.clear
    result = run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-fallback",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [
        {input: "a", expected: "A"},
        {input: "b", expected: "B"}
      ],
      task: task,
      scorers: [scorer],
      parallelism: 0,
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )
    assert result.success?
    assert_equal %w[a b], order

    # Test parallelism: -1 falls back to sequential
    order.clear
    result = run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-fallback",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [
        {input: "a", expected: "A"},
        {input: "b", expected: "B"}
      ],
      task: task,
      scorers: [scorer],
      parallelism: -1,
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )
    assert result.success?
    assert_equal %w[a b], order
  end

  # ============================================
  # Origin tests (for remote dataset linking)
  # ============================================
  # Origin is automatically generated when using remote datasets.
  # It links eval spans back to their source dataset records in the UI.

  def test_runner_does_not_set_origin_when_case_has_no_origin
    # Inline cases (not from remote datasets) have no origin
    rig = setup_otel_test_rig

    task = ->(input:) { input.upcase }
    scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

    run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-no-origin",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [{input: "hello", expected: "HELLO"}],
      task: task,
      scorers: [scorer],
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )

    spans = rig.drain
    eval_span = spans.find { |s| s.name == "eval" }

    assert eval_span, "Expected eval span"
    assert_nil eval_span.attributes["braintrust.origin"]
  end

  # Origin pointers travel as Hashes and are serialized once, here, at the span
  # boundary. Handing OpenTelemetry a Hash does not raise: it logs and drops the
  # attribute, so the dataset link would be lost silently.
  def test_runner_serializes_hash_origin_onto_eval_span
    rig = setup_otel_test_rig
    origin = {
      "object_type" => "dataset",
      "object_id" => "ds-abc",
      "id" => "row-1",
      "_xact_id" => "1000196022104685824"
    }

    task = ->(input:) { input.upcase }
    scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

    run_test_eval(
      experiment_id: "test-exp-123",
      experiment_name: "test-hash-origin",
      project_id: "test-proj-123",
      project_name: "test-project",
      cases: [{input: "hello", expected: "HELLO", origin: origin}],
      task: task,
      scorers: [scorer],
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )

    eval_span = rig.drain.find { |s| s.name == "eval" }

    assert eval_span, "Expected eval span"
    assert_equal origin, JSON.parse(eval_span.attributes["braintrust.origin"])
  end

  # Integration test: verify real API dataset records result in correct origin on spans
  # Note: Dataset is not deleted after test - relies on idempotent create (same pattern as other dataset tests)
  def test_eval_with_remote_dataset_sets_origin_from_api_response
    VCR.use_cassette("eval/dataset_origin") do
      # Set up span capture (uses unit test state internally, but we override state for API calls)
      rig = setup_otel_test_rig
      # Get integration API for real API calls via VCR
      api = get_integration_test_api

      # Create/reuse test dataset (idempotent)
      project_name = "ruby-sdk-test"
      dataset_name = "test-ruby-sdk-dataset-origin"

      result = api.datasets.create(
        name: dataset_name,
        project_name: project_name,
        description: "Test dataset for origin integration"
      )
      dataset_id = result["dataset"]["id"]

      # Insert test record
      api.datasets.insert(
        id: dataset_id,
        events: [{input: "origin-test", expected: "ORIGIN-TEST"}]
      )

      # Run eval with remote dataset
      task = ->(input:) { input.upcase }
      scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

      eval_result = Braintrust::Eval.run(
        project: project_name,
        experiment: "test-ruby-sdk-exp-origin",
        dataset: dataset_name,
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: rig.tracer_provider,
        quiet: true
      )

      assert eval_result.success?

      # Verify origin was set on eval spans
      spans = rig.drain
      eval_spans = spans.select { |s| s.name == "eval" }
      assert eval_spans.any?, "Expected at least one eval span"

      # All eval spans from a dataset should have origin
      eval_spans.each do |span|
        origin_json = span.attributes["braintrust.origin"]
        assert origin_json, "Expected braintrust.origin on eval span"

        # Verify origin structure matches expected format
        origin = JSON.parse(origin_json)
        assert_equal "dataset", origin["object_type"]
        assert origin["object_id"], "origin.object_id should be present"
        assert origin["id"], "origin.id (record id) should be present"
        assert origin["_xact_id"], "origin._xact_id should be present"
      end

      # Verify experiment was linked to dataset via the actual HTTP request
      assert_requested :post, %r{v1/experiment} do |req|
        body = JSON.parse(req.body)
        assert_equal dataset_id, body["dataset_id"],
          "Expected dataset_id in experiment creation payload"
        assert body["dataset_version"],
          "Expected dataset_version in experiment creation payload"
      end
    end
  end

  def test_eval_run_without_dataset_does_not_send_dataset_fields
    # When no dataset is provided, dataset_id and dataset_version should be nil
    VCR.use_cassette("eval/run_basic") do
      api = get_integration_test_api

      task = ->(input:) { input.upcase }
      scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

      Braintrust::Eval.run(
        project: "ruby-sdk-test",
        experiment: "test-ruby-sdk-basic",
        cases: [{input: "hello", expected: "HELLO"}],
        task: task,
        scorers: [scorer],
        state: api.state,
        tracer_provider: @rig.tracer_provider,
        quiet: true
      )

      # Verify experiment creation did not include dataset fields
      assert_requested :post, /v1\/experiment/ do |req|
        body = JSON.parse(req.body)
        assert_nil body["dataset_id"],
          "Expected no dataset_id when no dataset provided"
        assert_nil body["dataset_version"],
          "Expected no dataset_version when no dataset provided"
      end
    end
  end

  # ============================================
  # Dataset::ID integration tests
  # ============================================

  # Test Dataset::ID: resolve dataset by UUID through Eval.run
  def test_eval_run_with_dataset_id_struct
    VCR.use_cassette("eval/dataset_id_struct") do
      api = get_integration_test_api

      project_name = "ruby-sdk-test"
      uid = SecureRandom.hex(4)
      dataset_id = nil

      begin
        result = api.datasets.create(
          name: "test-ruby-sdk-dataset-id-struct-#{uid}",
          project_name: project_name
        )
        dataset_id = result["dataset"]["id"]

        api.datasets.insert(
          id: dataset_id,
          events: [
            {input: "alpha", expected: "ALPHA"},
            {input: "beta", expected: "BETA"}
          ]
        )

        task = ->(input:) { input.upcase }
        scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

        eval_result = Braintrust::Eval.run(
          project: project_name,
          experiment: "test-ruby-sdk-exp-dataset-id-struct-#{uid}",
          dataset: Braintrust::Dataset::ID.new(id: dataset_id),
          task: task,
          scorers: [scorer],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert eval_result.success?
        assert_equal [], eval_result.errors
        assert_equal [1.0, 1.0], eval_result.scores["exact"]
      ensure
        api.datasets.delete(id: dataset_id) if dataset_id
      end
    end
  end

  # Test Dataset::ID: experiment is linked to the dataset
  def test_eval_run_with_dataset_id_struct_links_experiment
    VCR.use_cassette("eval/dataset_id_struct_links") do
      api = get_integration_test_api

      project_name = "ruby-sdk-test"
      uid = SecureRandom.hex(4)
      dataset_id = nil

      begin
        result = api.datasets.create(
          name: "test-ruby-sdk-dataset-id-struct-links-#{uid}",
          project_name: project_name
        )
        dataset_id = result["dataset"]["id"]

        api.datasets.insert(
          id: dataset_id,
          events: [{input: "hello", expected: "HELLO"}]
        )

        task = ->(input:) { input.upcase }
        scorer = Braintrust::Scorer.new("exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

        Braintrust::Eval.run(
          project: project_name,
          experiment: "test-ruby-sdk-exp-dataset-id-struct-links-#{uid}",
          dataset: Braintrust::Dataset::ID.new(id: dataset_id),
          task: task,
          scorers: [scorer],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        # Verify experiment creation included dataset fields
        assert_requested :post, %r{v1/experiment} do |req|
          body = JSON.parse(req.body)
          assert_equal dataset_id, body["dataset_id"],
            "Expected dataset_id in experiment creation payload"
          assert body["dataset_version"],
            "Expected dataset_version in experiment creation payload"
        end
      ensure
        api.datasets.delete(id: dataset_id) if dataset_id
      end
    end
  end

  # ============================================
  # Scorer::ID integration tests
  # ============================================

  # Test Scorer::ID: resolve remote scorer by function UUID through Eval.run
  def test_eval_run_with_scorer_id
    VCR.use_cassette("eval/scorer_id") do
      api = get_integration_test_api

      project_name = "ruby-sdk-test"
      uid = SecureRandom.hex(4)
      function_id = nil

      begin
        # Create a deterministic code scorer function
        created = api.functions.create(
          project_name: project_name,
          slug: "test-ruby-sdk-scorer-id-eval-#{uid}",
          function_data: {
            type: "code",
            data: {
              type: "inline",
              runtime_context: {runtime: "node", version: "18"},
              code: "function handler({ output, expected }) { return { score: output === expected ? 1.0 : 0.0 }; }"
            }
          }
        )
        function_id = created["id"]

        task = ->(input:) { input.upcase }

        eval_result = Braintrust::Eval.run(
          project: project_name,
          experiment: "test-ruby-sdk-exp-scorer-id-#{uid}",
          cases: [
            {input: "hello", expected: "HELLO"},
            {input: "world", expected: "WORLD"}
          ],
          task: task,
          scorers: [Braintrust::Scorer::ID.new(function_id: function_id)],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert_instance_of Braintrust::Eval::Result, eval_result
        assert_equal 0, eval_result.errors.length, "Remote scorer should not error: #{eval_result.errors}"
        assert eval_result.duration > 0
      ensure
        api.functions.delete(id: function_id) if function_id
      end
    end
  end

  # Test Scorer::ID: mixed local + remote scorers
  def test_eval_run_with_scorer_id_and_local_scorers
    VCR.use_cassette("eval/scorer_id_mixed") do
      api = get_integration_test_api

      project_name = "ruby-sdk-test"
      uid = SecureRandom.hex(4)
      function_id = nil

      begin
        # Create a deterministic code scorer
        created = api.functions.create(
          project_name: project_name,
          slug: "test-ruby-sdk-scorer-id-mixed-#{uid}",
          function_data: {
            type: "code",
            data: {
              type: "inline",
              runtime_context: {runtime: "node", version: "18"},
              code: "function handler({ output, expected }) { return { score: output === expected ? 1.0 : 0.0 }; }"
            }
          }
        )
        function_id = created["id"]

        task = ->(input:) { input.upcase }
        local_scorer = Braintrust::Scorer.new("local_exact") { |expected:, output:| (output == expected) ? 1.0 : 0.0 }

        eval_result = Braintrust::Eval.run(
          project: project_name,
          experiment: "test-ruby-sdk-exp-scorer-id-mixed-#{uid}",
          cases: [{input: "hello", expected: "HELLO"}],
          task: task,
          scorers: [
            local_scorer,
            Braintrust::Scorer::ID.new(function_id: function_id)
          ],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert eval_result.success?
        assert eval_result.scores.key?("local_exact"), "Should have local scorer results"
        assert_equal [1.0], eval_result.scores["local_exact"]
      ensure
        api.functions.delete(id: function_id) if function_id
      end
    end
  end

  # ============================================
  # Combined Dataset::ID + Scorer::ID integration
  # ============================================

  # Test Dataset::ID + Scorer::ID together: full remote eval path
  def test_eval_run_with_dataset_id_and_scorer_id
    VCR.use_cassette("eval/dataset_id_and_scorer_id") do
      api = get_integration_test_api

      project_name = "ruby-sdk-test"
      uid = SecureRandom.hex(4)
      dataset_id = nil
      function_id = nil

      begin
        # Create dataset
        ds_result = api.datasets.create(
          name: "test-ruby-sdk-ds-combined-#{uid}",
          project_name: project_name
        )
        dataset_id = ds_result["dataset"]["id"]

        api.datasets.insert(
          id: dataset_id,
          events: [
            {input: "foo", expected: "FOO"},
            {input: "bar", expected: "BAR"}
          ]
        )

        # Create remote scorer
        fn_result = api.functions.create(
          project_name: project_name,
          slug: "test-ruby-sdk-scorer-combined-#{uid}",
          function_data: {
            type: "code",
            data: {
              type: "inline",
              runtime_context: {runtime: "node", version: "18"},
              code: "function handler({ output, expected }) { return { score: output === expected ? 1.0 : 0.0 }; }"
            }
          }
        )
        function_id = fn_result["id"]

        task = ->(input:) { input.upcase }

        eval_result = Braintrust::Eval.run(
          project: project_name,
          experiment: "test-ruby-sdk-exp-combined-#{uid}",
          dataset: Braintrust::Dataset::ID.new(id: dataset_id),
          task: task,
          scorers: [Braintrust::Scorer::ID.new(function_id: function_id)],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert eval_result.success?
        assert_equal [], eval_result.errors
        assert eval_result.duration > 0

        # Verify experiment was linked to dataset
        assert_requested :post, %r{v1/experiment} do |req|
          body = JSON.parse(req.body)
          assert_equal dataset_id, body["dataset_id"]
        end
      ensure
        api.datasets.delete(id: dataset_id) if dataset_id
        api.functions.delete(id: function_id) if function_id
      end
    end
  end

  # ============================================
  # String scorer slug tests
  # ============================================

  def test_eval_run_with_string_scorer_without_project_raises
    task = ->(input:) { input.upcase }

    error = assert_raises(ArgumentError) do
      Braintrust::Eval.run(
        cases: [{input: "hello", expected: "HELLO"}],
        task: task,
        scorers: ["my-scorer-slug"]
      )
    end

    assert_match(/project.*required.*my-scorer-slug/i, error.message)
  end

  def test_eval_run_with_string_scorer_resolves_via_functions_scorer
    VCR.use_cassette("eval/scorer_slug") do
      api = get_integration_test_api

      project_name = "ruby-sdk-test"
      slug = "test-ruby-sdk-scorer-slug-abc12345"
      function_id = nil

      begin
        created = api.functions.create(
          project_name: project_name,
          slug: slug,
          function_data: {
            type: "code",
            data: {
              type: "inline",
              runtime_context: {runtime: "node", version: "18"},
              code: "function handler({ output, expected }) { return { score: output === expected ? 1.0 : 0.0 }; }"
            }
          }
        )
        function_id = created["id"]

        task = ->(input:) { input.upcase }

        eval_result = Braintrust::Eval.run(
          project: project_name,
          experiment: "test-ruby-sdk-exp-scorer-slug-abc12345",
          cases: [
            {input: "hello", expected: "HELLO"},
            {input: "world", expected: "WORLD"}
          ],
          task: task,
          scorers: [slug],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert_instance_of Braintrust::Eval::Result, eval_result
        assert_equal 0, eval_result.errors.length, "String scorer slug should not error: #{eval_result.errors}"
        assert eval_result.duration > 0
      ensure
        api.functions.delete(id: function_id) if function_id
      end
    end
  end

  # ============================================
  # Scorer resolution (Eval.run flow-through tests)
  # ============================================

  def test_eval_run_resolves_scorer_id
    resolved_kwargs = nil
    fake_scorer = Braintrust::Scorer.new("remote") { 1.0 }

    VCR.use_cassette("eval/run_basic") do
      Braintrust::Functions.stub(:scorer, ->(**kw) {
        resolved_kwargs = kw
        fake_scorer
      }) do
        api = get_integration_test_api

        result = Braintrust::Eval.run(
          project: "ruby-sdk-test",
          experiment: "test-ruby-sdk-basic",
          cases: [{input: "hello", expected: "HELLO"}],
          task: ->(input:) { input.upcase },
          scorers: [Braintrust::Scorer::ID.new(function_id: "func-abc", version: "v2")],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert result.success?
        assert_equal "func-abc", resolved_kwargs[:id]
        assert_equal "v2", resolved_kwargs[:version]
      end
    end
  end

  def test_eval_run_resolves_deprecated_scorer_id_alias
    resolved_kwargs = nil
    fake_scorer = Braintrust::Scorer.new("remote") { 1.0 }

    VCR.use_cassette("eval/run_basic") do
      Braintrust::Functions.stub(:scorer, ->(**kw) {
        resolved_kwargs = kw
        fake_scorer
      }) do
        api = get_integration_test_api

        result = Braintrust::Eval.run(
          project: "ruby-sdk-test",
          experiment: "test-ruby-sdk-basic",
          cases: [{input: "hello", expected: "HELLO"}],
          task: ->(input:) { input.upcase },
          scorers: [Braintrust::ScorerId.new(function_id: "func-xyz")],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert result.success?
        assert_equal "func-xyz", resolved_kwargs[:id]
      end
    end
  end

  def test_eval_run_resolves_string_scorer_slug
    resolved_kwargs = nil
    fake_scorer = Braintrust::Scorer.new("remote") { 1.0 }

    VCR.use_cassette("eval/run_basic") do
      Braintrust::Functions.stub(:scorer, ->(**kw) {
        resolved_kwargs = kw
        fake_scorer
      }) do
        api = get_integration_test_api

        Braintrust::Eval.run(
          project: "ruby-sdk-test",
          experiment: "test-ruby-sdk-basic",
          cases: [{input: "hello", expected: "HELLO"}],
          task: ->(input:) { input.upcase },
          scorers: ["my-scorer"],
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert_equal "my-scorer", resolved_kwargs[:slug]
        assert_equal "ruby-sdk-test", resolved_kwargs[:project]
      end
    end
  end

  # ============================================
  # Parameters integration tests
  # ============================================

  def test_eval_run_with_parameters
    VCR.use_cassette("eval/run_with_parameters") do
      api = get_integration_test_api
      experiments = Braintrust::API::Internal::Experiments.new(api.state)
      result = nil

      begin
        # Task uses parameters to transform output
        task = ->(input:, parameters:) {
          suffix = parameters["suffix"] || ""
          input.upcase + suffix
        }

        scorer = Braintrust::Scorer.new("exact") do |expected:, output:|
          (output == expected) ? 1.0 : 0.0
        end

        result = Braintrust::Eval.run(
          project: "ruby-sdk-test",
          experiment: "test-ruby-sdk-parameters",
          cases: [
            {input: "hello", expected: "HELLO!"},
            {input: "world", expected: "WORLD!"}
          ],
          task: task,
          scorers: [scorer],
          parameters: {"suffix" => "!"},
          state: api.state,
          tracer_provider: @rig.tracer_provider,
          quiet: true
        )

        assert result.success?
        assert_equal [], result.errors
        assert_equal [1.0, 1.0], result.scores["exact"]
      ensure
        experiments.delete(id: result.experiment_id) if result&.experiment_id
      end
    end
  end

  # ============================================
  # Classifier validation tests
  # ============================================

  def test_eval_run_requires_at_least_scorers_or_classifiers
    error = assert_raises(ArgumentError) do
      Braintrust::Eval.run(
        cases: [{input: "hello"}],
        task: ->(input:) { input }
      )
    end
    assert_match(/at least one of scorers or classifiers is required/i, error.message)
  end

  def test_eval_run_requires_at_least_scorers_or_classifiers_when_empty_arrays
    error = assert_raises(ArgumentError) do
      Braintrust::Eval.run(
        cases: [{input: "hello"}],
        task: ->(input:) { input },
        scorers: [],
        classifiers: []
      )
    end
    assert_match(/at least one of scorers or classifiers is required/i, error.message)
  end

  def test_eval_run_with_classifiers_only_no_scorers
    rig = setup_otel_test_rig

    result = run_test_eval(
      experiment_id: "exp-123",
      experiment_name: "classifier-only",
      project_id: "proj-456",
      project_name: "test-project",
      cases: [{input: "hello"}],
      task: ->(input:) { input },
      classifiers: [
        Braintrust::Classifier.new("category") { |**| {name: "category", id: "greeting"} }
      ],
      state: rig.state,
      tracer_provider: rig.tracer_provider
    )

    assert result.success?
    assert_equal({}, result.scores)
    assert_equal({"category" => [{id: "greeting"}]}, result.classifications)
  end
end
