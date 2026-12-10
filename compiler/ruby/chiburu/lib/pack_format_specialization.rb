# frozen_string_literal: true
require 'tmpdir'
require 'open3'
require_relative 'rite_lite'
require_relative 'core_library_source'
module ChiburuPrototype
  # Specialize the pinned Ruby integer/float loop, not a second codec API.
  # Only fresh adjacent String literals at every possible application call
  # site qualify. Reflection, mutation and core overrides disable the proof.
  module PackFormatSpecialization
    APIS=%w[pack unpack unpack1].freeze
    def self.apply(snapshot)
      return snapshot if ENV['CHIBURU_PACK_SPECIALIZATION']=='off' || !snapshot['core_methods']
      core_ids=Set.new;queue=Array(snapshot['core_records_roots']).dup
      until queue.empty?
        id=queue.pop;next unless core_ids.add?(id)
        queue.concat(snapshot['ireps'].fetch(id).fetch('children',[]))
      end
      user_methods=snapshot.fetch('methods')
      return snapshot if user_methods.values.any?{|id|core_ids.include?(id)}
      return snapshot if user_methods.any?{|key,_|owner,method=key.split('#',2);snapshot['classes'].dig(owner,'builtin') || method=='__pack_specs'}
      return snapshot if snapshot['classes'].any?{|_,c|c['builtin'] && (!c.fetch('prepends',[]).empty? || !(c.fetch('includes',[])-%w[Enumerable Comparable Kernel]).empty?)}
      return snapshot if snapshot['objects'].any?{|o|core_ids.include?(o['irep']) || APIS.include?(o['method'])}
      ids=Set.new;queue=user_methods.values+snapshot['objects'].filter_map{|o|o['irep']}
      until queue.empty?
        id=queue.pop;next if core_ids.include?(id) || !ids.add?(id)
        queue.concat(snapshot['ireps'].fetch(id).fetch('children',[]))
      end
      formats=Hash.new{|h,k|h[k]=[]};blocked=Set.new
      ids.each do |id|
        r=snapshot['ireps'].fetch(id)
        r['instructions'].each_with_index do |ins,index|
          return snapshot if GenericReachability::MUTABLE_WORLD.include?(ins['op']) || ins['op']=='SUPER'
          if ins['op']=='LOADSYM' && APIS.include?(r['symbols'][ins['args'][1]])
            return snapshot
          end
          next unless GenericReachability::SENDS.include?(ins['op'])
          name=r['symbols'][ins['args'][1]]
          return snapshot if GenericReachability::REFLECTION.include?(name)
          next unless APIS.include?(name)
          before=index>0 && r['instructions'][index-1]
          # No branch may enter the SEND directly, bypassing the fresh literal.
          targets=r['instructions'].each_with_index.filter_map do |jump,j|
            next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(jump['op'])
            following=r['instructions'][j+1]&.fetch('pc') || r['ilen']
            offset=jump['args'].last;offset-=65536 if offset>=32768
            following+offset
          end
          targets.concat(r.fetch('catch_handlers',[]).map{|h|h['target']})
          if ins['op']=='SEND' && ins['args'][2]==1 && before && before['op']=='STRING' && before['args'][0]==ins['args'][0]+1 && !targets.include?(ins['pc'])
            formats[name]<<[r['pool'].fetch(before['args'][1]).fetch('bytes')].pack('H*')
          else
            blocked<<name
          end
        end
      end
      formats['unpack'].concat(formats['unpack1']);blocked<<'unpack' if blocked.include?('unpack1')
      return snapshot unless %w[pack unpack].any?{|name|!blocked.include?(name) && formats[name].uniq.length==1}
      return snapshot unless pinned_library?(snapshot)
      source=File.read(File.join(__dir__,'core/parity/pack.rb'))
      parser_source=source.split('  def __pack_specs(format)',2).last.split('  def __pack_hex',2).first
      parser_class=Class.new
      parser_class.class_eval("def __pack_specs(format)"+parser_source)
      wrapper=Struct.new(:text){def __to_str; text; end}
      changes=[];copy=nil
      %w[pack unpack].each do |name|
        choices=formats[name].uniq
        next if blocked.include?(name) || choices.length!=1
        begin
          specs=parser_class.new.__pack_specs(wrapper.new(choices.first))
        rescue StandardError
          next # Preserve runtime errors and malformed-format behavior.
        end
        next unless specs.all?{|spec|spec[4]>0 || spec[0]=='m'}
        owner=name=='pack' ? 'Array' : 'String';key=owner+'#'+name
        id=snapshot['core_methods'][key];next unless id
        part=source.split("  def #{name}(format)\n",2).last
        body=part.split('      elsif width>0',2).last.split("      elsif type=='U'",2).first
        template=body
        codec_template=part.split("      elsif ['m','M','u'].include?(type)\n",2).last.split("      elsif ['a','A','Z','b','B','h','H'].include?(type)",2).first
        body=specs.map do |spec|
          type,count,star,big,width,floating,signed=spec
          chunk=(width>0 ? template : codec_template).gsub('width==8',(width==8).inspect)
          chunk=chunk.gsub('[count,length-index].min','(count<length-index ? count : length-index)')
          if type=='m'
            if name=='pack'
              # Reuse the Ruby m branch; specialize its count/line control.
              call= count==0 && !star ? 'value.__vm_base64_encode' : "value.__vm_base64_encode_lines(#{star || count<3 ? 45 : count-count%3})"
              chunk=chunk.sub('__pack_codec(type,value,count,star)',call)
            else
              chunk=chunk.sub('value,offset=__unpack_codec(type,self,offset)', 'value=__vm_base64_decode_text(offset); offset=__vm_base64_decode_end(offset)')
            end
          end
          {'type'=>type,'count'=>count,'star'=>star,'big'=>big,'width'=>width,'floating'=>floating,'signed'=>signed}.each do |var,value|
            chunk=chunk.gsub(/\b#{var}\b/,value.inspect)
          end
          chunk
        end.join("\n")
        pre=name=='pack' ? "out=''; index=0" : 'result=[]; offset=0; n=bytesize'
        post=name=='pack' ? 'out.b' : 'result'
        ruby="class #{owner}\n def #{name}(format)\n #{pre}\n#{body}\n#{post}\n end\nend\n"
        record=compile(ruby)
        next unless record && record.fetch('children').empty?
        copy ||= Marshal.load(Marshal.dump(snapshot))
        record['id']=id;copy['ireps'][id]=record
        changes<<{'method'=>key,'format_hex'=>choices.first.unpack1('H*'),'spec'=>specs.first,'specs'=>specs,'irep'=>id,'ruby_source'=>ruby}
      end
      return snapshot unless copy
      copy['pack_format_specialization']={'version'=>1,'source'=>'pinned Ruby parser and numeric loop','proof'=>'all application calls use one fresh literal; matching pinned RITE bodies; no core aliases, reflection, mutable method world or core override','changes'=>changes}
      copy
    end
    def self.pinned_library?(snapshot)
      roots=snapshot['core_records_roots'];return false unless roots&.length==1
      records=compile_records(CoreLibrarySource.source);return false unless records
      offset=roots.first
      records.each{|record|CoreOperations.annotate!(record)}
      CoreFixedBindings.link!(records,snapshot.fetch('core_fixed_definitions',{}))
      records.all? do |expected|
        actual=snapshot['ireps'][offset+expected['id']]
        actual && %w[nlocals nregs instructions symbols pool catch_handlers].all?{|field|actual[field]==expected[field]} &&
          actual.fetch('children',[])==expected.fetch('children',[]).map{|id|offset+id}
      end
    end
    def self.compile(source)
      record=compile_records(source)&.find{|r|r['instructions'].first&.fetch('op')=='ENTER'}
      # Specialization produces a new RITE method after the pinned library's
      # normal install pass. Reapply compiler-owned core call annotations so
      # internal primitives such as __core_array_length become CORECALLs,
      # rather than ordinary guest sends to a method that is not installed.
      CoreOperations.annotate!(record) if record
      record
    end
    def self.compile_records(source)
      mrbc=ENV['MRBC'];return nil unless mrbc && File.executable?(mrbc)
      Dir.mktmpdir('chiburu-pack-specialization') do |dir|
        input=File.join(dir,'codec.rb');output=File.join(dir,'codec.mrb');File.write(input,source)
        log,status=Open3.capture2e(mrbc,'-o',output,input)
        return nil unless status.success?
        JSON.parse(JSON.generate(RiteLite.new(File.binread(output)).records))
      end
    end
  end
end

