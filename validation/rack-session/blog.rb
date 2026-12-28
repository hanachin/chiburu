# frozen_string_literal: true

# Run explicitly with ruby validation/rack-session/blog.rb. Keep the test
# secret and session requirements out of the deployable blog.
require 'fileutils'
require_relative '../native_release'

module BlogSessionCheck
  def self.prepare(directory)
    example = File.join(NativeReleaseCheck::ROOT, 'examples/sinatra-blog')
    %w[config.ru html_helpers.rb views].each do |path|
      FileUtils.cp_r(File.join(example, path), directory)
    end
    source = File.read(File.join(example, 'app.rb'))
    source.sub!('require "sinatra/base"') { |line| %(require "openssl"\n#{line}) } or raise 'missing Sinatra require'
    source.sub!('class Blog < Sinatra::Base', <<~'RUBY'.chomp) or raise 'missing Blog'
      class Blog < Sinatra::Base
        set :session_secret, 'fixture-only-' * 6
        enable :sessions
    RUBY
    source.sub!('redirect path, 303', %(session[:notice] = "Article published"\n    redirect path, 303)) or
      raise 'missing redirect'
    render = 'erb :post, locals: {title: post["title"], post:}'
    notice = 'erb :post, locals: {title: post["title"], post:, notice:}'
    source.sub!(render, "notice = session.delete(:notice)\n    #{notice}") or raise 'missing article'
    File.write(File.join(directory, 'app.rb'), source)
    template = File.join(directory, 'views/post.erb')
    File.write(template, "<% if notice %><p><%= escape_html(notice) %></p><% end %>\n" + File.read(template))

    env = NativeReleaseCheck.environment('sinatra-blog', File.join(directory, 'build'))
    config = JSON.parse(env.fetch('CHIBURU_BUILD_OPTIONS'))
    config.fetch('request_field_names').concat(%w[HTTP_COOKIE HTTP_X_CSRF_TOKEN HTTP_SEC_FETCH_SITE])
    env.merge('APP' => File.join(directory, 'config.ru'), 'CHIBURU_BUILD_OPTIONS' => JSON.generate(config))
  end
end

if $PROGRAM_NAME == __FILE__
  Dir.mktmpdir('blog-session') do |directory|
    env = BlogSessionCheck.prepare(directory)
    root = NativeReleaseCheck::ROOT
    system(env, 'rake', 'static:release', chdir: root, exception: true)
    release = File.join(env.fetch('BUILD_DIR'), 'static/release')
    system(ENV.fetch('NODE', 'node'), 'validation/check_sinatra_blog.mjs', release, '--sessions',
           chdir: root, exception: true)
  end
end
