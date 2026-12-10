# Generated from host.wit; value conversion is lowered directly to typed IR.
class Host; end
class Host::Timestamp;
def self.now(); __wit_now(); end
def self.local_offset(seconds); __wit_local_offset(seconds); end
def self.local_epoch(year, month, day, hour, minute, second); __wit_local_epoch(year, month, day, hour, minute, second); end
def self.local_dst(seconds); __wit_local_dst(seconds); end
end
