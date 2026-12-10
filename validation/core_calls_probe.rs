//! Test-only driver for isolated source and baseline records.
use std::{fs, path::Path};

fn run() -> Result<(), String> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let [source, baseline, output] = args.as_slice() else {
        return Err("expected source, baseline and output paths".into());
    };
    let read = |path: &std::ffi::OsStr| -> Result<_, String> {
        let bytes = fs::read(path).map_err(|error| error.to_string())?;
        serde_json::from_slice(&bytes).map_err(|error| error.to_string())
    };
    let app = chiburu_analysis::application::analyze(read(source)?, read(baseline)?)
        .map_err(|error| format!("{error:?}"))?;
    let wasm = chiburu_analysis::wasm::emit(&app)?.wasm;
    fs::write(Path::new(output).join("application.wasm"), wasm).map_err(|error| error.to_string())
}

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(2);
    }
}
