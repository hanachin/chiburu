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
    escaped = first + "|" + second + "|" + third + "|" + fourth

    # The same method on a request-local receiver uses return joins.
    local = EscapeJoin.new
    a = local.escape_text(env["HTTP_X_FIRST"])
    b = local.escape_text(env["HTTP_X_SECOND"])
    c = local.escape_text(env["HTTP_X_THIRD"])
    d = local.escape_text(env["HTTP_X_FOURTH"])
    [200, {}, [escaped, "/", a + "|" + b + "|" + c + "|" + d]]
  end
end

Chiburu.run EscapeJoin.new
