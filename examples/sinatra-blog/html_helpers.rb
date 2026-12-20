# frozen_string_literal: true

module BlogPostLinks
  def latest_post_links(posts)
    posts.map { |post| yield(post) }.join
  end
end

module BlogHTML
  include BlogPostLinks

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

  ESCAPES = {"&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;", "'" => "&#39;"}.freeze

  def escape_html(value)
    return "" unless value.is_a?(String)
    value.b.gsub(/[&<>"']/, ESCAPES).force_encoding(Encoding::UTF_8)
  end
end
