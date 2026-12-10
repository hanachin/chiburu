//! Compact handles keep recursive compiler graphs out of owned value trees.
use serde::{Deserialize, Serialize};
macro_rules! id {($($name:ident),*)=>{$(#[derive(Clone,Copy,Debug,PartialEq,Eq,PartialOrd,Ord,Hash,Serialize,Deserialize)]pub struct $name(pub u32);)*}}
id!(NameId, FunctionId, LoopId, NodeId, ExprId, ClassId);
#[derive(Clone, Debug, Default)]
pub struct Names {
    values: Vec<std::rc::Rc<str>>,
    indices: std::collections::HashMap<std::rc::Rc<str>, NameId>,
}
impl Names {
    pub fn intern(&mut self, name: &str) -> NameId {
        if let Some(id) = self.indices.get(name) {
            return *id;
        }
        let id = NameId(self.values.len().try_into().expect("name table overflow"));
        let name: std::rc::Rc<str> = name.into();
        self.values.push(name.clone());
        self.indices.insert(name, id);
        id
    }
    pub fn get(&self, id: NameId) -> &str {
        &self.values[id.0 as usize]
    }
}
