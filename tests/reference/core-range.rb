# mruby 4.0.0 default gems, except mruby-range-ext.
# The extension changes endless Range#last from nil to RangeError; the core
# test/t/range.rb expects the core behavior. No upstream source is patched.
MRuby::Build.new('chiburu-core-range') do |conf|
  conf.toolchain :gcc
  conf.cc.defines << 'MRB_UTF8_STRING'
  %w[
    mruby-compar-ext
    mruby-enum-ext
    mruby-string-ext
    mruby-numeric-ext
    mruby-array-ext
    mruby-hash-ext
    mruby-proc-ext
    mruby-symbol-ext
    mruby-object-ext
    mruby-objectspace
    mruby-set
    mruby-fiber
    mruby-enumerator
    mruby-enum-lazy
    mruby-enum-chain
    mruby-toplevel-ext
    mruby-kernel-ext
    mruby-class-ext
    mruby-catch
    mruby-pack
    mruby-sprintf
    mruby-time
    mruby-struct
    mruby-data
    mruby-random
    mruby-io
    mruby-socket
    mruby-errno
    mruby-dir
    mruby-math
    mruby-rational
    mruby-complex
    mruby-bigint
    mruby-metaprog
    mruby-method
    mruby-eval
    mruby-binding
    mruby-proc-binding
    mruby-compiler
    mruby-bin-mrbc
    mruby-bin-debugger
    mruby-bin-mirb
    mruby-bin-mruby
    mruby-bin-strip
    mruby-bin-config
  ].each { |name| conf.gem core: name }
end
