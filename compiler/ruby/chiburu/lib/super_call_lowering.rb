# frozen_string_literal: true
module ChiburuPrototype
  class SuperCallLowering
    def self.apply(snapshot)
      return snapshot unless snapshot['ireps'].any?{|record|record['instructions'].any?{|ins|ins['op']=='SUPER'}}
      copy=Marshal.load(Marshal.dump(snapshot));generator=WatGenerator.allocate
      generator.instance_variable_set(:@snapshot,copy);generator.instance_variable_set(:@ireps,copy['ireps']);generator.instance_variable_set(:@objects,copy['objects'])
      methods=copy['methods'].dup
      copy['ireps'].each do |record|
        next if record['aot_missing_template'] || (!snapshot['missing_method_aot_active'] && methods.any?{|name,id|id==record['id'] && %w[method_missing respond_to_missing?].include?(name.split('#',2).last)})
        next unless record['instructions'].any?{|ins|ins['op']=='SUPER'}
        names=methods.select{|_,id|id==record['id']}.keys
        raise Unsupported,'super requires one closed method owner and selector' unless names.one?
        owner,selector=names.first.split('#',2);parent_id=copy['classes'].fetch(owner)['super'];parent=copy['classes'].find{|_,klass|klass['id']==parent_id}&.first;target=nil
        while parent
          target=methods[parent+'#'+selector];break if target
          parent_id=copy['classes'].fetch(parent)['super'];parent=copy['classes'].find{|_,klass|klass['id']==parent_id}&.first
        end
        target=record.dig('missing_super_target','irep') if record['missing_super_target']
        raise Unsupported,'super requires a closed Ruby superclass implementation' unless target || record['instructions'].select{|ins|ins['op']=='SUPER'}.all?{|ins|ins['missing_super_target']}
        hidden="__chiburu_super_#{record['id']}";raise Unsupported,'super internal selector collision' if copy['ireps'].any?{|r|r['symbols'].include?(hidden)} || methods.key?(owner+'#'+hidden)
        indices={}
        record['instructions'].select{|ins|ins['op']=='SUPER'}.each do |ins|
          site_target=ins['missing_super_target'] || target
          next if indices.key?(site_target)
          site_hidden=indices.empty? ? hidden : hidden+'_'+indices.length.to_s
          raise Unsupported,'super internal selector collision' if copy['ireps'].any?{|r|r['symbols'].include?(site_hidden)} || copy['methods'].key?(owner+'#'+site_hidden)
          copy['methods'][owner+'#'+site_hidden]=site_target
          indices[site_target]=record['symbols'].length;record['symbols'] << site_hidden
        end
        record['super_original_aspec']=record['instructions'].first['args'][0]
        record['instructions'].first['args'][0] |= 1
        replacements={}
        record['instructions'].each do |ins|
          if ins['op']=='ARGARY'
            a,b=ins['args'];front=(b>>11)&63;rest=(b>>10)&1;post=(b>>5)&31;keyword=(b>>4)&1
            raise Unsupported,'super captured lexical argument frame requires a lexical entry proof' unless (b&15)==0
            raise Unsupported,'super argument scratch overlaps live formal frame' unless a>front+rest+post+keyword+1
            ops=[]
            ops << {'op'=>'ARRAY2','args'=>[a,1,front]}
            if rest==1
              scratch=[record['nregs'],a+3].max;record['nregs']=scratch+1
              ops << {'op'=>'MOVE','args'=>[scratch,front+1]}
              ops << {'op'=>'MOVE','args'=>[a+1,scratch]};ops << {'op'=>'ARYCAT','args'=>[a]}
            end
            post.times do |n|
              ops << {'op'=>'MOVE','args'=>[a+1,front+rest+1+n]};ops << {'op'=>'ARYPUSH','args'=>[a,1]}
            end
            if keyword==1
              ops << {'op'=>'HASH','args'=>[a+1,0]}
              ops << {'op'=>'MOVE','args'=>[a+2,front+rest+post+1]}
              ops << {'op'=>'HASHCAT','args'=>[a+1]}
            end
            ops << {'op'=>'MOVE','args'=>[a+1+keyword,front+rest+post+keyword+1]}
            replacements[ins['pc']]=ops
          elsif ins['op']=='SUPER'
            a,count=ins['args'];site_target=ins['missing_super_target'] || target;index=indices.fetch(site_target);call=Marshal.load(Marshal.dump(ins));call['op']='SSENDB';call['args']=[a,index,count];call['super_call_origin']={'owner'=>owner,'selector'=>selector,'target'=>site_target}
            replacements[ins['pc']]=[call]
          end
        end
        generator.proc_api_rewrite(record,replacements)
        record['instructions'].each_with_index do |ins,n|
          next unless ins['aot_jump_target'] && %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
          ins['args'][%w[JMP JMPUW].include?(ins['op']) ? 0 : 1]=(ins['aot_jump_target']-(n+1))&65535
        end
      end
      copy
    end
  end
end
