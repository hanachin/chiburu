// Internal continuation stored by EXCEPT in the handler's normal register.
// Separate from V_UNWIND, so nested local jumps do not replace a pending return.
const JUMP_MARKER:Value=0x8000_0000_0000_0004;
fn v_jump(destination:usize)->Value{JUMP_MARKER|((destination as u64)<<3)}
fn jump_destination(v:Value)->Option<usize>{
    if v&0xffff_0000_0000_0007==JUMP_MARKER{Some(((v>>3)&0xffff_ffff) as usize)}else{None}
}
fn jump_ensure_target(ir:Irep,position:usize,destination:usize)->Option<usize>{
    let mut best=None;let mut span=usize::MAX;
    for i in 0..ir.clen as usize{
        let p=ir.catch_pos as usize+i*13;let begin=be32(p+1) as usize;let end=be32(p+5) as usize;
        if byte(p)==1 && position>=begin && position<end && !(destination>=begin&&destination<=end) && end-begin<span{
            best=Some(be32(p+9) as usize);span=end-begin;
        }
    }
    best
}
