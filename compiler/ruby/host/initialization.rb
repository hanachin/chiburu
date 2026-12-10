# frozen_string_literal: true
require 'open3'
require_relative '../capture/initialization_vm'
require_relative 'initialization_codec'
require_relative 'initialization_peer'
module ChiburuWIT
  module InitializationHost
    def dispatch(receiver,name,arguments,record,ins,block:nil,keywords:[])
      object=core_object(receiver)
      if Thread.current[:chiburu_wit_rack_entry] && object && object['kind']=='ClassRef' && object['name']=='Chiburu' && name=='run' && arguments.length==1
        app=core_object(arguments[0])
        # Sinatra also prepares its prototype before starting its own server.
        # Build the normal middleware stack during capture; retain the class as
        # the root so its actual .call and synchronization policy still apply.
        if app && app['kind']=='ClassRef' && @classes.key?('Sinatra::Base') && definition_ancestors(app['name']).include?('Sinatra::Base')
          dispatch(arguments[0],'prototype',[],record,ins)
        end
        if app && %w[Instance ClassRef Closure].include?(app['kind']) && !(app['kind']=='Instance' && app['class']=='Host::Rack::Application')
          boundary=dispatch(class_value('Host::Rack::Boundary'),'new',arguments,record,ins)
          wrapper=dispatch(class_value('Host::Rack::Application'),'new',[boundary],record,ins)
          return super(receiver,name,[wrapper],record,ins,block:block,keywords:keywords)
        end
      end
      if object && object['kind']=='ClassRef' && object['name']=='Host::Regexp' && name.start_with?('__wit_')
        op=ChiburuWIT::OPS.find{|entry|entry['interface']=='regexp' && '__wit_'+entry['ruby_name']==name}
        if op
          core_arity!(arguments,op['params'].length)
          values=op['params'].keys.zip(arguments.map{|v|wit_export_value(v)}).to_h
          request=InitializationCodec.encode({'kind'=>'record','fields'=>op['params']},values)
          node=ENV.fetch('NODE', 'node')
          peers=Thread.current[:chiburu_wit_initialization_peers]
          if peers
            unless @wit_initialization_peer
              @wit_initialization_peer=InitializationPeer.new(node,File.join(__dir__,'initialize-host.mjs'))
              peers << @wit_initialization_peer
            end
            begin
              index=ChiburuWIT::OPS.select{|entry|entry['interface']=='regexp'}.index(op)
              bytes=@wit_initialization_peer.call(index,request)
            rescue InitializationPeer::Error=>error
              core_error('RegexpError',error.message)
            end
          else
            bytes,error,status=Open3.capture3(node,File.join(__dir__,'initialize-host.mjs'),op['name'],stdin_data:request,binmode:true)
            core_error('RegexpError',error) unless status.success?
          end
          return wit_import_value(InitializationCodec.decode(op['result']['args'][0],bytes))
        end
      end
      super
    end
    def wit_export_value(value)
      object=core_object(value)
      return value unless object
      case object['kind']
      when 'String' then [object['bytes']].pack('H*')
      when 'Array' then object['elements'].map{|v|wit_export_value(v)}
      when 'Hash' then object['entries'].to_h{|k,v|[wit_export_value(k),wit_export_value(v)]}
      when 'Float' then [object['bits']].pack('Q<').unpack1('E')
      else core_error('TypeError','unsupported WIT initialization value')
      end
    end
    def wit_import_value(value)
      case value
      when Hash then allocate('Hash','entries'=>value.map{|k,v|[wit_import_value(k),wit_import_value(v)]})
      when Array then allocate('Array','elements'=>value.map{|v|wit_import_value(v)})
      else string_core_value(value)
      end
    end
  end
end
ChiburuPrototype::RubyIR::InitializationVM.prepend(ChiburuWIT::InitializationHost)
