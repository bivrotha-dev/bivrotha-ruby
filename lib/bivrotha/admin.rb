# frozen_string_literal: true

require "time"

module Bivrotha
  # Plumbing of the generated management methods (admin_gen.rb); see sdk/go/gen/mgmt_ops.json.
  module Admin
    private

    # A query value: a list is comma-joined.
    def admin_q(v) = v.is_a?(Array) ? v.map { admin_q(_1) }.join(",") : v.to_s

    # ISO-8601 UTC with milliseconds; a string that does not parse is sent as it is.
    def admin_iso(v)
      t = v.is_a?(Time) ? v : Time.iso8601(v.to_s)
      t.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    rescue ArgumentError
      v
    end

    def admin_params(params, o)
      p = (o["defaults"] || {}).merge((params || {}).transform_keys(&:to_s))
      p.to_h { |k, v| [k, (o["time"] || []).include?(k) ? admin_iso(v) : v] }
    end

    def admin_query(p, o, rest)
      q = (o["fixed"] || {}).transform_keys(&:to_sym)
      p.each do |k, v|
        next if v.nil? || (rest && !(o["query"] || []).include?(k))

        q[(o.dig("rename", k) || k).to_sym] = admin_q(v)
      end
      q
    end

    # One management call: path ids fill the `{}` holes; o["body"] is none (params are the query), rest
    # (params outside o["query"] are the JSON body) or whole (params are the body).
    def mgmt_call(method, path, args, params, o)
      args.each { |a| path = path.sub("{}") { URI.encode_uri_component(a.to_s) } }
      p = admin_params(params, o)
      mode = o["body"]
      body = mode == "whole" ? p : (p.reject { |k, _| (o["query"] || []).include?(k) } if mode == "rest")
      send_request(method.downcase.to_sym, mgmt(path, admin_query(p, o, mode != "none")), body,
                   %w[POST PUT PATCH].include?(method) ? Bivrotha.uuid7 : nil)
    end

    # Every item of a list, page by page; the filters go with every page.
    def mgmt_pager(path, params, o) = paginate(path, admin_query(admin_params(params, o), o, false).transform_keys(&:to_s))
  end
end
