// Internal method numbers in string-extra.rb.
fn string_ext_core(hash:u32)->Option<(usize,usize,usize)>{
    let hash=canonical_string_method(hash);
    match hash {
        #[cfg(chiburu_core_133)]
        1571382826=>Some((133,0,0)), // chars
        #[cfg(chiburu_core_134)]
        3940724237=>Some((134,0,0)), // each_char
        #[cfg(chiburu_core_135)]
        846246427=>Some((135,0,0)), // codepoints
        #[cfg(chiburu_core_137)]
        176532340=>Some((137,0,0)), // chr
        #[cfg(chiburu_core_138)]
        3789825596=>Some((138,0,1)), // lines
        #[cfg(chiburu_core_139)]
        697778949=>Some((139,0,255)), // start_with?
        #[cfg(chiburu_core_140)]
        162540600=>Some((140,0,255)), // end_with?
        #[cfg(chiburu_core_141)]
        1841348688=>Some((141,1,2)), // slice!
        #[cfg(chiburu_core_142)]
        3332609576=>Some((142,2,2)), // insert
        #[cfg(chiburu_core_143)]
        4063481551=>Some((143,0,255)), // prepend
        #[cfg(chiburu_core_144)]
        3940613301=>Some((144,3,3)), // __vm_string_justify
        #[cfg(chiburu_core_145)]
        4293286885=>Some((145,1,2)), // ljust
        #[cfg(chiburu_core_146)]
        1250085263=>Some((146,1,2)), // rjust
        #[cfg(chiburu_core_147)]
        93078660=>Some((147,1,2)), // center
        #[cfg(chiburu_core_148)]
        3641267209=>Some((148,1,1)), // partition
        #[cfg(chiburu_core_149)]
        970169977=>Some((149,1,1)), // rpartition
        #[cfg(chiburu_core_150)]
        4273249610=>Some((150,0,0)), // hex
        #[cfg(chiburu_core_151)]
        2940689481=>Some((151,0,0)), // oct
        #[cfg(chiburu_core_152)]
        1951136131=>Some((152,1,1)), // delete_prefix
        #[cfg(chiburu_core_153)]
        3046767110=>Some((153,1,1)), // delete_prefix!
        #[cfg(chiburu_core_154)]
        522207418=>Some((154,1,1)), // delete_suffix
        #[cfg(chiburu_core_155)]
        2596647937=>Some((155,1,1)), // delete_suffix!
        #[cfg(chiburu_core_156)]
        1742509918=>Some((156,0,0)), // +@
        #[cfg(chiburu_core_157)]
        2211297512=>Some((157,0,0)), // -@
        #[cfg(chiburu_core_158)]
        797823401=>Some((158,1,2)), // upto
        #[cfg(chiburu_core_161)]
        730356610=>Some((161,0,0)), // clone
        _=>None,
    }
}
