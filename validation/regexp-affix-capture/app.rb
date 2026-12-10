# frozen_string_literal: true

class RegexpAffixApp
  PATTERN = /\A(?-mix:\/asset\/(?:_|%5f|%5F)(?<name>[^\/\?#]+)(?:\.|%2e|%2E)(?:p|%70)ng)\Z/

  def call(env)
    input = env["PATH_INFO"] || ""
    input = input.b unless env["HTTP_X_ENCODING"] == "text"
    capture = PATTERN.match(input)
    return [404, {"content-type" => "text/plain"}, ["missing"]] unless capture

    [200, {"content-type" => "text/plain"}, [capture[:name], "|", capture[0]]]
  end
end

Chiburu.run(RegexpAffixApp.new) if defined?(Chiburu)
