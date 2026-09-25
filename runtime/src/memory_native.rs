// Native VM-lifetime allocations. Relocation preserves old blocks until reset,
// matching Wasm's bump semantics. Never truncate native pointers to u32.
static mut NATIVE_BLOCKS: std::vec::Vec<(*mut u8, std::alloc::Layout)> = std::vec::Vec::new();
static mut NATIVE_BYTES: usize = 0;

unsafe fn native_memory_reset() { unsafe {
    let blocks = &mut *core::ptr::addr_of_mut!(NATIVE_BLOCKS);
    for (ptr, layout) in blocks.drain(..) { std::alloc::dealloc(ptr, layout); }
    NATIVE_BYTES = 0;
}}

unsafe fn memory_reserve(ptr: *mut u8, capacity: usize, required: usize) -> Option<(*mut u8, usize)> { unsafe {
    if required <= capacity { return Some((ptr, capacity)); }
    if !MEMORY_GROW { return None; }
    let available = MEMORY_MAX.checked_sub(NATIVE_BYTES)?;
    if required > available { return None; }
    let next = required.max(capacity.saturating_mul(2)).min(available);
    let layout = std::alloc::Layout::from_size_align(next, 16).ok()?;
    let out = std::alloc::alloc(layout);
    if out.is_null() { return None; }
    if !ptr.is_null() { core::ptr::copy_nonoverlapping(ptr, out, capacity); }
    (&mut *core::ptr::addr_of_mut!(NATIVE_BLOCKS)).push((out, layout));
    NATIVE_BYTES += next;
    MEMORY_GROWS += 1;
    Some((out, next))
}}
