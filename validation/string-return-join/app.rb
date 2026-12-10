# frozen_string_literal: true

require 'cgi/escape'

class EscapeJoin
  def escape_text(value)
    return "" unless value.is_a?(String)

    CGI.escapeHTML(value.b.force_encoding(Encoding::UTF_8))
  end

  def call(env)
    first = escape_text(env["HTTP_X_FIRST"])
    second = escape_text(env["HTTP_X_SECOND"])
    third = escape_text(env["HTTP_X_THIRD"])
    fourth = escape_text(env["HTTP_X_FOURTH"])
    [200, {}, [first + "|" + second + "|" + third + "|" + fourth]]
  end
end

Chiburu.run EscapeJoin.new
