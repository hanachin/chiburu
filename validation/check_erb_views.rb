# frozen_string_literal: true

require 'erb'
require 'tmpdir'
require 'fileutils'
require_relative 'rack_release'

module ErbViewsChecks
  extend self

  BLOG = File.join(RackRelease::ROOT, 'examples/sinatra-blog')
  GEMFILE = File.join(BLOG, 'Gemfile')

  class Renderer
    # Do not share the application's escaping or link builder with the oracle.
    include ERB::Util
    alias escape_html html_escape

    def article_path(slug)
      raise "unexpected preview slug" unless slug == 'one'
      '/articles/one'
    end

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
    inputs = ['沖縄<&>"\'', '', '🙂 &amp; &#39; <b>text</b>', %q['"&<>] * 50]
    rows = inputs.product(%w[/ /empty /articles/one /admin/posts/new /missing]).map do |text, path|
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
    rows << rows.first.merge(text: inputs.first.bytes)
    rows << {path: '/', text: [0xff], status: 422, type: 'text/plain', html: 'Invalid preview text'}
  end

  # Exercise both module_function and Rack's define_method(UnboundMethod).
  # The reference runs outside capture, with CRuby's own extensions loaded.
  def escape_checks(dir, env)
    source = File.join(dir, 'escape.rb')
    File.write(source, <<~'RUBY')
      require 'erb'
      require 'rack/utils'

      class Escape
        def call(env)
          value = env["HTTP_X_PREVIEW_TEXT"]
          html = %(<span title="#{ERB::Util.html_escape(value)}">#{Rack::Utils.escape_html(value)}</span>)
          [200, {"content-type"=>"text/html"}, [html, CGI.escapeHTML(value), ERB::Util.h(value)]]
        end
      end
      Chiburu.run(Escape.new)
    RUBY
    release = RackRelease.build(source, File.join(dir, 'escaping'), environment: env)
    rows = ['', '沖縄🙂', %q{"'&<>}, %q{" title="more"><b>}, '&amp; &#39;', (0..127).map(&:chr).join].map do |text|
      escaped = ERB::Util.html_escape(text)
      html = %(<span title="#{escaped}">#{escaped}</span>) + CGI.escapeHTML(text) + ERB::Util.h(text)
      {path: '/', text: text, status: 200, html: html}
    end
    check_html(release, rows)
  end

  # The template generator runs during capture. A separate method definition
  # becomes known during request analysis. Both bodies use ordinary Ruby sends.
  def generated_views(dir)
    source = File.join(dir, 'site.rb')
    File.write(source, <<~'RUBY')
      require 'tilt'
      require 'tilt/erb'

      class Site
        TITLE = File.read(File.join(__dir__, "title.txt"))
        CARD = Tilt::ERBTemplate.new(File.join(__dir__, "card.erb")).compiled_method([:name], self)

        def erb(name)
          "[" + name + "]"
        end

        def call(env)
          template = Class.new
          def template.method_added(name)
            @last = name
          end
          def template.last
            @last
          end
          # All three definitions allocate records in the same analysis.
          template.class_eval("def prefix; TITLE; end")
          template.class_eval { attr_reader :data }
          name = "title"
          key = template.module_eval("def #{name}(text); prefix + yield(text); end")
          text = env["HTTP_X_PREVIEW_TEXT"]
          title = template.new.title(text) { |value| erb(value) }
          html = CARD.bind_call(self, {name: text}) { title }
          html = "missing hook" unless key == :title && template.last == key
          html = "missing parameters" unless template.instance_method(:title).parameters == [[:req, :text]]
          [200, {"content-type"=>"text/html"}, [html]]
        end
      end
      Chiburu.run(Site.new)
    RUBY
    fields = %w[REQUEST_METHOD PATH_INFO HTTP_X_PREVIEW_TEXT]
    options = {capture: {gemfile: GEMFILE},
               request_field_names: fields, required_request_fields: fields}
    env = {'CHIBURU_BUILD_OPTIONS' => JSON.generate(options), 'WASM_OPT' => ''}
    # Edit a single non-Ruby input on each rebuild, keeping the same build directory.
    title = 'Title '
    File.write(File.join(dir, 'title.txt'), title)
    %w[first second second].each_with_index do |prefix, index|
      if index == 2
        title = 'Updated '
        File.write(File.join(dir, 'title.txt'), title)
      else
        File.write(File.join(dir, 'card.erb'), "#{prefix}:<%= erb(name) %>|<%= locals[:name] %>|<%= yield %>")
      end
      release = RackRelease.build(source, File.join(dir, 'generated'), environment: env)
      rows = ['沖縄', '', 'Ruby'].map do |text|
        {path: '/', text: text, status: 200, html: "#{prefix}:[#{text}]|#{text}|#{title}[#{text}]"}
      end
      check_html(release, rows)
    end
    marker = File.join(dir, 'unexpected')
    {
      'env["HTTP_X_PREVIEW_TEXT"]' => 'statically known source',
      "File.write(#{marker.dump}, 'ran')".dump => 'closed instance method definitions'
    }.each do |expression, reason|
      File.write(source, <<~RUBY)
        class Site
          def call(env)
            Class.new.class_eval(#{expression})
            [200, {}, ["unexpected"]]
          end
        end
        Chiburu.run(Site.new)
      RUBY
      begin
        RackRelease.build(source, File.join(dir, 'refused'), environment: env)
        raise 'unexpectedly accepted string evaluation'
      rescue RackRelease::BuildFailed => error
        raise unless error.message.include?(reason)
        raise 'executed guest code during analysis' if File.exist?(marker)
      end
    end
  end

  # A completely independent generator. Only the shape of the input is
  # available when generating the method. Values and yield belong to Wasm.
  def staged_formatter(dir)
    source = File.join(dir, 'formatter.rb')
    code = <<~'RUBY'
      module Formats
      end

      class Formatter
        def initialize(source)
          @source = source
        end

        def apply(target, fields, &block)
          field = fields.keys.first
          Formats.module_eval("def format(values); #{@source} + yield(values[#{field.inspect}]); end")
          body = Formats.instance_method(:format)
          Formats.module_eval { remove_method(:format) }
          body.bind_call(target, fields, &block)
        end
      end

      class Site
        def formatter(name)
          path = File.join(__dir__, name)
          source = File.read(path)
          return nil if Encoding.default_internal || Encoding.default_external != Encoding::UTF_8
          return nil if source.encoding != Encoding::UTF_8 || File.binread(path).encoding != Encoding::BINARY
          Formatter.new(source)
        end

        def format_text(fields, &block)
          writer = formatter("label.txt")
          writer.apply(self, fields, &block)
        end

        def call(env)
          text = env["HTTP_X_PREVIEW_TEXT"]
          one = dup.format_text({first: text}) { |v| "[" + v + "]" }
          two = dup.format_text({other: text}) { |v| "(" + v + ")" }
          [200, {"content-type"=>"text/html"}, [one + two]]
        end
      end
      Chiburu.run(Site.new)
    RUBY
    File.write(source, code)
    fields = %w[REQUEST_METHOD PATH_INFO HTTP_X_PREVIEW_TEXT]
    options = {request_field_names: fields, required_request_fields: fields}
    env = {'CHIBURU_BUILD_OPTIONS' => JSON.generate(options), 'WASM_OPT' => ''}
    build = File.join(dir, 'formatter')
    label = File.join(dir, 'label.txt')
    %w[before after].each do |prefix|
      File.write(label, prefix.dump)
      # Exercise a build host that transcodes by default. The generator
      # reads UTF-8 text and binary bytes under its own encoding settings.
      build_env = env.merge('RUBYOPT' => [ENV['RUBYOPT'], '-EUTF-8:UTF-8'].compact.join(' '))
      release = RackRelease.build(source, build, environment: build_env)
      rows = ['沖縄', '', 'Ruby'].map do |text|
        {path: '/', text: text, status: 200, html: "#{prefix}[#{text}]#{prefix}(#{text})"}
      end
      check_html(release, rows)
    end
    marker = File.join(dir, 'unexpected-staged')
    {
      'fields[:first]' => 'request values needed during partial evaluation',
      'block.call("early")' => 'generator invoked a request block',
      "File.write(#{marker.dump}, 'unexpected')" => 'unsupported file operation'
    }.each do |statement, reason|
      File.write(source, code.sub('field = fields.keys.first', "#{statement}\n    field = fields.keys.first"))
      begin
        RackRelease.build(source, build, environment: env)
        raise "accepted unsafe generator: #{statement}"
      rescue RackRelease::BuildFailed => error
        raise unless error.message.include?(reason)
        raise 'unexpected file written by generator' if File.exist?(marker)
      end
    end

    invalid = {
      code.sub('writer = formatter', "@flag = fields[:first] || fields[:other]\n    writer = formatter")
          .sub('Formatter.new(source)', "return nil if @flag\n    Formatter.new(source)") => 'request-dependent field',
      code.sub('class Site', "class Site\n  def initialize; @memo = {}; end")
          .sub('Formatter.new(source)', '@memo[name] = Formatter.new(source)')
          .sub('one + two', 'one + two + @memo.size.to_s') => 'partially evaluated table'
    }
    invalid.each do |app, reason|
      File.write(source, app)
      begin
        RackRelease.build(source, build, environment: env)
        raise "accepted #{reason}"
      rescue RackRelease::BuildFailed => error
        raise unless error.message.include?(reason)
      end
    end
  end

  # Exercise layout order, multiple yields and partials with real Tilt methods.
  def layout_checks(site, build, env)
    source = File.join(site, 'order.rb')
    File.write(source, <<~'RUBY')
      require "tilt"
      require "tilt/erb"
      require_relative "html_helpers"
      class Site
        include BlogHTML

        def call(env)
          log = []
          value = env["HTTP_X_PREVIEW_TEXT"]
          body = erb(:list, locals: {log: log, items: (log << "argument"; [value, nil])})
          html = erb(:outer, locals: {log: log}) { body }
          [200, {"content-type" => "text/html"}, [html, log.join(",")]]
        end
      end
      Chiburu.run(Site.new)
    RUBY
    files = {
      'outer' => '<% log << "layout" %>[<%= yield %>|<%= yield %>]',
      'list' => '<% log << "page" %><% items.each do |item| %><%= erb :item, locals: {item:} %><% end %>',
      'item' => '<%# ignored %><% if item %><%= item %><% else %>-<% end %>'
    }
    files.each { |name, text| File.write(File.join(site, 'views', "#{name}.erb"), text) }
    release = RackRelease.build(source, build, environment: env)
    rows = ['沖縄', ''].map do |text|
      {path: '/', text: text, status: 200, html: "[#{text}-|#{text}-]argument,page,layout"}
    end
    check_html(release, rows)
  end

  def check_html(release, rows)
    output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), File.join(__dir__, 'check_erb_views.mjs'),
                                    release, stdin_data: JSON.generate(rows))
    raise output unless status.success?
    puts output
  end

  def run
    Dir.mktmpdir('chiburu-erb-') do |dir|
      staged_formatter(dir)
      generated_views(dir)
      # Keep a real entry and its data files together so a view edit can
      # exercise the normal dependency tracking without editing the example.
      site = File.join(dir, 'blog')
      FileUtils.mkdir_p(site)
      FileUtils.cp_r(File.join(BLOG, 'views'), site)
      FileUtils.cp([File.join(BLOG, 'preview.rb'), File.join(BLOG, 'html_helpers.rb'),
                    File.join(__dir__, 'erb_d1_app.rb')], site)
      source = File.join(site, 'preview.rb')
      views = File.join(site, 'views')
      env = {'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: {gemfile: GEMFILE}), 'WASM_OPT' => ''}
      escape_checks(dir, env)
      [false, true].each do |edit|
        File.open(File.join(views, 'layout.erb'), 'a') { |file| file.puts '編集後' } if edit
        release = RackRelease.build(source, File.join(dir, 'build'), environment: env)
        check_html(release, cases(views))
      end

      [false, true].each do |strict|
        options = {capture: {gemfile: GEMFILE}}
        options[:d1_migrations] = {DB: File.join(BLOG, 'migrations')} if strict
        release = RackRelease.build(File.join(site, 'erb_d1_app.rb'), File.join(dir, 'd1'),
                                    environment: env.merge('CHIBURU_BUILD_OPTIONS' => JSON.generate(options),
                                                           'CHIBURU_STATIC_DIAGNOSTICS' => '1'))
        args = [ENV.fetch('NODE', 'node'), File.join(__dir__, 'check_erb_d1.mjs'), release]
        args << '--strict' if strict
        output, status = Open3.capture2e(*args)
        raise output unless status.success?
        puts output
      end

      layout_checks(site, File.join(dir, 'order'), env)
      fixture = File.join(__dir__, 'erb-encodings')
      release = RackRelease.build(File.join(fixture, 'app.rb'), File.join(dir, 'encodings'),
                                  environment: {'WASM_OPT' => ''})
      output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), File.join(fixture, 'check.mjs'), release)
      raise output unless status.success?
      puts output
    end
  end
end
