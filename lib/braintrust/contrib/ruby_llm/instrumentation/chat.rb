# frozen_string_literal: true

require "opentelemetry/sdk"
require "json"

require_relative "common"
require_relative "../../support/otel"
require_relative "../../../internal/encoding"
require_relative "../../../internal/time"

module Braintrust
  module Contrib
    module RubyLLM
      module Instrumentation
        # Chat instrumentation for RubyLLM.
        # Wraps the method that makes one chat request, and execute_tool(), to create spans.
        module Chat
          def self.included(base)
            # Guard against double-wrapping
            return if applied?(base)

            base.prepend(InstanceMethods)
            base.prepend(base.public_method_defined?(:generate) ? GenerateTracing : CompleteTracing)
          end

          def self.applied?(base)
            base.ancestors.include?(InstanceMethods)
          end

          # ruby_llm 1.x: each complete() call makes one request, and recursive calls from
          # tool execution create nested spans.
          module CompleteTracing
            def complete(&block)
              return block ? super : super() unless tracing_enabled?

              trace_chat_request(block) { |wrapper| super(&wrapper) }
            end
          end

          # ruby_llm 2.x: complete() loops over step(), which calls generate() once per
          # request, so each generate() call gets its own span. complete() gets a parent
          # span so a turn's chat and tool spans share one trace when the caller has no span.
          module GenerateTracing
            def generate(&block)
              return block ? super : super() unless tracing_enabled?

              trace_chat_request(block) { |wrapper| super(&wrapper) }
            end

            def complete(&block)
              return block ? super : super() unless tracing_enabled?

              tracer = Braintrust::Contrib.tracer_for(self)

              tracer.in_span("ruby_llm.complete") do |span|
                Support::OTel.set_json_attr(span, "braintrust.span_attributes", {type: "task"})
                input_messages = build_input_messages
                Support::OTel.set_json_attr(span, "braintrust.input_json", input_messages) if input_messages.any?

                response = block ? super : super()

                # No metrics here: each request's tokens live on its ruby_llm.chat child span.
                Support::OTel.set_json_attr(span, "braintrust.output_json", [format_message_for_input(response)]) if response
                response
              end
            end
          end

          module InstanceMethods
            private

            # Traces one chat request. Yields the streaming wrapper block, or nil when not
            # streaming, for the caller to pass to super.
            def trace_chat_request(block)
              tracer = Braintrust::Contrib.tracer_for(self)

              tracer.in_span("ruby_llm.chat") do |span|
                if block
                  handle_streaming_complete(span, block) { |&wrapper| yield wrapper }
                else
                  handle_non_streaming_complete(span) { yield nil }
                end
              end
            end

            # Wrap execute_tool() to trace tool executions.
            # This is a private method in RubyLLM - wrapping it avoids
            # conflicting with user-registered on_tool_call/on_tool_result callbacks.
            def execute_tool(tool_call)
              return super unless tracing_enabled?

              tracer = Braintrust::Contrib.tracer_for(self)

              tracer.in_span("ruby_llm.tool.#{tool_call.name}") do |span|
                Support::OTel.set_json_attr(span, "braintrust.span_attributes", {type: "tool"})
                span.set_attribute("tool.name", tool_call.name)
                span.set_attribute("tool.call_id", tool_call.id)

                Support::OTel.set_json_attr(span, "braintrust.input_json", {
                  "name" => tool_call.name,
                  "arguments" => tool_call.arguments
                })

                result = super

                Support::OTel.set_json_attr(span, "braintrust.output_json", result)
                result
              end
            end

            # DEPRECATED: Support legacy unwrap()
            # Checks Context for enabled: false on instance or class.
            # This will be removed in a future version.
            def tracing_enabled?
              ctx = Braintrust::Contrib.context_for(self)
              class_ctx = Braintrust::Contrib.context_for(self.class)
              ctx&.[](:enabled) != false && class_ctx&.[](:enabled) != false
            end

            # Handle streaming complete request with tracing.
            # Calls the provided block with a wrapper that aggregates chunks.
            # @param span [OpenTelemetry::Trace::Span] the span to record to
            # @param user_block [Proc] the streaming block from user
            # @param super_caller [Proc] block that calls super(&wrapper)
            def handle_streaming_complete(span, user_block, &super_caller)
              aggregated_chunks = []
              metadata = extract_metadata(stream: true)
              input_messages = build_input_messages
              start_time = Braintrust::Internal::Time.measure
              time_to_first_token = nil

              Support::OTel.set_json_attr(span, "braintrust.input_json", input_messages) if input_messages.any?
              Support::OTel.set_json_attr(span, "braintrust.metadata", metadata)

              existing_messages = {}.compare_by_identity
              messages&.each { |m| existing_messages[m] = true } if respond_to?(:messages)

              # Wrapper block that RubyLLM calls once per chunk.
              # Aggregates chunks for span recording and forwards to user's block.
              wrapper = proc do |chunk|
                time_to_first_token ||= Braintrust::Internal::Time.measure(start_time)
                aggregated_chunks << chunk
                user_block.call(chunk)
              end

              begin
                result = super_caller.call(&wrapper)

                capture_streaming_output(
                  span,
                  aggregated_chunks,
                  result,
                  existing_messages: existing_messages,
                  time_to_first_token: time_to_first_token
                )
                result
              rescue => e
                span.record_exception(e)
                span.status = ::OpenTelemetry::Trace::Status.error("RubyLLM error: #{e.message}")
                raise
              end
            end

            # Handle non-streaming complete request with tracing.
            # Calls the provided block to invoke super() and returns the response.
            # @param span [OpenTelemetry::Trace::Span] the span to record to
            # @param super_caller [Proc] block that calls super()
            def handle_non_streaming_complete(span, &super_caller)
              metadata = extract_metadata
              input_messages = build_input_messages
              Support::OTel.set_json_attr(span, "braintrust.input_json", input_messages) if input_messages.any?
              # Capture the request settings before callbacks can change the chat for a later request.
              Support::OTel.set_json_attr(span, "braintrust.metadata", metadata)

              messages_before_count = messages&.length || 0

              begin
                response = nil
                time_to_first_token = Braintrust::Internal::Time.measure do
                  response = super_caller.call
                end

                # RubyLLM 2.x generate returns the response for this request. In 1.x,
                # complete can return a later tool-loop response.
                if respond_to?(:generate)
                  # RubyLLM 2.0 exposes the serving model as Message#model.
                  response_model_id = if response.respond_to?(:model_id)
                    response.model_id
                  elsif response.respond_to?(:model)
                    response.model
                  end
                  if response_model_id
                    Support::OTel.set_json_attr(span, "braintrust.metadata", metadata.merge("model" => response_model_id))
                  end
                end

                capture_non_streaming_output(span, response, messages_before_count, time_to_first_token)

                response
              rescue => e
                span.record_exception(e)
                span.status = ::OpenTelemetry::Trace::Status.error("RubyLLM error: #{e.message}")
                raise
              end
            end

            # Extract metadata from chat instance (provider, model, tools, stream flag)
            def extract_metadata(stream: false)
              metadata = {"provider" => "ruby_llm"}
              metadata["stream"] = true if stream

              # Extract model
              if respond_to?(:model) && model
                model_id = model.respond_to?(:id) ? model.id : model.to_s
                metadata["model"] = model_id
              end

              # Extract tools (only for non-streaming)
              if !stream && respond_to?(:tools) && tools&.any?
                metadata["tools"] = extract_tools_metadata
              end

              metadata
            end

            # Extract tools metadata from chat instance
            def extract_tools_metadata
              provider = instance_variable_get(:@provider) if instance_variable_defined?(:@provider)

              tools.map do |_name, tool|
                format_tool_schema(tool, provider)
              end
            end

            # Format a tool into OpenAI-compatible schema
            def format_tool_schema(tool, provider)
              tool_schema = nil

              # Use provider-specific tool_for method if available
              if provider
                begin
                  tool_schema = if provider.is_a?(::RubyLLM::Providers::OpenAI)
                    ::RubyLLM::Providers::OpenAI::Tools.tool_for(tool)
                  elsif defined?(::RubyLLM::Providers::Anthropic) && provider.is_a?(::RubyLLM::Providers::Anthropic)
                    ::RubyLLM::Providers::Anthropic::Tools.tool_for(tool)
                  elsif tool_params_schema(tool)
                    build_basic_tool_schema(tool)
                  else
                    build_minimal_tool_schema(tool)
                  end
                rescue NameError, ArgumentError => e
                  Braintrust::Log.debug("Failed to extract tool schema using provider-specific method: #{e.class.name}: #{e.message}")
                  tool_schema = tool_params_schema(tool) ? build_basic_tool_schema(tool) : build_minimal_tool_schema(tool)
                end
              else
                tool_schema = tool_params_schema(tool) ? build_basic_tool_schema(tool) : build_minimal_tool_schema(tool)
              end

              # Strip RubyLLM-specific fields to match native OpenAI format. Build copies: the
              # parameters hash is the tool's cached schema, which RubyLLM sends to the provider.
              function_key = tool_schema&.key?(:function) ? :function : "function"
              function = tool_schema && tool_schema[function_key]
              return tool_schema unless function

              params_key = function.key?(:parameters) ? :parameters : "parameters"
              tool_params = function[params_key]
              return tool_schema unless tool_params.is_a?(Hash)

              stripped = tool_params.reject { |key, _| %w[strict additionalProperties].include?(key.to_s) }
              tool_schema.merge(function_key => function.merge(params_key => stripped))
            end

            # A tool's JSON Schema, across ruby_llm versions.
            # 1.x exposes it as params_schema; 2.0 renamed it to parameters_schema.
            # @param tool [Object] the RubyLLM tool
            # @return [Hash, nil] the schema, or nil when the tool declares none
            def tool_params_schema(tool)
              %i[params_schema parameters_schema].each do |name|
                next unless tool.respond_to?(name)
                schema = tool.public_send(name)
                return schema if schema
              end
              nil
            end

            # Build a basic tool schema with parameters
            def build_basic_tool_schema(tool)
              {
                "type" => "function",
                "function" => {
                  "name" => tool.name.to_s,
                  "description" => tool.description,
                  "parameters" => tool_params_schema(tool)
                }
              }
            end

            # Build a minimal tool schema without parameters
            def build_minimal_tool_schema(tool)
              {
                "type" => "function",
                "function" => {
                  "name" => tool.name.to_s,
                  "description" => tool.description,
                  "parameters" => {}
                }
              }
            end

            # Build input messages array from chat history
            def build_input_messages
              return [] unless respond_to?(:messages) && messages&.any?

              messages.map { |m| format_message_for_input(m) }
            end

            # Format a RubyLLM message to OpenAI-compatible format
            def format_message_for_input(msg)
              formatted = {"role" => msg.role.to_s}

              # Handle content
              if msg.respond_to?(:content) && msg.content
                raw_content = msg.content
                attachments = extract_attachments(msg)

                # Include attachments alongside the text when present (issue #71)
                formatted["content"] = if attachments.any?
                  format_multipart_content(content_text(raw_content), attachments)
                else
                  format_simple_content(raw_content, msg.role.to_s)
                end
              end

              # Handle tool_calls for assistant messages
              if msg.respond_to?(:tool_calls) && msg.tool_calls&.any?
                formatted["tool_calls"] = format_tool_calls(msg.tool_calls)
                formatted["content"] = nil
              end

              # Handle tool_call_id for tool result messages
              if msg.respond_to?(:tool_call_id) && msg.tool_call_id
                formatted["tool_call_id"] = msg.tool_call_id
              end

              formatted
            end

            # Collect a message's attachments.
            #
            # ruby_llm 1.x wraps text and attachments in a Content object hanging off
            # the message; 2.0 removed Content, leaving content a plain String and
            # exposing attachments on the message itself. Support both.
            #
            # @param msg [Object] the RubyLLM message
            # @return [Array] the message's attachments, empty when there are none
            def extract_attachments(msg)
              content = msg.content if msg.respond_to?(:content)
              if content.respond_to?(:attachments)
                from_content = Array(content.attachments)
                return from_content if from_content.any?
              end

              msg.respond_to?(:attachments) ? Array(msg.attachments) : []
            end

            # Extract the plain text of a message's content.
            # @param raw_content [Object] String, or a 1.x Content object
            # @return [Object] the text
            def content_text(raw_content)
              raw_content.respond_to?(:text) ? raw_content.text : raw_content
            end

            # Format multipart content with text and attachments
            # @param text [Object] the message text
            # @param attachments [Array] the message's attachments
            # @return [Array<Hash>] array of content parts
            def format_multipart_content(text, attachments)
              content_parts = []

              # Add text part
              content_parts << {"type" => "text", "text" => text} if text

              # Add attachment parts (convert to Braintrust format)
              attachments.each do |attachment|
                content_parts << format_attachment_for_input(attachment)
              end

              content_parts
            end

            # Format simple text content
            # @param raw_content [Object] String or Content object with text
            # @param role [String] the message role
            # @return [String] formatted text content
            def format_simple_content(raw_content, role)
              content = raw_content
              content = content.text if content.respond_to?(:text)

              # Convert Ruby hash string to JSON for tool results
              if role == "tool" && content.is_a?(String) && content.start_with?("{:")
                begin
                  content = content.gsub(/(?<=\{|, ):(\w+)=>/, '"\1":').gsub("=>", ":")
                rescue
                  # Keep original if conversion fails
                end
              end

              content
            end

            # Format a RubyLLM attachment to OpenAI-compatible format
            # @param attachment [Object] the RubyLLM attachment
            # @return [Hash] OpenAI image_url format for consistency with other integrations
            def format_attachment_for_input(attachment)
              # RubyLLM Attachment has: source (Pathname), filename, mime_type
              if attachment.respond_to?(:source) && attachment.source
                begin
                  data = File.binread(attachment.source.to_s)
                  encoded = Braintrust::Internal::Encoding::Base64.strict_encode64(data)
                  mime_type = attachment.respond_to?(:mime_type) ? attachment.mime_type : "application/octet-stream"

                  # Use OpenAI's image_url format for consistency
                  {
                    "type" => "image_url",
                    "image_url" => {
                      "url" => "data:#{mime_type};base64,#{encoded}"
                    }
                  }
                rescue => e
                  Braintrust::Log.debug("Failed to read attachment file: #{e.message}")
                  # Return a placeholder if we can't read the file
                  {"type" => "text", "text" => "[attachment: #{attachment.respond_to?(:filename) ? attachment.filename : "unknown"}]"}
                end
              elsif attachment.respond_to?(:to_h)
                # Try to use attachment's own serialization
                attachment.to_h
              else
                {"type" => "text", "text" => "[attachment]"}
              end
            end

            # Format tool calls into OpenAI format
            def format_tool_calls(tool_calls)
              # Both the pre-2.2 Hash and ToolCall::Collection expose values.
              tool_calls.values.map do |tc|
                args_string = format_tool_call_arguments(tc)

                {
                  "id" => tc.id,
                  "type" => "function",
                  "function" => {
                    "name" => tc.name,
                    "arguments" => args_string
                  }
                }
              end
            end

            def format_tool_call_arguments(tc)
              return tc.malformed_arguments.to_s if tc.respond_to?(:malformed_arguments?) && tc.malformed_arguments?

              args = tc.arguments
              return args if args.is_a?(String)

              JSON.generate(args)
            rescue JSON::GeneratorError
              args.to_s
            end

            # Capture streaming output and metrics
            def capture_streaming_output(span, aggregated_chunks, result, existing_messages:, time_to_first_token:)
              return if aggregated_chunks.empty? && result.nil?

              tool_call_msg = find_streamed_tool_call_message(result, existing_messages)
              output_msg = tool_call_msg || result
              content = extract_message_content(output_msg)
              if content.nil? && (tool_call_msg.nil? || tool_call_msg.equal?(result))
                content = extract_chunks_content(aggregated_chunks)
              end

              message = {
                "role" => "assistant",
                "content" => content
              }
              message["tool_calls"] = format_tool_calls(tool_call_msg.tool_calls) if tool_call_msg

              output = [{
                "index" => 0,
                "message" => message,
                "finish_reason" => normalize_finish_reason(output_msg, message.key?("tool_calls"))
              }]
              Support::OTel.set_json_attr(span, "braintrust.output_json", output)

              # Set metrics (token usage + time_to_first_token)
              # RubyLLM stores tokens directly in the response hash, not in a nested usage object
              metrics = Common.message_usage_metrics(output_msg)
              metrics["time_to_first_token"] = time_to_first_token if time_to_first_token
              Support::OTel.set_json_attr(span, "braintrust.metrics", metrics) unless metrics.empty?
            end

            def find_streamed_tool_call_message(result, existing_messages)
              current_messages = respond_to?(:messages) ? messages : nil
              if current_messages
                added = current_messages.find { |m| !existing_messages.key?(m) && assistant_tool_calls?(m) }
                return added if added
              end

              result if assistant_tool_calls?(result)
            end

            def assistant_tool_calls?(msg)
              msg&.role.to_s == "assistant" && msg.respond_to?(:tool_calls) && msg.tool_calls&.any?
            end

            def normalize_finish_reason(msg, has_tool_calls)
              reason = msg.finish_reason if msg.respond_to?(:finish_reason)
              case reason&.to_s
              when nil, ""
                has_tool_calls ? "tool_calls" : "stop"
              when "max_tokens"
                "length"
              else
                reason.to_s
              end
            end

            def extract_chunks_content(aggregated_chunks)
              # Extract text from Content objects if present (issue #71)
              aggregated_content = aggregated_chunks.map { |c|
                content = c.respond_to?(:content) ? c.content : c.to_s
                content = content.text if content.respond_to?(:text)
                content
              }.join
              aggregated_content.empty? ? nil : aggregated_content
            end

            def extract_message_content(msg)
              return nil unless msg.respond_to?(:content) && msg.content

              content = msg.content
              content = content.text if content.respond_to?(:text)
              (content.nil? || (content.respond_to?(:empty?) && content.empty?)) ? nil : content
            end

            # Capture non-streaming output and metrics
            def capture_non_streaming_output(span, response, messages_before_count, time_to_first_token)
              return unless response

              message = {
                "role" => "assistant",
                "content" => nil
              }

              # Add content if it's a simple text response
              # Extract text from Content objects if present (issue #71)
              if response.respond_to?(:content) && response.content && !response.content.empty?
                content = response.content
                content = content.text if content.respond_to?(:text)
                message["content"] = content
              end

              # Check if there are tool calls in the messages history
              if respond_to?(:messages) && messages
                assistant_msg = messages[messages_before_count..]&.find { |m|
                  m.role.to_s == "assistant" && m.respond_to?(:tool_calls) && m.tool_calls&.any?
                }

                if assistant_msg&.tool_calls&.any?
                  message["tool_calls"] = format_tool_calls(assistant_msg.tool_calls)
                  message["content"] = nil
                end
              end

              output = [{
                "index" => 0,
                "message" => message,
                "finish_reason" => message["tool_calls"] ? "tool_calls" : "stop"
              }]

              Support::OTel.set_json_attr(span, "braintrust.output_json", output)

              # Set metrics (token usage + time_to_first_token)
              metrics = Common.message_usage_metrics(response)
              metrics["time_to_first_token"] = time_to_first_token if time_to_first_token
              Support::OTel.set_json_attr(span, "braintrust.metrics", metrics) unless metrics.empty?
            end
          end
        end
      end
    end
  end
end
