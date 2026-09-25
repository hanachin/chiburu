raise 'identity' unless :word.to_sym.equal?(:word) && :word.intern.equal?(:word)
raise 'case equality' unless :word === 'word'.to_sym
raise 'different type' if :word === 'word'
raise 'different symbol' if :word === :other
raise 'packed case' unless :word.__send__(:===, *[:word])
raise 'proc' unless :abs.to_proc[-3] == 3
puts 'CHIBURU_PROBE_PASS'
