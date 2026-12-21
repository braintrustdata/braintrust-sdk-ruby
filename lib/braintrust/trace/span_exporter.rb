# frozen_string_literal: true

require "opentelemetry/exporter/otlp"
require_relative "../internal/http"
require_relative "../state"
require_relative "span_origin"
require_relative "span_customization"

module Braintrust
  module Trace
    # Custom OTLP exporter for the Braintrust backend. On export it:
    # - stamps span origin provenance onto each SpanData (via the prepended SpanOrigin behavior)
    # - runs optional customizers (via the prepended SpanCustomization behavior)
    # - groups spans by braintrust.parent and sets the x-bt-parent header per group,
    #   so the backend routes them to the correct experiment/project
    #
    # Thread safety: BatchSpanProcessor serializes export() calls via its
    # @export_mutex, so @headers mutation here is safe.
    class SpanExporter < OpenTelemetry::Exporter::OTLP::Exporter
      # The last prepended runs first: origin, then customization, then export below.
      prepend SpanCustomization
      prepend SpanOrigin

      PARENT_ATTR_KEY = SpanProcessor::PARENT_ATTR_KEY
      PARENT_HEADER = "x-bt-parent"

      SUCCESS = OpenTelemetry::SDK::Trace::Export::SUCCESS
      FAILURE = OpenTelemetry::SDK::Trace::Export::FAILURE

      def initialize(endpoint:, api_key:)
        raise State::MissingAPIKeyError, "api_key is required" if api_key.nil? || api_key.empty?

        # The OTLP exporter appends its own product identification.
        headers = Internal::Http::USER_AGENT_HEADERS.merge("Authorization" => "Bearer #{api_key}")
        super(endpoint: endpoint, headers: headers)
      end

      def export(span_data, timeout: nil)
        failed = false
        span_data.group_by { |sd| sd.attributes&.[](PARENT_ATTR_KEY) }.each do |parent_value, spans|
          @headers[PARENT_HEADER] = parent_value if parent_value
          failed = true unless super(spans, timeout: timeout) == SUCCESS
        ensure
          @headers.delete(PARENT_HEADER)
        end
        failed ? FAILURE : SUCCESS
      end
    end
  end
end
