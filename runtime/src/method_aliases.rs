// Generated from lib/chiburu/method_aliases.rb. Do not edit by hand.
#[inline(always)] fn canonical_array_method(h:u32)->u32{match h{
1737076817=>1947613349, // slice -> []
597743964=>2211460629, // size -> length
110723809=>2272264157, // append -> push
4063481551=>2002081282, // prepend -> unshift
4258742114=>17212644, // filter! -> select!
_=>h}}
#[inline(always)] fn canonical_hash_method(h:u32)->u32{match h{
2035975748=>759847593, // has_key? -> key?
333158536=>759847593, // include? -> key?
2212675508=>759847593, // member? -> key?
1245209046=>1883744943, // has_value? -> value?
597743964=>2211460629, // size -> length
3353852974=>1459296072, // store -> []=
672109684=>4214242162, // update -> merge!
2004231809=>343580968, // each_pair -> each
3353438327=>297952813, // filter -> select
4258742114=>17212644, // filter! -> select!
_=>h}}
#[inline(always)] fn canonical_string_method(h:u32)->u32{match h{
1737076817=>1947613349, // slice -> []
597743964=>2211460629, // size -> length
2895713008=>3941291525, // to_sym -> intern
2574819676=>921413014, // to_str -> to_s
1555467752=>488765235, // next -> succ
3160486763=>4000837974, // next! -> succ!
3155762714=>846246427, // each_codepoint -> codepoints
4124019837=>2516001605, // concat -> <<
_=>h}}
