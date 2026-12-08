# Braintrust Ruby SDK

Ruby SDK for Braintrust observability (tracing, evals, logging).

## Code Structure

- `lib/braintrust/` - Main SDK code
  - `trace.rb`, `trace/` - Tracing/spans for LLM calls
  - `contrib/` - Integrations for optional gems (openai, anthropic, ruby_llm, ...)
  - `eval.rb`, `eval/` - Evaluation framework
  - `api.rb`, `api/` - API client
  - `state.rb` - Global state management
- `test/` - Tests mirror lib/ structure
- `examples/` - Usage examples

## Commands

```bash
rake              # Run lint + all appraisal tests (CI)
rake test         # Run tests
rake test[12345]  # Run tests with a seed (e.g. to reproduce a CI failure)
rake lint         # StandardRB linter
rake lint:fix     # Auto-fix lint issues
rake -T           # List all tasks
```

`rake test` ignores `TEST=` and always runs the whole suite. To run one file:

```bash
bundle exec ruby -Ilib:test test/braintrust/eval_test.rb
bundle exec appraisal openai ruby -Ilib:test test/braintrust/contrib/openai/integration_test.rb
```

## Testing

When fixing a bug, reproduce it in a failing test before fixing it, so the test proves the fix.

Prefer real code over mocks. VCR records real HTTP interactions and replays them, so tests check real response shapes without API keys:

```bash
rake test                    # Run with VCR cassettes
VCR_MODE=all rake test       # Re-record all cassettes
VCR_MODE=new_episodes rake test  # Record new, keep existing
```

Recording needs real API keys in `.env`. Integration cassettes live in per-gem-version folders; see "Cassettes for different integration versions" in `CONTRIBUTING.md`.

### Appraisals (Optional Dependencies)

The SDK integrates with optional gems (openai, ruby-openai, anthropic, ruby_llm, roast, rails). They are not in the main Gemfile, so their tests skip under plain `rake test`; run them under an appraisal. The LLM provider gems have appraisals for several versions plus an `-uninstalled` one that checks the SDK still works without the gem:

```bash
bundle exec appraisal list                    # Show scenarios
bundle exec appraisal openai rake test        # Test with openai gem
bundle exec appraisal openai-uninstalled rake test  # Test without
```

CI runs `rake ci` (lint + every appraisal) on Ruby 3.2, 3.3, 3.4 and 4.0, on Ubuntu and macOS.

## Linting

Uses StandardRB. Run `rake lint:fix` before committing. The pre-commit hook that `mise install` sets up runs `rake lint` and fails if `Gemfile.lock` is out of sync with the gemspec.
