// Single-process native Host adapter. Ruby Values and reply frames use the
// same ABI as the Worker adapter; only the transport is target-specific.
use std::io::{BufRead, Read, Write};

fn cli_string(value: Value) -> Result<std::vec::Vec<u8>, std::string::String> {
    if !is_str(value) { return Err("Host argument must be a String".into()); }
    let len = host_string_len(value);
    Ok((0..len).map(|i| host_string_byte(value, i) as u8).collect())
}

fn cli_reply(bytes: &[u8], kind: Value) -> Value {
    let Ok(len) = u32::try_from(bytes.len()) else { memory_oom(); };
    if host_reply_set_len(len) != 1 { memory_oom(); }
    unsafe { core::ptr::copy_nonoverlapping(bytes.as_ptr(), host_reply_ptr(), bytes.len()); }
    kind
}

fn cli_io(id: u32, args: &[Value]) -> Result<Value, std::string::String> {
    let resource = cli_string(args[0])?;
    match (id, resource.as_slice(), args.len()) {
        (1, b"stdin://", 1) => {
            let mut line = std::vec::Vec::new();
            let size = std::io::stdin().lock().take(MEMORY_MAX as u64 + 1)
                .read_until(b'\n', &mut line).map_err(|e| format!("stdin: {e}"))?;
            if size == 0 { return Ok(V_NIL); }
            if size > MEMORY_MAX { return Err("stdin line exceeds VM memory limit".into()); }
            std::str::from_utf8(&line).map_err(|_| "stdin must be UTF-8".to_string())?;
            Ok(cli_reply(&line, HOST_REPLY_STRING))
        }
        (1, b"argv://", 1) => {
            let values: Result<std::vec::Vec<_>, _> = std::env::args_os().skip(1)
                .map(|v| v.into_string().map_err(|_| "argv must be UTF-8".to_string())).collect();
            let values = values?;
            let mut frame = std::vec![HOST_VALUE_ARRAY];
            frame.extend_from_slice(&(values.len() as u32).to_le_bytes());
            for value in values {
                frame.push(HOST_VALUE_STRING);
                frame.extend_from_slice(&(value.len() as u32).to_le_bytes());
                frame.extend_from_slice(value.as_bytes());
            }
            Ok(cli_reply(&frame, HOST_REPLY_VALUE))
        }
        (2, b"stdout://", 2) => {
            let bytes = cli_string(args[1])?;
            let mut out = std::io::stdout().lock();
            out.write_all(&bytes).and_then(|_| out.flush()).map_err(|e| format!("stdout: {e}"))?;
            Ok(V_NIL)
        }
        _ => Err(format!("unsupported CLI Host operation: {}", std::string::String::from_utf8_lossy(&resource))),
    }
}

unsafe fn call(id: u32, argc: u32, args: *const Value, kwc: u32, _keys: *const u32, _values: *const Value) -> Value {
    #[cfg(chiburu_focus_capture)] {
        // Build-time execution must never consume stdin, observe argv, or write stdout.
        eprintln!("host call before focus");
        std::process::exit(2);
    }
    let result = if kwc != 0 || argc == 0 || argc > 2 {
        Err("invalid CLI Host arguments".to_string())
    } else {
        cli_io(id, unsafe { core::slice::from_raw_parts(args, argc as usize) })
    };
    match result {
        Ok(value) => value,
        Err(message) => cli_reply(message.as_bytes(), HOST_REPLY_ERROR),
    }
}

fn cli_hash(name: &[u8]) -> u32 {
    name.iter().fold(2166136261u32, |hash, byte| (hash ^ *byte as u32).wrapping_mul(16777619))
}

#[cfg(chiburu_focus_capture)] include!("native_focus.rs");

fn main() {
    #[cfg(not(chiburu_focus_capture))]
    let bytecode = include_bytes!(env!("CHIBURU_CLI_BYTECODE"));
    #[cfg(chiburu_focus_capture)]
    let bytecode = std::fs::read(std::env::args_os().nth(1).expect("capture bytecode path"))
        .expect("capture bytecode");
    host_reset();
    let host = host_define_module(cli_hash(b"Host"), 0);
    if host == 0 || host_define_singleton_method(host, cli_hash(b"read"), 1) != 1
        || host_define_singleton_method(host, cli_hash(b"write"), 2) != 1 {
        eprintln!("Chiburu: Host registration failed");
        std::process::exit(1);
    }
    if bytecode.len() > MAX_PROGRAM { eprintln!("Chiburu: program too large"); std::process::exit(1); }
    unsafe { core::ptr::copy_nonoverlapping(bytecode.as_ptr(), program_ptr(), bytecode.len()); }
    let result = run(bytecode.len() as u32);
    #[cfg(chiburu_focus_capture)] { native_focus_finish(result); return; }
    if result < -(1i64 << 62) {
        #[cfg(op_message)] {
            let length = error_message_len() as usize;
            let message = if length == 0 { &[] } else { unsafe { core::slice::from_raw_parts(error_message_ptr(), length) } };
            eprintln!("Chiburu: VM {}: {}", result.wrapping_sub(i64::MIN), std::string::String::from_utf8_lossy(message));
        }
        #[cfg(not(op_message))] eprintln!("Chiburu: VM {}", result.wrapping_sub(i64::MIN));
        std::process::exit(1);
    }
    unsafe { native_memory_reset(); }
}
