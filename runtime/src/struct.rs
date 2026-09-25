const H_STRUCT:u32=3679494464;
const H_STRUCT_MEMBERS:u32=937576464;
const H_STRUCT_KEYWORD_INIT:u32=626457599;
const H_STRUCT_TO_A:u32=619415872;
const H_STRUCT_VALUES:u32=877087803;
const H_STRUCT_TO_H:u32=770414443;
const H_STRUCT_INITIALIZE_COPY:u32=1234590049;
const H_STRUCT_INSPECTING:u32=1751614447;
fn struct_class(v:Value,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES])->Option<usize>{
    if !is_user_object(v){return None;}let c=objects[user_object_index(v)].class as usize;
    if c<MAX_CLASSES&&classes[c].struct_members!=V_NIL{Some(c)}else{None}
}
fn struct_name_hash(v:Value)->Option<u32>{
    if is_str(v){Some(string_hash_value(v))}else if v!=V_TRUE{symbol_hash_value(v)}else{None}
}
fn struct_core(h:u32)->Option<(usize,usize,usize)>{match h{
343580968=>Some((238,0,0)),
2004231809=>Some((239,0,0)),
297952813=>Some((240,0,0)),
2431966415=>Some((241,1,1)),
211395095|921413014=>Some((242,0,0)),
3596784555=>Some((243,1,255)),
1983457721=>Some((244,0,255)),
_=>None}}
const H_STRUCT_TEXT:u32=114484480;
