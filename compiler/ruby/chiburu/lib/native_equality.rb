# frozen_string_literal: true
module ChiburuPrototype
  module NativeEquality
    # Native entries are absent from the saved Ruby IREP map. Stop ancestry
    # lookup at their actual owner after checking for a saved redefinition.
    OWNERS = {
      '=='=>%w[Hash Array String Integer Float Symbol],
      'eql?'=>%w[Hash Array String Numeric Float],
      'inspect'=>%w[Hash Array String Integer Float Symbol NilClass TrueClass FalseClass],
      'to_s'=>%w[Hash Array String Integer Float Symbol NilClass TrueClass FalseClass],
      'flatten'=>%w[Hash Array],
      'hash'=>%w[Hash Array String Numeric Float Symbol NilClass TrueClass FalseClass]
    }.tap do |catalog|
      # Match vm_object_lookup's native barriers before searching included
      # modules. Integer comparisons must not fall through to Comparable.
      owners={
        'Integer'=>%w[+ - * / % modulo < <= > >= <=> == != eql? === hash abs magnitude -@ +@ to_i to_int to_f floor ceil truncate round & | ^ ~ << >> to_s inspect **],
        'Float'=>%w[+ - * / % modulo < <= > >= <=> == != eql? === hash abs magnitude -@ +@ to_i to_int to_f floor ceil truncate round finite? infinite? nan? to_s inspect **],
        'String'=>%w[== eql? hash <=> to_s to_str],
        'Symbol'=>%w[== eql? hash <=> to_s inspect to_sym],
        'Array'=>%w[== eql? hash length size empty? first last],
        'Hash'=>%w[== eql? hash has_key? key? include? member? length size empty? keys values each each_pair each_key each_value],
        'NilClass'=>%w[== eql? hash], 'TrueClass'=>%w[== eql? hash], 'FalseClass'=>%w[== eql? hash]
      }
      owners.each{|owner,names|names.each{|name|catalog[name]=(catalog.fetch(name,[])+[owner]).uniq}}
    end.freeze
  end
end
