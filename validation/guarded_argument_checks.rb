# frozen_string_literal: true

require_relative 'static_rack_checks'

StaticRackChecks.compare('guarded-argument', [['/text', 'key'], ['/number', 'key'], ['/override', 'key']],
                         oracle: [:cruby, :mruby], body: <<~'APP')
  class Wrapper
    def initialize(value)
      @values = {value => "found"}
    end

    def lookup(key)
      raise ArgumentError unless key.kind_of?(String)
      @values[key]
    end

    def normalize(value)
      value.is_a?(Integer) ? value.to_s : value
    end

    def number(value)
      raise ArgumentError if value.kind_of?(String)
      value
    end
  end

  class Pretender
    def is_a?(klass)
      klass == Integer
    end

    def to_s
      "override"
    end
  end

  def call(env)
    wrapper = Wrapper.new("key")
    answer = case env["PATH_INFO"]
    when "/number"
      begin
        wrapper.lookup(12)
      rescue ArgumentError
        wrapper.normalize(wrapper.number(12))
      end
    when "/override"
      wrapper.normalize(Pretender.new)
    else
      # The original argument and the returned String must be aliases.
      value = +"key"
      normalized = wrapper.normalize(value)
      result = wrapper.lookup(normalized)
      normalized << "!"
      result + ":" + value
    end
    [200, {}, [answer]]
  end
APP
