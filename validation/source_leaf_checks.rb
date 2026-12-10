# frozen_string_literal: true

require_relative 'static_rack_checks'

StaticRackChecks.compare('method-result-reuse', [['/alias', 'first'], ['/override', 'second'], ['/frozen', 'third']],
                         oracle: [:cruby, :mruby], body: <<~'APP')
  class Holder
    attr_accessor :value
    def record(key, value)
      {"key" => key, "value" => value}
    end
  end
  class OtherHolder < Holder
    def value=(value)
      @value = "other"
    end
  end

  def call(env)
    path = env["PATH_INFO"]
    input = env["QUERY_STRING"]
    holder = path == "/override" ? OtherHolder.new : Holder.new
    left = holder.record("left", [input])
    right = holder.record("right", [input])
    holder.value = left
    assigned = holder.value
    answer = if path == "/frozen"
      holder.freeze
      begin
        holder.value = right
        "unexpected write"
      rescue FrozenError
        holder.value["key"]
      end
    elsif path == "/override"
      assigned
    else
      assigned["key"] = "changed"
      assigned["value"] << "suffix"
      holder.value["key"] + right["key"] + right["value"].join + left["value"].join
    end
    [200, {}, [answer]]
  end
APP
