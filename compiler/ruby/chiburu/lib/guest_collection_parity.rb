# frozen_string_literal: true
module ChiburuPrototype
  module GuestCollectionParity
    def dispatch(receiver, name, args, record, ins, block: nil, keywords: [])
      object=core_object(receiver)
      return super unless object && object['kind']=='Array' && %w[+ join].include?(name)
      method=lookup_instance_method(object['class'] || 'Array',name)
      return execute(method,receiver,args,block:block,keywords:keywords) if method
      core_error('ArgumentError','Array operation does not accept keywords') unless keywords.empty?
      if name=='+'
        core_arity!(args,1)
        other=core_try_conversion(args[0],'to_ary','Array')
        core_error('TypeError','no implicit conversion into Array') unless other
        return allocate('Array','elements'=>object['elements']+obj(other)['elements'])
      end
      core_arity!(args,0..1)
      separator=args.empty? || args[0].nil? ? '' : string_core_host(string_core_convert(args[0]))
      string_core_value(collection_join_text(receiver,separator,[]))
    end

    def collection_join_text(receiver,separator,path)
      object=obj(receiver)
      core_error('ArgumentError','recursive array join') if path.include?(object['id'])
      path=path+[object['id']]
      object['elements'].map do |value|
        item=core_object(value)
        if item && item['kind']=='String'
          string_core_host(value)
        elsif item && item['kind']=='Array'
          collection_join_text(value,separator,path)
        elsif (string=core_try_conversion(value,'to_str','String'))
          string_core_host(string)
        elsif (array=core_try_conversion(value,'to_ary','Array'))
          collection_join_text(array,separator,path)
        else
          string=core_send(value,'to_s')
          core_error('TypeError','to_s must return String') unless core_object(string)&.[]('kind')=='String'
          string_core_host(string)
        end
      end.join(separator)
    end
  end
  GuestVM.prepend(GuestCollectionParity)
end
