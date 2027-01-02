//! Request bindings at a typed native call boundary.
use crate::{
    builtins::Failure,
    expr::{Encoding, Expr, Types},
    heap_regions::{Domains, Layer, Regions},
    integer_limits::{IntegerDomain, FINITE_LIMIT, MAXIMUM, MINIMUM},
    machine::{Machine, Step},
    runtime_hashes::{Action, Allocation},
    value::Value,
};
use std::{collections::BTreeMap, rc::Rc};

const CELL: &str = "request-environment-cell";
const EXCEPTION_SLOT: &str = "request-exception-slot";
const ANY_INTEGER: IntegerDomain = IntegerDomain::Range(MINIMUM as i64, MAXIMUM as i64);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Domain {
    pub(crate) types: Types,
    encoding: Option<Encoding>,
    collections: Domains,
    errors: u64,
    integers: Option<IntegerDomain>,
}

impl From<Encoding> for Domain {
    fn from(encoding: Encoding) -> Self {
        Self { types: Types::OPTIONAL_BYTES, encoding: Some(encoding), collections: Domains::default(), errors: 0, integers: None }
    }
}

impl Domain {
    pub(crate) fn integers(values: [i64; FINITE_LIMIT]) -> Self {
        Self { integers: Some(IntegerDomain::Finite(values)), ..Self::cursor() }
    }

    pub(crate) fn candidates(self) -> Option<[i64; FINITE_LIMIT]> {
        if self.types != Types::INT || self.errors != 0 { return None; }
        match self.integers? {
            IntegerDomain::Finite(values) => Some(values),
            _ => None,
        }
    }

    pub(crate) fn finite_integer_predicate(self, predicate: impl Fn(i64) -> bool) -> Option<bool> {
        let values = self.candidates()?;
        let result = predicate(values[0]);
        values[1..].iter().all(|&v| predicate(v) == result).then_some(result)
    }

    pub(crate) fn cursor() -> Self {
        Self { types: Types::INT, encoding: None, collections: Domains::default(), errors: 0, integers: Some(ANY_INTEGER) }
    }

    // A candidate read-only view of a captured Array. Every store
    // must independently establish this contract, including nested calls.
    pub(crate) fn optional_scalar_array() -> Self {
        let scalar = Types::INT.union(Types::BOOL).union(Types::SYMBOL).union(Types::OPTIONAL_BYTES);
        let mut collections = Domains::default();
        collections.levels[0].arrays = scalar.0;
        Self { types: Types::ARRAY.union(Types::NIL), encoding: None,
            collections, errors: 0, integers: None }
    }

    pub(crate) fn of(machine: &Machine, value: &Value) -> Option<Self> {
        Self::for_field(machine, value, &Value::Bool(false))
    }

    pub(crate) fn for_field(machine: &Machine, value: &Value, present: &Value) -> Option<Self> {
        let types = crate::runtime_hashes::type_with_symbol(value)?;
        let arena = machine.expressions.borrow();
        // A zero-iteration binding can still point at the original header.
        // Project its current elements, including changes through aliases.
        let value = if types == Types::ARRAY && !machine.state.array_contents.is_empty() {
            machine.state.array_contents.read(&arena, value)
        } else { value };
        let retyped = |types| match value {
            Value::Dynamic { id, .. } => Value::Dynamic { id: *id, types },
            value => value.clone(),
        };
        let integers = if types.contains(Types::INT) {
            Some(arena.binding_integer_domain(value)?)
        } else {
            None
        };
        let array_values = if types.contains(Types::ARRAY) {
            crate::runtime_hashes::array_domain(machine, &retyped(Types::ARRAY))
        } else {
            Types(0)
        };
        let hash_values = if types.contains(Types::HASH) {
            crate::runtime_hashes::value_domain(&arena, &retyped(Types::HASH))
        } else {
            Types(0)
        };
        let collections = match arena.heap_regions(value) {
            Some(regions) if types.contains(Types::ARRAY.union(Types::HASH)) => regions.whole,
            _ if array_values.0 != 0 || hash_values.0 != 0 => Regions::shared(array_values, hash_values).whole,
            _ => Domains::default(),
        };
        let types = if *present == Value::Bool(true) { types } else { types.union(Types::NIL) };
        Some(Self { types, encoding: arena.encoding(value), collections, errors: 0, integers })
    }

    pub(crate) fn union(self, other: Self) -> Self {
        let encoding = match (self.types.contains(Types::BYTES), other.types.contains(Types::BYTES)) {
            (false, _) => other.encoding,
            (_, false) => self.encoding,
            _ if self.encoding == other.encoding => self.encoding,
            _ => None,
        };
        Self {
            types: self.types.union(other.types), encoding,
            collections: self.collections.union(other.collections),
            errors: self.errors | other.errors,
            integers: match (self.integers, other.integers) {
                (Some(left), Some(right)) => Some(left.union(right)),
                (left, right) => left.or(right),
            },
        }
    }

    pub(crate) fn kind(self) -> crate::recursive_methods::Kind {
        crate::recursive_methods::Kind::Heap(Types::HASH, Some(self.types))
    }

    pub(crate) fn error_candidates(self, shapes: &[crate::native_arguments::Shape]) -> Vec<crate::native_arguments::Shape> {
        shapes.iter().enumerate().filter_map(|(index, shape)| {
            (self.errors & (1 << index) != 0).then(|| shape.clone())
        }).collect()
    }

    pub(crate) fn for_errors(errors: u64) -> Option<Self> {
        (errors != 0).then_some(Self {
            types: Types::NIL, encoding: None, collections: Domains::default(), errors, integers: None,
        })
    }

    pub(crate) fn exception_tags(self) -> u64 { self.errors }

    pub(crate) fn exception_shapes(self) -> u32 {
        self.errors.count_ones()
    }

    pub(crate) fn broad_exception_domain(self) -> bool {
        self.exception_shapes() > 2
    }
}

/// A projected store may learn its field path and the element types of its
/// collection together. Only read a pointer already present in this solve.
pub(crate) fn collection_store_domain(machine: &Machine, input: &Value) -> Option<Domain> {
    let value = machine.resolve(input);
    let pointer = if let Value::Local(id) = &value {
        shared_collection(machine, *id).ok()??
    } else {
        &value
    };
    let types = crate::expr::types(pointer)?;
    if !types.contains(crate::heap_regions::COLLECTIONS)
        || !types.subset(crate::heap_regions::COLLECTIONS.union(Types::NIL))
        || !crate::runtime_hashes::collection_origin(machine, pointer)
    {
        return None;
    }
    Domain::for_field(machine, pointer, &Value::Bool(true))
}

fn shared_collection(machine: &Machine, id: u64) -> Result<Option<&Value>, Failure> {
    let Some(pointer) = machine.state.runtime_hashes.get(&id).or_else(|| machine.state.runtime_arrays.get(&id))
        else { return Ok(None) };
    let object = machine.state.heap.get(&id).ok_or("runtime object binding is missing")?;
    if !matches!(object.class.as_str(), "Hash" | "Array")
        && !machine.world.runtime_classes.represented_hash(&object.class)
    {
        return Err("shared value has an unrepresented collection subclass".into());
    }
    Ok(Some(pointer))
}

