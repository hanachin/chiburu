# frozen_string_literal: true

require "erb"

class ErbEncodings
  ERB.new(File.read(File.join(__dir__, "views/parts.erb"))).def_method(self, "parts(left, right)")
  ERB.new(File.read(File.join(__dir__, "views/list.erb"))).def_method(self, "list(left, right)")

  def call(env)
    left = env["QUERY_STRING"].to_s.b.force_encoding(Encoding::UTF_8)
    right = env["HTTP_X_PART"].to_s.b
    mode = env["PATH_INFO"]
    begin
      result = case mode
               when "/plus" then left + right
               when "/append" then left << right
               when "/list" then list(left, right)
               else parts(left, right)
               end
      [200, {}, [result.encoding.name, "\n", result]]
    rescue Encoding::CompatibilityError => error
      [422, {}, [error.message, "\n", left]]
    end
  end
end
Chiburu.run ErbEncodings.new
