# frozen_string_literal: true
module Chiburu
  module IrepId
    LIMITS = {8 => 250, 16 => 65_530, 32 => 4_294_967_290}.freeze

    def self.width_for_capacity(capacity, minimum_width: 8)
      raise ArgumentError, "unsupported minimum IREP id width: #{minimum_width}" unless LIMITS.key?(minimum_width)
      LIMITS.each do |width, limit|
        next if width < minimum_width
        return width if capacity <= limit
      end
      raise ArgumentError, "IREP id capacity #{capacity} exceeds u32"
    end

    def self.sentinels(width)
      raise ArgumentError, "unsupported IREP id width: #{width}" unless LIMITS.key?(width)
      max = (1 << width) - 1
      {native_alias: max - 5, host: max - 4, undef: max - 3, attr_write: max - 2, attr: max - 1}.freeze
    end
  end
end
