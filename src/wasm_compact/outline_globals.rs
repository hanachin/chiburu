//! Dispatch varying operands to the original global access or direct call.
use super::binary::{leb_size, type_entry, Module, Rewrite, Signature};
use super::sequence::{indexed, Sequence};

#[derive(Clone, PartialEq, Eq)]
enum Operation {
    Read(u8),
    Write(u8),
    Call(Signature),
}

#[derive(Clone)]
struct Accessor {
    operation: Operation,
    function: usize,
    targets: Vec<usize>,
}

#[derive(Clone, Default)]
pub(super) struct Accessors(Vec<Accessor>);

impl Accessor {
    fn signature(&self) -> Signature {
        match &self.operation {
            Operation::Read(ty) => (vec![0x7f], vec![*ty]),
            Operation::Write(ty) => (vec![*ty, 0x7f], vec![]),
            Operation::Call((parameters, results)) => {
                let mut parameters = parameters.clone();
                parameters.push(0x7f);
                (parameters, results.clone())
            }
        }
    }

    fn body(&self) -> Sequence {
        let (opcode, arguments) = match &self.operation {
            Operation::Read(_) => (0x23, 0),
            Operation::Write(_) => (0x24, 1),
            Operation::Call((parameters, _)) => (0x10, parameters.len()),
        };
        let mut out = Sequence::declarations(&[]);
        super::sequence::signed_constant(&mut out, 2, -64); // No locals. The outer label is the invalid case.
        for _ in &self.targets {
            super::sequence::signed_constant(&mut out, 2, -64);
        }
        indexed(&mut out, 0x20, arguments);
        out.branch(0x0e, &(0..=self.targets.len()).collect::<Vec<_>>());
        for &target in &self.targets {
            out.push(0x0b);
            for argument in 0..arguments {
                indexed(&mut out, 0x20, argument);
            }
            indexed(&mut out, opcode, target);
            out.push(0x0f);
        }
        out.push(11);
        out.push(0);
        out.push(11); // Invalid selector traps.
        out
    }
}

impl Accessors {
    pub(super) fn selector(&mut self, opcode: u8, ty: u8, global: usize, next: usize) -> (usize, usize) {
        let operation = match opcode {
            0x23 => Operation::Read(ty),
            0x24 => Operation::Write(ty),
            _ => unreachable!(),
        };
        self.bind(operation, global, next)
    }

    pub(super) fn callee(&mut self, signature: &Signature, target: usize, next: usize) -> (usize, usize) {
        self.bind(Operation::Call(signature.clone()), target, next)
    }

    fn bind(&mut self, operation: Operation, target: usize, next: usize) -> (usize, usize) {
        let index = self
            .0
            .iter()
            .position(|accessor| accessor.operation == operation)
            .unwrap_or_else(|| {
                self.0.push(Accessor {
                    operation,
                    function: next,
                    targets: vec![],
                });
                self.0.len() - 1
            });
        let accessor = &mut self.0[index];
        let ordinal = accessor
            .targets
            .iter()
            .position(|&candidate| candidate == target)
            .unwrap_or_else(|| {
                accessor.targets.push(target);
                accessor.targets.len() - 1
            });
        (accessor.function, ordinal)
    }

    pub(super) fn len(&self) -> usize {
        self.0.len()
    }

    pub(super) fn install_new(&self, previous: usize, rewrite: &mut Rewrite) {
        for accessor in &self.0[previous..] {
            rewrite.push_helper(accessor.signature(), Sequence::default());
        }
    }

    pub(super) fn finish(&self, module: &Module<'_>, rewrite: &mut Rewrite) {
        for accessor in &self.0 {
            rewrite.helpers[accessor.function - module.ids.len()] = accessor.body();
        }
    }

    pub(super) fn cost(&self) -> usize {
        self.0
            .iter()
            .map(|accessor| {
                let body = accessor.body();
                let mut signature = vec![];
                type_entry(&mut signature, &accessor.signature());
                body.len() + leb_size(body.len()) + signature.len() + 1
            })
            .sum()
    }
}
