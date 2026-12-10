# frozen_string_literal: true
require_relative 'contract'
require 'fileutils'
module ChiburuWIT
  class GuestGenerator
    def initialize(contract, only: nil, shared_scalars: false)
      @contract=contract;@only=only;@types={};@defs=[];@directions={};@shared_scalars=shared_scalars;@shared_defs={}
    end
    def type(t, direction: nil)
      unless direction
        name=type(t,direction: :encode)
        type(t,direction: :decode)
        return name
      end
      raise ArgumentError, 'codec direction' unless [:encode,:decode].include?(direction)
      key=JSON.generate(t)
      scalar=%w[u8 u32 s32 s64 f64 bool string].include?(t['kind']) ? t['kind'] : (t['kind']=='list' && t['args'][0]['kind']=='u8' ? 'bytes' : nil)
      name=@types[key] ||= (@shared_scalars && scalar ? "type_shared_#{scalar}" : "type_#{@only || 'all'}_#{@types.size}")
      return name if @directions[[key,direction]]
      @directions[[key,direction]]=true
      encode,decode=case t['kind']
      when 'u8','u32','s32','s64','f64'
        format={'u8'=>'C','u32'=>'L<','s32'=>'l<','s64'=>'q<','f64'=>'E'}.fetch(t['kind'])
        size={'u8'=>1,'u32'=>4,'s32'=>4,'s64'=>8,'f64'=>8}.fetch(t['kind'])
        range={'u8'=>[0,255],'u32'=>[0,4294967295],'s32'=>[-2147483648,2147483647],'s64'=>[-(1<<60),(1<<60)-1]}[t['kind']]
        check=range ? "raise TypeError, 'WIT integer' unless value.is_a?(Integer); raise RangeError, 'WIT range' unless value >= #{range[0]} && value <= #{range[1]}; " : "raise TypeError, 'WIT float' unless value.is_a?(Float) || value.is_a?(Integer); "
        encode=check+"value.__vm_pack_#{t['kind']=='f64' ? 'float' : 'integer'}(#{size},false)"
        decode=if t['kind']=='f64'
          "reader.take(8).__vm_unpack_float(8,false)"
        elsif t['kind']=='s64'
          "bytes=reader.take(8); high=bytes.getbyte(7); raise RangeError, 'WIT integer range' if high>=16 && high<240; bytes.__vm_unpack_integer(0,8,false,true)"
        else
          "reader.take(#{size}).__vm_unpack_integer(0,#{size},false,#{%w[s32 s64].include?(t['kind'])})"
        end
        [encode,decode]
      when 'bool'
        ["raise TypeError, 'WIT bool' unless value == true || value == false; (value ? 1 : 0).__vm_pack_integer(1,false)", "tag=reader.take(1).getbyte(0); raise ArgumentError, 'WIT bool tag' if tag > 1; tag == 1"]
      when 'string'
        ["raise TypeError, 'WIT string' unless value.is_a?(String); raise ArgumentError, 'WIT UTF-8' unless value.dup.force_encoding('UTF-8').valid_encoding?; raise RangeError, 'WIT bytes limit' if value.bytesize > 1048576; value.bytesize.__vm_pack_integer(4,false) + value", "size=reader.take(4).__vm_unpack_integer(0,4,false,false); value=reader.take(size); raise ArgumentError, 'WIT UTF-8' unless value.dup.force_encoding('UTF-8').valid_encoding?; value"]
      when 'list'
        if t['args'][0]['kind']=='u8'
          ["raise TypeError, 'WIT bytes' unless value.is_a?(String); raise RangeError, 'WIT bytes limit' if value.bytesize > 1048576; value.bytesize.__vm_pack_integer(4,false) + value", "reader.take(reader.take(4).__vm_unpack_integer(0,4,false,false))"]
        else
          child=type(t['args'][0],direction:direction)
          ["raise TypeError, 'WIT list' unless value.is_a?(Array); raise RangeError, 'WIT list limit' if value.length > 4096; out=value.length.__vm_pack_integer(4,false); value.each { |item| out << encode_#{child}(item) }; out", "out=[]; reader.count.times { out << decode_#{child}(reader) }; out"]
        end
      when 'option'
        child=type(t['args'][0],direction:direction);["value.nil? ? 0.__vm_pack_integer(1,false) : 1.__vm_pack_integer(1,false) + encode_#{child}(value)", "tag=reader.take(1).getbyte(0); raise ArgumentError, 'WIT option tag' if tag > 1; tag == 0 ? nil : decode_#{child}(reader)"]
      when 'record'
        fields=t['fields'].map{|k,v|[k,type(v,direction:direction)]}
        ["raise TypeError, 'WIT record' unless value.is_a?(Hash); raise ArgumentError, 'WIT record fields' unless value.length == #{fields.length} && #{fields.map{|k,_|"value.key?(#{k.inspect})"}.join(" && ")}; "+fields.map{|k,n|"encode_#{n}(value.fetch(#{k.inspect}))"}.join(' + '),'{'+fields.map{|k,n|"#{k.inspect} => decode_#{n}(reader)"}.join(', ')+'}']
      else raise "unsupported Guest codec #{t['kind']}"
      end
      definition=direction==:encode ? "def self.encode_#{name}(value); #{encode}; end" : "def self.decode_#{name}(reader); #{decode}; end"
      if @shared_scalars && scalar
        @shared_defs["#{direction}_#{scalar}"]=definition
      else
        @defs << definition
      end
      name
    end
    def shared_requires
      @shared_defs.keys.sort.map{|name|"require_relative 'scalars/#{name}'"}.join("\n")+"\n"
    end
    def write_shared(directory)
      FileUtils.mkdir_p(File.join(directory,'scalars'))
      @shared_defs.each do |name,definition|
        File.write(File.join(directory,'scalars',name+'.rb'),"require_relative '../wire'\nclass Host::Wire\n#{definition}\nend\n")
      end
    end
    def ruby
      classes=@contract.operations.select{|op|op['result']['kind']=='result' && (!@only || op['interface']==@only)}.group_by{|op|op['class']}.map do |klass,ops|
        methods=ops.map do |op|
          params=op['params'].map{|name,t|[name.tr('-','_'),type(t,direction: :encode)]}
          result=type(op['result']['args'][0],direction: :decode);name=op['ruby_name'];name='fields' if klass=='Host::Rack' && name=='env';name='query_values' if klass=='Host::D1' && name=='query'
          args=params.map(&:first).join(', ')
          encoding=params.map{|arg,t|"Host::Wire.encode_#{t}(#{arg})"}.join(' + ');encoding="''" if encoding.empty?
          "def self.#{name}(#{args}); request=#{encoding}; raise RangeError, 'WIT frame limit' if request.bytesize > 1048576; response=__wit_#{op['ruby_name']}(request); reader=Host::Wire.new(response); result=Host::Wire.decode_#{result}(reader); reader.finish; result; end"
        end
        "class #{klass};\n#{methods.join("\n")}\nend"
      end
      "# Generated from host.wit.\nrequire_relative '../wire'\n"+shared_requires+"class Host\n"+@contract.ir['interfaces'].keys.reject{|i|i=='time' || (@only && i!=@only)}.map{|i|"class #{({'json'=>'JSON','d1'=>'D1'}[i] || i.capitalize)}; end"}.join("\n")+"\nend\nclass Host::Wire\n#{@defs.join("\n")}\nend\n#{classes.join("\n")}\n"
    end
    def native_ruby
      classes=@contract.operations.select{|o|o['result']['kind']=='result' && (!@only || o['interface']==@only)}.group_by{|o|o['class']}
      "# Generated from host.wit; value conversion is lowered directly to typed IR.\nclass Host; end\n"+classes.map do |klass,ops|
        methods=ops.map do |o|
          name=o['ruby_name'];name='fields' if o['interface']=='rack';name='query_values' if o['interface']=='d1'
          args=o['params'].keys.map{|key|key.tr('-','_')}.join(', ')
          "def self.#{name}(#{args}); __wit_#{o['ruby_name']}(#{args}); end"
        end
        "class #{klass};\n#{methods.join("\n")}\nend\n"
      end.join
    end
  end

  def self.rbs_type(t)
    case t['kind']
    when 'u8','u32','s32','s64' then 'Integer'
    when 'f64' then 'Float'
    when 'bool' then 'bool'
    when 'string' then 'String'
    when 'list' then t['args'][0]['kind']=='u8' ? 'String' : "Array[#{rbs_type(t['args'][0])}]"
    when 'option' then "(#{rbs_type(t['args'][0])} | nil)"
    when 'record' then '{ '+t['fields'].map{|k,v| "#{k.inspect} => #{rbs_type(v)}"}.join(', ')+' }'
    else raise "RBS type #{t['kind']}"
    end
  end
  def self.rbs(contract)
    rows=['class Host']
    contract.operations.select{|op|op['result']['kind']=='result'}.group_by{|op|op['class']}.each do |klass,ops|
      rows << "  class #{klass.split('::').last}"
      ops.each do |op|
        name=op['ruby_name'];name='fields' if op['interface']=='rack' && name=='env';name='query_values' if op['interface']=='d1' && name=='query'
        rows << "    def self.#{name}: (#{op['params'].values.map{|t|rbs_type(t)}.join(', ')}) -> #{rbs_type(op['result']['args'][0])}"
      end
      rows << '  end'
    end
    (rows+['end']).join("\n")+"\n"
  end
  def self.application_rbs(contract)
    operation=contract.operations.fetch(0)
    request=rbs_type(operation['params'].fetch('request'))
    response=rbs_type(operation['result']['args'].fetch(0))
    "class Host\n  class Rack\n    class ApplicationCodec\n      def self.decode: (String) -> #{request}\n      def self.encode: (#{response}) -> String\n    end\n  end\nend\n"
  end
end
if $PROGRAM_NAME==__FILE__
  c=ChiburuWIT::Contract.new(File.read(File.join(__dir__,'host.wit')))
  out=File.join(__dir__,'generated');FileUtils.mkdir_p(out)
  names=c.ir['interfaces'].keys.reject{|i|i=='time'}
  names.each do |name|
    g=ChiburuWIT::GuestGenerator.new(c,only:name,shared_scalars:true)
    File.write(File.join(out,name+'.rb'),g.native_ruby)
  end
  File.write(File.join(out,'host.rb'),names.map{|name|"require_relative '#{name}'"}.join("\n")+"\n")
  File.write(File.join(out,'host.rbs'),ChiburuWIT.rbs(c))
  # cp280 analysis rejects recursive aliases; keep nested JSON values unknown.
  facade_rbs=File.read(File.join(__dir__,'facades.rbs')).sub('Array[value] | Hash[String, value]','Array[untyped] | Hash[String, untyped]')
  File.write(File.join(out,'facades-analysis.rbs'),facade_rbs)
  File.write(File.join(out,'boundary-ir.json'),JSON.pretty_generate(c.ir.merge('operations'=>c.operations))+"\n")
  File.write(File.join(out,'binding.mjs'),"import {bind} from '../binding.mjs';\nexport const contract=#{JSON.generate(c.ir.merge('operations'=>c.operations))};\nexport const bindHost=(module,services,options)=>bind(contract,module,services,options);\n")
end
