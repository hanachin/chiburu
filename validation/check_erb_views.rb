# frozen_string_literal: true

require 'erb'
require 'tmpdir'
require 'fileutils'
require_relative 'rack_release'
require_relative '../examples/sinatra-blog/html_helpers'

module ErbViewsChecks
  extend self

  VIEWS = File.join(RackRelease::ROOT, 'examples/sinatra-blog/views')

  class Renderer
    include BlogHTML

    def initialize(views)
      @views = views
    end

    def erb(name, locals:)
      context = binding
      locals.each { |key, value| context.local_variable_set(key, value) }
      text = File.read(File.join(@views, "#{name}.erb"))
      ERB.new(text, trim_mode: '<>').result(context)
    end
  end

  def cases(views)
    renderer = Renderer.new(views)
    ['沖縄<&>"\'', ''].product(%w[/ /empty /articles/one /admin/posts/new /missing]).map do |text, path|
      post = {'title' => text, 'slug' => 'one', 'body' => text}
      name, locals = case path
                     when '/', '/empty' then [:index, {title: 'Chiburu Blog', posts: path == '/' ? [post] : []}]
                     when '/articles/one' then [:post, {title: text, post: post}]
                     when '/admin/posts/new' then [:new_post, {title: 'New post', email: text}]
                     else [:not_found, {title: 'Post not found'}]
                     end
      body = renderer.erb(name, locals: locals)
      html = renderer.erb(:layout, locals: locals) { body }.force_encoding(Encoding::UTF_8)
      {path: path, text: text, status: path == '/missing' ? 404 : 200, html: html}
    end
  end

  def run
    Dir.mktmpdir('chiburu-erb-') do |dir|
      source = File.join(RackRelease::ROOT, 'examples/sinatra-blog/preview.rb')
      views = File.join(dir, 'views')
      FileUtils.cp_r(VIEWS, views)
      options = JSON.generate(capture: {erb_views: {source => views}})
      check = File.join(__dir__, 'check_erb_views.mjs')
      [false, true].each do |edit|
        File.open(File.join(views, 'layout.erb'), 'a') { |file| file.puts '編集後' } if edit
        release = RackRelease.build(source, File.join(dir, 'build'), environment: {
          'CHIBURU_BUILD_OPTIONS' => options, 'WASM_OPT' => ''
        })
        output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), check, release, stdin_data: JSON.generate(cases(views)))
        raise output unless status.success?
        puts output
      end

      d1_source = File.join(__dir__, 'erb_d1_app.rb')
      d1_options = JSON.generate(capture: {erb_views: {d1_source => VIEWS}})
      release = RackRelease.build(d1_source, File.join(dir, 'd1'), environment: {
        'CHIBURU_BUILD_OPTIONS' => d1_options, 'WASM_OPT' => ''
      })
      output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), File.join(__dir__, 'check_erb_d1.mjs'), release)
      raise output unless status.success?
      puts output

      fixture = File.join(__dir__, 'erb-encodings')
      options = JSON.generate(capture: {erb_views: {'app.rb' => 'views'}})
      release = RackRelease.build(File.join(fixture, 'app.rb'), File.join(dir, 'encodings'), environment: {
        'CHIBURU_BUILD_OPTIONS' => options, 'WASM_OPT' => ''
      })
      output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), File.join(fixture, 'check.mjs'), release)
      raise output unless status.success?
      puts output
    end
  end
end