/// Convert a source binding to its runtime value, preserving its Ruby aliases.
pub(crate) fn represented(
    machine: &mut Machine, value: &Value,
) -> Result<(Value, Vec<Allocation>), Failure> {
    let value = machine.resolve(value);
    if let Value::Local(id) = &value {
        if let Some(pointer) = shared_collection(machine, *id)? {
            return Ok((pointer.clone(), vec![]));
        }
        if let Some(shared) = crate::fresh_result::share(machine, &value)? {
            return Ok(shared);
        }
        if crate::runtime_hashes::native_receiver(machine, &value).is_some() {
            return crate::runtime_hashes::native_value(machine, &value);
        }
    }
    if crate::runtime_hashes::type_with_symbol(&value).is_some_and(|types| !types.contains(crate::heap_regions::COLLECTIONS)
        || crate::runtime_hashes::collection_origin(machine, &value))
    {
        return Ok((value, vec![]));
    }
    Err("source binding needs a value represented in the native heap".into())
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Input {
    Header(Rc<str>, Option<Rc<Vec<u8>>>),
    Presence(Rc<str>),
    Cell(Rc<str>, Domain, bool),
    // A destination for a forwarded exception, with no assumptions about
    // the previous value. Only the caller owns its concrete type domain.
    ExceptionSlot(Rc<str>),
    Resource(crate::request_resources::Resource),
}

impl Input {
    pub(crate) fn key(&self) -> &str {
        match self {
            Self::Header(key, _) | Self::Presence(key) | Self::Cell(key, _, _) | Self::ExceptionSlot(key) => key,
            Self::Resource(resource) => resource.key(),
        }
    }

    pub(crate) fn bind(&self, machine: &mut Machine, parameter: Value) -> Result<(), Failure> {
        let key = Value::text(self.key());
        let state = &mut machine.state;
        match self {
            Self::Header(_, bytes) => {
                if let (Some(bytes), Some(fact)) = (bytes, text_fact(&parameter)) {
                    state.assumptions.insert(fact, Value::Bytes(bytes.clone()));
                }
                state.env.insert(key, parameter);
            }
            Self::Presence(_) => { state.env_presence.insert(key, parameter); }
            Self::ExceptionSlot(_) => {
                state.env.insert(key, Value::Record(EXCEPTION_SLOT.into(), Rc::new(vec![parameter])));
            }
            Self::Cell(_, domain, non_nil) => {
                state.env.insert(key, cell(parameter.clone(), *domain));
                if *non_nil && domain.errors == 0 {
                    machine.iterator_hash_reads.bind_non_nil(parameter, Types(domain.types.0 & !Types::NIL.0));
                }
            }
            Self::Resource(resource) => {
                use crate::request_resources::{Resource, body};
                let bytes = body(&mut machine.expressions.borrow_mut(), machine.rack_binary);
                let value = resource.allocate(state, Some(&bytes))?;
                if *resource == Resource::Input {
                    *state = state.write(&value, "@position", cell(parameter, Domain::cursor()))?;
                }
            }
        }
        Ok(())
    }
}

const INPUT_TEXT: &str = "request-field-bytes";

pub(crate) fn assume_text(machine: &mut Machine, value: &Value, bytes: Rc<Vec<u8>>) {
    if let Some(fact) = text_fact(value) {
        machine.state.assumptions.insert(fact, Value::Bytes(bytes));
    }
}

fn text_fact(value: &Value) -> Option<Value> {
    let Value::Dynamic { id, .. } = value else { return None };
    let string = Value::Dynamic { id: *id, types: Types::BYTES };
    Some(Value::Record(INPUT_TEXT.into(), vec![string].into()))
}

pub(crate) fn is_text_fact(value: &Value) -> bool {
    matches!(value, Value::Record(kind, _) if kind.as_ref() == INPUT_TEXT)
}

/// A constrained field has these bytes on the present arm. This fact
/// survives a retag but is invalidated by a possible content write.
pub(crate) fn text_bytes(machine: &Machine, value: &Value) -> Option<Rc<Vec<u8>>> {
    let arena = machine.expressions.borrow();
    let mut value = value;
    for _ in 0..32 {
        if let Some(Value::Bytes(bytes)) = text_fact(value).and_then(|fact| machine.state.assumptions.get(&fact)) {
            return Some(bytes.clone());
        }
        let Value::Dynamic { id, .. } = value else { return None };
        match arena.nodes.get(id.0 as usize)? {
            Expr::Copy { value: source } | Expr::Encoded { value: source, .. }
            | Expr::Snapshot { value: source, .. } => value = source,
            _ => return None,
        }
    }
    None
}

/// Only the present arm can use the byte constraint as a String value.
/// ASCII content is valid in every supported String encoding.
pub(crate) fn known_ascii(machine: &Machine, value: &Value) -> Option<Rc<Vec<u8>>> {
    if crate::expr::types(value) != Some(Types::BYTES) { return None; }
    text_bytes(machine, value).filter(|bytes| bytes.is_ascii())
}

pub(crate) fn header_input(machine: &Machine, key: Rc<str>, value: &Value) -> Input {
    let known = text_bytes(machine, value).or_else(|| {
        let arena = machine.expressions.borrow();
        let expected = arena.optional_request_fields.get(key.as_ref())?.as_bytes();
        if !expected.is_ascii() { return None; }
        let value = match value {
            Value::Dynamic { id, .. } => match arena.nodes.get(id.0 as usize)? {
                Expr::Select { yes, no, .. } if *no == Value::Nil => yes,
                Expr::Select { yes, no, .. } if *yes == Value::Nil => no,
                _ => value,
            },
            _ => value,
        };
        let actual = machine.resolve(value);
        let actual = arena.literal_bytes(&actual)?;
        (actual == expected).then(|| Rc::new(actual))
    });
    Input::Header(key, known)
}

pub(crate) type Keys = BTreeMap<Rc<str>, (bool, Option<Domain>)>;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Demand {
    pub(crate) function: usize,
    pub(crate) key: Rc<str>,
    pub(crate) writable: bool,
    pub(crate) domain: Option<Domain>,
}

/// Requirements discovered on sibling paths of one speculative body.
/// The caller retries with their union and discards the incomplete graph.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DemandBatch {
    pub(crate) function: usize,
    pub(crate) keys: Keys,
    pub(crate) observations: usize,
}

impl DemandBatch {
    pub(crate) fn new(function: usize) -> Self {
        Self { function, keys: Keys::new(), observations: 0 }
    }

    fn insert(&mut self, key: Rc<str>, writable: bool, domain: Option<Domain>) {
        let (prior_write, prior_domain) = self.keys.entry(key).or_default();
        *prior_write |= writable;
        *prior_domain = match (*prior_domain, domain) {
            (Some(a), Some(b)) => Some(a.union(b)),
            (a, b) => a.or(b),
        };
    }

    pub(crate) fn collect(&mut self, error: Failure) -> Result<(), Failure> {
        match error {
            Failure::NeedEnvironment(demand) if demand.function == self.function => {
                self.insert(demand.key, demand.writable, demand.domain);
                self.observations += 1;
            }
            Failure::NeedEnvironmentBatch(other) if other.function == self.function => {
                for (key, (writable, domain)) in other.keys {
                    self.insert(key, writable, domain);
                }
                self.observations += other.observations;
            }
            other => return Err(other),
        }
        Ok(())
    }

    /// A shared cell at the entry already has its representation. Retrying
    /// this call with a larger exception mask cannot change the cell it was
    /// given. A nested caller, however, can still learn a wider parameter.
    pub(crate) fn only_adds_bound_exception_tags(&self, caller: &Machine) -> bool {
        caller.native_frame.is_none() && !self.keys.is_empty() && self.keys.iter().all(|(key, entry)| {
            let (true, Some(observed)) = *entry else { return false };
            let Some((_, prior)) = caller.state.env.get(&Value::text(key)).and_then(shared) else {
                return false;
            };
            let joined = prior.union(observed);
            prior.errors != 0 && joined.errors != prior.errors
                && joined == Domain { errors: joined.errors, ..prior }
        })
    }

    pub(crate) fn single(demand: Demand) -> Self {
        let mut batch = Self::new(demand.function);
        batch.insert(demand.key, demand.writable, demand.domain);
        batch.observations = 1;
        batch
    }
}

pub(crate) fn demand(machine: &Machine, key: &[u8], writable: bool) -> Failure {
    let Some(frame) = &machine.native_frame else {
        return "request environment demand outside a native call".into();
    };
    let Ok(key) = std::str::from_utf8(key) else {
        return "native request environment key is not UTF-8".into();
    };
    if key.len() > 128 || key == "rack.version" {
        return "native request environment key needs an independent resource contract".into();
    }
    Failure::NeedEnvironment(Demand { function: frame.function, key: key.into(), writable, domain: None })
}

