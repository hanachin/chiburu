# frozen_string_literal: true
require 'json'
require 'digest'

module ChiburuWIT
  # Deliberately small, rejecting parser. This is not a general WIT parser.
  class Contract
    attr_reader :ir
    PRIMITIVES = %w[string u8 u32 s32 s64 f64 bool].freeze
    def initialize(source, delegated: false)
      # Private static adapters also support tuples and return error records
      # to Ruby. The generated Host bindings only accept string errors.
      @delegated = delegated
      text = source.gsub(%r{//[^\n]*}, '')
      @tokens = text.scan(/->|[a-z][a-z0-9]*(?:-[a-z0-9]+)*|[0-9]+|[^\s]/)
      take('package'); package = ident; take(':'); package += ':' + ident
      take('@'); version = 3.times.map { |i| take('.') if i>0; number }.join('.')
      take(';')
      interfaces = {}
      while peek == 'interface'
        take('interface'); name = ident; take('{'); types = {}; operations = {}
        until peek == '}'
          if peek == 'record'
            take('record'); n = ident; take('{'); fields = {}
            until peek == '}'
              key = ident; take(':'); unique(fields, key, type(types))
              break unless peek == ','
              take(',')
            end
            take('}'); unique(types,n,{'kind'=>'record','fields'=>fields})
          else
            n = ident; take(':'); take('func'); take('('); params = {}
            until peek == ')'
              key = ident; take(':'); unique(params,key,type(types))
              break unless peek == ','
              take(',')
            end
            take(')'); take('->'); result = type(types); take(';')
            raise 'unsupported operation result' unless supported_result?(result)
            unique(operations,n,{'params'=>params,'result'=>result})
          end
        end
        take('}'); unique(interfaces,name,{'types'=>types,'operations'=>operations})
      end
      take('world'); world=ident; take('{'); imports=[]; exports=[]
      until peek == '}'
        direction=ident; raise 'unsupported world item' unless %w[import export].include?(direction)
        name=ident; take(';')
        raise 'unknown/duplicate interface' unless interfaces.key?(name) && !(imports+exports).include?(name)
        (direction=='import' ? imports : exports) << name
      end
      take('}'); raise 'trailing/unsupported WIT' unless @tokens.empty?
      raise 'unused interface' unless (imports+exports).sort==interfaces.keys.sort
      @ir={'package'=>package,'version'=>version,'world'=>world,'interfaces'=>interfaces,
        'profile'=>'typed-buffer-core-v2','source_sha256'=>Digest::SHA256.hexdigest(source)}
      @ir['exports']=exports unless exports.empty?
      @ir['abi_id']=Digest::SHA256.hexdigest(JSON.generate(@ir))[0,24]
    end
    def operations
      ir['interfaces'].flat_map do |interface, spec|
        spec['operations'].map do |name, op|
          op.merge('interface'=>interface,'name'=>name,'class'=>'Host::'+({'json'=>'JSON','d1'=>'D1'}[interface] || interface.split('-').map(&:capitalize).join),
            'ruby_name'=>name.tr('-','_'),'id'=>"wit_#{interface.tr('-','_')}_#{name.tr('-','_')}",
            'module'=>"#{ir['package']}/#{interface}@#{ir['version']}+#{ir['profile']}+#{ir['abi_id']}")
        end
      end
    end
    private
    def supported_result?(result)
      return true if %w[s32 f64].include?(result['kind'])
      return false unless result['kind'] == 'result'
      error = result.fetch('args').fetch(1)
      error['kind'] == 'string' || (@delegated && error['kind'] == 'record' && !error['fields'].empty?)
    end
    def peek = @tokens.first
    def take(expected)
      value=@tokens.shift
      raise "expected #{expected.inspect}, got #{value.inspect}" unless value==expected
      value
    end
    def ident
      s=@tokens.shift
      raise "unsupported identifier #{s.inspect}" unless s && /\A[a-z][a-z0-9]*(?:-[a-z0-9]+)*\z/.match?(s)
      s
    end
    def number
      s=@tokens.shift; raise 'version' unless s && /\A\d+\z/.match?(s)
      s
    end
    def unique(hash,key,value)
      raise "duplicate #{key}" if hash.key?(key)
      hash[key]=value
    end
    def type(types)
      name=ident
      return {'kind'=>name} if PRIMITIVES.include?(name)
      return types.fetch(name) if types.key?(name)
      if @delegated && name == 'tuple'
        take('<')
        args = [type(types)]
        while peek == ','
          take(',')
          args << type(types)
        end
        take('>')
        return {'kind'=>name, 'args'=>args}
      end
      arity={'list'=>1,'option'=>1,'result'=>2}[name]
      raise "unsupported WIT type #{name}" unless arity
      take('<'); args=arity.times.map { |i| take(',') if i>0; type(types) }; take('>')
      {'kind'=>name,'args'=>args}
    end
  end
end
