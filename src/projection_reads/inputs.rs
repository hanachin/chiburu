//! Separate a projected graph into an exact skeleton and a row of
//! variable leaves. Object and parameter indices belong to the graph,
//! never to the heap of a particular caller.
use super::{Field, Graph, Kind, State, Value};
use crate::{
    builtins::Failure,
    expr::{Encoding, Types},
    integer_limits::{IntegerDomain, FINITE_LIMIT, MAXIMUM, MINIMUM},
    request_environment::{self, Domain},
};

pub(crate) type Values = [i64; FINITE_LIMIT];
pub(crate) type Row = Vec<Leaf>;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Leaf {
    // Folded cell tests require the finite set. A read-only integer
    // can also use the ordinary bounded-interval parameter.
    Cell(Values),
    Integer(IntegerDomain),
    Boolean(Option<bool>),
    String(Option<Encoding>, bool),
}

impl Leaf {
    pub(crate) fn join(self, other: Self) -> Option<Self> {
        use Leaf::*;
        if self == other { return Some(self); }
        Some(match (self, other) {
            (Cell(a), Cell(b)) => match IntegerDomain::Finite(a).union(IntegerDomain::Finite(b)) {
                IntegerDomain::Finite(values) => Cell(values),
                IntegerDomain::Range(..) => return None,
            },
            (Integer(a), Integer(b)) => Integer(a.union(b)),
            (Boolean(_), Boolean(_)) => Boolean(None),
            (String(a, valid), String(b, also_valid)) =>
                String(if a == b { a } else { None }, valid && also_valid),
            _ => return None,
        })
    }

    pub(crate) fn kind(self, template: &Kind) -> Kind {
        match self {
            Self::Integer(IntegerDomain::Finite(values)) if values[0] != values[FINITE_LIMIT - 1] =>
                Kind::FiniteInt(values),
            Self::Integer(domain) => {
                let (low, high) = domain.bounds();
                Kind::ProjectedInt { types: Types::INT, low, high }
            }
            Self::Boolean(_) => Kind::Bool,
            Self::String(encoding, valid) => {
                let types = template.bytes().unwrap();
                match encoding {
                    Some(encoding) => Kind::ProjectedBytes { types, encoding, valid },
                    None => Kind::BytesWithRuntimeEncoding { types, valid, non_binary: false },
                }
            }
            Self::Cell(_) => unreachable!("cell kinds do not depend on integer sets"),
        }
    }
}

/// Exists only between preparation and admission of this call. Widening
/// an older cell would invalidate other aliases and earlier callers.
#[derive(Clone, Debug)]
pub(crate) struct Fresh {
    pub(crate) pointer: Value,
    pub(crate) owner: Value,
    pub(crate) field: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Column {
    Cell(usize),
    Integer(usize, String),
    Boolean(usize, String),
    Parameter(usize),
}

impl Graph {
    pub(crate) fn normalize(
        &mut self, args: &[Value], fresh: &[Fresh], row: &mut Row, retags: bool,
    ) -> Vec<Column> {
        let mut columns = Vec::new();
        for (index, object) in self.objects.iter_mut().enumerate() {
            for (name, field) in &mut object.fields {
                match field {
                    Some(Field::Cell(i, domain)) if fresh.iter().any(|f| f.pointer == args[*i]) => {
                        let Some(values) = domain.candidates() else { continue };
                        if !columns.contains(&Column::Cell(*i)) {
                            columns.push(Column::Cell(*i));
                            row.push(Leaf::Cell(values));
                        }
                        *domain = Domain::integers([0; FINITE_LIMIT]);
                    }
                    Some(Field::Scalar(value @ Value::Integer(_))) => {
                        let Ok(n) = value.small() else { continue };
                        if !(MINIMUM..=MAXIMUM).contains(&i128::from(n)) { continue; }
                        columns.push(Column::Integer(index, name.clone()));
                        row.push(Leaf::Integer(IntegerDomain::Finite([n; FINITE_LIMIT])));
                        *value = Value::int(0);
                    }
                    Some(Field::Scalar(Value::Bool(b))) => {
                        columns.push(Column::Boolean(index, name.clone()));
                        row.push(Leaf::Boolean(Some(*b)));
                        *b = false;
                    }
                    _ => {}
                }
            }
        }
        for (i, kind) in self.parameters.iter_mut().enumerate() {
            match *kind {
                Kind::ProjectedInt { types: Types::INT, low, high } => {
                    row.push(Leaf::Integer(if low == high { IntegerDomain::Finite([low; FINITE_LIMIT]) }
                        else { IntegerDomain::Range(low, high) }));
                    *kind = Kind::Int;
                }
                Kind::ProjectedBytes { types, encoding, valid } if retags => {
                    row.push(Leaf::String(Some(encoding), valid));
                    *kind = Kind::BytesWithRuntimeEncoding { types, valid: false, non_binary: false };
                }
                _ => continue,
            }
            columns.push(Column::Parameter(i));
        }
        columns
    }

