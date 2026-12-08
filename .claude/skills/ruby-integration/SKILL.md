---
name: ruby-integration
description: Add a new LLM provider or agent framework integration to the Ruby SDK (lib/braintrust/contrib). Use when adding support for OpenAI-like providers, Anthropic-like providers, or agent frameworks. Covers the generator, appraisals, VCR cassettes, examples, and what the tests must cover.
---

# Writing Ruby SDK Integrations

An integration is done when:

- every library method that calls an LLM or AI service is traced, with the test coverage below;
- tests pass under each of the gem's appraisals, including `<gem>-uninstalled`;
- `bundle exec rake lint` passes;
- the customer and internal examples run and print a permalink to the expected trace.

CI runs `rake ci` (lint + every appraisal) on Ruby 3.2, 3.3, 3.4 and 4.0, on Ubuntu and macOS.

## Start from the generator

```bash
rake contrib:generate NAME=your_provider AUTO_REGISTER=true   # see CONTRIBUTING.md for GEM_NAMES, MIN_VERSION, ...
```

This creates `lib/braintrust/contrib/<name>/{integration,patcher}.rb` and their tests from `templates/contrib/`, and registers the integration in `lib/braintrust/contrib.rb`. "Adding new integrations for AI Libraries" in `CONTRIBUTING.md` explains each piece. Users enable it with `Braintrust.instrument!(:<name>)` (all clients) or `Braintrust.instrument!(:<name>, target: client)` (one client).

Reference integrations, to match their structure (one instrumentation module per API surface under `instrumentation/`, shared helpers in `common.rb`):

- **OpenAI** `lib/braintrust/contrib/openai/`: class- and instance-level patching, and streaming that attaches tracing state to the returned stream with `Contrib::Context` so the span is created as the stream is consumed.
- **Anthropic** `lib/braintrust/contrib/anthropic/`: Anthropic-style token accounting, beta APIs.
- **RubyLLM** `lib/braintrust/contrib/ruby_llm/`: a library that wraps several providers.

Tests are under `test/braintrust/contrib/<name>/`. Provider integrations have an `integration_helper.rb` with `skip_unless_<gem>!`, plus a cassette helper when cassettes are versioned (anthropic, ruby_llm).

## What to trace

Read the library's docs and source to find every method that calls an LLM, not only the obvious one; calls through an untraced method silently disappear from users' logs.

Libraries that wrap several providers (e.g. ruby_llm) should be tested with each provider they support. Their traces should match the direct provider integration (tools format, token metrics, output structure), so users see the same shape whichever library they call. Compare them side by side with `BRAINTRUST_ENABLE_TRACE_CONSOLE_LOG=true`.

Instrumentation must not change the library's behavior: return the original response, re-raise exceptions after recording them on the span, and pass every stream chunk through. A stream span must finish when the consumer stops early or the stream raises; otherwise the span is lost.

## Token metrics

Normalize usage to the metric names the other Braintrust SDKs use:

- `prompt_tokens`, `completion_tokens`, `tokens` (total)
- `prompt_cached_tokens`, `prompt_cache_creation_tokens` (if the provider reports cache use)
- `completion_reasoning_tokens` (if the provider reports reasoning)

For OpenAI-shaped usage, reuse `Support::OpenAI.parse_usage_tokens` (`lib/braintrust/contrib/support/openai.rb`). Anthropic adds cache tokens into `prompt_tokens` to match the TypeScript and Python SDKs (`lib/braintrust/contrib/anthropic/instrumentation/common.rb`).

## Appraisals

Optional gems are not in the main Gemfile, so the integration's tests skip until an appraisal installs the gem. Set this up before writing tests.

Add the gem to `OPTIONAL_GEMS` in `Appraisals`: the oldest supported version, recent versions with API changes customers are likely to use, and `latest`. The `<gem>-uninstalled` appraisal is generated automatically. Then regenerate the committed gemfiles:

```bash
bundle exec appraisal generate
bundle exec appraisal install
bundle exec appraisal list
```

Also add the integration to the `test:contrib` list and `appraisal_for` in `Rakefile` (and the `example` task in `mise.toml`), which map integrations to appraisals.

## Test coverage (LLM providers)

1. Non-streaming requests (input, output, metadata, metrics)
2. Streaming requests (full consumption)
3. Early stream termination (partial consumption)
4. Errors (exception recorded on the span and re-raised)
5. Every feature the provider supports: tool/function calling, images/vision, system messages, multi-turn history, and any provider-specific features
6. Token usage edge cases (cached, reasoning tokens)
7. Each API endpoint the integration traces
8. The library's return values and behavior are unchanged
9. The SDK loads and works without the gem (`<gem>-uninstalled`)

## VCR cassettes

Record cassettes as you write tests; recording needs real API keys in `.env` (add new keys to `.env.example`):

```bash
VCR_MODE=all bundle exec appraisal <appraisal> rake test           # Re-record all
VCR_MODE=new_episodes bundle exec appraisal <appraisal> rake test  # Record new only
VCR_OFF=true bundle exec appraisal <appraisal> rake test           # Skip VCR
```

If the gem's wire format changes between supported versions, keep a cassette folder per version and look cassettes up with a helper like `anthropic_cassette`; see "Cassettes for different integration versions" in `CONTRIBUTING.md`.

`rake test` ignores `TEST=`; run one file with `bundle exec appraisal <appraisal> ruby -Ilib:test <file>`.

## Examples

Write two examples:

- **Customer** (`examples/contrib/<name>/basic.rb`): concise setup and basic usage.
- **Internal** (`examples/internal/contrib/<name>/`): exercises every library feature.

Follow `examples/contrib/openai/basic.rb`: nest API calls under a manual root span, use consistent span and project names, and print `Braintrust::Trace.permalink(root_span)` at the end. Run one with `rake example[path]`.

## Checking traces

- `BRAINTRUST_ENABLE_TRACE_CONSOLE_LOG=true` prints spans locally, to check hierarchy, attributes, and parent/child relationships.
- If the Braintrust MCP server is configured (`scripts/claude-docker.sh` sets it up), query the logged spans to check `input`, `output`, `metadata`, `metrics`, and `span_attributes` as they reached Braintrust.