/// Follow ordinary Rack bindings on the isolated discovery state. Its caller
/// records the demand and discards the entire provisional graph before emission.
pub(crate) fn discover_access(
    machine: &mut Machine, demand: &mut Demand, method: &str, assigned: Option<&Value>, membership: bool,
) -> Value {
    let key = Value::text(&demand.key);
    let previous = value(machine, demand.key.as_bytes());
    if let Some(assigned) = assigned {
        let assigned = machine.resolve(assigned);
        demand.domain = Domain::of(machine, &assigned);
        machine.state.bind_env(key, assigned.clone(), true);
        assigned
    } else if method == "delete" {
        machine.state.bind_env(key, Value::Nil, false);
        previous
    } else if membership {
        presence(machine, &key, &previous)
    } else {
        previous
    }
}

pub(crate) fn cell(pointer: Value, domain: Domain) -> Value {
    let collections = if domain.collections == Domains::default() {
        Value::Nil
    } else {
        let layers = domain.collections.levels.into_iter().chain([domain.collections.deeper])
            .flat_map(|layer| [layer.arrays, layer.hashes, layer.array_writes, layer.hash_writes, layer.hash_keys]
                .into_iter().flat_map(u16::to_le_bytes))
            .collect();
        Value::Bytes(Rc::new(layers))
    };
    let mut fields = vec![
        pointer, Value::int(i64::from(domain.types.0)),
        domain.encoding.map_or(Value::Nil, |encoding| Value::int(encoding as i64)),
        collections, Value::int(domain.errors as i64),
    ];
    match domain.integers {
        None | Some(ANY_INTEGER) => (),
        Some(IntegerDomain::Range(low, high)) => {
            fields.extend([Value::int(low), Value::int(high)]);
        }
        Some(IntegerDomain::Finite(values)) => {
            fields.push(Value::Sequence(Rc::new(values.into_iter().map(Value::int).collect())));
        }
    }
    Value::Record(CELL.into(), Rc::new(fields))
}

pub(crate) fn shared(binding: &Value) -> Option<(&Value, Domain)> {
    let Value::Record(kind, fields) = binding else { return None };
    let [pointer, types, encoding, collections, errors, integers @ ..] = fields.as_slice() else { return None };
    if kind.as_ref() != CELL {
        return None;
    }
    let encoding = match encoding {
        Value::Nil => None,
        value => Some(match value.small().ok()? {
            0 => Encoding::Utf8,
            4 => Encoding::Binary,
            8 => Encoding::Ascii,
            _ => return None,
        }),
    };
    let mut domains = Domains::default();
    match collections {
        Value::Nil => (),
        Value::Bytes(layers) if layers.len() == 10 * (domains.levels.len() + 1) => {
            for (layer, packed) in domains.levels.iter_mut().chain([&mut domains.deeper]).zip(layers.chunks_exact(10)) {
                let mut words = packed.chunks_exact(2).map(|pair| u16::from_le_bytes([pair[0], pair[1]]));
                *layer = Layer {
                    arrays: words.next()?, hashes: words.next()?,
                    array_writes: words.next()?, hash_writes: words.next()?, hash_keys: words.next()?,
                };
            }
        }
        _ => return None,
    }
    let types = Types(types.small().ok()?.try_into().ok()?);
    let integers = match integers {
        [] => types.contains(Types::INT).then_some(ANY_INTEGER),
        [low, high] => Some(IntegerDomain::Range(low.small().ok()?, high.small().ok()?)),
        [Value::Sequence(values)] => {
            let mut choices = [0; FINITE_LIMIT];
            if values.len() != choices.len() {
                return None;
            }
            for (choice, value) in choices.iter_mut().zip(values.iter()) {
                *choice = value.small().ok()?;
            }
            Some(IntegerDomain::Finite(choices))
        }
        _ => return None,
    };
    Some((pointer, Domain { types, encoding, collections: domains, errors: errors.small().ok()? as u64, integers }))
}

pub(crate) fn presence(machine: &Machine, key: &Value, value: &Value) -> Value {
    if let Some(present) = machine.state.env_presence.get(key) {
        return machine.resolve(present);
    }
    if let Some(nil) = value.nil_known() {
        return Value::Bool(!nil);
    }
    let mut arena = machine.expressions.borrow_mut();
    let nil = arena.apply(crate::expr::PureOp::IsNil, vec![value.clone()], Types::BOOL);
    arena.apply(crate::expr::PureOp::Not, vec![nil], Types::BOOL)
}

pub(crate) struct Seed {
    pub key: Value,
    pub binding: Value,
    pub initial: Value,
    pub allocation: Allocation,
}

pub(crate) fn prepare(machine: &Machine, key: &str, initial: Value, domain: Domain) -> Seed {
    let key = Value::text(key);
    let present = presence(machine, &key, &initial);
    let (binding, allocation) = prepare_cell(machine, &initial, present, domain);
    Seed { key, binding, initial, allocation }
}

pub(crate) fn prepare_cell(
    machine: &Machine, initial: &Value, present: Value, domain: Domain,
) -> (Value, Allocation) {
    let mut arena = machine.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let pointer = arena.fresh(Expr::CollectionSlot { event, values: Some(domain.types) }, Types::HASH);
    let fields = [initial.clone(), present, Value::int(0)];
    (cell(pointer, domain), Allocation::Binding { event, fields })
}

pub(crate) fn read_cell(machine: &Machine, pointer: Value, domain: Domain) -> (Value, Action) {
    if let Some(frame) = &machine.native_frame { frame.cell_demands.read(&pointer); }
    let mut arena = machine.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    if domain.errors != 0 {
        let tag = machine.iterator_hash_reads.binding_error_tag(&pointer);
        return read_error_cell(&mut arena, pointer, domain, event, tag);
    }
    let types = machine.iterator_hash_reads.postcondition(&pointer, &item_key()).unwrap_or(domain.types);
    let value = read_value(&mut arena, event, Domain { types, ..domain });
    let action = Action::ReadBinding { event, binding: pointer, presence: false };
    (value, action)
}

/// A shared instance field uses the same ordered binding facts as an
/// environment key. A call, conflicting write or join can invalidate them.
pub(crate) fn read_field(
    machine: &mut Machine, pointer: Value, domain: Domain,
) -> (Value, Option<Action>) {
    let key = item_key();
    if let Some(value) = machine.iterator_hash_reads.get(&pointer, &key, false) {
        return (machine.resolve(value), None);
    }
    let (value, action) = read_cell(machine, pointer.clone(), domain);
    machine.iterator_hash_reads.observe(pointer, key, false, value.clone());
    (value, Some(action))
}

fn read_error_cell(
    arena: &mut crate::expr::Expressions, pointer: Value, domain: Domain, event: u32, tag: Option<u32>,
) -> (Value, Action) {
    crate::load_hints::inputs::binding_tags(domain.errors);
    let mut field = |field, types: Types, encoding| arena.fresh(
        Expr::HandlerValue { event, field, encoding, modes: None,
            element: None, shared_heap_read: false, non_ascii: None, joined_string: types.contains(Types::BYTES) }, types,
    );
    let regular = field(0, domain.types, domain.encoding);
    let error = field(0, Types(0), None);
    let status = field(1, Types::INT, None);
    if let Some(index) = tag.and_then(|t| t.checked_sub(1)).filter(|i| *i < u64::BITS && domain.errors & (1 << i) != 0) {
        if let Some(shape) = arena.binding_error_shapes.get(index as usize).cloned() {
            return (shape.view(arena, error), Action::ReadExceptionBinding { event, binding: pointer });
        }
    }
    let mut choices = vec![(0, if domain.types == Types::NIL { Value::Nil } else { regular })];
    for index in 0..arena.binding_error_shapes.len() {
        if domain.errors & (1 << index) != 0 {
            let shape = arena.binding_error_shapes[index].clone();
            choices.push((index as u32 + 1, shape.view(arena, error.clone())));
        }
    }
    let value = crate::class_union::make(status, choices);
    (value, Action::ReadExceptionBinding { event, binding: pointer })
}