    /// Apply only to the graph which supplied the row. All existing
    /// indices stay stable, including slots shared through several roots.
    pub(crate) fn specialize(
        &mut self, state: &mut State, args: &mut Vec<Value>, fresh: &[Fresh],
        columns: &[Column], input: &Row, group: &Row,
    ) -> Result<(), Failure> {
        for (i, column) in columns.iter().enumerate() {
            if input[i] == group[i] { continue; }
            match column {
                Column::Cell(index) => {
                    let Leaf::Cell(values) = group[i] else { return Err("expected cell domain".into()) };
                    let cell = fresh.iter().find(|f| f.pointer == args[*index])
                        .ok_or("projected field is not a fresh cell")?;
                    let binding = state.object(&cell.owner)?.ivars.get(&cell.field)
                        .and_then(request_environment::shared)
                        .filter(|(pointer, _)| **pointer == cell.pointer)
                        .ok_or("projected field has changed binding")?;
                    let domain = binding.1.union(Domain::integers(values));
                    for object in &mut self.objects {
                        for field in object.fields.values_mut() {
                            if let Some(Field::Cell(j, d)) = field {
                                if j == index { *d = domain; }
                            }
                        }
                    }
                    *state = state.write(&cell.owner, &cell.field,
                        request_environment::cell(cell.pointer.clone(), domain))?;
                }
                Column::Integer(object, name) | Column::Boolean(object, name) => {
                    let field = self.objects[*object].fields.get_mut(name).unwrap();
                    let Some(Field::Scalar(value)) = field else {
                        return Err("expected projected scalar".into());
                    };
                    self.parameters.push(group[i].kind(&Kind::Int));
                    args.push(value.clone());
                    *field = Some(Field::Parameter(args.len() - 1));
                }
                Column::Parameter(index) => self.parameters[*index] = group[i].kind(&self.parameters[*index]),
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::projection_reads::ArgumentReads;
    use indexmap::IndexMap;
    use std::collections::BTreeSet;

    #[test]
    fn exact_skeleton_retains_cycles_aliases_classes_and_missing_fields() {
        let build = |n, alias, cycle, frozen, class: &str, present| {
            let (root, state) = State::default().allocate("Root", "Instance", IndexMap::new(), vec![]);
            let (child, state) = state.allocate(class, "Instance", IndexMap::new(), vec![]);
            let (other, mut state) = state.allocate(class, "Instance", IndexMap::new(), vec![]);
            state = state.write(&root, "@child", child.clone()).unwrap()
                .write(&child, "@n", Value::int(n)).unwrap()
                .write(&child, "@back", if cycle { root.clone() } else { child.clone() }).unwrap();
            if present { state = state.write(&child, "@optional", Value::Nil).unwrap(); }
            if frozen { state.frozen.insert(child.local().unwrap()); }
            let args = [child.clone(), if alias { child } else { other }];
            let reads = ArgumentReads::from([(0, BTreeSet::from([
                vec!["@n".into()], vec!["@back".into()], vec!["@optional".into()]
            ]))]);
            let (mut graph, fields) = Graph::capture_inputs(&state, &root, &[vec!["@child".into()]],
                &args, Some(&reads), false, |_| None).unwrap();
            let mut row = Vec::new();
            let columns = graph.normalize(&fields, &[], &mut row, false);
            assert_eq!(columns, [Column::Integer(1, "@n".into())]);
            (graph, row)
        };
        let (a, left) = build(10, true, true, false, "Child", true);
        let (b, right) = build(20, true, true, false, "Child", true);
        assert_eq!(a, b);
        assert_ne!(left, right);
        assert_ne!(a, build(10, false, true, false, "Child", true).0);
        assert_ne!(a, build(10, true, false, false, "Child", true).0);
        assert_ne!(a, build(10, true, true, true, "Child", true).0);
        assert_ne!(a, build(10, true, true, false, "Other", true).0);
        assert_ne!(a, build(10, true, true, false, "Child", false).0);
    }
}
