MRuby::Build.new('chiburu-regexp') do |conf|
  conf.toolchain :gcc
  conf.cc.defines << 'MRB_UTF8_STRING'
  conf.cc.defines << 'MRB_NO_IO_POPEN'
  %w[compiler io encoding bin-mruby bin-mrbc array-ext pack catch class-ext enum-ext hash-ext kernel-ext metaprog method numeric-ext object-ext proc-ext sprintf string-ext struct regexp].each do |name|
    conf.gem core: "mruby-#{name}"
  end
end
