# frozen_string_literal: true

class ErbEncodings
  def call(env)
    left = env["QUERY_STRING"].to_s.b.force_encoding(Encoding::UTF_8)
    right = env["HTTP_X_PART"].to_s.b
    mode = env["PATH_INFO"]
    begin
      result = case mode
               when "/plus" then left + right
               when "/append" then left << right
               else erb(:parts, locals: {left: left, right: right}, layout: false)
               end
      [200, {}, [result.encoding.name, "\n", result]]
    rescue Encoding::CompatibilityError => error
      [422, {}, [error.message, "\n", left]]
    end
  end
end
Chiburu.run ErbEncodings.new
