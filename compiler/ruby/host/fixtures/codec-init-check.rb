require_relative 'codec-native'
result=CodecNativeCheck.new.call({})
raise result[2][0] unless result[0]==200
