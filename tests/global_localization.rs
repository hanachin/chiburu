use chiburu_analysis::wasm_compact::localize_static_globals;

#[test]
fn keeps_a_lazy_memo_in_the_enclosing_request_activation() {
    let source = r#"(module
        (import "host" "value" (func (param i32) (result i32)))
        (global (mut i32) (i32.const 0)) ;; request guard
        (global (mut i32) (i32.const 0)) ;; value (may be nil)
        (global (mut i32) (i32.const 0)) ;; computed flag
        (func (param i32) (result i32)
            global.get 2 i32.eqz
            if
                local.get 0 call 0 global.set 1
                i32.const 1 global.set 2
            end
            global.get 1)
        (func (param i32) (result i32 i32)
            local.get 0 i32.const 1 i32.eq
            if
                local.get 0 call 1 i32.const 11 br 1
            end
            local.get 0 i32.const 2 i32.eq
            if
                local.get 0 call 1 i32.const 22 return
            end
            local.get 0 call 1 i32.const 33)
        (func (export "run") (param i32) (result i32 i32 i32)
            global.get 0 i32.eqz
            if
                i32.const 1 global.set 0
                local.get 0 call 2
                i32.const 9 call 1
                return
            end
            i32.const -1 i32.const -1 i32.const -1)
        ALTERNATE_EXPORT)"#;
    let input = wat::parse_str(source.replace("ALTERNATE_EXPORT", "")).unwrap();
    let (output, report) = localize_static_globals(&input).unwrap();
    assert_eq!(report["globals_after"], 1);
    assert_eq!(report["memo_slots_localized"], 2);

    // A Host callback could change the same memo through an unguarded export.
    let alternative = wat::parse_str(source.replace("ALTERNATE_EXPORT", r#"(export "alternate" (func 1))"#)).unwrap();
    assert_eq!(localize_static_globals(&alternative).unwrap().0, alternative);

    let marked = wat::parse_str(source.replace("ALTERNATE_EXPORT",
        r#"(export "__chiburu_global:used" (global 0)) (export "__chiburu_global:heap" (global 3))
           (global (mut i32) (i32.const 1000))"#)).unwrap();
    assert_eq!(localize_static_globals(&marked).unwrap().0, marked);
    let (localized, report) = chiburu_analysis::wasm_compact::localize_release_globals(&marked).unwrap();
    assert_eq!(report["globals_after"], 2);
    assert_eq!(chiburu_analysis::wasm_compact::release_globals::seal(&localized).unwrap().1, ["heap", "used"]);

    if let Some(output_dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let output_dir = std::path::PathBuf::from(output_dir);
        std::fs::write(output_dir.join("memo-before.wasm"), input).unwrap();
        std::fs::write(output_dir.join("memo-after.wasm"), output).unwrap();
    }
}

#[test]
fn localizes_unoptimized_request_state_and_preserves_unread_store_operands() {
    let input = wat::parse_str(r#"(module
        (import "host" "effect" (func (param i32) (result i32)))
        (global (export "__chiburu_global:heap") (mut i32) (i32.const 1000))
        (global (export "__chiburu_global:used") (mut i32) (i32.const 0))
        (global (mut i32) (i32.const 0))
        (global (mut i32) (i32.const 0))
        (func (param i32)
            local.get 0 call 0 global.set 2
            local.get 0 global.set 3)
        (func (result i32) global.get 3)
        (func (export "wit_call") (param i32) (result i32)
            global.get 1
            if i32.const -1 return end
            i32.const 1 global.set 1
            local.get 0 call 1
            call 2))"#).unwrap();
    let (localized, report) = chiburu_analysis::wasm_compact::localize_release_globals(&input).unwrap();
    assert_eq!(report["unread_slots_removed"], 1);
    assert_eq!(report["request_slots_localized"], 1);
    let (output, roles) = chiburu_analysis::wasm_compact::release_globals::seal(&localized).unwrap();
    assert_eq!(roles, ["heap", "used"]);

    if let Some(output_dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let output_dir = std::path::PathBuf::from(output_dir);
        std::fs::write(output_dir.join("unoptimized-before.wasm"), input).unwrap();
        std::fs::write(output_dir.join("unoptimized-after.wasm"), output).unwrap();
    }
}

#[test]
fn moves_only_values_written_on_every_path() {
    let input = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 99)) ;; assigned in both arms
        (global (mut i32) (i32.const 12)) ;; read before assignment in one arm
        (global (export "visible") (mut i32) (i32.const 15))
        (func (export "run") (param i32) (result i32 i32)
            local.get 0
            if
                i32.const 5 global.set 0
                i32.const 10 global.set 1
            else
                i32.const 8 global.set 0
            end
            global.get 0
            global.get 1))"#).unwrap();
    let (_, report) = localize_static_globals(&input).unwrap();
    assert_eq!(report["globals_before"], 3);
    assert_eq!(report["globals_after"], 2);
}

