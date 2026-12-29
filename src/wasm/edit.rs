//! A build worker retains one immutable fragment library and the last
//! successfully assembled module. Neither cache borrows an Application.
use super::*;
use crate::{
    function_locals::Assembly,
    wasm_commands::fragments::{Fragments, Keys, Recorded},
};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
};

pub struct EditSession<'s> {
    arena: &'s bumpalo::Bump,
    pub(super) fragments: Fragments<'s>,
    pub(super) recording: Cell<bool>,
    pub(super) proofs: RefCell<[crate::wasm_temporaries::Proofs; 2]>,
    pub(super) previous: RefCell<Option<(Inputs, Assembly)>>,
}

impl<'s> EditSession<'s> {
    pub fn new(symbols: &'s Symbols) -> Self {
        Self {
            arena: &symbols.0,
            fragments: Fragments::default(),
            recording: Cell::new(true),
            previous: RefCell::default(),
            proofs: RefCell::default(),
        }
    }

    pub fn lower<'a>(
        &'a self,
        app: &Application,
        reporter: Option<crate::analysis_log::Reporter>,
        symbols: &'a Symbols,
    ) -> R<LoweredModule<'a>> {
        let result = lower_with_facts(app, reporter, None, None, &symbols.0, Some(self));
        self.recording.set(false);
        result
    }

    pub(super) fn append<'a>(
        &'a self,
        arena: &'a bumpalo::Bump,
        builder: &mut Builder<'a>,
        source: Recorded<'_>,
        offset: &mut usize,
    ) -> R<bool> {
        self.fragments
            .append(self.arena, self.recording.get(), arena, builder, source, offset)
    }
}

// Equality is over typed commands, including operand values, partition and
// order. Symbol names alone cannot identify a body after a graph splice.
#[derive(Default, PartialEq, Eq)]
pub(super) struct Inputs {
    pub functions: Keys,
    pub shell: Code,
    pub addresses: Vec<i32>,
    pub expressions: Rc<[Pending]>,
    pub details: bool,
    pub markers: bool,
}

impl Inputs {
    // The payloads of immutable string imports and data segments are
    // opaque to placement, transport and name resolution. Keep the
    // declaration order, symbols, memory offsets and every code operand.
    fn same_code(&self, next: &Self) -> bool {
        use crate::wasm_commands::{Op, Part};
        let a = &self.shell.parts;
        let b = &next.shell.parts;
        self.details == next.details
            && self.markers == next.markers
            && self.addresses == next.addresses
            && self.expressions == next.expressions
            && self.functions == next.functions
            && a.len() == b.len()
            && a.iter().zip(b).enumerate().all(|(i, (left, right))| {
                if left == right {
                    return true;
                }
                match (left, right) {
                    (Part::Data(x), Part::Data(y)) => x.0 == y.0 && x.1 == y.1,
                    (Part::Word(_), Part::Word(_)) if i >= 2 => matches!(
                        &a[i-2..i], [Part::Open(Op::Import), Part::Word(module)]
                            if module == "\"wasm:js/string-constants\""
                    ),
                    _ => false,
                }
            })
    }
}

pub(super) struct Revision<'a> {
    pub proofs: &'a RefCell<[crate::wasm_temporaries::Proofs; 2]>,
    pub previous: &'a RefCell<Option<(Inputs, Assembly)>>,
    pub inputs: Inputs,
}

impl Revision<'_> {
    pub fn assemble(mut self, plan: Plan<'_>, details: bool, markers: bool) -> R<Assembly> {
        self.inputs.details = details;
        self.inputs.markers = markers;
        let mut previous = self.previous.borrow_mut();
        if let Some((inputs, assembly)) = &*previous {
            if *inputs == self.inputs {
                if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
                    eprintln!("edit wasm unchanged assembly");
                }
                return Ok(assembly.clone());
            }
            if crate::wasm_compact::editing() && inputs.same_code(&self.inputs) {
                if let Some(linked) = crate::wasm_compact::generated::relink(&assembly.release_plan, &plan.module)
                {
                    let (release_plan, report) = linked;
                    let assembly = Assembly {
                        wasm: release_plan.encode()?,
                        release_plan,
                        locals: assembly.locals.clone(),
                        compaction: Rc::new(report),
                    };
                    if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
                        eprintln!("edit wasm relinked literals");
                    }
                    *previous = Some((self.inputs, assembly.clone()));
                    return Ok(assembly);
                }
            }
        }
        // A failed attempt may discard a cache entry. It must never
        // publish a partial module or keep two full input sets alive.
        let prior = previous.take().map(|(_, a)| a.release_plan);
        let assembly = crate::function_locals::assemble_after(
            plan,
            details,
            markers,
            prior.as_ref(),
            Some(&mut self.proofs.borrow_mut()),
        )?;
        *previous = Some((self.inputs, assembly.clone()));
        Ok(assembly)
    }
}

#[test]
fn only_literal_payloads_may_change_during_relinking() {
    use crate::wasm_commands::{self, Part};
    #[chiburu_wasm_templates::lower]
    fn shell(field: &str, n: i32) -> Code {
        format!(
            r#"(module
            (import "wasm:js/string-constants" {field} (global $text externref))
            (func $read (result i32) (i32.const {n})))"#
        )
    }
    let image = |field, n, offset, value| {
        let mut shell = shell(field, n);
        wasm_commands::data(&mut shell, None, offset, &[value]);
        Inputs {
            shell,
            ..Default::default()
        }
    };
    let original = image("\"old\"", 17, 8, 0);
    assert!(original.same_code(&image("\"new\"", 17, 8, 1)));
    assert!(!original.same_code(&image("\"new\"", 18, 8, 1)));
    assert!(!original.same_code(&image("\"old\"", 17, 9, 0)));
    let mut changed = image("\"old\"", 17, 8, 0);
    changed.addresses.push(100);
    assert!(!original.same_code(&changed));
    changed.addresses.clear();
    changed.functions.record(false, &Code::address(Part::Frame(0)));
    assert!(!original.same_code(&changed));
}
