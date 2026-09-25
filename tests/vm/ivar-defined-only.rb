# This fixture must compile on its own, with only the defined? entry selected.
raise unless Object.new.instance_variable_defined?(:@missing) == false
puts 'CHIBURU_PROBE_PASS'