fn read_value(arena: &mut crate::expr::Expressions, event: u32, domain: Domain) -> Value {
    let types = domain.types;
    let value = arena.fresh(
        Expr::HashReadSlot { event, types, encoding: domain.encoding, environment_string: true, owned_string: false }, types,
    );
    if domain.collections != Domains::default() {
        arena.set_heap_regions(&value, Regions::wide(domain.collections));
    }
    if let Some(domain) = domain.integers.filter(|_| !types.contains(crate::heap_regions::COLLECTIONS)) {
        domain.annotate(arena, value, types)
    } else {
        value
    }
}

pub(crate) fn present_cell(machine: &Machine, pointer: Value) -> (Value, Action) {
    let mut arena = machine.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let result = arena.fresh(Expr::HashReadSlot {
        event, types: Types::BOOL, encoding: None, environment_string: false, owned_string: false,
    }, Types::BOOL);
    (result, Action::ReadBinding { event, binding: pointer, presence: true })
}

/// Store the global cell tag, which need not equal the source call's status.
fn cell_tag(machine: &Machine, shape: crate::native_arguments::Shape) -> Result<u32, Failure> {
    // Binding tags outlive the function that owns a forwarded cause.
    if shape.depends_on_caller() {
        return Err("shared binding needs a concrete exception cause".into());
    }
    let mut arena = machine.expressions.borrow_mut();
    if let Some(index) = arena.binding_error_shapes.iter().position(|known| *known == shape) {
        crate::load_hints::inputs::binding_tags(1 << index);
        return Ok(index as u32 + 1);
    }
    // Adding a shape changes admission and prevents retention. Even
    // reaching the tag limit depends on the full table.
    crate::load_hints::inputs::binding_tags(u64::MAX);
    if arena.binding_error_shapes.len() >= 63 {
        return Err("shared exception domain exceeds the shape limit".into());
    }
    arena.binding_error_shapes.push(shape);
    machine.native_admission.borrow_mut().binding_error_shapes = arena.binding_error_shapes.clone();
    Ok(arena.binding_error_shapes.len() as u32)
}

pub(crate) fn exception_slot(binding: &Value) -> Option<&Value> {
    match binding {
        Value::Record(kind, fields) if kind.as_ref() == EXCEPTION_SLOT => fields.first(),
        _ => None,
    }
}

// A conditional write or a raise can leave either the old value or the
// argument in the cell. Widen the caller's domain on all paths. Definite
// writes on normal exits are refined separately by binding_postconditions.
pub(crate) fn bind_store(
    machine: &mut Machine, keys: &std::collections::BTreeSet<Rc<str>>,
    shape: crate::native_arguments::Shape,
) -> Result<u32, Failure> {
    let tag = cell_tag(machine, shape)?;
    for key in keys {
        let key = Value::text(key);
        let (pointer, mut domain) = machine.state.env.get(&key).and_then(shared)
            .ok_or("missing forwarded exception cell")?;
        domain.errors |= 1 << (tag - 1);
        machine.state.env.insert(key, cell(pointer.clone(), domain));
    }
    Ok(tag)
}

/// A native result can already carry several classes in one exception pointer.
/// On that path only the tag is conditional. Each alternative retains its
/// message, cause, and backtrace in the original object.
fn shared_error_cases(
    machine: &Machine, cases: &[(u32, &Value)], alternatives: &crate::exception_union::Alternatives<'_>,
) -> Result<Option<(Value, u64, Value)>, Failure> {
    let mut common = None;
    let mut shapes = Vec::with_capacity(cases.len());
    for &(code, value) in cases {
        let Some((pointer, shape)) = crate::native_arguments::existing_shape(machine, value, 0) else {
            return Ok(None);
        };
        if common.as_ref().is_some_and(|earlier| *earlier != pointer) { return Ok(None); }
        common = Some(pointer);
        shapes.push((code, shape));
    }
    let Some(pointer) = common else { return Ok(None) };
    let mut tags = BTreeMap::<u32, Vec<u32>>::new();
    let mut mask = 0;
    for (code, shape) in shapes {
        let tag = cell_tag(machine, shape)?;
        mask |= 1u64 << (tag - 1);
        tags.entry(tag).or_default().push(code);
    }
    let (last, _) = tags.pop_last().expect("nonempty exception alternatives");
    let mut tag_value = Value::int(i64::from(last));
    for (tag, codes) in tags {
        let test = alternatives.test(machine, codes);
        tag_value = machine.expressions.borrow_mut().select(test, Value::int(i64::from(tag)), tag_value)?;
    }
    Ok(Some((pointer, mask, tag_value)))
}

pub(crate) fn write_cell(
    machine: &mut Machine, pointer: Value, value: &Value, domain: Domain, widen: impl FnOnce(Domain) -> Failure,
) -> Result<Action, Failure> {
    // prepare_fields combines the learned writes with each receiver's
    // own initial value. Including the first receiver here would make
    // every subsequent comparison depend on the order of callers.
    write_with_learning(machine, pointer, value, domain, |actual| {
        let joined = domain.union(actual);
        Err(widen(if joined.types == Types::INT && joined.errors == 0 { actual } else { joined }))
    })
}

fn write_with_learning(
    machine: &mut Machine, pointer: Value, input: &Value, domain: Domain,
    learn: impl FnOnce(Domain) -> Result<(), Failure>,
) -> Result<Action, Failure> {
    let value = machine.resolve(input);
    let error = crate::native_arguments::exception(&value);
    let mapped = crate::structured_lower::mapped_items(machine, &value);
    let split = machine.expressions.borrow().split_result(&value).is_some();
    let mut candidate = (error || mapped.is_some() || split || matches!(value, Value::Local(_))).then(|| machine.clone());
    let target = candidate.as_mut().unwrap_or(machine);
    let (value, actual, tag, allocations) = if error {
        let mut allocations = Vec::new();
        let packed = crate::native_arguments::pack_shared_cause(target, &value, &mut allocations)?;
        let value = packed.as_ref().unwrap_or(&value);
        if let Some(test) = crate::shared_exceptions::nested_case(target, value) {
            return Err(Failure::Refine(test));
        }
        let concrete = |machine: &mut Machine, value: &Value, allocations: &mut Vec<Allocation>| {
            let error = crate::native_arguments::prepare_cause(machine, value, allocations, 0)?;
            let tag = cell_tag(machine, error.shape)?;
            Ok::<_, Failure>((error.pointer, 1u64 << (tag - 1), Value::int(i64::from(tag))))
        };
        let (pointer, mask, tag) = if let Some(union) = crate::exception_union::Alternatives::exception(value) {
            let cases = union.possible(target);
            match cases.as_slice() {
                [] => return Err("empty shared exception".into()),
                [(_, value)] => concrete(target, value, &mut allocations)?,
                _ => match shared_error_cases(target, &cases, &union)? {
                    Some(payload) => payload,
                    None => return Err(Failure::Refine(union.test(target, vec![cases[0].0]))),
                },
            }
        } else {
            concrete(target, value, &mut allocations)?
        };
        let mut actual = Domain::of(target, &Value::Nil).expect("nil binding representation");
        actual.errors = mask;
        (pointer, actual, Some(tag), allocations)
    } else {
        let (value, allocations) = if let Some(items) = mapped {
            let (shared, allocation) = crate::structured_lower::share_map(target, value, items);
            (shared, vec![allocation])
        } else if split {
            let (shared, allocation) = crate::structured_lower::stored_split(target, &value)
                .ok_or("a binding can only publish a split owned by this activation")?;
            (shared, vec![allocation])
        } else {
            represented(target, &value)?
        };
        let present = Value::Bool(!domain.types.contains(Types::NIL));
        let actual = Domain::for_field(target, &value, &present)
            .ok_or("shared binding value exceeds the native representation")?;
        (value, actual, None, allocations)
    };
    if let Some(frame) = &target.native_frame { frame.cell_demands.write(&pointer, actual); }
    let joined = domain.union(actual);
    if joined != domain {
        learn(actual)?;
    }
    crate::runtime_hashes::mark_escape(target, &value);
    // The original exception now names the same runtime object through
    // exception_pointers. Keep its more precise class on this ordered path.
    let cached = if error { target.resolve(input) } else { value.clone() };
    target.iterator_hash_reads.edit_cell(&target.expressions.borrow(), pointer.clone(), cached, true);
    let tag = (joined.errors != 0).then(|| tag.unwrap_or_else(|| Value::int(0)));
    if let Some(candidate) = candidate {
        *machine = candidate;
    }
    Ok(Action::WriteBinding { binding: pointer, value, tag, allocations })
}

