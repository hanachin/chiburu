{
let utf=match arena_put_lit(b"UTF-8",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};
let binary=match arena_put_lit(b"ASCII-8BIT",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};
for v in [utf,binary]{unsafe{(&mut *core::ptr::addr_of_mut!(STRING_FROZEN)).as_mut_ptr().add(((v>>3)&0x0fff_ffff) as usize).write(true);}}
[utf,binary]
}
