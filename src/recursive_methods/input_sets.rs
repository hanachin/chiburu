//! Plan signatures for complete projected calls. A proposal may forget
//! facts, but never replaces the ordinary body, alias and exit proofs.
use super::{Call, Failure, Function, Kind, Machine, Projection, Registry, Value};
use crate::{
    expr::Types,
    projection_reads::inputs::{Column, Fresh, Leaf, Row},
    read_predicates::IntegerTest,
    request_environment::{Domain, Input},
};
use std::{collections::{BTreeMap, BTreeSet}, rc::Rc};

mod minimum;
mod outputs;

const MAX_INPUTS: usize = 64;
const SEARCH_BUDGET: usize = 100_000;

#[derive(Clone, Debug, PartialEq, Eq)]
enum Argument {
    Integer(usize),
    String(usize),
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Shape {
    entry: Option<String>,
    projection: Projection,
    columns: Vec<Column>,
    arguments: Vec<Argument>,
    kinds: Vec<Kind>,
    environment: Vec<Input>,
    active_exception: Option<usize>,
    distinct_roots: bool,
    ambient_independent: bool,
    transfer_targets: crate::native_transfers::Targets,
}

pub(super) struct Sample {
    shape: Shape,
    row: Row,
}

impl Sample {
    pub(super) fn prepare(
        m: &mut Machine, call: &Call, projection: &mut Projection, fields: &mut Vec<Value>,
        fresh: &[Fresh], kinds: &mut [Kind], args: &[Value], environment: &[Input],
        active_exception: Option<usize>, distinct_roots: bool,
        ambient_independent: bool, transfer_targets: &crate::native_transfers::Targets,
    ) -> Result<Option<Self>, Failure> {
        {
            let pass = m.native_admission.borrow();
            if pass.input_sets_disabled || pass.skip_graph_partitions { return Ok(None); }
        }
        let mut skeleton = projection.clone();
        let mut row = Row::new();
        let retags = m.expressions.borrow().shared_string_retags;
        let columns = skeleton.graph.normalize(fields, fresh, &mut row, retags);
        if columns.is_empty() && !projection.object_inputs { return Ok(None); }
        let mut arguments = Vec::new();
        let mut signature = kinds.to_vec();
        // Only the object-input preflight follows scalar arguments through
        // delegates. Other signatures may dispatch or store by exact value.
        let arity = if projection.object_inputs { call.args.len() } else { 0 };
        for (i, kind) in signature.iter_mut().take(arity).enumerate() {
            if retags {
                let tag = match *kind {
                    Kind::Bytes { types, encoding } if types.contains(Types::BYTES) => Some((types, Leaf::String(Some(encoding), false))),
                    Kind::BytesWithRuntimeEncoding { types, valid, non_binary: false } => Some((types, Leaf::String(None, valid))),
                    _ => None,
                };
                if let Some((types, tag)) = tag {
                    row.push(tag);
                    arguments.push(Argument::String(i));
                    *kind = Kind::BytesWithRuntimeEncoding { types, valid: false, non_binary: false };
                    continue;
                }
            }
            // Recover the actual range even after the online constant limit.
            if !matches!(kind, Kind::Int | Kind::ProjectedInt { types: Types::INT, .. }) { continue; }
            let Some(domain) = m.expressions.borrow().binding_integer_domain(&args[i]) else { continue };
            row.push(Leaf::Integer(domain));
            arguments.push(Argument::Integer(i));
            *kind = Kind::Int;
        }
        if row.is_empty() { return Ok(None); }
        let shape = Shape {
            entry: call.entry.clone(), projection: skeleton, columns, arguments, kinds: signature,
            environment: environment.to_vec(), active_exception,
            distinct_roots, ambient_independent, transfer_targets: transfer_targets.clone(),
        };
        let admission = m.native_admission.borrow();
        let assigned = admission.input_sets.get(&call.rid)
            .and_then(|p| p.graphs.iter().find(|g| g.shape == shape))
            .and_then(|g| g.assignment.get(&row));
        let proposed = if assigned.is_none() {
            outputs::propose(m, call.rid, &shape, &row)
        } else { None };
        if let Some(group) = assigned.or(proposed.as_ref()) {
            projection.graph.specialize(&mut m.state, fields, fresh, &shape.columns, &row, group)?;
            for (i, argument) in shape.arguments.iter().enumerate() {
                let column = shape.columns.len() + i;
                match *argument {
                    Argument::Integer(slot) => kinds[slot] = group[column].kind(&kinds[slot]),
                    Argument::String(slot) if row[column] != group[column] =>
                        kinds[slot] = group[column].kind(&kinds[slot]),
                    _ => {}
                }
            }
        }
        Ok(Some(Self { shape, row }))
    }
}

#[derive(Clone, Debug)]
struct Observed {
    shape: Shape,
    inputs: BTreeSet<Row>,
    bodies: BTreeSet<usize>,
    tests: BTreeMap<usize, Vec<IntegerTest>>,
}

#[derive(Clone, Default, Debug)]
pub(crate) struct Samples(BTreeMap<u64, Vec<Observed>>);

impl Samples {
    // Include successful hits, not just retained function definitions.
    pub(super) fn add(&mut self, sample: Sample, f: &Function) {
        let graphs = self.0.entry(f.rid).or_default();
        let observed = if let Some(i) = graphs.iter().position(|g| g.shape == sample.shape) {
            &mut graphs[i]
        } else {
            graphs.push(Observed { shape: sample.shape, inputs: BTreeSet::new(), bodies: BTreeSet::new(), tests: BTreeMap::new() });
            graphs.last_mut().unwrap()
        };
        if observed.inputs.len() > MAX_INPUTS { return; }
        observed.inputs.insert(sample.row);
        observed.bodies.insert(f.id);
        let offset = f.arguments.len() - f.projection.as_ref().unwrap().graph.parameters.len();
        for (index, column) in observed.shape.columns.iter().enumerate() {
            if let Column::Cell(i) = column {
                f.cell_demands.collect_tests(f.parameters[offset + i], observed.tests.entry(index).or_default());
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Groups {
    shape: Shape,
    assignment: BTreeMap<Row, Row>,
}

#[derive(Clone, Default, Debug, PartialEq, Eq)]
pub(crate) struct Plan {
    graphs: Vec<Groups>,
    runtime_headers: BTreeSet<Rc<str>>,
}

pub(crate) type Table = BTreeMap<u64, Rc<Plan>>;

pub(crate) fn runtime_header(table: &Table, record: u64, key: &str) -> bool {
    table.get(&record).is_some_and(|plan| plan.runtime_headers.contains(key))
}

pub(crate) fn same_graphs(left: &Table, right: &Table, record: u64) -> bool {
    left.get(&record).map_or(&[][..], |p| &p.graphs) == right.get(&record).map_or(&[][..], |p| &p.graphs)
}

pub(super) fn apply_header(table: &Table, record: u64, key: &Rc<str>, kind: &mut Kind) {
    if let Kind::ProjectedBytes { types, .. } | Kind::BytesWithRuntimeEncoding { types, .. } = *kind {
        let widened = Kind::BytesWithRuntimeEncoding { types, valid: false, non_binary: false };
        if *kind == widened { return; }
        let runtime = runtime_header(table, record, key);
        crate::load_hints::inputs::header_plan(record, key, runtime);
        if runtime { *kind = widened; }
    }
}

// A folded true, folded false and a runtime test impose three different
// obligations. Their cross product partitions whole rows, never columns.
fn partition(
    inputs: &BTreeSet<Row>, tests: &BTreeMap<usize, Vec<IntegerTest>>,
) -> Option<BTreeMap<Row, Row>> {
    if !(2..=MAX_INPUTS).contains(&inputs.len()) { return None; }
    let mut groups = BTreeMap::<Vec<Option<bool>>, Vec<Row>>::new();
    for input in inputs {
        let outcome = tests.iter().flat_map(|(&i, tests)| {
            let Leaf::Cell(values) = input[i] else { unreachable!() };
            let d = Domain::integers(values);
            tests.iter().map(move |test| d.finite_integer_predicate(|n| test.matches(n)))
        }).collect();
        groups.entry(outcome).or_default().push(input.clone());
    }
    let mut result = BTreeMap::new();
    let mut budget = SEARCH_BUDGET;
    for rows in groups.into_values() {
        let unions = minimum::solve(&rows, &mut budget)?;
        result.extend(rows.into_iter().zip(unions));
    }
    result.iter().any(|(input, union)| input != union).then_some(result)
}

#[derive(Default)]
struct Headers {
    fixed: BTreeSet<Rc<str>>,
    runtime: BTreeSet<Rc<str>>,
}

pub(crate) fn observe(table: &mut Table, registry: &Registry, replay: bool) -> bool {
    let mut reduces = false;
    let mut methods = BTreeMap::<u64, Headers>::new();
    for f in &registry.functions {
        if !f.environment || f.body.is_none() || f.projection.is_none() { continue; }
        let facts = methods.entry(f.rid).or_default();
        for (input, kind) in f.environment_inputs.iter().zip(&f.kinds[f.source_arity..]) {
            if let Input::Header(key, _) = input {
                match kind {
                    Kind::ProjectedBytes { .. } => { facts.fixed.insert(key.clone()); }
                    Kind::BytesWithRuntimeEncoding { .. } => { facts.runtime.insert(key.clone()); }
                    _ => {}
                }
            }
        }
    }
    for (record, facts) in methods {
        let mut plan = table.get(&record).map(|p| (**p).clone()).unwrap_or_default();
        if !replay { plan.runtime_headers.extend(facts.fixed.intersection(&facts.runtime).cloned()); }
        if let Some(graphs) = registry.input_samples.0.get(&record) {
            for graph in graphs {
                if graph.bodies.len() < 2 && graph.inputs.len() <= MAX_INPUTS { continue; }
                let assignment = partition(&graph.inputs, &graph.tests);
                if replay && !assignment.as_ref().is_some_and(|a|
                    a.values().collect::<BTreeSet<_>>().len() < graph.bodies.len()) { continue; }
                if plan.graphs.iter().find(|g| g.shape == graph.shape).map(|g| &g.assignment) == assignment.as_ref() {
                    continue;
                }
                plan.graphs.retain(|g| g.shape != graph.shape);
                if let Some(assignment) = assignment {
                    reduces = true;
                    plan.graphs.push(Groups { shape: graph.shape.clone(), assignment });
                }
            }
        }
        if plan.graphs.is_empty() && plan.runtime_headers.is_empty() { table.remove(&record); }
        else { table.insert(record, Rc::new(plan)); }
    }
    reduces
}

pub(crate) fn report(table: &Table) -> serde_json::Value {
    let plans: Vec<_> = table.iter().flat_map(|(record, plan)| plan.graphs.iter().map(move |g| {
        serde_json::json!({"record": record, "inputs": g.assignment.len(),
            "groups": g.assignment.values().collect::<BTreeSet<_>>().len()})
    })).collect();
    serde_json::json!(plans)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::PureOp, integer_limits::FINITE_LIMIT};

    fn values(v: &[i64]) -> Leaf {
        let mut result = [*v.last().unwrap(); FINITE_LIMIT];
        result[..v.len()].copy_from_slice(v);
        Leaf::Cell(result)
    }

    #[test]
    fn only_header_decisions_that_can_change_a_callee_are_dependencies() {
        use crate::{expr::Encoding, load_hints::inputs, native_admission::Pass};
        let record = 7;
        let records = BTreeSet::from([record]);
        let key: Rc<str> = "HTTP_X_TEST".into();
        let recorded = Pass::default();
        let mut widened = recorded.clone();
        widened.input_sets.insert(record, Rc::new(Plan {
            runtime_headers: BTreeSet::from([key.clone()]), ..Default::default()
        }));
        let fixed = Kind::ProjectedBytes { types: Types::BYTES, encoding: Encoding::Utf8, valid: true };
        let runtime = Kind::BytesWithRuntimeEncoding { types: Types::BYTES, valid: false, non_binary: false };
        let capture = |pass: &Pass, mut kind| {
            inputs::start(record, 0);
            apply_header(&pass.input_sets, record, &key, &mut kind);
            (kind, inputs::finish())
        };
        let (actual, absent) = capture(&recorded, fixed.clone());
        assert_eq!(actual, fixed);
        assert!(!widened.satisfies_capture_reads(&recorded, &records, &absent));
        let (actual, present) = capture(&widened, fixed);
        assert_eq!(actual, runtime);
        assert!(!recorded.satisfies_capture_reads(&widened, &records, &present));
        let (_, independent) = capture(&recorded, runtime);
        assert!(widened.satisfies_capture_reads(&recorded, &records, &independent));
        assert!(!widened.satisfies_reads(&recorded, &records));
    }

    #[test]
    fn rows_preserve_every_comparison_in_every_column() {
        let tests = BTreeMap::from([
            (0, vec![IntegerTest::Compare(PureOp::GreaterEqual, 400)]),
            (1, vec![IntegerTest::Member(1, vec![8, 9])]),
        ]);
        let pair = |a, b| vec![values(&[a, 500]), values(&[b])];
        let rows = [pair(201, 8), pair(409, 8), pair(411, 9), pair(411, 10)];
        let expected = partition(&rows.iter().cloned().collect(), &tests).unwrap();
        assert_eq!(expected[&rows[1]], vec![values(&[409, 411, 500]), values(&[8, 9])]);
        assert_eq!(expected[&rows[2]], expected[&rows[1]]);
        assert_eq!(expected[&rows[0]], rows[0]);
        assert_eq!(expected[&rows[3]], rows[3]);
        for order in [[3, 1, 2, 0], [2, 0, 3, 1]] {
            let inputs = order.map(|i| rows[i].clone()).into_iter().chain(rows.clone()).collect();
            assert_eq!(partition(&inputs, &tests).unwrap(), expected);
        }
    }

    #[test]
    fn never_plan_an_arbitrary_prefix() {
        let rows = (0..=MAX_INPUTS).map(|i| vec![values(&[i as i64])]).collect();
        assert!(partition(&rows, &BTreeMap::new()).is_none());
    }
}
