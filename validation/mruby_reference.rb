# frozen_string_literal: true

MRuby::Build.new('host') do |config|
  config.toolchain :gcc
  config.disable_lock
  config.cc.defines << 'MRB_UTF8_STRING'
  config.gembox 'default'
  config.gem core: 'mruby-encoding'
end
