// Same logical fields as the Wasm capture, never native addresses or heap dumps.
static mut NATIVE_FOCUS_FIELDS: std::vec::Vec<(u32, u32, u32, u64)> = std::vec::Vec::new();

unsafe fn neck_field(kind: u32, index: u32, key: u32, value: u64) {
    unsafe { (&mut *core::ptr::addr_of_mut!(NATIVE_FOCUS_FIELDS)).push((kind, index, key, value)); }
}

fn native_focus_finish(result: i64) {
    let fields = unsafe { &*core::ptr::addr_of!(NATIVE_FOCUS_FIELDS) };
    if result != 0 || fields.iter().filter(|f| f.0 == 0 && f.2 == 0).count() != 1 {
        eprintln!("unsupported state or focus not reached (VM result {result})");
        std::process::exit(2);
    }
    #[cfg(op_puts)] if stdout_len() > 0 {
        eprintln!("output before focus must remain observable");
        std::process::exit(2);
    }
    let mut out = std::io::BufWriter::new(std::io::stdout().lock());
    for (kind, index, key, value) in fields {
        writeln!(out, "{kind} {index} {key} {value}").expect("capture output");
    }
    out.flush().expect("capture flush");
}
