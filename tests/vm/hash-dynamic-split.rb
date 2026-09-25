def invoke(hash,name,*args)
  hash.public_send(name,*args)
end
merge_name=('mer'+'ge').to_sym
flatten_name=('flat'+'ten').to_sym
h={a:1}
raise 'dynamic merge' unless invoke(h,merge_name,{b:2})=={a:1,b:2}
raise 'dynamic flatten' unless invoke(h,flatten_name)==[:a,1]
puts 'CHIBURU_PROBE_PASS'
