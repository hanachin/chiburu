# frozen_string_literal: true

require "rack/utils"

module BlogHelpers
  def escape_html(value)
    return "" unless value.is_a?(String)

    Rack::Utils.escape_html(value)
  end

  def valid_slug?(slug)
    # The entire path segment must be ASCII, even for imported data.
    slug.is_a?(String) && slug.bytesize <= 80 && /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/.match?(slug.b)
  end

  def article_path(slug)
    "/articles/#{slug}" if valid_slug?(slug)
  end

  def latest_post_links(posts)
    posts.map { |post| yield(post) }.join
  end
end

module BlogHTML
  include BlogHelpers

  def page(name, locals:)
    body = erb(name, locals: locals)
    erb(:layout, locals: locals) { body }
  end

  def erb(name, locals:, &block)
    view = template(name)
    view.render(self, locals, &block)
  end

  def template(name)
    Tilt::ERBTemplate.new(File.join(__dir__, "views", "#{name}.erb"))
  end
end
