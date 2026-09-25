fn hash_extra_method(h:u32)->bool{
    let h=canonical_hash_method(h);let mut found=false;
    #[cfg(op_hash_to_h)] {found=found||hash_to_h_method(h);}
    #[cfg(op_hash_clear)] {found=found||hash_clear_method(h);}
    #[cfg(op_hash_copy)] {found=found||hash_copy_method(h);}
    #[cfg(op_hash_key)] {found=found||hash_key_method(h);}
    #[cfg(op_hash_values)] {found=found||hash_values_method(h);}
    #[cfg(op_hash_merge_fallback)] {found=found||hash_merge_fallback_method(h);}
    #[cfg(op_hash_flatten_fallback)] {found=found||hash_flatten_fallback_method(h);}
    found
}
