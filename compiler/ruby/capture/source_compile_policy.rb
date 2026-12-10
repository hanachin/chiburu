# frozen_string_literal: true
require 'digest'
module ChiburuPrototype
  module RubyIR
    # mrbc 4.0 folds String + across a branch join into only the final arm.
    # Compile application/library units without peephole optimization. The
    # exact existing ABI facades retain their contractual bytecode; their
    # complete sources and bodies are separately checked by the AOT adapter.
    module SourceCompilePolicy
      CANONICAL = {
        '../host/application.rb' => '3f9123e76295e8a3eaf1fe86b2cef07b224b849e1f068ae792be2898717fd1a1',
        '../host/generated/application.rb' => '7cf496e7a069178ff8048f12cf833fe18c237c34703a9e56add13bc626ccb175',
        '../host/regexp.rb' => '767671e7f6e22e5b98198f724c09781193beb3a5d435de7c50be63c72a72b155',
        '../host/generated/regexp.rb' => 'f55394937d5215193bf2aacb8e5331a7bd9032a283daa8bef6761fc2da3cf920',
        '../host/generated/stdio.rb' => '56356241ae73edf76a45d4a4c1adb5b481820762fb62e3b071e1ad8db072e1ee',
      }.freeze
      def self.flags(path)
        real=File.realpath(path)
        expected=CANONICAL.find { |name,_| File.expand_path(name,__dir__)==real }
        return [] if expected && Digest::SHA256.file(real).hexdigest==expected[1]
        ['--no-optimize']
      end
    end
  end
end
