# frozen_string_literal: true

module Bivrotha
  # Incremental server-sent-events parser: feed raw chunks, get {"event", "id", "data"} hashes.
  class SSE
    def initialize
      @buf = +""
      reset
    end

    def feed(chunk)
      @buf << chunk
      out = []
      while (i = @buf.index("\n"))
        line = @buf.slice!(0, i + 1).chomp.delete_suffix("\r")
        if line.empty?
          out << { "event" => @event, "id" => @id, "data" => @data.join("\n") } unless @data.empty?
          reset
        elsif !line.start_with?(":")
          k, v = line.split(":", 2)
          v = v.to_s.delete_prefix(" ")
          case k
          when "event" then @event = v
          when "id" then @id = v
          when "data" then @data << v
          end
        end
      end
      out
    end

    private

    def reset
      @event = "message"
      @id = ""
      @data = []
    end
  end
end
