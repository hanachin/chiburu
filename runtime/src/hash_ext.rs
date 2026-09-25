// Internal IREP dispatch for Hash extensions.
fn hash_ext_core(hash:u32)->Option<(usize,usize,usize)>{
    let hash=canonical_hash_method(hash);
    match hash {
        #[cfg(chiburu_core_113)]
        4214242162=>Some((113,1,255)), // merge!
        #[cfg(chiburu_core_114)]
        1983457721=>Some((114,0,255)), // values_at
        #[cfg(chiburu_core_115)]
        2705491686=>Some((115,0,0)), // compact
        #[cfg(chiburu_core_116)]
        2730109765=>Some((116,0,0)), // compact!
        #[cfg(chiburu_core_117)]
        3376076060=>Some((117,0,0)), // delete_if
        #[cfg(chiburu_core_118)]
        3321249737=>Some((118,0,1)), // flatten
        #[cfg(chiburu_core_119)]
        829202337=>Some((119,0,0)), // invert
        #[cfg(chiburu_core_120)]
        2378885174=>Some((120,0,0)), // keep_if
        #[cfg(chiburu_core_121)]
        2499223986=>Some((121,1,1)), // <=
        #[cfg(chiburu_core_122)]
        957132539=>Some((122,1,1)), // <
        #[cfg(chiburu_core_123)]
        284975636=>Some((123,1,1)), // >=
        #[cfg(chiburu_core_124)]
        990687777=>Some((124,1,1)), // >
        #[cfg(chiburu_core_125)]
        3596784555=>Some((125,1,255)), // dig
        #[cfg(chiburu_core_126)]
        3647543384=>Some((126,0,0)), // transform_keys
        #[cfg(chiburu_core_127)]
        3111224955=>Some((127,0,0)), // transform_keys!
        #[cfg(chiburu_core_128)]
        3252069410=>Some((128,0,0)), // transform_values
        #[cfg(chiburu_core_129)]
        669266105=>Some((129,0,0)), // transform_values!
        #[cfg(chiburu_core_130)]
        1737076817=>Some((130,0,255)), // slice
        #[cfg(chiburu_core_131)]
        1841348688=>Some((131,0,255)), // slice!
        #[cfg(chiburu_core_132)]
        950914032=>Some((132,0,255)), // except
        _=>None,
    }
}
