---
name: fix-integration-bug
description: Fix a bug in an existing Ruby SDK integration (lib/braintrust/contrib). Covers reproducing it under the right appraisal, adding a failing test, and checking every supported gem version.
---

# Fixing Integration Bugs

The fix is done when a test that failed before the fix passes under every appraisal for the integration's gem (e.g. `anthropic-min`, `anthropic-1-11`, `anthropic-2-0`, `anthropic`, `anthropic-uninstalled`), and `bundle exec rake lint` passes. CI runs every appraisal, so a fix that only works on the latest gem version will fail there.

## Where things live

Replace `<name>` with the integration (`openai`, `ruby_openai`, `anthropic`, `ruby_llm`, `roast`):

- Integration: `lib/braintrust/contrib/<name>/` (`instrumentation/` holds the wrapped methods)
- Tests: `test/braintrust/contrib/<name>/`
- Examples: `examples/contrib/<name>/` (customer), `examples/internal/contrib/<name>/` (every feature; roast has no internal examples)
- VCR cassettes: resolved by the test's cassette helper, e.g. `anthropic_cassette("basic_message")` in `integration_helper.rb`. Gems whose wire format changed between versions keep a folder per version under `test/fixtures/vcr_cassettes/contrib/<gem>/`; see `CONTRIBUTING.md`.

## Reproducing

Console logging prints the spans an integration emits. For roast, run `examples/contrib/roast/basic.rb` instead:

```bash
BRAINTRUST_ENABLE_TRACE_CONSOLE_LOG=true bundle exec appraisal <appraisal> ruby examples/internal/contrib/<name>/basic.rb

# Or a minimal script
BRAINTRUST_ENABLE_TRACE_CONSOLE_LOG=true bundle exec appraisal <appraisal> ruby -e '
  require "braintrust"
  # minimal reproduction code
'
```

If the bug only shows up on some gem versions, run the reproduction under each version's appraisal (`bundle exec appraisal list`).

If the Braintrust MCP server is configured (`scripts/claude-docker.sh` sets it up), you can also query the logged spans to see what reached Braintrust.

## Appraisal commands

```bash
bundle exec appraisal install                    # Install dependencies for all appraisals
bundle exec appraisal <appraisal> rake test      # All tests for one appraisal
bundle exec appraisal <appraisal> ruby -Ilib:test test/braintrust/contrib/<name>/integration_test.rb  # One file (rake test ignores TEST=)
bundle exec appraisal <appraisal> rake test[12345]  # Reproduce a CI failure with its seed
bundle exec appraisal rake test                  # Every appraisal
VCR_MODE=all bundle exec appraisal <appraisal> rake test  # Re-record cassettes (needs real API keys in .env)
```

## Examples

If the bug is in a code path the internal examples don't exercise, add a case to `examples/internal/contrib/<name>/`. Follow the existing examples: nest calls under the root span and print the permalink. `rake example[path]` runs one with the right appraisal.
