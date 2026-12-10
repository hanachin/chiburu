Object.constants.sort.each do |sym|
  type = Object.const_get(sym)
  next unless type.kind_of?(Module)
  [[sym.to_s, type], ["SingletonClass:#{sym}", type.singleton_class]].each do |key, owner|
    puts key
    methods = owner.public_instance_methods(false) + owner.protected_instance_methods(false) + owner.private_instance_methods(false)
    found = []
    methods.sort.each do |name|
      method = owner.instance_method(name)
      next unless method.source_location.nil?
      same = found.find { |previous| method == previous[1] }
      puts name.to_s + "\t" + (same ? same[0] : name.to_s)
      found << [name.to_s, method] unless same
    end
  end
end
