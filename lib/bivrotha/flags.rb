# frozen_string_literal: true

require "time"

module Bivrotha
  # Flags ruleset v2 evaluation, mirroring engine/crates/experiment and sdk/py/bivrotha/flags.py.
  # Pure: no I/O. sdk/flags-v2-vectors.json pins every SDK to the same answers.
  module Flags
    MASK = (1 << 64) - 1
    RFC3339 = /\A(\d{4})-(\d{2})-(\d{2})[Tt ](\d{2}):(\d{2}):(\d{2})(\.\d+)?(Z|z|[+-]\d{2}:\d{2})\z/

    module_function

    # FNV-1a 64 over salt, flag and subject (each followed by 0xff); top 53 bits as [0, 1).
    def bucket(salt, flag, subject)
      h = 0xcbf29ce484222325
      [salt, flag, subject].each do |part|
        (part.to_s.b.bytes + [0xff]).each { |b| h = ((h ^ b) * 0x100000001b3) & MASK }
      end
      (h >> 11).to_f / (2**53)
    end

    def num?(v) = v.is_a?(Numeric)
    def bool?(v) = v == true || v == false

    def same?(a, b)
      return a.to_f == b.to_f if num?(a) && num?(b)
      return false if num?(a) || num?(b) || bool?(a) != bool?(b)

      a == b
    end

    # RFC 3339 to Unix ms; nil when malformed (the bound is then ignored, like the engine).
    def parse_rfc3339_ms(s)
      m = RFC3339.match(s.to_s)
      return nil unless m

      frac = (m[7] || ".")[1, 3].ljust(3, "0").to_i
      tz = m[8].upcase == "Z" ? "+00:00" : m[8]
      t = Time.new(m[1].to_i, m[2].to_i, m[3].to_i, m[4].to_i, m[5].to_i, m[6].to_i, tz)
      return nil unless t.month == m[2].to_i && t.day == m[3].to_i

      t.to_i * 1000 + frac
    rescue ArgumentError
      nil
    end

    # One targeting condition; a missing attribute only satisfies the negative operators.
    def matches(c, ctx)
      attr, op, want = c["attr"].to_s, c["op"].to_s, c["value"]
      actual = case attr
               when "audience" then Array(ctx["segments"])
               when "environment" then ctx["environment"]
               when "subject" then ctx["subject"] || ""
               else attr.start_with?("trait.") ? (ctx["traits"] || {})[attr[6..]] : nil
               end
      missing = actual.nil?
      return !missing if %w[exists known].include?(op)
      return missing if %w[not_exists unknown].include?(op)

      wants = want.is_a?(Array) ? want : [want]
      any_in = ->(a) { (a.is_a?(Array) ? a : [a]).any? { |x| wants.any? { |w| same?(x, w) } } }
      return missing || !any_in.call(actual) if %w[not_in neq].include?(op)
      return false if missing

      case op
      when "in", "eq" then any_in.call(actual)
      when "gt", "gte", "lt", "lte"
        ok = (num?(actual) && num?(want)) || (actual.is_a?(String) && want.is_a?(String))
        return false unless ok

        o = actual <=> want
        { "gt" => o.positive?, "gte" => o >= 0, "lt" => o.negative?, "lte" => o <= 0 }[op]
      when "contains"
        return want.is_a?(String) && actual.include?(want) if actual.is_a?(String)

        actual.is_a?(Array) && actual.any? { |x| same?(x, want) }
      else false
      end
    end

    # ctx keys (strings): subject, personalization, segments, traits, environment, now (Unix ms).
    # Returns {"variant", "value", "exposure"}; exposure only for a random assignment.
    def evaluate(flag, ctx)
      variants = flag["variants"] || []
      decide = lambda do |key, exposure|
        v = variants.find { |x| x["key"] == key }&.fetch("value", nil)
        { "variant" => key, "value" => v.nil? ? key : v, "exposure" => exposure }
      end
      default = decide.call(flag["default_variant"] || "control", false)
      total = variants.sum { |v| v["weight"] || 0 }
      subject = ctx["subject"].to_s
      return default if !ctx["personalization"] || !flag["enabled"] || total.zero? || subject.empty?

      envs = flag["environments"] || []
      return default if !envs.empty? && !envs.include?(ctx["environment"])

      now = ctx["now"]
      unless now.nil?
        st = parse_rfc3339_ms(flag["start_at"])
        en = parse_rfc3339_ms(flag["end_at"])
        return default if (st && now < st) || (en && now >= en)
      end
      key = flag["key"].to_s
      split = lambda do |pct|
        return default if bucket("rollout", key, subject) * 100 >= pct.to_f.clamp(0.0, 100.0)

        at = bucket("variant", key, subject) * total
        variants.each do |v|
          w = v["weight"] || 0
          return decide.call(v["key"], true) if at < w

          at -= w
        end
        default
      end
      (flag["rules"] || []).each do |r|
        next unless (r["conditions"] || []).all? { |c| matches(c, ctx) }
        return decide.call(r["variant"], false) unless r["variant"].nil?

        return split.call(r["rollout_pct"].nil? ? 100.0 : r["rollout_pct"])
      end
      aud = flag["audience"]
      return default if aud && !aud.empty? && !Array(ctx["segments"]).include?(aud)

      split.call(flag["rollout_pct"].nil? ? 100.0 : flag["rollout_pct"])
    end
  end
end
