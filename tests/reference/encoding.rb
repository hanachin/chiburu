# Reference-only build: encoding is not in mruby's default gembox.
MRuby::Build.new('chiburu-encoding') do |conf|
  conf.toolchain :gcc
  conf.cc.defines << 'MRB_UTF8_STRING'
  conf.gembox 'default'
  conf.gem core: 'mruby-encoding'
end
