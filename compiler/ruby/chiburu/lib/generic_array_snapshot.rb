# frozen_string_literal: true
require_relative 'closure_snapshot'
module ChiburuPrototype
  # Generic Array and Hash payloads can grow while saved Values continue to
  # name the stable object header. The full AOT snapshot ABI stays unchanged.
  class GenericArraySnapshot < ClosureSnapshot
    # Addresses are chosen before encoding object references and descriptor tables.
    def initialize(snapshot, instance_layouts: nil, image_base: 0, **options)
      unless image_base.is_a?(Integer) && image_base.between?(0, 2**32 - 65_536) && (image_base % 65_536).zero?
        raise ArgumentError, 'image base must be an aligned Wasm page'
      end
      @image_base = image_base
      super(snapshot, instance_layouts: instance_layouts, **options)
    end

    def object_bytes(object)
      return 72 if object['kind']=='Instance' && object['method_value']
      object['kind']=='GuestException' ? 72 : object['kind']=='Array' ? 48 : object['kind']=='Hash' ? 72 : super
    end
    def allocate_offsets
      super
      unless @image_base.zero?
        @offsets.transform_values! { |offset| offset + @image_base }
        @heap_start += @image_base
      end
      @array_payloads={}
      cursor=@heap_start
      @objects.select{|o|o['kind']=='Array'}.each do |o|
        count=o.fetch('elements').length
        raise Unsupported,'Array capacity exceeds VM memory budget' if count>131000
        @array_payloads[o['id']]=count==0 ? 0 : cursor
        cursor+=align(count*8)
      end
      @hash_payloads={};@hash_codes={}
      @objects.select{|o|o['kind']=='Hash'}.each do |o|
        n=o['entries'].length;@hash_payloads[o['id']]=n==0 ? 0 : cursor;cursor+=align(n*16);@hash_codes[o['id']]=n==0 ? 0 : cursor;cursor+=align(n*8)
      end
      raise Unsupported,'Array snapshot exceeds VM memory budget' if cursor-@image_base>@snapshot_max_bytes
      raise Unsupported, 'snapshot exceeds Wasm32 address space' if cursor >= 2**32
      @heap_start=cursor
      @memory_pages=[2,(cursor+65535)/65536].max
    end
    def legacy_hash_code(key)
      return ((key<<3)|1)&((1<<60)-1) if key.is_a?(Integer)
      return ((key['symbol']<<3)|3)&((1<<60)-1) if key.is_a?(Hash) && key.key?('symbol')
      return key.nil? ? 0 : key ? 6 : 2 unless key.is_a?(Hash)
      o=@objects.find{|v|v['id']==key['ref']}
      return [o['bits']].pack('Q<').unpack1('d')==0 ? 0 : o['bits']&((1<<60)-1) if o['kind']=='Float'
      return [o['bytes']].pack('H*').bytes.reduce(2166136261){|h,c|((h^c)*16777619)&((1<<60)-1)} if o['kind']=='String'
      raise Unsupported,'saved structural Hash key requires cached hash' if %w[Array Hash].include?(o['kind'])
      o['id']&((1<<60)-1)
    end
    def segments
      result=super
      @objects.select{|o|o['kind']=='Instance' && o['method_value']}.each do |o|
        descriptor=o.fetch('method_value')
        kind=descriptor['bound'] ? 'Method' : 'UnboundMethod'
        id=descriptor['irep']
        valid_id=id.is_a?(Integer) && (id>=0 && id<@snapshot['ireps'].length || [-3,-4,-5,-7].include?(id))
        raise Unsupported,'saved Method descriptor contract is invalid' unless o['class']==kind && @snapshot.dig('classes',kind,'builtin') && @snapshot['classes'].key?(descriptor['owner']) && valid_id && [true,false].include?(descriptor['bound'])
        selector=@snapshot.fetch('symbols',[]).find{|entry|entry['name']==descriptor['selector']}&.fetch('id')
        raise Unsupported,'saved Method selector must be interned' unless selector
        native=descriptor['native']==true || id==-3
        native_target=descriptor['native_target'] || descriptor['selector']
        original_name=descriptor['original_name'] || @snapshot.fetch('method_definition_names',{}).fetch(descriptor['owner']+'#'+descriptor['selector'],native ? native_target : descriptor['selector'])
        original_entry=@snapshot.fetch('symbols',[]).find{|entry|entry['name']==original_name}
        raise Unsupported,'saved Method original name must be interned' unless original_entry
        target_entry=@snapshot.fetch('symbols',[]).find{|entry|entry['name']==native_target}
        raise Unsupported,'saved native Method target must be interned' if native && !target_entry
        raise Unsupported,'saved native Method target metadata is invalid' if !descriptor['native_target'].nil? && !native
        validate_value!(descriptor['receiver']) if descriptor.key?('receiver')
        referenced(descriptor['body'],'Closure') if descriptor['body']
        receiver=descriptor.fetch('receiver'){o.fetch('ivars',{})['@receiver']}
        raise Unsupported,'saved UnboundMethod must not retain a receiver' if !descriptor['bound'] && !receiver.nil?
        header=[20,o['frozen'] ? 1 : 0,@snapshot['classes'][kind]['id'],32,0,0,0,0].pack('V8')
        target=native ? [((target_entry.fetch('id')<<3)|3)].pack('Q<') : value_bytes(descriptor['body'])
        body=[id,descriptor['bound'] ? 0 : 1].pack('l<V')+value_bytes(receiver)+[@snapshot['classes'][descriptor['owner']]['id'],selector].pack('V2')+target+[((original_entry.fetch('id')<<3)|3)].pack('Q<')
        result.map!{|p,data|p==@offsets[o['id']] ? [p,header+body] : [p,data]}
      end
      @objects.select{|o|o['kind']=='GuestException'}.each do |o|
        header=result.find{|p,_|p==@offsets[o['id']]}[1].byteslice(0,32).dup
        header[12,4]=[40].pack('V')
        body=value_bytes(o['message'])+value_bytes(o['name'])+value_bytes(o['args'])+[o['explicit_message'] ? 1 : 0,0].pack('V2')+value_bytes(o['backtrace'])
        result.map!{|p,data|p==@offsets[o['id']] ? [p,header+body] : [p,data]}
      end
      @objects.select{|o|o['kind']=='Array'}.each do |o|
        n=o.fetch('elements').length
        header=result.find{|p,_|p==@offsets[o['id']]}[1].byteslice(0,32).dup
        header[12,4]=[16].pack('V')
        body=[n,n,@array_payloads.fetch(o['id']),0].pack('V4')
        result.map!{|p,data|p==@offsets[o['id']] ? [p,header+body] : [p,data]}
        result<<[@array_payloads[o['id']],o['elements'].map{|v|value_bytes(v)}.join] if n>0
      end
      @objects.select{|o|o['kind']=='Hash'}.each do |o|
        raise Unsupported,'Hash subclass instance variables need a runtime layout' unless o.fetch('ivars',{}).empty?
        raise Unsupported,'Hash keyword marker must be boolean' unless [true,false].include?(o.fetch('ruby2_keywords_hash',false))
        n=o['entries'].length;header=result.find{|p,_|p==@offsets[o['id']]}[1].byteslice(0,32).dup;header[12,4]=[40].pack('V');header[8,4]=[@snapshot['classes'].fetch(o.fetch('class','Hash'))['id']].pack('V')
        hash_flags=(o['compare_by_identity'] ? 1 : 0) | (o.fetch('ruby2_keywords_hash',false) ? 2 : 0)
        body=[n,n,@hash_payloads[o['id']],@hash_codes[o['id']]].pack('V4')+value_bytes(o['default'])+value_bytes(o['default_proc'])+[o['default_mode']=='proc' ? 1 : 0,hash_flags].pack('V2')
        result.map!{|p,data|p==@offsets[o['id']] ? [p,header+body] : [p,data]}
        result<<[@hash_payloads[o['id']],o['entries'].flatten(1).map{|v|value_bytes(v)}.join] if n>0
        codes=o['key_hashes'] || o['entries'].map{|k,_|legacy_hash_code(k)}
        result<<[@hash_codes[o['id']],codes.pack('Q<*')] if n>0
      end
      result
    end
  end
end