fn item_key() -> crate::hash_read_facts::Key {
    crate::hash_read_facts::Key::Binding
}

/// A present nil is a hit. Test the binding before scheduling a missing-key
/// block, which can itself populate the environment.
pub(crate) fn fetch(
    m: &mut Machine, args: &[Value], block: &Value, implicit: bool, destination: usize,
) -> Result<Step, Failure> {
    crate::dynamic::verify(m, "Hash", "fetch", implicit)?;
    crate::collection_fetch::arity(args)?;
    let key = &args[..1];
    let literal = m.expressions.borrow().literal_bytes(&key[0]).map(Rc::new);
    let slot = literal.as_ref().and_then(|key| {
        let binding = m.state.env.get(&Value::Bytes(key.clone()))?;
        let pointer = shared(binding).map(|(pointer, _)| pointer).or_else(|| exception_slot(binding))?;
        Some((key, pointer.clone()))
    });
    let present = if let Some((name, pointer)) = slot {
        crate::recursive_methods::note_environment(m, name);
        if let Some(value) = m.iterator_hash_reads.get(&pointer, &item_key(), true) {
            m.resolve(value)
        } else {
            let (value, action) = present_cell(m, pointer.clone());
            m.iterator_hash_reads.observe(pointer, item_key(), true, value);
            return Ok(Step::IteratorHash(action));
        }
    } else {
        crate::dynamic::send(m, &Value::Environment, "key?", key, false)?
            .ok_or("environment fetch presence")?
    };
    match crate::branch_facts::known(m, &present) {
        None => return Ok(Step::Refine { value: present, nil_test: false }),
        Some(false) => return crate::collection_fetch::absent(m, args, block, destination),
        Some(true) => {}
    }
    if let Some(step) = send_cell(m, "[]", key, false, destination)? {
        return Ok(step);
    }
    let value = crate::dynamic::send(m, &Value::Environment, "[]", key, false)?
        .ok_or("environment fetch value")?;
    crate::arrays::returning(m, value, destination)?.ok_or("environment fetch continuation".into())
}

/// Snapshot reads at their source operation, since a subsequent call can
/// update the same binding. Membership distinguishes an assigned nil from a miss.
pub(crate) fn send_cell(
    machine: &mut Machine, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(key) = args.first().and_then(|key| machine.expressions.borrow().literal_bytes(key)) else {
        return Ok(None);
    };
    let key = Rc::new(key);
    let Some(binding) = machine.state.env.get(&Value::Bytes(key.clone())) else { return Ok(None) };
    let (pointer, domain) = if let Some(pointer) = exception_slot(binding) {
        (pointer, None)
    } else if let Some((pointer, domain)) = shared(binding) {
        (pointer, Some(domain))
    } else {
        return Ok(None);
    };
    let pointer = pointer.clone();
    crate::recursive_methods::note_environment(machine, &key);
    crate::dynamic::verify(machine, "Hash", name, implicit)?;
    if machine.native_frame.as_ref().is_some_and(|frame| frame.environment) && name == "[]" {
        crate::dynamic::verify(machine, "Hash", "default", false)?;
    }
    let (value, action) = match (name, args) {
        ("[]", [_]) | ("key?" | "has_key?" | "include?" | "member?", [_]) => {
            let contains = name != "[]";
            let key = item_key();
            if let Some(cached) = machine.iterator_hash_reads.get(&pointer, &key, contains) {
                let value = machine.resolve(cached);
                crate::arrays::returning(machine, value, destination)?;
                return Ok(Some(Step::Continue));
            }
            let domain = domain.ok_or("exception destination needs an ordered read")?;
            // Without a path-local value this read would reopen every
            // exception alternative in a saved-receiver specialization.
            if !contains && domain.broad_exception_domain() && machine.iterator_hash_reads.binding_error_tag(&pointer).is_none()
                && machine.native_frame.as_ref()
                .is_some_and(|frame| frame.environment && frame.projection.is_none())
            {
                return Err("saved receiver reads a shared exception without a path-local value".into());
            }
            let (value, action) = if contains {
                present_cell(machine, pointer.clone())
            } else {
                read_cell(machine, pointer.clone(), domain)
            };
            machine.iterator_hash_reads.observe(pointer, key, contains, value.clone());
            (value, action)
        }
        ("[]=" | "store", [_, value]) if domain.is_none() => {
            let value = machine.resolve(value);
            let tag = crate::recursive_methods::exception_store_tag(machine, &key, &value)?;
            let mut allocations = vec![];
            let error = crate::native_arguments::prepare_cause(machine, &value, &mut allocations, 0)?;
            crate::runtime_hashes::mark_escape(machine, &error.pointer);
            machine.iterator_hash_reads.edit_cell(&machine.expressions.borrow(), pointer.clone(), value.clone(), true);
            (value, Action::WriteBinding { binding: pointer, value: error.pointer, tag: Some(tag), allocations })
        }
        ("[]=" | "store", [_, value]) => {
            let domain = domain.expect("ordinary cell");
            let value = machine.resolve(value);
            let extension = machine.native_frame.as_ref().and_then(|frame| {
                let key = std::str::from_utf8(&key).ok()?;
                let projected = frame.projection.as_ref().is_some_and(|(_, projection)| projection.field.is_none());
                (frame.environment || projected)
                    .then(|| (frame.function, Rc::<str>::from(key), frame.environment_learning.clone()))
            });
            let mut provisional = None;
            let action = match write_with_learning(machine, pointer.clone(), &value, domain, |actual| {
                let joined = domain.union(actual);
                let Some((function, key, learning)) = extension else {
                    return Err("shared environment value domain changed".into());
                };
                let demand = Failure::NeedEnvironment(Demand { function, key, writable: true, domain: Some(joined) });
                if let Some(learning) = learning.filter(|_| joined.errors & !domain.errors != 0) {
                    learning.borrow_mut().collect(demand)?;
                    provisional = Some(joined);
                    Ok(())
                } else {
                    Err(demand)
                }
            }) {
                Ok(action) => action,
                Err(Failure::Refusal(_)) if machine.native_frame.is_none() => return Ok(None),
                Err(error) => return Err(error),
            };
            if let Some(joined) = provisional {
                machine.state.env.insert(Value::Bytes(key), cell(pointer, joined));
            }
            (value, action)
        }
        ("delete", [_]) => {
            let domain = domain.ok_or("delete needs the previous exception type")?;
            if domain.errors != 0 {
                return Err("delete of a shared exception needs a tagged read before removal".into());
            }
            let mut arena = machine.expressions.borrow_mut();
            let event = arena.nodes.len() as u32;
            let result = read_value(&mut arena, event, domain);
            machine.iterator_hash_reads.edit_cell(&arena, pointer.clone(), Value::Nil, false);
            (result, Action::DeleteBinding { event, binding: pointer })
        }
        _ => return Err(format!("shared environment operation is not represented: {name}").into()),
    };
    crate::arrays::returning(machine, value, destination)?;
    Ok(Some(Step::IteratorHash(action)))
}

