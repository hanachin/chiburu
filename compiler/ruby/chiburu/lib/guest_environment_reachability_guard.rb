# frozen_string_literal: true
module ChiburuPrototype
  # Initial ENV values are part of the captured initialization snapshot. A
  # worker-specific environment facade is a separate runtime feature; reject
  # request-reachable ENV reads until that binding exists.
  module GuestEnvironmentReachabilityGuard
    module_function

    def validate_sites!(snapshot)
      source=snapshot.fetch('source_loader',{})
      sites=Array(source['environment_sites'])
      return [] if sites.empty?
      paths=source['record_paths']
      raise Unsupported,'guest ENV record paths are missing' unless paths.is_a?(Hash)
      records=snapshot.fetch('ireps').to_h{|record|[record['id'] || record[:id],record]}
      keys={}
      sites.each do |site|
        unless site.is_a?(Hash)&&site['irep'].is_a?(Integer)&&site['irep']>=0&&site['pc'].is_a?(Integer)&&site['pc']>=0&&site['source_path'].is_a?(String)
          raise Unsupported,'guest ENV source metadata has invalid IREP/PC'
        end
        key=[site['irep'],site['pc']]
        raise Unsupported,'duplicate guest ENV source metadata site' if keys[key]
        keys[key]=true
        record=records[site['irep']]
        instruction=record && record.fetch(:instructions,record['instructions']).find{|ins|(ins['pc'] || ins[:pc])==site['pc']}
        args=instruction && (instruction['args'] || instruction[:args])
        symbols=record && record.fetch(:symbols,record['symbols'])
        valid=instruction && (instruction['op'] || instruction[:op])=='GETCONST' && symbols[args[1]]=='ENV'
        raise Unsupported,'guest ENV source metadata does not match its RITE instruction' unless valid
        raise Unsupported,'guest ENV source path does not match RITE record' unless paths[site['irep'].to_s]==site['source_path']
      end
      inventory=snapshot.fetch('ireps').flat_map do |record|
        id=record['id']||record[:id]
        instructions=record.fetch(:instructions,record['instructions'])
        symbols=record.fetch(:symbols,record['symbols'])
        instructions.filter_map do |ins|
          args=ins['args']||ins[:args]
          [id,ins['pc']||ins[:pc]] if (ins['op']||ins[:op])=='GETCONST'&&symbols[args[1]]=='ENV'
        end
      end
      unless inventory.sort==keys.keys.sort
        raise Unsupported,'guest ENV metadata does not cover the exact saved RITE sites'
      end
      sites
    end
    def check!(snapshot, proof)
      sites=validate_sites!(snapshot)
      return if sites.empty?
      unless proof.is_a?(Hash) && proof['fallback'].nil? && proof['retained_ireps'].is_a?(Array)
        raise Unsupported,'guest ENV reachability could not be proven closed'
      end
      retained=proof.fetch('retained_ireps').to_h{|id|[id,true]}
      sites.each do |site|
        next unless retained[site['irep']]
        location=[site['source_path'],site['line']].compact.join(':')
        raise Unsupported,"request-reachable ENV access requires worker environment injection (#{location})"
      end
    end
  end
end