#[test]
fn respects_recursive_and_host_reentrant_writes() {
    let recursive = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 0))
        (func (export "run") (param i32) (result i32)
            local.get 0 global.set 0
            local.get 0 if i32.const 0 call 0 drop end
            global.get 0))"#).unwrap();
    assert_eq!(localize_static_globals(&recursive).unwrap().0, recursive);

    let reentrant = wat::parse_str(r#"(module
        (import "host" "effect" (func))
        (global (mut i32) (i32.const 0))
        (func (export "run") (param i32) (result i32)
            local.get 0 global.set 0
            call 0
            global.get 0))"#).unwrap();
    assert_eq!(localize_static_globals(&reentrant).unwrap().0, reentrant);
}

#[test]
fn permits_a_private_slot_behind_a_one_shot_entry() {
    let input = wat::parse_str(r#"(module
        (import "host" "effect" (func))
        (global (mut i32) (i32.const 0)) ;; one-shot flag
        (global (mut i32) (i32.const 0)) ;; local to the private callee
        (func (param i32) (result i32)
            local.get 0 global.set 1
            call 0
            global.get 1)
        (func (export "run") (param i32) (result i32)
            global.get 0 i32.eqz
            if
                i32.const 1 global.set 0
                local.get 0 call 1 return
            end
            i32.const -1))"#).unwrap();
    let (output, report) = localize_static_globals(&input).unwrap();
    assert_eq!(report["localized_slots"], 1);
    if let Some(output_dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let output_dir = std::path::PathBuf::from(output_dir);
        std::fs::write(output_dir.join("input.wasm"), input).unwrap();
        std::fs::write(output_dir.join("output.wasm"), output).unwrap();
    }

    // A host can also reach the private callee through an unguarded export.
    let alternative = wat::parse_str(r#"(module
        (import "host" "effect" (func))
        (global (mut i32) (i32.const 0))
        (global (mut i32) (i32.const 0))
        (func (param i32) (result i32)
            local.get 0 global.set 1 call 0 global.get 1)
        (func (export "run") (param i32) (result i32)
            global.get 0 i32.eqz
            if i32.const 1 global.set 0 local.get 0 call 1 return end
            i32.const -1)
        (export "alternate" (func 1)))"#).unwrap();
    assert_eq!(localize_static_globals(&alternative).unwrap().0, alternative);
}

#[test]
fn erases_private_save_restore_pairs_without_hiding_a_later_read() {
    let input = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 7))
        (global (mut i32) (i32.const 11))
        (func (export "run") (param i32) (result i32) (local i32 i32)
            global.get 0
            global.get 1 local.set 1
            block
                local.get 0 global.set 0
                local.get 0 global.set 1
                global.get 0 global.get 1 i32.add local.set 2
            end
            global.set 0
            local.get 1 global.set 1
            local.get 2))"#).unwrap();
    let (output, report) = localize_static_globals(&input).unwrap();
    assert_eq!(report["removed_save_restore"], 2);
    if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let dir = std::path::PathBuf::from(dir);
        std::fs::write(dir.join("saved-input.wasm"), input).unwrap();
        std::fs::write(dir.join("saved-output.wasm"), output).unwrap();
    }

    let after_restore = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 7))
        (func (export "run") (result i32) (local i32)
            global.get 0 local.set 0
            i32.const 8 global.set 0
            local.get 0 global.set 0
            global.get 0))"#).unwrap();
    assert_eq!(localize_static_globals(&after_restore).unwrap().0, after_restore);
}