/// At the wire boundary each supplied field creates one independent, mutable
/// Ruby String. Only its presence varies when the decoder enforces its bytes.
pub(crate) fn field_name(name: &str) -> bool {
    name.as_bytes().first().is_some_and(u8::is_ascii_uppercase)
        && name.bytes().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == b'_')
}

fn input_names(config: &serde_json::Value) -> Result<std::collections::BTreeSet<Vec<u8>>, Failure> {
    let names: Vec<String> = serde_json::from_value(config.clone())
        .map_err(|_| "request field names must be a list of CGI field names")?;
    if names.len() > 128 || !names.iter().all(|name| name.len() <= 128 && field_name(name)) {
        return Err("invalid request field names".into());
    }
    let keys = names.iter().map(|name| name.as_bytes().to_vec()).collect::<std::collections::BTreeSet<_>>();
    if names.len() != keys.len() {
        return Err("duplicate request field names".into());
    }
    Ok(keys)
}

pub(crate) fn seed_input_contract(machine: &mut Machine) -> Result<(), Failure> {
    let snapshot = &machine.world.snapshot;
    let allowed = snapshot.get("request_field_names").map(input_names).transpose()?;
    let required = snapshot.get("required_request_fields").map(input_names).transpose()?.unwrap_or_default();
    if allowed.as_ref().is_some_and(|allowed| !required.is_subset(allowed)) {
        return Err("required_request_fields must be included in request_field_names".into());
    }
    let utf8 = snapshot.get("request_fields_utf8").map(|value| value.as_bool()
        .ok_or("request_fields_utf8 must be Boolean")).transpose()?.unwrap_or(false);
    let mut arena = machine.expressions.borrow_mut();
    arena.request_field_names = allowed;
    arena.required_request_fields = required;
    arena.request_fields_utf8 = utf8;
    drop(arena);
    seed_optional_literals(machine)
}

fn seed_optional_literals(machine: &mut Machine) -> Result<(), Failure> {
    let Some(config) = machine.world.snapshot.get("optional_request_fields") else { return Ok(()) };
    let fields: BTreeMap<String, String> = serde_json::from_value(config.clone())
        .map_err(|_| "optional_request_fields must map field names to strings")?;
    for (name, text) in &fields {
        if !field_name(name) || name == "CHIBURU_URL_SCHEME"
            || machine.expressions.borrow().request_field_names.as_ref().is_some_and(|names| !names.contains(name.as_bytes())) {
            return Err(format!("invalid optional request field {name}").into());
        }
        let key = Value::text(name);
        let wire = value(machine, name.as_bytes());
        let present = presence(machine, &key, &wire);
        let mut arena = machine.expressions.borrow_mut();
        let encoding = if machine.rack_binary { Encoding::Binary } else { Encoding::Utf8 };
        let literal = arena.encoded(Value::text(text), encoding, Types::BYTES);
        let string = arena.fresh_copy(literal);
        let optional = arena.select(present.clone(), string.clone(), Value::Nil)?;
        drop(arena);
        let bytes = Rc::new(text.as_bytes().to_vec());
        assume_text(machine, &string, bytes.clone());
        assume_text(machine, &optional, bytes);
        machine.state.env.insert(key.clone(), optional);
        machine.state.env_presence.insert(key, present);
    }
    machine.expressions.borrow_mut().optional_request_fields = fields;
    Ok(())
}

// Only String keys are admitted from the wire. The environment itself
// marks a local overlay. Its Boolean records whether clear hid all inputs.
// Keeping this in State makes forks, joins and restarts see the same change.
pub(crate) fn has_overlay(machine: &Machine) -> bool {
    machine.state.env.contains_key(&Value::Environment)
}

pub(crate) fn cleared(machine: &Machine) -> bool {
    machine.state.env.get(&Value::Environment) == Some(&Value::Bool(true))
}

pub(crate) fn clear(machine: &mut Machine) {
    machine.state.env.clear();
    machine.state.env_presence.clear();
    machine.state.env.insert(Value::Environment, Value::Bool(true));
}

// At a write, split only if the new key might alias an existing binding.
// Distinct stored keys are therefore disjoint on every subsequent path.
pub(crate) fn overlay_key(machine: &Machine, key: &Value, writing: bool) -> Result<Option<Value>, Failure> {
    let prefix = machine.expressions.borrow().literal_prefix(key);
    let mut fields = machine.state.env.keys().filter(|field|
        matches!(field, Value::Dynamic { .. }) || writing && matches!(field, Value::Bytes(b) if b.starts_with(&prefix)))
        .collect::<Vec<_>>();
    fields.sort_by_key(|field| match field {
        Value::Bytes(bytes) => (0, Some(bytes.clone())),
        Value::Dynamic { id, .. } => (id.0 + 1, None),
        _ => unreachable!(),
    });
    for field in fields {
        if field == key { return Ok(Some(field.clone())); }
        let test = machine.expressions.borrow_mut().apply(crate::expr::PureOp::Equal,
            vec![key.clone(), field.clone()], Types::BOOL);
        match machine.resolve(&test).truth_known() {
            Some(true) => return Ok(Some(field.clone())),
            Some(false) => (),
            None => return Err(Failure::Refine(test)),
        }
    }
    Ok(None)
}

/// A computed String may alias a prior Ruby assignment or deletion. Resolve
/// these in the same order as literal reads, before consulting the wire.
pub(crate) fn computed_read(machine: &Machine, key: &Value, membership: bool) -> Result<Value, Failure> {
    use crate::expr::PureOp;
    if crate::expr::types(key) != Some(Types::BYTES) {
        return Err("computed environment key needs a String".into());
    }
    let encoding = if machine.rack_binary { Encoding::Binary } else { Encoding::Utf8 };
    let closed = machine.expressions.borrow().request_field_names.clone();
    let prefix = machine.expressions.borrow().literal_prefix(key);
    let mut names = closed.clone().unwrap_or_default();
    for field in machine.state.env.keys() {
        if let Value::Bytes(bytes) = field {
            names.insert(bytes.as_ref().clone());
        }
    }
    let mut result = if closed.is_some() || cleared(machine) {
        if membership { Value::Bool(false) } else { Value::Nil }
    } else {
        machine.expressions.borrow_mut().apply(
            PureOp::RequestRead { encoding, presence: membership }, vec![key.clone()],
            if membership { Types::BOOL } else { Types::OPTIONAL_BYTES },
        )
    };
    for bytes in names {
        if !bytes.starts_with(&prefix) { continue; }
        let field = Value::Bytes(Rc::new(bytes.clone()));
        let test = machine.expressions.borrow_mut().apply(PureOp::Equal, vec![key.clone(), field.clone()], Types::BOOL);
        let test = machine.resolve(&test);
        if test == Value::Bool(false) { continue; }
        let current = value(machine, &bytes);
        if shared(&current).is_some() || exception_slot(&current).is_some() {
            return Err("computed environment access needs a source binding".into());
        }
        let entry = if membership {
            presence(machine, &field, &current)
        } else {
            machine.resolve(&current)
        };
        if test == Value::Bool(true) { return Ok(entry); }
        // Keep heterogeneous values (IO, Array, flags) on their own paths.
        if !membership && !crate::expr::types(&entry).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES)) {
            return Err(Failure::Refine(test));
        }
        result = machine.expressions.borrow_mut().select(test, entry, result)?;
    }
    Ok(machine.resolve(&result))
}

