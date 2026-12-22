require "digest"

module Bivrotha
  # Identifier helpers (shared vectors: sdk/conformance.d/dx-sdk-helpers.json, run by every SDK).
  module Identifiers
    EMAIL_IN_TEXT = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/
    # A key is secret by its whole segments (camelCase, _, -, .), never by a substring: max_tokens, token_count,
    # tokenizer and passwordless_enabled are not.
    WORDS = %w[password passwd pwd passphrase secret ssn cvv cvc authorization].freeze
    JOINED = %w[apikey accesskey privatekey secretkey cardnumber cardnum accesstoken refreshtoken idtoken authtoken apitoken bearertoken sessiontoken csrftoken].freeze
    module_function

    # Trimmed, lower-cased address; for gmail.com and googlemail.com also without dots and +tag. nil when it is not an address.
    def normalize_email(raw)
      s = raw.to_s.strip.downcase
      at = s.index("@")
      return nil if at.nil? || at < 1 || at != s.rindex("@") || s.match?(/\s/)
      local = s[0...at]
      domain = s[(at + 1)..]
      return nil if !domain.include?(".") || domain.start_with?(".") || domain.end_with?(".")
      if %w[gmail.com googlemail.com].include?(domain)
        local = local.split("+", -1).first.to_s.delete(".")
        domain = "gmail.com"
        return nil if local.empty?
      end
      "#{local}@#{domain}"
    end

    # E.164 (+14155552671) or nil. A number without + or 00 needs default_calling_code (digits, e.g. "44"); its one leading 0 is dropped, except for code 1.
    def normalize_phone(raw, default_calling_code = nil)
      s = raw.to_s.strip
      return nil unless s.match?(/\A\+?[\d\s().-]*\z/)
      digits = s.gsub(/\D/, "")
      if s.start_with?("+")
        # the digits are the full number
      elsif digits.start_with?("00")
        digits = digits[2..]
      elsif default_calling_code.to_s.match?(/\A\d{1,3}\z/)
        digits = default_calling_code + (default_calling_code == "1" ? digits : digits.sub(/\A0/, ""))
      else
        return nil
      end
      digits.match?(/\A[1-9]\d{7,14}\z/) ? "+#{digits}" : nil
    end

    # SHA-256 (lower-case hex) of the normalized email or phone, the form ad platforms match on; nil when it does not normalize.
    def hash_identifier(kind, raw, default_calling_code = nil)
      raise ArgumentError, "kind is email or phone" unless %w[email phone].include?(kind.to_s)
      v = kind.to_s == "email" ? normalize_email(raw) : normalize_phone(raw, default_calling_code)
      v && Digest::SHA256.hexdigest(v)
    end

    def secret_key?(key)
      seg = key.to_s.gsub(/([a-z0-9])([A-Z])/, '\1 \2').split(/[^A-Za-z0-9]+/).reject(&:empty?).map(&:downcase)
      return true if seg == ["token"]
      seg.each_with_index.any? { |w, i| WORDS.include?(w) || JOINED.include?(w) || (i > 0 && JOINED.include?(seg[i - 1] + w)) }
    end

    # A copy with secret keys set to "[redacted]" and email addresses in text to "[email]". allow and deny are key
    # names (any case, exact) that are never or always redacted; deny wins.
    def scrub_pii(value, allow: [], deny: [])
      a = allow.map { |k| k.to_s.downcase }
      d = deny.map { |k| k.to_s.downcase }
      case value
      when String then value.gsub(EMAIL_IN_TEXT, "[email]")
      when Array then value.map { |v| scrub_pii(v, allow: allow, deny: deny) }
      when Hash
        value.to_h do |k, v|
          l = k.to_s.downcase
          [k, d.include?(l) || (!a.include?(l) && secret_key?(k)) ? "[redacted]" : scrub_pii(v, allow: allow, deny: deny)]
        end
      else value
      end
    end
  end
end