#[test]
fn localizes_zero_initialized_state_only_when_a_call_site_runs_once() {
    let guarded = |continuation| wat::parse_str(format!(r#"(module
        (global (mut i32) (i32.const 0)) ;; entry guard
        (global (mut i32) (i32.const 0)) ;; private counter
        (func (result i32)
            global.get 1 global.get 1 i32.const 1 i32.add global.set 1)
        (func (export "run") (param i32) (result i32)
            global.get 0 i32.eqz
            if
                i32.const 1 global.set 0
                {continuation}
            end
            i32.const -1))"#)).unwrap();

    let once = guarded("call 0 return");
    let (output, report) = localize_static_globals(&once).unwrap();
    assert_eq!(report["localized_once"], 1);
    if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let dir = std::path::PathBuf::from(dir);
        std::fs::write(dir.join("single-input.wasm"), once).unwrap();
        std::fs::write(dir.join("single-output.wasm"), output).unwrap();
    }

    let alternatives = guarded(r#"
        local.get 0
        if (result i32) call 0 else call 0 end
        return"#);
    let (output, report) = localize_static_globals(&alternatives).unwrap();
    assert_eq!(report["localized_once"], 1);
    if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let dir = std::path::PathBuf::from(dir);
        std::fs::write(dir.join("alternatives-input.wasm"), alternatives).unwrap();
        std::fs::write(dir.join("alternatives-output.wasm"), output).unwrap();
    }

    let sequential = guarded("call 0 drop call 0 return");
    assert_eq!(localize_static_globals(&sequential).unwrap().0, sequential);

    let repeated = guarded(r#"
        loop
            call 0
            local.get 0 i32.eq if local.get 0 return end
            br 0
        end"#);
    assert_eq!(localize_static_globals(&repeated).unwrap().0, repeated);
}

#[test]
fn proves_the_initial_zero_again_after_a_complete_restore() {
    let program = |before_restore| wat::parse_str(format!(r#"(module
        (global (mut i32) (i32.const 0)) ;; one-shot entry
        (global (mut i32) (i32.const 0)) ;; private call-local scratch
        (func (param i32) (result i32) (local i32 i32)
            global.get 1 local.set 1
            local.get 0 if i32.const 8 global.set 1 end
            {before_restore}
            global.get 1 local.set 2
            local.get 1 global.set 1
            local.get 2)
        (func (export "run") (result i32 i32)
            global.get 0 i32.eqz
            if
                i32.const 1 global.set 0
                i32.const 1 call 0
                i32.const 0 call 0
                return
            end
            i32.const -1 i32.const -1))"#)).unwrap();

    let input = program("");
    let (output, report) = localize_static_globals(&input).unwrap();
    assert_eq!(report["removed_save_restore"], 1);
    assert_eq!(report["globals_after"], 1);
    if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let dir = std::path::PathBuf::from(dir);
        std::fs::write(dir.join("zero-input.wasm"), input).unwrap();
        std::fs::write(dir.join("zero-output.wasm"), output).unwrap();
    }

    let early = program("local.get 0 if global.get 1 return end");
    assert_eq!(localize_static_globals(&early).unwrap().0, early);
}

#[test]
fn passes_multiple_globals_to_exclusive_readers_and_shifts_existing_locals() {
    let input = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 0))
        (global (mut i64) (i64.const 0))
        (global (mut i32) (i32.const 0))
        (func (param i32) (result i32 i64) (local i32)
            local.get 0 i32.const 2 i32.mul local.set 1
            global.get 0 local.get 1 i32.add global.set 2
            local.get 1 call 1
            global.get 1)
        (func (param i32) (result i32)
            global.get 2 local.get 0 i32.add)
        (func (export "run") (param i32) (result i32 i64 i32 i64)
            local.get 0 global.set 0
            local.get 0 i64.extend_i32_s global.set 1
            i32.const 3 call 0
            i32.const 4 call 0))"#).unwrap();
    let (output, report) = localize_static_globals(&input).unwrap();
    assert_eq!(report["passed_slots"], 3);
    assert_eq!(report["globals_after"], 0);
    if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let dir = std::path::PathBuf::from(dir);
        std::fs::write(dir.join("passed-input.wasm"), input).unwrap();
        std::fs::write(dir.join("passed-output.wasm"), output).unwrap();
    }
}

