# Reference for Time and its bundled strftime extension.
MRuby::Build.new('chiburu-time') do |conf|
  conf.toolchain :gcc
  conf.cc.defines << 'MRB_UTF8_STRING'
  conf.gembox 'default'
  conf.gem core: 'mruby-strftime'
end
