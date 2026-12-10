# frozen_string_literal: true
module ChiburuPrototype
  # Names are the source/manifest interface; numeric selectors are an internal ABI.
  module ArrayOperations
    READ = { first: 0, last: 1, at: 2, slice: 3, clear: 4, delete_at: 5, pop: 6 }.freeze
    CHANGE = { push: 0, concat: 1, replace: 2, unshift: 3, shift: 4 }.freeze
    READ_ALIASES = { '[]'=>:slice }.freeze
    CHANGE_ALIASES = { '<<'=>:push, 'append'=>:push, 'prepend'=>:unshift, 'initialize_copy'=>:replace, 'initialize'=>:replace }.freeze
    FUNCTIONS = { '$vm_array_builtin'=>READ, '$vm_array_change'=>CHANGE }.freeze
    WAT_CONSTANTS = { 'read'=>READ, 'change'=>CHANGE }.flat_map do |group,entries|
      entries.map{|name,id|["array_#{group}_#{name}",id]}
    end.to_h.freeze
    def self.read(name) = READ.fetch(READ_ALIASES.fetch(name,name.to_sym))
    def self.change(name) = CHANGE.fetch(CHANGE_ALIASES.fetch(name,name.to_sym))
    def self.names(function, values) = values&.map{|id|FUNCTIONS.fetch(function).key(id)&.to_s || raise(ArgumentError,"unknown selector #{function}: #{id}")}
  end
end
