# frozen_string_literal: true

module Bivrotha
  # One entry of the `sizes` preference (PF-72): a size in one garment domain. At most 100 entries,
  # none twice. domain is shoes (or footwear), tops, bottoms, dresses or outerwear; value is the size
  # as written in its system (1 to 32 characters); system is us, uk, eu, fr, it, jp, au, intl, alpha,
  # cm, in or mondopoint (nil: the catalog's or org's system is assumed); scale is mens, womens, kids
  # or unisex. width and length are kept, not compared.
  SizeEntry = Struct.new(:domain, :value, :system, :scale, :width, :length, keyword_init: true) do
    # The wire form of the entry; unset parts are left out.
    def to_h
      { domain: domain, value: value, system: system, scale: scale, width: width, length: length }
        .compact
    end
  end
end
