# frozen_string_literal: true
module ChiburuPrototype
  # Optional first closure over classes that can enter a closed guest. A class
  # definition alone cannot produce an instance. Saved values, Host value kinds,
  # reached constant references, ancestors and included modules can.
  module GenericClassClosure
    def class_name_closure(roots,enum_names)
      classes=(%w[Object Class Module Comparable Enumerable Kernel Integer String Array Hash Float Symbol NilClass TrueClass FalseClass Proc Enumerator Exception StandardError RuntimeError ArgumentError TypeError NoMethodError IndexError KeyError RangeError StopIteration] + @snapshot['objects'].flat_map{|o|[o['class'],o['name']]}).compact.uniq
      class_refs=@snapshot['objects'].filter_map{|o|o['name'] if o['kind']=='ClassRef'}.uniq
      selectors=@snapshot['objects'].filter_map{|o|o['method'] if o['kind']=='Enumerator'}.uniq
      names=[];queue=roots.dup;reached={}
      loop do
        before=classes.dup
        until queue.empty?
          id=queue.shift;next if reached[id]
          r=@records[id];return unless r
          reached[id]=true;queue.concat(r.fetch('children',[]))
          r['instructions'].each_with_index do |ins,index|
            previous=index>0 ? r['instructions'][index-1] : nil
            literals=previous && previous['op']=='LOADSYM' ? {previous['args'][0]=>r['symbols'][previous['args'][1]]} : {}
            op=ins['op'];return unless @supported.include?(op) && !GenericReachability::MUTABLE_WORLD.include?(op)
            if %w[GETCONST GETMCNST].include?(op)
              name=r['symbols'][ins['args'][1]]
              references=@snapshot['classes'].keys.select{|c|c==name || c.end_with?('::'+name)}
              classes |= references;class_refs |= references
            elsif %w[RANGE_INC RANGE_EXC].include?(op)
              classes |= ['Range']
            end
            method=GenericReachability::SENDS.include?(op) ? r['symbols'][ins['args'][1]] : GenericReachability::IMPLICIT[op]
            return if GenericReachability::DYNAMIC_SENDS.include?(method)
            class_refs |= classes if %w[class superclass ancestors included_modules].include?(method)
            next unless method
            if method=='to_enum'
              a,_,count=ins['args']
              selected=count==0 || ins['op'].end_with?('0') ? 'each' : count && count<15 ? literals[a+1] : nil
              selectors |= selected ? [selected] : (enum_names+NativeValues::ENUM_METHODS)
            end
            callbacks=GenericReachability::NATIVE_CALLBACKS.fetch(method,[])
            if GenericReachability::ENUM_DISPATCH.include?(method)
              callbacks=(callbacks-GenericReachability::ENUM_CALLBACKS)+%w[__array_enum_step keys values size call default]
              callbacks |= selectors
            end
            names |= [method]+callbacks
            literals={}
          end
          # Literal Symbol arguments have immutable names. Only accept an
          # immediately preceding LOADSYM, avoiding aliases and branch joins.
          # Repeat ancestry closure after each newly discovered class reference.
          pending=classes.dup
          until pending.empty?
            klass=@snapshot['classes'][pending.shift];next unless klass
            parent=@snapshot['classes'].find{|_,c|c['id']==klass['super']}&.first
            ([parent]+klass.fetch('includes',[])+klass.fetch('prepends',[])).compact.each do |owner|
              next if classes.include?(owner)
              classes<<owner;pending<<owner
            end
          end
          names |= selectors
          names.each do |name|
            (@by_name[name]||[]).each do |key,target|
              owner=key.split('#',2).first
              allowed=owner.start_with?('SingletonClass:') ? class_refs : classes
              owner=owner.delete_prefix('SingletonClass:')
              queue<<target if allowed.include?(owner) && !reached[target] && !queue.include?(target)
            end
          end
        end
        break if before==classes
        names.each do |name|
          (@by_name[name]||[]).each do |key,target|
            owner=key.split('#',2).first
            allowed=owner.start_with?('SingletonClass:') ? class_refs : classes
            owner=owner.delete_prefix('SingletonClass:')
            queue<<target if allowed.include?(owner) && !reached[target] && !queue.include?(target)
          end
        end
        break if queue.empty?
      end
      {ids:reached.keys,classes:classes}
    end
  end
end
