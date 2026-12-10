# frozen_string_literal: true

module BlogPostLinks
  # The index query selects at most three rows.
  def latest_post_links(posts)
    [0, 1, 2].map do |index|
      post = posts[index]
      post ? yield(post) : ""
    end.join
  end
end

module BlogHTML
  include BlogPostLinks

  ESCAPES = {"&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;", "'" => "&#39;"}.freeze

  def escape_html(value)
    return "" unless value.is_a?(String)
    value.b.gsub(/[&<>"']/, ESCAPES).force_encoding(Encoding::UTF_8)
  end
end
