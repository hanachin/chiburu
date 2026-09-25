// Low 128 bits of a product, using only 32/64-bit multiplication.
// Needed by libm's software sqrt on the minimal wasm compiler-builtins setup.
#[unsafe(no_mangle)]
pub extern "C" fn __multi3(a: u128, b: u128) -> u128 {
    let al = a as u64; let bl = b as u64;
    let a0 = al & 0xffff_ffff; let a1 = al >> 32;
    let b0 = bl & 0xffff_ffff; let b1 = bl >> 32;
    let p00 = a0 * b0;
    let mid = (p00 >> 32) + a1 * b0;
    let mid_low = (mid & 0xffff_ffff) + a0 * b1;
    let low = (p00 & 0xffff_ffff) | (mid_low << 32);
    let high = (a1 * b1).wrapping_add(mid >> 32).wrapping_add(mid_low >> 32)
        .wrapping_add(((a >> 64) as u64).wrapping_mul(bl))
        .wrapping_add(al.wrapping_mul((b >> 64) as u64));
    ((high as u128) << 64) | low as u128
}
