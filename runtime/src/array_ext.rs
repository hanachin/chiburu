// Internal IREP dispatch for Array extensions; source order is array-extra.rb.
fn array_ext_core(hash:u32)->Option<(usize,usize,usize)>{
    let hash=canonical_array_method(hash);
    match hash {
        #[cfg(chiburu_core_74)]
        3519674212=>Some((74,1,1)), // assoc
        #[cfg(chiburu_core_75)]
        3039195220=>Some((75,1,1)), // rassoc
        #[cfg(chiburu_core_76)]
        3820294696=>Some((76,0,0)), // uniq
        #[cfg(chiburu_core_77)]
        2131452971=>Some((77,0,0)), // uniq!
        #[cfg(chiburu_core_78)]
        671913016=>Some((78,1,1)), // -
        #[cfg(chiburu_core_79)]
        4178332219=>Some((79,1,1)), // |
        #[cfg(chiburu_core_80)]
        588024921=>Some((80,1,1)), // &
        #[cfg(chiburu_core_81)]
        3688814324=>Some((81,0,255)), // union
        #[cfg(chiburu_core_82)]
        3935268418=>Some((82,0,255)), // difference
        #[cfg(chiburu_core_83)]
        1809966536=>Some((83,0,255)), // intersection
        #[cfg(chiburu_core_84)]
        925094811=>Some((84,1,1)), // intersect?
        #[cfg(chiburu_core_85)]
        3321249737=>Some((85,0,1)), // flatten
        #[cfg(chiburu_core_86)]
        2730109765=>Some((86,0,0)), // compact!
        #[cfg(chiburu_core_87)]
        2910765027=>Some((87,1,2)), // fetch
        #[cfg(chiburu_core_88)]
        3932842362=>Some((88,0,255)), // fetch_values
        #[cfg(chiburu_core_89)]
        2984927816=>Some((89,0,3)), // fill
        #[cfg(chiburu_core_90)]
        4015853427=>Some((90,0,0)), // reverse_each
        #[cfg(chiburu_core_91)]
        2784296202=>Some((91,0,1)), // rotate
        #[cfg(chiburu_core_92)]
        1806338737=>Some((92,0,1)), // rotate!
        #[cfg(chiburu_core_93)]
        2568710565=>Some((93,0,0)), // reject!
        #[cfg(chiburu_core_94)]
        2378885174=>Some((94,0,0)), // keep_if
        #[cfg(chiburu_core_95)]
        17212644=>Some((95,0,0)), // select!
        #[cfg(chiburu_core_96)]
        3332609576=>Some((96,1,255)), // insert
        #[cfg(chiburu_core_97)]
        3761877705=>Some((97,0,0)), // bsearch
        #[cfg(chiburu_core_98)]
        1983457721=>Some((98,0,255)), // values_at
        #[cfg(chiburu_core_99)]
        770414443=>Some((99,0,0)), // to_h
        #[cfg(chiburu_core_100)]
        3596784555=>Some((100,1,255)), // dig
        #[cfg(chiburu_core_101)]
        1841348688=>Some((101,1,2)), // slice!
        #[cfg(chiburu_core_102)]
        3224470464=>Some((102,0,0)), // transpose
        #[cfg(chiburu_core_103)]
        3846717740=>Some((103,0,255)), // product
        #[cfg(chiburu_core_104)]
        3928048283=>Some((104,0,0)), // deconstruct
        #[cfg(chiburu_core_105)]
        3187854570=>Some((105,0,1)), // rfind
        #[cfg(chiburu_core_106)]
        218746724=>Some((106,1,1)), // <=>
        #[cfg(chiburu_core_107)]
        210458510=>Some((107,2,2)), // __vm_array_tuples
        #[cfg(chiburu_core_108)]
        1861498683=>Some((108,0,1)), // permutation
        #[cfg(chiburu_core_109)]
        3797594688=>Some((109,1,1)), // combination
        #[cfg(chiburu_core_110)]
        1278700624=>Some((110,1,1)), // repeated_permutation
        #[cfg(chiburu_core_111)]
        614057355=>Some((111,1,1)), // repeated_combination
        _=>None,
    }
}
