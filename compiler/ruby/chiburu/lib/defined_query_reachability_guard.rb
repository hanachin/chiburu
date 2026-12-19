# frozen_string_literal: true
require_relative 'defined_constant_lowering'
require_relative 'regexp_literal_lowering'
require 'digest'
module ChiburuPrototype
  # Validates source-lowered sites independently from the reachability policy.
  module DefinedQueryReachabilityGuard
    module_function

    def validate_sites!(snapshot)
      source_loader = snapshot.fetch('source_loader', {})
      sites = Array(source_loader['query_sites']) + Array(source_loader['initialization_only_api_sites'])
      return [] if sites.empty?
      records_by_path=source_loader['record_paths']
      plan=source_loader['plan']
      plan_callsites=plan.is_a?(Hash) ? plan['callsites'] : nil
      unless source_loader['version']=='callsite-loader-v1' && records_by_path.is_a?(Hash) && plan_callsites.is_a?(Array)
        raise Unsupported,'saved graph defined? query metadata is missing or invalid'
      end
      unless records_by_path.all?{|id,path|id.is_a?(String)&&id.match?(/\A(?:0|[1-9][0-9]*)\z/)&&path.is_a?(String)}&&records_by_path.keys.map(&:to_i).uniq.length==records_by_path.length
        raise Unsupported,'saved graph defined? record paths are invalid'
      end
      records = snapshot.fetch('ireps').to_h { |record| [record.fetch('id'), record] }
      is_runtime_site=->(row){row.is_a?(Hash)&&(row['kind'].to_s.start_with?('defined_')||row['kind']=='regexp_literal')}
      expected=plan_callsites.select(&is_runtime_site)
      query_rows=Array(source_loader['query_sites']).select(&is_runtime_site)
      plan_keys=expected.map{|row|row.reject{|key,_|%w[irep pc].include?(key)}}
      static_paths=Array(plan['files']).filter_map{|item|item['path'] if item.is_a?(Hash)}
      extras=query_rows.reject{|row|plan_keys.include?(row.reject{|key,_|%w[irep pc].include?(key)})}
      valid_eval_extras=extras.all? do |row|
        operand = case row['kind']
                  when 'defined_method_call' then row['method']
                  when 'defined_instance_variable' then row['instance_variable']
                  end
        operand.is_a?(String) && row['source_path'].is_a?(String) && !static_paths.include?(row['source_path']) &&
          row['token']==Digest::SHA256.hexdigest("#{row['source_path']}:#{row['start_offset']}:#{operand}")[0,12]
      end
      unless query_rows.length>=expected.length&&expected.all?{|candidate|query_rows.any?{|row|row.reject{|key,_|%w[irep pc].include?(key)}==candidate}}&&valid_eval_extras
        raise Unsupported,'saved graph defined? query metadata is incomplete'
      end
      registered={}
      sites.each do |site|
        unless site.is_a?(Hash) && site['irep'].is_a?(Integer) && site['irep'] >= 0 && site['pc'].is_a?(Integer) && site['pc'] >= 0
          raise Unsupported,'source-lowered query site has an invalid IREP/PC'
        end
        kind=site['kind']
        token=site['token']
        unless (kind.to_s.start_with?('defined_')||kind=='regexp_literal')&&token.is_a?(String)&&token.match?(kind=='regexp_literal' ? /\A[0-9a-f]{16}\z/ : /\A[0-9a-f]{12}\z/)
          unless %w[kernel_caller kernel_caller_locations].include?(kind)
            raise Unsupported,'saved graph runtime query metadata is malformed'
          end
        end
        prefix={
          'defined_constant'=>DefinedConstantLowering::API_PREFIX,
          'defined_class_variable'=>DefinedConstantLowering::CLASS_VARIABLE_API_PREFIX,
          'defined_instance_variable'=>DefinedConstantLowering::INSTANCE_VARIABLE_API_PREFIX,
          'defined_constant_path'=>DefinedConstantLowering::CONSTANT_PATH_API_PREFIX,
          'defined_method_call'=>DefinedConstantLowering::METHOD_API_PREFIX,
          'defined_forwarding_super'=>DefinedConstantLowering::SUPER_API_PREFIX,
          'regexp_literal'=>RegexpLiteralLowering::API_PREFIX
        }[kind]
        if prefix && site['synthetic_name']!="#{prefix}#{token}__"
          raise Unsupported,'saved graph runtime query kind and selector mismatch'
        end
        irep_id = site['irep']
        pc = site['pc']
        key=[irep_id,pc]
        raise Unsupported,'duplicate saved graph defined? query site' if registered[key]
        registered[key]=true
        record = records[irep_id]
        instruction = record && record.fetch('instructions').find { |ins| ins['pc'] == pc }
        selector = if instruction && GenericReachability::SENDS.include?(instruction['op'])
                     record.fetch('symbols')[instruction.fetch('args')[1]]
                   end
        valid_defined = site['synthetic_name'] && selector == site['synthetic_name'] && selector.to_s.start_with?(DefinedConstantLowering::API_PREFIX, DefinedConstantLowering::CLASS_VARIABLE_API_PREFIX, DefinedConstantLowering::INSTANCE_VARIABLE_API_PREFIX, DefinedConstantLowering::CONSTANT_PATH_API_PREFIX, DefinedConstantLowering::METHOD_API_PREFIX, DefinedConstantLowering::SUPER_API_PREFIX)
        valid_regexp_literal = site['kind']=='regexp_literal' && site['synthetic_name'] && selector==site['synthetic_name'] && selector.to_s.start_with?(RegexpLiteralLowering::API_PREFIX)
        valid_init_api = %w[kernel_caller kernel_caller_locations].include?(site['kind']) && selector == site['kind'].delete_prefix('kernel_')
        unless instruction && (valid_defined || valid_regexp_literal || valid_init_api)
          raise Unsupported, 'source-lowered initialization API metadata does not match its RITE instruction'
        end
        unless record['id']==irep_id&&site['source_path'].is_a?(String)&&records_by_path[irep_id.to_s]==site['source_path']
          raise Unsupported,'saved graph runtime query source path/IREP mismatch'
        end
        if kind.to_s.start_with?('defined_')||kind=='regexp_literal'
          call=AppKeywordEntry.decode_call(%w[SSEND0 SEND0].include?(instruction['op']) ? 0 : instruction['args'][2])
          expected_arity=case kind
            when 'defined_constant','defined_class_variable','defined_instance_variable','defined_constant_path' then 2
            when 'defined_method_call' then site['receiver_kind']=='self' ? 4 : 3
            when 'defined_forwarding_super' then 1
            when 'regexp_literal' then 3
          end
          unless expected_arity&&!call[:packed_positional]&&call[:positional_count]==expected_arity&&call[:keyword_count].zero?&&!call[:packed_keywords]
            raise Unsupported,'saved graph runtime query argument layout mismatch'
          end
          block_op=%w[SENDB SSENDB].include?(instruction['op'])
          if kind=='defined_method_call'&&((site['receiver_kind']=='local')!=block_op)
            raise Unsupported,'saved graph defined? method block layout mismatch'
          end
          if kind=='defined_method_call'&&!%w[implicit self local constant constant_path].include?(site['receiver_kind'])
            raise Unsupported,'saved graph defined? receiver kind is unsupported'
          end
          if %w[defined_method_call defined_instance_variable].include?(kind)
            wanted = kind == 'defined_method_call' ? [site['method'],token,site['receiver_kind']] : [site['instance_variable'],token]
            reg=instruction['args'][0]+1
            wanted.each_with_index do |literal,index|
              unless source_query_literal(record,instruction['pc'],reg+index)==literal
                raise Unsupported,'saved graph defined? literal arguments do not match RITE'
              end
            end
          end
        end
      end
      sites
    end

    def source_query_literal(record,pc,register)
      instruction=record.fetch('instructions').select{|ins|ins['pc']<pc&&ins['args'][0]==register}.max_by{|ins|ins['pc']}
      return unless instruction&&instruction['op']=='STRING'
      entry=record.fetch('pool')[instruction['args'][1]]
      return unless entry&&entry['type']==0&&entry['bytes'].is_a?(String)
      [entry['bytes']].pack('H*').force_encoding(Encoding::UTF_8)
    end

    def check!(snapshot, proof)
      sites = validate_sites!(snapshot)
      return if sites.empty?
      unless proof.is_a?(Hash) && proof['fallback'].nil? && proof['retained_ireps'].is_a?(Array)
        raise Unsupported, 'defined? query reachability could not be proven closed'
      end
      retained = proof.fetch('retained_ireps').to_h { |id| [id, true] }
      sites.each do |site|
        next unless retained[site['irep']]
        location = [site['source_path'], site['line']].compact.join(':')
        raise Unsupported, "request-reachable source-lowered initialization API is capture-only (#{site['kind']} at #{location})"
      end
    end
  end
end
