# frozen_string_literal: true

class Settings
  def self.get(key)
    __wit_get(key)
  end
end