#[test]
fn keeps_cross_function_slots_with_public_readers_or_reads_before_write() {
    let public = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 0))
        (func (export "read") (result i32) global.get 0)
        (func (export "run") (param i32) (result i32)
            local.get 0 global.set 0 call 0))"#).unwrap();
    assert_eq!(localize_static_globals(&public).unwrap().0, public);

    let before_write = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 1))
        (func (result i32) global.get 0)
        (func (export "run") (param i32) (result i32)
            local.get 0
            if local.get 0 global.set 0 end
            call 0))"#).unwrap();
    assert_eq!(localize_static_globals(&before_write).unwrap().0, before_write);
}

#[test]
fn leaves_a_global_when_an_alternate_caller_can_read_it() {
    let input = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 0))
        (func (result i32) global.get 0)
        (func (export "run") (param i32) (result i32)
            local.get 0 global.set 0 call 0)
        (func (export "read_later") (result i32)
            call 0))"#).unwrap();
    assert_eq!(localize_static_globals(&input).unwrap().0, input);
}

#[test]
fn passes_a_saved_global_to_a_private_reader() {
    let input = wat::parse_str(r#"(module
        (global (mut i32) (i32.const 4))
        (global (mut i32) (i32.const 0))
        (func (param i32) (result i32)
            global.get 0 local.get 0 i32.add)
        (func (export "run") (param i32) (result i32 i32) (local i32 i32)
            global.get 0 local.set 1
            local.get 0 global.set 0
            local.get 0 call 0 local.set 2
            local.get 1 global.set 0
            local.get 0 global.set 1
            local.get 2 global.get 1))"#).unwrap();
    let (output, report) = localize_static_globals(&input).unwrap();
    assert_eq!(report["removed_save_restore"], 1);
    assert_eq!(report["passed_slots"], 1);
    assert_eq!(report["globals_after"], 0);
    if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let dir = std::path::PathBuf::from(dir);
        std::fs::write(dir.join("reader-input.wasm"), input).unwrap();
        std::fs::write(dir.join("reader-output.wasm"), output).unwrap();
    }
}

#[test]
fn forwards_through_two_readers_of_a_closed_call_graph() {
    let program = |extra_export| wat::parse_str(format!(r#"(module
        (global (mut i32) (i32.const 0))
        (global (mut i32) (i32.const 0))
        (func (param i32) (result i32)
            local.get 0 global.get 1 i32.add)
        (func (param i32) (result i32)
            local.get 0 call 0)
        (func (param i32) (result i32)
            local.get 0 call 0)
        (func (export "run") (param i32) (result i32 i32)
            global.get 0 i32.eqz
            if
                i32.const 1 global.set 0
                i32.const 7 call 1
                local.get 0 global.set 1
                i32.const 9 call 2
                return
            end
            i32.const -1 i32.const -1)
        {extra_export})"#)).unwrap();

    let input = program("");
    let (output, report) = localize_static_globals(&input).unwrap();
    assert_eq!(report["passed_slots"], 1);
    assert_eq!(report["forwarded_slots"], 1);
    assert_eq!(report["localized_once"], 1);
    assert_eq!(report["globals_after"], 1);
    if let Some(dir) = std::env::var_os("CHIBURU_LOCAL_GLOBALS_TEST_OUTPUT") {
        let dir = std::path::PathBuf::from(dir);
        std::fs::write(dir.join("forwarded-input.wasm"), input).unwrap();
        std::fs::write(dir.join("forwarded-output.wasm"), output).unwrap();
    }

    let escaped = program(r#"(export "read_elsewhere" (func 1))"#);
    assert_eq!(localize_static_globals(&escaped).unwrap().0, escaped);
}
