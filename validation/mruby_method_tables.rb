Object.constants.sort.each do |sym|
  thing = Object.const_get(sym)
  next unless thing.kind_of?(Module)
  [[sym.to_s,thing],["SingletonClass:#{sym}",thing.singleton_class]].each do |key, type|
    puts key
    [:public,:protected,:private].each do |flag|
      methods = type.send("#{flag}_instance_methods", false)
      puts flag.to_s + " " + methods.sort.join("\t")
    end
  end
end