pub(crate) fn value(machine: &Machine, key: &[u8]) -> Value {
    let key_value = Value::Bytes(Rc::new(key.to_vec()));
    // Writes and deletions shadow the original input, even if its String
    // has already been materialized and a caller still holds a reference.
    if let Some(value) = machine.state.env.get(&key_value) {
        return value.clone();
    }
    if key.starts_with(b"rack.") || cleared(machine) {
        return Value::Nil;
    }
    let mut arena = machine.expressions.borrow_mut();
    if arena.request_field_names.as_ref().is_some_and(|names| !names.contains(key)) {
        return Value::Nil;
    }
    let types = if arena.required_request_fields.contains(key) { Types::BYTES } else { Types::OPTIONAL_BYTES };
    let field = arena.intern(Expr::Field(key.to_vec()), types);
    if machine.rack_binary && !key.contains(&b'.') {
        // The boundary constructs this String once per input entry. An
        // application-level String#b still has its own allocation identity.
        arena.intern(Expr::Encoded { value: field, encoding: Encoding::Binary, request_input: true },
            types)
    } else {
        field
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{builtins::Failure, exceptions, exception_union::Alternatives, world::World};

    #[test]
    fn request_contract_restricts_ingress_and_preserves_ruby_environment_writes() {
        let world = World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": [],
            "request_field_names": ["PATH_INFO", "CONTENT_TYPE"],
            "optional_request_fields": {"CONTENT_TYPE": "text/plain"}
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        seed_input_contract(&mut machine).unwrap();
        assert!(matches!(value(&machine, b"PATH_INFO"), Value::Dynamic { .. }));
        assert_ne!(value(&machine, b"CONTENT_TYPE"), Value::Nil);
        assert_eq!(value(&machine, b"sinatra.error"), Value::Nil);
        let key = Value::text("sinatra.error");
        machine.state.bind_env(key.clone(), Value::int(7), true);
        assert_eq!(value(&machine, b"sinatra.error"), Value::int(7));
        assert_eq!(presence(&machine, &key, &Value::int(7)), Value::Bool(true));
    }

    #[test]
    fn discovering_bindings_preserves_nil_membership_and_delete_result() {
        let world = World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {}, "request_field_names": ["PATH_INFO"]
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        seed_input_contract(&mut machine).unwrap();
        let mut demand = Demand { function: 0, key: "rack.note".into(), writable: true, domain: None };
        assert_eq!(discover_access(&mut machine, &mut demand, "key?", None, true), Value::Bool(false));
        assert_eq!(discover_access(&mut machine, &mut demand, "store", Some(&Value::Nil), false), Value::Nil);
        assert_eq!(discover_access(&mut machine, &mut demand, "key?", None, true), Value::Bool(true));
        let number = Value::int(42);
        assert_eq!(discover_access(&mut machine, &mut demand, "[]=", Some(&number), false), number);
        assert_eq!(demand.domain, Domain::of(&machine, &number));
        assert_eq!(discover_access(&mut machine, &mut demand, "[]", None, false), number);
        assert_eq!(discover_access(&mut machine, &mut demand, "delete", None, false), number);
        assert_eq!(discover_access(&mut machine, &mut demand, "key?", None, true), Value::Bool(false));
    }

    #[test]
    fn literal_header_crosses_the_source_boundary_until_a_write() {
        let world = World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {},
            "optional_request_fields": {"CONTENT_TYPE": "text/plain"}
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        seed_input_contract(&mut machine).unwrap();
        let input = header_input(&machine, "CONTENT_TYPE".into(), &value(&machine, b"CONTENT_TYPE"));
        let parameter = {
            let mut arena = machine.expressions.borrow_mut();
            arena.shared_string_retags = true;
            arena.fresh(Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::OPTIONAL_BYTES)
        };
        input.bind(&mut machine, parameter.clone()).unwrap();
        crate::string_replace::invalidate(&mut machine);
        machine.expressions.borrow_mut().shared_string_writes = true;
        assert_eq!(text_bytes(&machine, &parameter).as_deref().map(Vec::as_slice), Some(b"text/plain".as_slice()));
        crate::string_replace::invalidate(&mut machine);
        assert!(text_bytes(&machine, &parameter).is_none());
    }

    #[test]
    fn collection_store_uses_the_existing_pointer_without_materializing_a_local() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let array = machine.allocate_literal_array(vec![Value::int(1)]);
        let pointer = machine.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::ARRAY);
        let expected = Domain::for_field(&machine, &pointer, &Value::Bool(true)).unwrap();
        let nodes = machine.expressions.borrow().nodes.len();
        assert_eq!(collection_store_domain(&machine, &array), None);
        assert_eq!(collection_store_domain(&machine, &Value::int(2)), None);
        assert_eq!(collection_store_domain(&machine, &pointer), Some(expected));
        machine.state.runtime_arrays.insert(array.local().unwrap(), pointer);
        assert_eq!(collection_store_domain(&machine, &array), Some(expected));
        assert_eq!(machine.expressions.borrow().nodes.len(), nodes);
    }

    #[test]
    fn present_fields_keep_their_value_domain() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let status = Value::int(200);
        let domain = Domain::for_field(&machine, &status, &Value::Bool(true)).unwrap();
        assert_eq!(domain.types, Types::INT);
        assert_eq!(Domain::of(&machine, &status).unwrap().types, Types::INT.union(Types::NIL));
        let (cell, _) = prepare_cell(&machine, &status, Value::Bool(true), domain);
        let (pointer, _) = shared(&cell).unwrap();
        write_cell(&mut machine, pointer.clone(), &status, domain, |_| "unexpected widening".into()).unwrap();
        let error = write_cell(&mut machine, pointer.clone(), &Value::Nil, domain,
            |widened| {
                assert_eq!(widened.types, Types::INT.union(Types::NIL));
                "nil widens the field".into()
            }).unwrap_err();
        assert!(matches!(error, Failure::Refusal(message) if message == "nil widens the field"));
    }

    #[test]
    fn integer_predicate_needs_one_answer_for_every_possible_value() {
        let values = [12, 14, 14, 14, 14, 14];
        let domain = Domain { integers: Some(IntegerDomain::Finite(values)), ..Domain::cursor() };
        assert_eq!(domain.finite_integer_predicate(|n| n % 2 == 0), Some(true));
        assert_eq!(domain.finite_integer_predicate(|n| n < 10), Some(false));
        assert_eq!(domain.finite_integer_predicate(|n| n == 12), None);
        let optional = Domain { types: Types::INT.union(Types::NIL), ..domain };
        assert_eq!(optional.finite_integer_predicate(|_| true), None);
        assert_eq!(Domain::cursor().finite_integer_predicate(|_| true), None);
    }

    #[test]
    fn initialized_binding_refines_reads_until_the_binding_changes() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let initial = Value::int(200);
        let domain = Domain::of(&machine, &initial).unwrap();
        let (binding, _) = prepare_cell(&machine, &initial, Value::Bool(true), domain);
        let (pointer, _) = shared(&binding).unwrap();
        Input::Cell("cached".into(), domain, true).bind(&mut machine, pointer.clone()).unwrap();
        assert_eq!(crate::expr::types(&read_cell(&machine, pointer.clone(), domain).0), Some(Types::INT));
        machine.iterator_hash_reads.edit_cell(&machine.expressions.borrow(), pointer.clone(), Value::Nil, false);
        assert!(!machine.iterator_hash_reads.binding_non_nil(pointer));
        assert_eq!(crate::expr::types(&read_cell(&machine, pointer.clone(), domain).0), Some(Types::INT.union(Types::NIL)));
    }

    #[test]
    fn shared_integer_field_widens_only_when_a_new_value_is_written() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let initial = Domain::of(&m, &Value::int(200)).unwrap();
        let domain = initial.union(Domain::of(&m, &Value::int(500)).unwrap());
        let (binding, _) = prepare_cell(&m, &Value::int(200), Value::Bool(true), domain);
        let (pointer, restored) = shared(&binding).unwrap();
        assert_eq!(restored, domain);

        let (optional, _) = read_cell(&m, pointer.clone(), restored);
        let Value::Dynamic { id, types } = optional else { panic!("expected a cell read") };
        assert_eq!(types, Types::INT.union(Types::NIL));
        let matches_204 = |m: &Machine, value: Value| m.expressions.borrow_mut().apply(
            crate::expr::PureOp::Equal, vec![value, Value::int(204)], Types::BOOL,
        );
        assert_ne!(matches_204(&m, Value::Dynamic { id, types }), Value::Bool(false));
        assert_eq!(matches_204(&m, Value::Dynamic { id, types: Types::INT }), Value::Bool(false));

        let widen = |domain| Failure::NeedEnvironment(Demand {
            function: 7, key: "status".into(), writable: true, domain: Some(domain),
        });
        write_cell(&mut m, pointer.clone(), &Value::int(500), restored, widen).unwrap();
        let Err(Failure::NeedEnvironment(demand)) =
            write_cell(&mut m, pointer.clone(), &Value::int(204), restored, widen) else {
                panic!("the new status must trigger reanalysis");
            };
        let widened = demand.domain.unwrap();
        let (widened_read, _) = read_cell(&m, pointer.clone(), widened);
        let Value::Dynamic { id, .. } = widened_read else { panic!("expected a cell read") };
        assert_ne!(matches_204(&m, Value::Dynamic { id, types: Types::INT }), Value::Bool(false));
        write_cell(&mut m, pointer.clone(), &Value::int(204), widened, widen).unwrap();
    }

    #[test]
    fn cached_pair_array_keeps_its_nested_domain_after_joining_an_empty_array() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (empty, state) = m.state.allocate("Array", "Array", Default::default(), vec![]);
        m.state = state;
        let (empty, _) = represented(&mut m, &empty).unwrap();
        let mut arena = m.expressions.borrow_mut();
        let pairs = arena.fresh(Expr::CollectionSlot { event: 0, values: Some(Types::ARRAY) }, Types::ARRAY);
        arena.set_heap_regions(&pairs, Regions::collected_pairs(Types::OPTIONAL_BYTES));
        drop(arena);
        let domain = Domain::of(&m, &empty).unwrap().union(Domain::of(&m, &pairs).unwrap());
        let (binding, _) = prepare_cell(&m, &Value::Nil, Value::Bool(false), domain);
        let (pointer, restored) = shared(&binding).unwrap();
        assert_eq!(restored, domain);
        let (cached, _) = read_cell(&m, pointer.clone(), restored);
        let arena = m.expressions.borrow();
        let regions = arena.heap_regions(&cached).unwrap();
        assert_eq!(regions.whole.values(Types::ARRAY), Some(Types::ARRAY.union(Types::NIL)));
        assert_eq!(regions.tail().whole.values(Types::ARRAY), Some(Types::OPTIONAL_BYTES));
    }

    #[test]
    fn only_extra_exception_tags_on_existing_tagged_cells_are_local() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let initial = Domain::of(&m, &Value::Nil).unwrap();
        let tagged = Domain { errors: 1, ..initial };
        let extra = Domain { errors: 2, ..initial };
        let demand = |domain| DemandBatch::single(Demand {
            function: 7, key: "error".into(), writable: true, domain: Some(domain),
        });
        let key = Value::text("error");
        assert!(!demand(extra).only_adds_bound_exception_tags(&m));
        m.state.env.insert(key.clone(), cell(Value::int(1), initial));
        assert!(!demand(extra).only_adds_bound_exception_tags(&m));
        m.state.env.insert(key, cell(Value::int(1), tagged));
        assert!(demand(extra).only_adds_bound_exception_tags(&m));
        assert!(!demand(tagged).only_adds_bound_exception_tags(&m));
        let mixed = Domain { errors: 2, ..Domain::from(Encoding::Utf8) };
        assert!(!demand(mixed).only_adds_bound_exception_tags(&m));
        let mut batch = demand(extra);
        batch.insert("second".into(), false, None);
        assert!(!batch.only_adds_bound_exception_tags(&m));
    }

    #[test]
    fn shared_exception_store_keeps_pointer_and_maps_each_reachable_status_to_a_cell_tag() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let error = |class: &str, pointer: Value| Value::Error {
            class: class.into(), message: Box::new(Value::Nil),
            identity: Box::new(exceptions::native_identity(pointer, false)),
            backtrace: Box::new(Value::Nil), cause: Box::new(Value::Nil), cause_explicit: false,
        };
        let mut arena = m.expressions.borrow_mut();
        let mut formal = |types| arena.fresh(Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, types);
        let status = formal(Types::INT);
        let pointer = formal(Types(0));
        let other = formal(Types(0));
        let cell = formal(Types::HASH);
        drop(arena);
        let a = error("TypeError", pointer.clone());
        let b = error("RuntimeError", pointer.clone());
        let alternatives = |second| Alternatives::make("native-exception-alternatives", status.clone(),
            [(9, a.clone()), (3, second)]);
        let union = alternatives(b.clone());
        let initial = Domain::of(&m, &Value::Nil).unwrap();
        let widen = |domain| Failure::NeedEnvironment(Demand { function: 7, key: "e".into(), writable: true, domain: Some(domain) });
        let Err(Failure::NeedEnvironment(demand)) = write_cell(&mut m, cell.clone(), &union, initial, widen) else {
            panic!("the first store must learn both classes");
        };
        let domain = demand.domain.unwrap();
        assert_eq!(domain.errors.count_ones(), 2);
        let Action::WriteBinding { value, tag, allocations, .. } =
            write_cell(&mut m, cell.clone(), &union, domain, widen).unwrap() else { panic!() };
        assert!(allocations.is_empty());
        let arena = m.expressions.borrow();
        assert_eq!(value, pointer);
        let Some(Value::Dynamic { id, .. }) = tag else { panic!() };
        let Expr::Select { test, yes, no } = &arena.nodes[id.0 as usize] else { panic!() };
        let Value::Dynamic { id, .. } = test.as_ref() else { panic!() };
        assert_eq!((yes, no), (&Value::int(1), &Value::int(2)));
        assert!(matches!(&arena.nodes[id.0 as usize], Expr::NativeErrorIn { status: base, accepted }
            if base == &status && accepted == &[9]));
        drop(arena);
        assert!(matches!(write_cell(&mut m, cell, &alternatives(error("RuntimeError", other)), domain, widen),
            Err(Failure::Refine(_))));
    }

    #[test]
    fn shared_exception_store_preserves_alternative_causes() {
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (identity, state) = m.state.allocate("RuntimeError", "ExceptionIdentity", Default::default(), vec![]);
        m.state = state;
        let error = |class: &str, identity, cause| Value::Error {
            class: class.into(), identity: Box::new(identity), message: Box::new(Value::text(class)),
            backtrace: Box::new(Value::Nil), cause: Box::new(cause), cause_explicit: true,
        };
        let cause = |class, pointer| error(class, exceptions::native_identity(Value::int(pointer), false), Value::Nil);
        let status = m.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::INT,
        );
        let exception = |other| error("RuntimeError", identity.clone(), Alternatives::indexed_errors(
            status.clone(), [(2, cause("ArgumentError", 41)), (3, cause("RangeError", other))],
        ));
        let domain = Domain::of(&m, &Value::Nil).unwrap();
        let (binding, _) = prepare_cell(&m, &Value::Nil, Value::Bool(false), domain);
        let (cell, _) = shared(&binding).unwrap();
        let widen = |domain| Failure::NeedEnvironment(Demand {
            function: 7, key: "error".into(), writable: true, domain: Some(domain),
        });
        let Err(Failure::Refine(_)) = write_cell(&mut m, cell.clone(), &exception(42), domain, widen) else {
            panic!("distinct cause pointers need a guarded store");
        };
        let same_pointer = exception(41);
        let Err(Failure::NeedEnvironment(demand)) = write_cell(&mut m, cell.clone(), &same_pointer, domain, widen) else {
            panic!("the store must admit both cause shapes together");
        };
        let domain = demand.domain.unwrap();
        assert_eq!(domain.errors.count_ones(), 2);
        let Action::WriteBinding { value, allocations, tag, .. } =
            write_cell(&mut m, cell.clone(), &same_pointer, domain, widen).unwrap() else { panic!() };
        let [Allocation::Exception { fields: [_, _, pointer], .. }] = allocations.as_slice() else { panic!() };
        assert_eq!(pointer, &Value::int(41));
        assert_eq!(m.state.exception_pointers.get(&identity), Some(&value));
        assert!(matches!(tag, Some(Value::Dynamic { .. })));
    }
}
