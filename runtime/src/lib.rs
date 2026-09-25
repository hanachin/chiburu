#![cfg_attr(target_arch = "wasm32", no_std)]

#[cfg(target_arch = "wasm32")]
use core::panic::PanicInfo;

#[cfg(target_arch = "wasm32")]
#[panic_handler]
fn panic(_: &PanicInfo) -> ! { loop {} }

#[cfg(chiburu_cli)] include!("native_cli.rs");

#[cfg(op_extend)] const H_EXTEND:u32=2860349769;
#[cfg(op_public_send)] const H_PUBLIC_SEND:u32=84237735;
#[cfg(op_loop)] const H_LOOP:u32=3723446379;
type Value = u64;
const TAG_MASK: Value = 7;
const TAG_INT: Value = 1;
const TAG_HASH: Value = 2;
const TAG_PROC: Value = 3;
const TAG_NATIVE: Value = 4;
const TAG_STR: Value = 5;
const TAG_SYMBOL: Value = 6;
const TAG_ARRAY: Value = 7;
const V_NIL: Value = 0;
const V_FALSE: Value = 2;
const V_SELF: Value = 4;
const V_TRUE: Value = 6;
const V_CLASS: Value = 12;
#[cfg(op_range)] const N_RANGE_BASE:u64=5000;
#[cfg(op_range)] const MAX_RANGES:usize=32;
#[cfg(op_range_include)] const H_RANGE_INCLUDE:u32=333158536;
#[cfg(op_range_member)] const H_RANGE_MEMBER:u32=2212675508;
#[cfg(op_range_case_equal)] const H_RANGE_CASE:u32=595054838;
#[cfg(op_range_begin)] const H_RANGE_BEGIN:u32=1748273790;
#[cfg(op_range_end)] const H_RANGE_END:u32=1787721130;
#[cfg(op_range_exclude_end)] const H_RANGE_EXCLUDE:u32=3187247088;


const H_IVAR_DEFINED:u32=2867230378; const H_IVAR_GET:u32=894262504; const H_IVAR_SET:u32=443100852; const H_IVARS:u32=579131528;
const N_UZUMIBI: u64 = 1;
const N_ROUTER: u64 = 2;
const N_ACCESS: u64 = 3;
const N_FETCH: u64 = 4;
const N_QUEUE: u64 = 5;
const N_KV: u64 = 6;
const N_RANDOM: u64 = 7;
const N_JSON: u64 = 8;
const N_APP_CLASS: u64 = 9;
const N_APP_INSTANCE: u64 = 10;
const N_REQUEST: u64 = 11;
const N_RESPONSE: u64 = 12;
#[cfg(op_uzumibi)] const N_USER: u64 = 15;
#[cfg(op_uzumibi)] const N_REMOTE_RESPONSE: u64 = 16;
#[cfg(op_argary)] const N_ARGARY_SENTINEL: u64 = 13;
#[cfg(op_closure)] const N_PROC_CLASS: u64 = 6009;
#[cfg(op_object)] const N_OBJECT_CLASS: u64 = 17;
#[cfg(op_uzumibi)] const RK_HEALTHZ: u8 = 0;
#[cfg(op_uzumibi)] const RK_ROOT: u8 = 1;
#[cfg(op_uzumibi)] const RK_RAND: u8 = 2;
#[cfg(op_uzumibi)] const RK_QUEUE: u8 = 3;
#[cfg(op_uzumibi)] const RK_KV_GET: u8 = 4;
#[cfg(op_uzumibi)] const RK_KV_POST: u8 = 5;
#[cfg(op_uzumibi)] const RK_USERS: u8 = 6;
#[cfg(op_uzumibi)] const RK_YESNO: u8 = 7;
#[cfg(op_uzumibi)] const RK_ASSETS: u8 = 8;
#[cfg(op_object)] const N_USER_CLASS_BASE: u64 = 1000;
#[cfg(op_object)] const N_USER_OBJECT_BASE: u64 = 2000;
#[cfg(op_object)] const N_USER_SCLASS_BASE: u64 = 3000;
#[cfg(op_float)] const N_FLOAT_BASE: u64 = 4000;
#[cfg(op_float)] const MAX_FLOATS: usize = capacity_setting(option_env!("CHIBURU_MAX_FLOATS"),32,1000);
type ClassKey = u16;
#[cfg(op_object)] const CLASS_PAYLOAD_MASK: ClassKey = ClassKey::MAX >> 2;
#[cfg(op_object)] const NATIVE_CLASS_FLAG: ClassKey = CLASS_PAYLOAD_MASK + 1;
#[cfg(op_object)] const SINGLETON_FLAG: ClassKey = NATIVE_CLASS_FLAG << 1;
#[cfg(op_object)] const OBJECT_SINGLETON_FLAG: ClassKey = NATIVE_CLASS_FLAG | SINGLETON_FLAG;
#[cfg(op_object)] const NO_CLASS: ClassKey = ClassKey::MAX;
#[cfg(op_object)] const H_INITIALIZE: u32 = 3465713227;
#[cfg(op_mixin)] const H_INCLUDE: u32 = 1968798311;
#[cfg(op_mixin)] const H_PREPEND: u32 = 4063481551;
#[cfg(op_exception)] const N_STDERR_CLASS: u64 = 100;
#[cfg(op_exception)] const N_ARGERR_CLASS: u64 = 101;
#[cfg(op_exception)] const N_NOMATCH_CLASS: u64 = 102;
#[cfg(op_exception)] const N_STDERR_EXC: u64 = 110;
#[cfg(op_exception)] const N_ARGERR_EXC: u64 = 111;
#[cfg(op_exception)] const N_NOMATCH_EXC: u64 = 112;
// Internal pseudo-exception used only to route Ruby non-local control flow through
// ensure catch handlers. Native ids start at 1, so payload/native-id 0 is reserved.
#[cfg(op_exception)] const V_UNWIND: Value = 20;
#[cfg(op_exception)] const UNWIND_OUTSIDE: u8 = 255;
#[cfg(any(all(chiburu_irep_id_u8,chiburu_irep_id_u16),all(chiburu_irep_id_u8,chiburu_irep_id_u32),all(chiburu_irep_id_u16,chiburu_irep_id_u32)))]
compile_error!("select exactly one IREP id width");
#[cfg(chiburu_irep_id_u16)] type IrepId = u16;
#[cfg(chiburu_irep_id_u32)] type IrepId = u32;
#[cfg(not(any(chiburu_irep_id_u16,chiburu_irep_id_u32)))] type IrepId = u8;
const IREP_NATIVE_ALIAS: IrepId = IrepId::MAX - 5;
const IREP_HOST: IrepId = IrepId::MAX - 4;
const IREP_UNDEF: IrepId = IrepId::MAX - 3;
const IREP_ATTR_WRITE: IrepId = IrepId::MAX - 2;
const IREP_ATTR: IrepId = IrepId::MAX - 1;
const IREP_VALUE_MASK: u64 = IrepId::MAX as u64;

#[cfg(all(op_closure,chiburu_irep_id_u32))]
compile_error!("u32 IREP ids with closures require a boxed Proc representation");
#[cfg(op_closure)] const MAX_ENVS: usize = capacity_setting(option_env!("CHIBURU_MAX_ENVS"),16,4096);
#[cfg(op_closure)] const NO_ENV: u16 = 65535;
#[cfg(op_proc_subclass)] static mut PROC_CLASSES:[ClassKey;MAX_ENVS]=[0;MAX_ENVS];
#[cfg(all(op_closure,chiburu_irep_id_u16))] const PROC_CLOSURE: u64 = 1u64 << 60;
#[cfg(all(op_closure,chiburu_irep_id_u16))] const PROC_STRICT: u64 = 1u64 << 59;
#[cfg(all(op_closure,chiburu_irep_id_u16))] const PROC_ORPHAN: u64 = 1u64 << 58;
#[cfg(all(op_closure,chiburu_irep_id_u16))] const PROC_ENV_SHIFT: u64 = 16;
#[cfg(all(op_closure,chiburu_irep_id_u16))] const PROC_HOME_SHIFT: u64 = 28;
#[cfg(all(op_closure,chiburu_irep_id_u16))] const PROC_RETURN_HOME_SHIFT: u64 = 43;
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))] const PROC_CLOSURE: u64 = 1u64 << 56;
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))] const PROC_STRICT: u64 = 1u64 << 55;
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))] const PROC_ORPHAN: u64 = 1u64 << 54;
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))] const PROC_HOME_SHIFT: u64 = 16;
#[cfg(op_exception)] const H_STANDARD_ERROR: u32 = 1935988238;
#[cfg(op_exception)] const H_ARGUMENT_ERROR: u32 = 1651291552;
#[cfg(op_exception)] const H_NO_MATCHING_PATTERN_ERROR: u32 = 313074965;
#[cfg(op_exception)] const H_RAISE: u32 = 1593437475;
#[cfg(op_closure)] const H_MAP: u32 = 3751997361;
#[cfg(op_closure)] const H_SUM: u32 = 3712891560;
#[cfg(op_closure)] const H_BLOCK_GIVEN: u32 = 2623471973;
#[cfg(op_closure)] const H_EACH: u32 = 343580968;
#[cfg(op_closure)] const H_TIMES: u32 = 1567157941;
#[cfg(op_closure)] const H_CALL: u32 = 3018949801;
#[cfg(op_closure)] const H_LAMBDA: u32 = 2131063274;
#[cfg(op_closure)] const H_PROC_CONST: u32 = 1394460417;

const MAX_PROGRAM: usize = capacity_setting(option_env!("CHIBURU_MAX_PROGRAM"),if cfg!(op_real_host){16384}else{4096},16_777_216);
const MAX_IREPS: usize = capacity_setting(option_env!("CHIBURU_MAX_IREPS"),if cfg!(op_real_host){128}else if cfg!(op_enumerable){64}else{24},IREP_NATIVE_ALIAS as usize);
const MAX_REGS: usize = capacity_setting(option_env!("CHIBURU_MAX_REGS"),32,255);
const MAX_FRAMES: usize = capacity_setting(option_env!("CHIBURU_MAX_FRAMES"),16,128);
#[cfg(not(op_real_host))] const MAX_METHODS: usize = 24;
#[cfg(op_real_host)] const MAX_METHODS: usize = 64;
const ARENA_SIZE: usize = capacity_setting(option_env!("CHIBURU_ARENA_BYTES"),8192,65536);
const fn capacity_setting(value:Option<&str>,default:usize,max:usize)->usize {
    let Some(text)=value else{return default;};let bytes=text.as_bytes();let mut n=0usize;let mut i=0;
    while i<bytes.len(){assert!(bytes[i]>=b'0'&&bytes[i]<=b'9',"invalid capacity");n=n*10+(bytes[i]-b'0') as usize;assert!(n<=max,"capacity exceeds hard limit");i+=1;}assert!(n>0,"capacity must be positive");n
}
const MAX_ARRAYS: usize = capacity_setting(option_env!("CHIBURU_MAX_ARRAYS"),1024,1024);
const ARRAY_WORDS:usize=(MAX_ARRAYS+63)/64;
#[derive(Clone,Copy)]
struct ArrayBits([u64;ARRAY_WORDS]);
impl ArrayBits {
    const EMPTY:Self=Self([0;ARRAY_WORDS]);
    fn has(&self,id:usize)->bool{self.0[id/64]&(1u64<<(id%64))!=0}
    fn insert(&mut self,id:usize){self.0[id/64]|=1u64<<(id%64);}
    fn remove(&mut self,id:usize){self.0[id/64]&=!(1u64<<(id%64));}
    fn pop(&mut self)->Option<usize>{for (i,word) in self.0.iter_mut().enumerate(){if *word!=0{let bit=word.trailing_zeros() as usize;*word&=*word-1;return Some(i*64+bit);}}None}
}
const ARRAY_INITIAL:usize=256;
const ARRAY_ELEMS:usize=capacity_setting(option_env!("CHIBURU_ARRAY_ELEMS"),4194304,268435455);
const MAX_HASHES: usize = capacity_setting(option_env!("CHIBURU_MAX_HASHES"),1024,1024);
#[derive(Clone,Copy)]
struct HashBits([u64;HASH_WORDS]);
impl HashBits {
    const EMPTY:Self=Self([0;HASH_WORDS]);
    fn has(&self,id:usize)->bool{self.0[id/64]&(1u64<<(id%64))!=0}
    fn insert(&mut self,id:usize){self.0[id/64]|=1u64<<(id%64);}
    fn remove(&mut self,id:usize){self.0[id/64]&=!(1u64<<(id%64));}
    fn pop(&mut self)->Option<usize>{for (i,word) in self.0.iter_mut().enumerate(){if *word!=0{let bit=word.trailing_zeros() as usize;*word&=*word-1;return Some(i*64+bit);}}None}
}
#[cfg(all(op_hash_singleton,op_sclass))] static mut HASH_SINGLETON_OWNER:[u8;MAX_HASHES]=[255;MAX_HASHES];
const HASH_WORDS:usize=(MAX_HASHES+63)/64;
const HASH_INITIAL:usize=256;
const HASH_ELEMS:usize=capacity_setting(option_env!("CHIBURU_HASH_ELEMS"),4194304,268435455);
const MAX_ROUTES: usize = 16;
#[cfg(op_uzumibi)] const INPUT_SIZE: usize = 1024;
#[cfg(op_uzumibi)] const KV_SIZE: usize = 256;
#[cfg(op_object)] const MAX_CLASSES: usize = capacity_setting(option_env!("CHIBURU_MAX_CLASSES"),16,16383);
#[cfg(op_object)] const MAX_OBJECTS: usize = capacity_setting(option_env!("CHIBURU_MAX_OBJECTS"),32,63);
#[cfg(op_object)] const MAX_IVARS: usize = capacity_setting(option_env!("CHIBURU_MAX_IVARS"),128,1024);
#[cfg(op_mixin)] const MAX_MIXINS: usize = 4;
#[cfg(op_mixin)] const MAX_LOOKUP_CHAIN: usize = 64;
#[cfg(op_keywords)] const MAX_KEYWORDS: usize = 8;
const HASH_BANG: u32 = 604802540;
const HASH_LENGTH: u32 = 2211460629;
const HASH_SIZE: u32 = 597743964;
const HASH_BYTESIZE: u32 = 3885495670;
const H_ABS: u32 = 709362235;
const H_BASIC_TO_I: u32 = 753636824;
const H_EMPTY_Q: u32 = 2702271235;
const H_ARRAY_AT:u32=1462048136;
const H_ARRAY_CLEAR:u32=1550717474;
const H_ARRAY_DELETE_AT:u32=3410911226;
const H_ARRAY_FIRST:u32=1216469057;
const H_ARRAY_LAST:u32=1675745305;
const H_ARRAY_POP:u32=1362321360;
const H_ARRAY_SHIFT:u32=1409389383;
const H_ARRAY_UNSHIFT:u32=2002081282;
const H_HASH_CLEAR:u32=1550717474;
const H_HASH_DUP:u32=3543200294;
const H_HASH_KEY:u32=1746258028;
const H_HASH_VALUES:u32=877087803;
const H_HASH_MERGE:u32=3111536167;
const H_HASH_MERGE_SELF:u32=4214242162;
const H_HASH_CLASS:u32=1324570353;
const H_NEGATE:u32=2211297512;
const H_POSITIVE:u32=1742509918;
const H_PUSH_METHOD: u32 = 2272264157;
const HASH_PUSH: u32 = 2516001605;
const H_UZUMIBI: u32 = 727119170;
const H_ROUTER: u32 = 2452541732;
const H_ACCESS: u32 = 1505013259;
const H_FETCH: u32 = 1396322691;
const H_QUEUE: u32 = 2593860184;
const H_KV: u32 = 955173972;
const H_RANDOM: u32 = 1091948930;
const H_JSON: u32 = 3753738179;
const H_APP: u32 = 2180324044;
#[cfg(op_inherited)] const H_INHERITED:u32=2939512545;
const H_NEW: u32 = 681154065;
const H_OBJECT: u32 = 3851314394;
const CONST_GET:u32=1818740483;
const CONST_SET:u32=4199376727;
const REMOVE_CONST:u32=1510023821;
const CONST_MISSING:u32=3520420739;
#[cfg(op_module_include)] const INCLUDE_ONE:u32=3162754091;
#[cfg(op_module_prepend)] const PREPEND_ONE:u32=1355940799;
#[cfg(op_module_include_query)] const INCLUDE_QUERY:u32=333158536;
#[cfg(op_method_undef)] const UNDEF_METHOD:u32=4283922007;
#[cfg(op_method_remove)] const REMOVE_METHOD:u32=2735229547;
#[cfg(op_method_private)] const PRIVATE:u32=1657474316;
#[cfg(op_method_protected)] const PROTECTED:u32=508850813;
#[cfg(op_method_public)] const PUBLIC:u32=3432027008;
#[cfg(op_method_module_function)] const MODULE_FUNCTION:u32=1346036186;
const H_TO_S: u32 = 921413014;
#[cfg(op_string_getbyte)] const H_STR_GETBYTE:u32=2120556165;
#[cfg(op_string_ord)] const H_STR_ORD:u32=2568874912;
#[cfg(op_string_lstrip)] const H_STR_LSTRIP:u32=454110211;
#[cfg(op_string_rstrip)] const H_STR_RSTRIP:u32=1290148865;
#[cfg(op_string_strip)] const H_STR_STRIP:u32=4246411473;
#[cfg(op_string_repeat)] const H_STR_REPEAT:u32=789356349;
#[cfg(op_integer_chr)] const H_CHR:u32=176532340;
#[cfg(op_clamp)] const H_CLAMP:u32=2821651644;
#[cfg(op_array_and)] const H_ARY_AND:u32=588024921;
#[cfg(op_array_or)] const H_ARY_OR:u32=4178332219;
#[cfg(op_array_uniq_bang)] const H_ARY_UNIQ_SELF:u32=2131452971;
#[cfg(op_string_new)] const H_STRING_CLASS:u32=1615808600;
#[cfg(op_intern)] const H_TO_SYM:u32=2895713008;
#[cfg(op_intern)] const H_INTERN:u32=3941291525;
#[cfg(op_intern)] static mut DYNAMIC_SYMBOLS:[(u32,Value);32]=[(0,0);32];
#[cfg(op_intern)] static mut DYNAMIC_SYMBOL_COUNT:usize=0;
#[cfg(any(op_array_min,chiburu_core_159,chiburu_core_271))] const H_ARY_MIN:u32=3381609815;
#[cfg(any(op_array_max,chiburu_core_160,chiburu_core_273))] const H_ARY_MAX:u32=3617776409;
#[cfg(op_array_minmax)] const H_ARY_MINMAX:u32=1714374239;
#[cfg(op_count)] const H_COUNT:u32=967958004;
#[cfg(op_find)] const H_FIND:u32=3186656602;
#[cfg(all(target_arch = "wasm32", any(op_integer_pow,op_string_parse,op_numeric_ceil,op_numeric_floor,op_numeric_round,op_numeric_truncate)))] mod wide_mul;
#[cfg(op_integer_pow)] const H_POWER:u32=668889397;
#[cfg(op_reduce)] const H_REDUCE:u32=2002030311;
#[cfg(op_iteration)] const H_ITER_SIZE:u32=3422150899;
#[cfg(op_iteration)] const H_ITER_GET:u32=540318630;
const H_UPCASE: u32 = 3056763724;
const H_NIL_Q: u32 = 1277211689;
const H_JOIN: u32 = 3374496889;
const H_INDEX_SET: u32 = 1459296072;
const H_INDEX_GET: u32 = 1947613349;
#[cfg(op_hash_deconstruct)] const HASH_DECONSTRUCT:u32=3686024920;
#[cfg(op_case_equal)] const H_CASE_EQUAL: u32 = 595054838;
const H_PLUS: u32 = 772578730;
const H_MINUS: u32 = 671913016;
const H_TEAM_SET: u32 = 3322680355;
const H_GET: u32 = 1410115415;
const H_POST: u32 = 2313681479;
const H_STATUS_SET: u32 = 4142985096;
const H_HEADERS_SET: u32 = 1448470716;
const H_BODY_SET: u32 = 358411352;
#[cfg(op_uzumibi)] const H_HEADERS: u32 = 3596999145;
#[cfg(op_uzumibi)] const H_COOKIE: u32 = 2007449791;
#[cfg(any(op_uzumibi,op_integer_inspect,op_nil_inspect,op_bool_inspect,op_symbol_inspect,op_exception_details,op_array_join,op_array_text,op_hash_text,op_array_repeat,op_real_host))] const H_INSPECT: u32 = 211395095;
#[cfg(op_uzumibi)] const H_DEBUG_CONSOLE: u32 = 615423658;
#[cfg(op_uzumibi)] const H_RUBY_ENGINE: u32 = 3543250116;
#[cfg(op_uzumibi)] const H_RUBY_VERSION: u32 = 3036912058;
#[cfg(op_uzumibi)] const H_PARAMS: u32 = 559900755;
#[cfg(op_uzumibi)] const H_TO_I: u32 = 753636824;
#[cfg(op_uzumibi)] const H_SRAND: u32 = 465518633;
#[cfg(op_uzumibi)] const H_RAND: u32 = 2711325910;
#[cfg(op_uzumibi)] const H_RETURN: u32 = 2246981567;
#[cfg(op_uzumibi)] const H_SEND: u32 = 1919010991;
#[cfg(op_uzumibi)] const H_SET: u32 = 3324446467;
#[cfg(op_uzumibi)] const H_BODY: u32 = 3685382517;
#[cfg(op_uzumibi)] const H_FETCH_ASSETS: u32 = 421517213;
#[cfg(op_uzumibi)] const H_GET_IDENTITY: u32 = 2694056218;
#[cfg(op_uzumibi)] const H_EMAIL: u32 = 2324124615;
#[cfg(op_uzumibi)] const H_USER_UUID: u32 = 750138252;
#[cfg(op_uzumibi)] const H_RAW_DATA: u32 = 678619546;
#[cfg(op_uzumibi)] const H_GENERATE: u32 = 3447982738;
#[cfg(op_uzumibi)] const H_FETCH_METHOD: u32 = 2910765027;
#[cfg(op_uzumibi)] const H_STATUS_CODE: u32 = 2724276069;
#[cfg(op_uzumibi)] const H_SEED: u32 = 1346747564;
#[cfg(op_uzumibi)] const H_KEY: u32 = 1746258028;
#[cfg(op_hash_keys)] const H_KEYS:u32=4182378701;
#[cfg(op_split)] const H_SPLIT:u32=2276994531;
#[cfg(op_reflect)] const H_CLASS:u32=2872970239;
#[cfg(op_reflect)] const H_RESPOND:u32=3610014827;
#[cfg(op_message)] const H_MESSAGE:u32=619841764;
#[cfg(op_message)] const N_RUNTIME_CLASS:u64=103;
#[cfg(op_message)] const H_RUNTIME_ERROR:u32=2382550963;
#[cfg(op_message)] const N_MESSAGE_BASE:u64=7000;
const ERR_BASE: i64 = i64::MIN;
const INT_MIN_VALUE:i64=-(1i64<<60);
const INT_MAX_VALUE:i64=(1i64<<60)-1;
#[cfg(any(op_integer_mod,op_numeric_mod))] const H_MOD:u32=537692064;
#[cfg(op_integer_and)] const H_AND:u32=588024921;
#[cfg(op_integer_or)] const H_OR:u32=4178332219;
#[cfg(op_integer_xor)] const H_XOR:u32=3675003649;
#[cfg(op_integer_not)] const H_NOT:u32=4211887457;
#[cfg(op_integer_lshift)] const H_LSHIFT:u32=2516001605;
#[cfg(op_integer_rshift)] const H_RSHIFT:u32=335308493;
#[cfg(any(op_integer_to_f,op_float_to_f))] const H_TO_F:u32=736859205;


#[inline(always)]
fn v_int(n: i64) -> Value { ((n as u64) << 3) | TAG_INT }
#[inline(always)]
fn is_int(v: Value) -> bool { v & TAG_MASK == TAG_INT }
#[inline(always)]
fn as_int(v: Value) -> i64 { (v as i64) >> 3 }

fn value_integer(v:Value,#[cfg(op_float)] floats:&[f64;MAX_FLOATS])->Result<i64,i64>{
    if is_int(v){return Ok(as_int(v));}
    #[cfg(op_float)] if is_float(v){let f=floats[float_index(v)];if !f.is_finite()||f<INT_MIN_VALUE as f64||f>=((INT_MAX_VALUE as f64)+1.0){return Err(ERR_BASE+287);}return Ok(f as i64);}
    Err(ERR_BASE+268)
}

// Shared Float-slot allocation for Numeric extensions and Time.
#[cfg(any(op_numeric_ceil,op_numeric_floor,op_numeric_round,op_numeric_truncate,op_numeric_quo,op_numeric_divmod,op_numeric_mod,op_numeric_pow,op_time))]
fn numeric_float(n:f64,floats:&mut[f64;MAX_FLOATS],count:&mut usize)->Result<Value,i64>{
    if let Some(i)=(0..*count).find(|&i|floats[i].to_bits()==n.to_bits()){return Ok(v_float(i));}
    if *count>=MAX_FLOATS{return Err(ERR_BASE+254);}let i=*count;*count+=1;floats[i]=n;Ok(v_float(i))
}
#[cfg(all(op_range,any(op_string_index,op_string_set,op_string_byteslice,op_string_bytesplice,op_array_get,op_array_set)))]
fn range_slice_span(r:RangeObj,n:i64,#[cfg(op_float)] floats:&[f64;MAX_FLOATS])->Result<(i64,i64),i64>{
    let mut start=if r.begin==V_NIL{0}else{value_integer(r.begin,#[cfg(op_float)] floats)?};if start<0{start+=n;}
    let mut end=if r.end==V_NIL{n}else{value_integer(r.end,#[cfg(op_float)] floats)?};
    if r.end!=V_NIL{if end<0{end+=n;}if !r.exclude{end=end.saturating_add(1);}}
    Ok((start,end.saturating_sub(start).max(0)))
}
#[inline(always)]
fn v_proc(i: usize) -> Value { ((i as u64) << 3) | TAG_PROC }
#[inline(always)]
fn as_proc(v: Value) -> usize { ((v >> 3) & IREP_VALUE_MASK) as usize }
#[cfg(all(op_closure,chiburu_irep_id_u16))]
#[inline(always)]
fn v_closure(i: usize, env: usize, home: u16, return_home: u16, strict: bool, orphan: bool) -> Value {
    let flags = PROC_CLOSURE | if strict { PROC_STRICT } else { 0 } | if orphan { PROC_ORPHAN } else { 0 };
    let home=(home&0x7fff) as u64;let return_home=(return_home&0x7fff) as u64;
    ((flags | (return_home << PROC_RETURN_HOME_SHIFT) | (home << PROC_HOME_SHIFT) | (((env as u64)&0xfff) << PROC_ENV_SHIFT) | i as u64) << 3) | TAG_PROC
}
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))]
#[inline(always)]
fn v_closure(i: usize, env: usize, home: u16, return_home: u16, strict: bool, orphan: bool) -> Value {
    let flags = PROC_CLOSURE | if strict { PROC_STRICT } else { 0 } | if orphan { PROC_ORPHAN } else { 0 };
    ((flags | ((return_home as u64) << 32) | ((home as u64) << PROC_HOME_SHIFT) | (((env as u64)&0xff) << 8) | (((env as u64)>>8)<<48) | i as u64) << 3) | TAG_PROC
}
#[cfg(op_closure)]
#[inline(always)]
fn is_closure(v: Value) -> bool { v & TAG_MASK == TAG_PROC && ((v >> 3) & PROC_CLOSURE) != 0 }
#[cfg(all(op_closure,chiburu_irep_id_u16))]
#[inline(always)]
fn closure_env(v: Value) -> usize { (((v >> 3) >> PROC_ENV_SHIFT) & 0xfff) as usize }
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))]
#[inline(always)]
fn closure_env(v: Value) -> usize { ((((v >> 3) >> 8) & 0xff) | (((v >> 51)&0x3f)<<8)) as usize }
#[cfg(all(op_closure,chiburu_irep_id_u16))]
#[inline(always)]
fn closure_home(v: Value) -> u16 { (((v >> 3) >> PROC_HOME_SHIFT) & 0x7fff) as u16 }
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))]
#[inline(always)]
fn closure_home(v: Value) -> u16 { (((v >> 3) >> PROC_HOME_SHIFT) & 0xffff) as u16 }
#[cfg(all(op_closure,chiburu_irep_id_u16))]
#[inline(always)]
fn closure_return_home(v: Value) -> u16 { (((v >> 3) >> PROC_RETURN_HOME_SHIFT) & 0x7fff) as u16 }
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))]
#[inline(always)]
fn closure_return_home(v: Value) -> u16 { ((v >> 35) & 0xffff) as u16 }
#[cfg(op_closure)]
#[inline(always)]
fn closure_strict(v: Value) -> bool { ((v >> 3) & PROC_STRICT) != 0 }
#[cfg(op_closure)]
#[inline(always)]
fn closure_orphan(v: Value) -> bool { ((v >> 3) & PROC_ORPHAN) != 0 }
#[cfg(op_closure)]
#[inline(always)]
fn closure_set_strict(v: Value, strict: bool) -> Value {
    let p=v>>3; (((if strict { p|PROC_STRICT } else { p&!PROC_STRICT })<<3) | TAG_PROC)
}
#[cfg(op_closure)]
#[inline(always)]
fn closure_set_orphan(v: Value, orphan: bool) -> Value {
    let p=v>>3; (((if orphan { p|PROC_ORPHAN } else { p&!PROC_ORPHAN })<<3) | TAG_PROC)
}
#[cfg(all(op_closure,chiburu_irep_id_u16))]
#[inline(always)]
fn advance_frame_token(token:u16)->u16 {let next=token.wrapping_add(1)&0x7fff;if next<2{2}else{next}}
#[cfg(all(op_closure,not(chiburu_irep_id_u16)))]
#[inline(always)]
fn advance_frame_token(token:u16)->u16 {token.wrapping_add(1).max(2)}

#[inline(always)]
fn v_native(id: u64) -> Value { ((id + 2) << 3) | TAG_NATIVE }
#[inline(always)]
fn is_native(v: Value) -> bool { v & TAG_MASK == TAG_NATIVE && v != V_SELF && v != V_CLASS }
#[inline(always)]
fn native_id(v: Value) -> u64 { (v >> 3).wrapping_sub(2) }
#[cfg(op_float)]
#[inline(always)]
fn v_float(i: usize) -> Value { v_native(N_FLOAT_BASE + i as u64) }
#[cfg(op_float)]
#[inline(always)]
fn is_float(v: Value) -> bool { is_native(v) && native_id(v) >= N_FLOAT_BASE && native_id(v) < N_FLOAT_BASE + MAX_FLOATS as u64 }
#[cfg(op_float)]
#[inline(always)]
fn float_index(v: Value) -> usize { (native_id(v) - N_FLOAT_BASE) as usize }
#[cfg(op_object)]
#[inline(always)]
fn v_user_class(i: usize) -> Value { v_native(N_USER_CLASS_BASE + i as u64) }
#[cfg(op_object)]
#[inline(always)]
fn is_user_class(v: Value) -> bool { is_native(v) && native_id(v) >= N_USER_CLASS_BASE && native_id(v) < N_USER_CLASS_BASE + MAX_CLASSES as u64 }
#[cfg(op_object)]
#[inline(always)]
fn user_class_index(v: Value) -> usize { (native_id(v) - N_USER_CLASS_BASE) as usize }
#[cfg(op_object)]
#[inline(always)]
fn v_user_sclass(i: usize) -> Value { v_native(N_USER_SCLASS_BASE + i as u64) }
#[cfg(op_object)]
#[inline(always)]
fn is_user_sclass(v: Value) -> bool { is_native(v) && native_id(v) >= N_USER_SCLASS_BASE && native_id(v) < N_USER_SCLASS_BASE + MAX_CLASSES as u64 }
#[cfg(op_object)]
#[inline(always)]
fn user_sclass_index(v: Value) -> usize { (native_id(v) - N_USER_SCLASS_BASE) as usize }
#[cfg(op_object)]
#[inline(always)]
fn singleton_key_from_index(i: usize) -> ClassKey { SINGLETON_FLAG | ((i + 1) as ClassKey) }

#[cfg(op_object)]
#[inline(always)]
fn v_user_object(i: usize) -> Value { v_native(N_USER_OBJECT_BASE + i as u64) }
#[cfg(op_object)]
#[inline(always)]
fn is_user_object(v: Value) -> bool { is_native(v) && native_id(v) >= N_USER_OBJECT_BASE && native_id(v) < N_USER_OBJECT_BASE + MAX_OBJECTS as u64 }
#[cfg(op_object)]
#[inline(always)]
fn user_object_index(v: Value) -> usize { (native_id(v) - N_USER_OBJECT_BASE) as usize }
#[cfg(all(op_object,op_sclass))]
#[inline(always)]
fn object_singleton_key(i: usize) -> ClassKey { OBJECT_SINGLETON_FLAG | ((i + 1) as ClassKey) }
#[inline(always)]
fn v_symbol(h: u32) -> Value { (((h as u64) + 1) << 3) | TAG_SYMBOL }
#[inline(always)]
fn symbol_hash_value(v: Value) -> Option<u32> { if v & TAG_MASK != TAG_SYMBOL { None } else { Some(((v >> 3) as u32).wrapping_sub(1)) } }
#[inline(always)]
fn v_hash(i: usize) -> Value { (((i as u64) + 1) << 3) | TAG_HASH }
#[inline(always)]
fn is_hash(v: Value) -> bool { v & TAG_MASK == TAG_HASH && v != V_FALSE }
#[inline(always)]
fn as_hash(v: Value) -> usize { ((v >> 3) as usize).wrapping_sub(1) }
#[inline(always)]
fn v_str(program: bool, off: usize, len: usize) -> Value {
    let raw=raw_str(program,off,len);
    #[cfg(op_string_mut)] {return string_handle(raw);}
    #[cfg(not(op_string_mut))] raw
}
#[inline(always)]
fn is_str(v: Value) -> bool { v & TAG_MASK == TAG_STR }
#[inline(always)]
#[cfg(any(op_string_ord,op_string_nextchar))]
fn str_codepoint(v:Value,offset:usize)->Option<(char,usize)> {
    if offset>=str_len(v){return None;}
    let first=str_byte(v,offset);
    let width=if first<0x80{1}else if first>=0xc2 && first<=0xdf{2}else if first>=0xe0 && first<=0xef{3}else if first>=0xf0 && first<=0xf4{4}else{return None;};
    if str_len(v)-offset<width{return None;}
    let mut bytes=[0u8;4];let mut i=0;while i<width{bytes[i]=str_byte(v,offset+i);i+=1;}
    let ch=core::str::from_utf8(&bytes[..width]).ok()?.chars().next()?;
    Some((ch,width))
}
#[inline(always)]
fn str_off(v: Value) -> usize { ((string_raw(v) >> 3) & 0x0fff_ffff) as usize }
#[inline(always)]
fn str_len(v: Value) -> usize { ((string_raw(v) >> 31) & 0x0fff_ffff) as usize }
#[inline(always)]
fn str_program(v: Value) -> bool { ((string_raw(v) >> 59) & 1) != 0 }
#[inline(always)]
fn raw_str(program:bool,off:usize,len:usize)->Value { ((off as u64)<<3)|((len as u64)<<31)|((program as u64)<<59)|TAG_STR }
include!("method_aliases.rs");
include!("string_ext.rs");
#[cfg(any(op_string_start_with,op_string_end_with,op_string_include))] include!("string_query.rs");
#[cfg(any(op_string_b,op_string_dup))] include!("string_copy.rs");
#[cfg(any(op_string_bytes,op_string_chars))] include!("string_parts.rs");
#[cfg(op_string_parse)] include!("string_parse.rs");
#[cfg(any(op_string_upcase,op_string_downcase,op_string_upcase_bang,op_string_downcase_bang))] include!("string_case.rs");
#[cfg(any(op_string_append,op_string_clear,op_string_setbyte,op_string_slice_bang,op_string_lstrip_bang,op_string_rstrip_bang,op_string_strip_bang))] include!("string_mutate.rs");
include!("encoding.rs");
#[cfg(op_time)] include!("time.rs");
include!("array_ext.rs");
include!("hash_ext.rs");
#[cfg(any(op_numeric_div,op_integer_zero,op_float_zero,op_integer_nonzero,op_float_nonzero,op_numeric_pow,op_numeric_gcd,op_numeric_lcm,op_numeric_ceildiv,op_numeric_even,op_numeric_odd,op_numeric_digits,op_numeric_sqrt,op_numeric_bit_length))] include!("numeric_ext.rs");
include!("string_core_ext.rs");
include!("enum_ext.rs");
include!("class_ext.rs");
include!("kernel_ext.rs");
include!("proc_ext.rs");
include!("sprintf.rs");
#[cfg(op_data)] include!("data.rs");
#[cfg(op_set)] include!("set_methods.rs");
#[cfg(op_enumerator)] include!("enumerator_methods.rs");
#[cfg(op_enum_external)] include!("enumerator_context.rs");
#[cfg(op_struct)] include!("struct.rs");
#[cfg(any(op_string_swapcase,op_string_swapcase_bang,op_string_casecmp,op_string_count_pattern,op_string_delete,op_string_delete_bang,op_string_squeeze,op_string_squeeze_bang,op_string_tr,op_string_tr_bang,op_string_tr_s,op_string_tr_s_bang,op_string_succ,op_string_succ_bang,op_string_dump,op_string_nextchar,op_string_decimal))] include!("string_native_ext.rs");
#[inline(always)]
fn v_array(i: usize) -> Value { ((i as u64) << 3) | TAG_ARRAY }
#[inline(always)]
fn is_array(v: Value) -> bool { v & TAG_MASK == TAG_ARRAY }
#[inline(always)]
fn as_array(v: Value) -> usize { (v >> 3) as usize }
#[inline(always)]
fn falsy(v: Value) -> bool { v == V_NIL || v == V_FALSE }
#[inline(always)]
fn v_bool(b: bool) -> Value { if b { V_TRUE } else { V_FALSE } }

static mut PROGRAM: [u8; MAX_PROGRAM] = [0; MAX_PROGRAM];
include!("memory.rs");
#[cfg(op_uzumibi)] static mut REQUEST_INPUT: [u8; INPUT_SIZE] = [0; INPUT_SIZE];
#[cfg(op_uzumibi)] static mut REQUEST_KIND: u8 = RK_HEALTHZ;
#[cfg(op_uzumibi)] static mut REQUEST_A_LEN: usize = 0;
#[cfg(op_uzumibi)] static mut REQUEST_B_LEN: usize = 0;
#[cfg(op_uzumibi)] static mut KV_KEY: [u8; KV_SIZE] = [0; KV_SIZE];
#[cfg(op_uzumibi)] static mut KV_VALUE: [u8; KV_SIZE] = [0; KV_SIZE];
#[cfg(op_uzumibi)] static mut KV_KEY_LEN: usize = 0;
#[cfg(op_uzumibi)] static mut KV_VALUE_LEN: usize = 0;
#[cfg(op_uzumibi)] static mut KV_PRESENT: bool = false;
#[cfg(op_uzumibi)] static mut QUEUE_SENDS: u32 = 0;
static mut LAST_ARENA_USED: u32 = 0;
static mut LAST_RESPONSE_STATUS: i32 = 0;
static mut LAST_RESPONSE_HEADER_COUNT: u32 = 0;
static mut LAST_ROUTE_COUNT: u32 = 0;
#[cfg(op_float)]
static mut LAST_FLOAT_BITS: u64 = 0;
#[cfg(op_string)]
static mut LAST_RESULT: Value = V_NIL;
#[cfg(op_array)]
static mut LAST_ARRAY_ELEMS: u32 = 0;
#[cfg(op_array)]
static mut LAST_ARRAY_OBJECTS: u32 = 0;

#[unsafe(no_mangle)]
pub extern "C" fn program_ptr() -> *mut u8 {
    core::ptr::addr_of_mut!(PROGRAM).cast::<u8>()
}

#[cfg(op_uzumibi)]
#[unsafe(no_mangle)]
pub extern "C" fn input_ptr() -> *mut u8 {
    core::ptr::addr_of_mut!(REQUEST_INPUT).cast::<u8>()
}

#[cfg(op_uzumibi)]
#[unsafe(no_mangle)]
pub extern "C" fn queue_send_count() -> u32 { unsafe { QUEUE_SENDS } }

#[unsafe(no_mangle)]
pub extern "C" fn arena_used() -> u32 {
    unsafe { LAST_ARENA_USED }
}
#[unsafe(no_mangle)]
pub extern "C" fn response_status() -> i32 { unsafe { LAST_RESPONSE_STATUS } }
#[unsafe(no_mangle)]
pub extern "C" fn response_header_count() -> u32 { unsafe { LAST_RESPONSE_HEADER_COUNT } }
#[unsafe(no_mangle)]
pub extern "C" fn route_count() -> u32 { unsafe { LAST_ROUTE_COUNT } }

#[cfg(op_array)]
#[unsafe(no_mangle)]
pub extern "C" fn array_elems_used() -> u32 { unsafe { LAST_ARRAY_ELEMS } }
#[cfg(op_array)]
#[unsafe(no_mangle)]
pub extern "C" fn array_objects_used() -> u32 { unsafe { LAST_ARRAY_OBJECTS } }

#[cfg(op_string)]
#[unsafe(no_mangle)]
pub extern "C" fn result_is_string() -> u32 {
    unsafe { if is_str(LAST_RESULT) { 1 } else { 0 } }
}

#[cfg(op_string)]
#[unsafe(no_mangle)]
pub extern "C" fn result_ptr() -> *const u8 {
    unsafe {
        let v = LAST_RESULT;
        if !is_str(v) { return core::ptr::null(); }
        if str_program(v) { core::ptr::addr_of!(PROGRAM).cast::<u8>().add(str_off(v)) }
        else { arena_ptr().add(str_off(v)) }
    }
}

#[cfg(op_string)]
#[unsafe(no_mangle)]
pub extern "C" fn result_len() -> u32 {
    unsafe { if is_str(LAST_RESULT) { str_len(LAST_RESULT) as u32 } else { 0 } }
}

#[inline(always)]
fn byte(p: usize) -> u8 {
    #[cfg(op_iteration)] if p>=MAX_PROGRAM {return internal_byte(p);}
    unsafe { *core::ptr::addr_of!(PROGRAM).cast::<u8>().add(p) }
}
#[inline(always)]
fn be16(p: usize) -> u16 { ((byte(p) as u16) << 8) | byte(p + 1) as u16 }
#[inline(always)]
fn be32(p: usize) -> u32 {
    ((byte(p) as u32) << 24) | ((byte(p+1) as u32) << 16) |
    ((byte(p+2) as u32) << 8) | byte(p+3) as u32
}

#[derive(Copy, Clone)]
struct Irep {
    code: u32,
    ilen: u32,
    pool_pos: u32,
    sym_pos: u32,
    catch_pos: u32,
    plen: u16,
    slen: u16,
    clen: u8,
    nregs: u8,
    rlen: u8,
    subtree_end: IrepId,
}
const EMPTY_IREP: Irep = Irep { code:0, ilen:0, pool_pos:0, sym_pos:0, catch_pos:0, plen:0, slen:0, clen:0, nregs:0, rlen:0, subtree_end:0 };

#[derive(Copy, Clone)]
struct Method { #[cfg(op_method_visibility_state)] visibility:u8, body:Value, hash: u32, irep: IrepId, class: ClassKey, #[cfg(op_attr)] attr_ivar:u32, #[cfg(op_alias)] origin_hash:u32, #[cfg(op_alias)] origin_class:ClassKey }
const EMPTY_METHOD: Method = Method { #[cfg(op_method_visibility_state)] visibility:0, body:V_NIL, hash:0, irep:0, class:0, #[cfg(op_attr)] attr_ivar:0, #[cfg(op_alias)] origin_hash:0, #[cfg(op_alias)] origin_class:0 };

#[inline(always)]
fn irep_get(a: &[Irep], i: usize) -> Irep { unsafe { *a.as_ptr().add(i) } }
#[inline(always)]
fn irep_set(a: &mut [Irep; MAX_IREPS], i: usize, v: Irep) { unsafe { *a.as_mut_ptr().add(i) = v } }
#[inline(always)]
fn reg_get(a: &[Value; MAX_REGS * MAX_FRAMES], d: usize, r: usize) -> Value {
    unsafe { *a.as_ptr().add(d * MAX_REGS + r) }
}
#[inline(always)]
fn reg_set(a: &mut [Value; MAX_REGS * MAX_FRAMES], d: usize, r: usize, v: Value) {
    unsafe { *a.as_mut_ptr().add(d * MAX_REGS + r) = v }
}
#[cfg(op_super)]
#[inline(always)]
fn orig_arg_get(a: &[Value; MAX_REGS * MAX_FRAMES], d: usize, r: usize) -> Value { unsafe { *a.as_ptr().add(d * MAX_REGS + r) } }
#[cfg(op_super)]
#[inline(always)]
fn orig_arg_set(a: &mut [Value; MAX_REGS * MAX_FRAMES], d: usize, r: usize, v: Value) { unsafe { *a.as_mut_ptr().add(d * MAX_REGS + r) = v } }
#[inline(always)]
fn meth_get(a: &[Method; MAX_METHODS], i: usize) -> Method { unsafe { *a.as_ptr().add(i) } }
#[inline(always)]
fn meth_set(a: &mut [Method; MAX_METHODS], i: usize, v: Method) { unsafe { *a.as_mut_ptr().add(i) = v } }

#[derive(Copy, Clone)]
struct ArrayObj { start: u32, len: u32, cap: u32 }
const EMPTY_ARRAY: ArrayObj = ArrayObj { start:0, len:0, cap:0 };
#[inline(always)]
fn arr_get(a: &ArrayObjects, i: usize) -> ArrayObj { unsafe { *a.as_ptr().add(i) } }
#[inline(always)]
fn arr_set(a: &mut ArrayObjects, i: usize, v: ArrayObj) {a[i]=v;}
#[inline(always)]
fn elem_get(a: &ArrayValues, i: usize) -> Value { unsafe { *a.as_ptr().add(i) } }
#[inline(always)]
fn elem_set(a: &mut ArrayValues, i: usize, v: Value) { a[i]=v; }

#[derive(Copy, Clone)]
struct HashObj { start: u32, len: u32 }
const EMPTY_HASH: HashObj = HashObj { start:0, len:0 };
#[inline(always)]
fn hash_get_obj(a: &HashObjects, i: usize) -> HashObj { unsafe { *a.as_ptr().add(i) } }
#[inline(always)]
fn hash_set_obj(a: &mut HashObjects, i: usize, v: HashObj) {a[i]=v;}
#[inline(always)]
fn hash_elem_get(a: &HashValues, i: usize) -> Value { unsafe { *a.as_ptr().add(i) } }
#[inline(always)]
fn hash_elem_set(a: &mut HashValues, i: usize, v: Value) { a[i]=v; #[cfg(any(op_hash_code,op_hash_code_set,op_hash_append,op_hash_replace_entries))] unsafe{if !(&mut *core::ptr::addr_of_mut!(HASH_KEY_CODES)).reserve(i+1){memory_oom();}} }

fn hash_elem_copy(a:&mut HashValues,from:usize,to:usize){
    hash_elem_set(a,to,hash_elem_get(a,from));
    #[cfg(any(op_hash_code,op_hash_code_set,op_hash_append,op_hash_replace_entries))] unsafe{HASH_KEY_CODES[to]=HASH_KEY_CODES[from];}
}

#[derive(Copy, Clone)]
struct Route { path: Value, irep: IrepId, method: u8 }
const EMPTY_ROUTE: Route = Route { path: V_NIL, irep: 0, method: 0 };
#[inline(always)]
fn route_get(a: &[Route; MAX_ROUTES], i: usize) -> Route { unsafe { *a.as_ptr().add(i) } }
#[inline(always)]
fn route_set(a: &mut [Route; MAX_ROUTES], i: usize, v: Route) { unsafe { *a.as_mut_ptr().add(i) = v } }


#[cfg(op_object)]
#[derive(Copy, Clone)]
struct UserClass {
    #[cfg(op_data)] data_members:Value,
    #[cfg(op_set)] set_core_base:IrepId,
    #[cfg(op_enumerator)] enumerator_core_base:IrepId,
    #[cfg(op_struct)] struct_members:Value,
    #[cfg(op_struct)] struct_keywords:u8,
    attached:Value, attached_valid:bool, root_mixins:bool,
    #[cfg(op_extend)] singleton_includes:[ClassKey;MAX_MIXINS],
    #[cfg(op_extend)] singleton_include_count:u8,
    hash: u32,
    namespace: ClassKey,
    native_base: u8,
    #[cfg(op_native_class_copy)] copied_native: bool,
    #[cfg(op_class_vars)] frozen: bool,
    parent: ClassKey,
    #[cfg(op_mixin)] is_module: u8,
    #[cfg(op_mixin)] include_count: u8,
    #[cfg(op_mixin)] prepend_count: u8,
    #[cfg(op_mixin)] includes: [ClassKey; MAX_MIXINS],
    #[cfg(op_mixin)] prepends: [ClassKey; MAX_MIXINS],
}
#[cfg(op_object)]
const EMPTY_USER_CLASS: UserClass = UserClass {
    #[cfg(op_data)] data_members:V_NIL,
    #[cfg(op_set)] set_core_base:0,
    #[cfg(op_enumerator)] enumerator_core_base:0,
    #[cfg(op_struct)] struct_members:V_NIL, #[cfg(op_struct)] struct_keywords:0,
    attached:V_NIL, attached_valid:false, root_mixins:false, #[cfg(op_extend)] singleton_includes:[0;MAX_MIXINS], #[cfg(op_extend)] singleton_include_count:0, hash: 0, namespace: 0, native_base: 0, #[cfg(op_native_class_copy)] copied_native:false, parent: 0,
    #[cfg(op_class_vars)] frozen: false,
    #[cfg(op_mixin)] is_module: 0,
    #[cfg(op_mixin)] include_count: 0,
    #[cfg(op_mixin)] prepend_count: 0,
    #[cfg(op_mixin)] includes: [0; MAX_MIXINS],
    #[cfg(op_mixin)] prepends: [0; MAX_MIXINS],
};
#[cfg(op_object)]
#[derive(Copy, Clone)]
struct UserObject { #[cfg(op_class_vars)] frozen:bool, class: ClassKey, #[cfg(op_extend)] extended: u8 }
#[cfg(op_object)]
const EMPTY_USER_OBJECT: UserObject = UserObject { #[cfg(op_class_vars)] frozen:false, class: 0, #[cfg(op_extend)] extended:0 };

#[cfg(all(op_object,op_class_vars))]
fn user_value_frozen(v:Value,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES])->bool{
    (is_user_object(v)&&objects[user_object_index(v)].frozen)||(is_user_class(v)&&classes[user_class_index(v)].frozen)
}
#[cfg(all(op_object,op_class_vars))]
fn stored_value_frozen(v:Value,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES])->bool{
    let mut frozen=user_value_frozen(v,objects,classes);
    #[cfg(any(op_array_freeze,op_array_frozen))] {frozen=frozen||(is_array(v)&&array_frozen(v));}
    #[cfg(any(op_hash_freeze,op_hash_frozen))] {frozen=frozen||(is_hash(v)&&hash_frozen(v));}
    #[cfg(op_string_mut)] {frozen=frozen||(is_str(v)&&string_frozen(v));}
    frozen
}
#[cfg(op_object)]
#[derive(Copy, Clone)]
struct IvarEntry { obj: u8, hash: u32, value: Value }
#[cfg(op_object)]
const EMPTY_IVAR: IvarEntry = IvarEntry { obj: 255, hash: 0, value: V_NIL };

#[cfg(op_object)]
fn class_find(classes: &[UserClass; MAX_CLASSES], count: usize, hash: u32, namespace:ClassKey) -> Option<usize> {
    let mut i=0usize; while i<count { if classes[i].namespace==namespace && classes[i].hash==hash { return Some(i); } i+=1; } None
}
#[cfg(op_object)]
fn class_get_or_add(classes: &mut [UserClass; MAX_CLASSES], count: &mut usize, hash: u32, parent: ClassKey, is_module: bool, namespace:ClassKey) -> Option<usize> {
    if let Some(i)=class_find(classes,*count,hash,namespace) {
        if parent != 0 { classes[i].parent = parent; }
        #[cfg(op_mixin)] { if is_module { classes[i].is_module = 1; } }
        return Some(i);
    }
    if *count>=MAX_CLASSES { return None; }
    let i=*count;
    let mut v=EMPTY_USER_CLASS; v.hash=hash; v.parent=parent;v.namespace=namespace;
    #[cfg(op_data)] if parent!=0{v.data_members=classes[(parent-1) as usize].data_members;}
    #[cfg(op_mixin)] { v.is_module=if is_module {1}else{0}; }
    let _=is_module;
    classes[i]=v; *count+=1; Some(i)
}

#[cfg(op_mixin)]
fn mixin_add(classes: &mut [UserClass; MAX_CLASSES], class_key: ClassKey, module_key: ClassKey, prepend: bool) -> bool {
    if class_key==0 || module_key==0 { return false; }
    let ci=(class_key-1) as usize; let mi=(module_key-1) as usize;
    if ci>=MAX_CLASSES || mi>=MAX_CLASSES || classes[mi].is_module==0 { return false; }
    let c=&mut classes[ci];
    if c.includes[..c.include_count as usize].contains(&module_key)||c.prepends[..c.prepend_count as usize].contains(&module_key){return true;}
    if prepend {
        let n=c.prepend_count as usize;
        let mut i=0usize; while i<n { if c.prepends[i]==module_key { return true; } i+=1; }
        if n>=MAX_MIXINS{return false;}c.prepends[n]=module_key; c.prepend_count+=1;
    } else {
        let n=c.include_count as usize;
        let mut i=0usize; while i<n { if c.includes[i]==module_key { return true; } i+=1; }
        if n>=MAX_MIXINS{return false;}c.includes[n]=module_key; c.include_count+=1;
    }
    true
}
#[cfg(op_object)]
fn object_visible_class(o:UserObject,classes:&[UserClass;MAX_CLASSES])->ClassKey {
    #[cfg(op_extend)] if o.extended!=0 {let parent=classes[o.class as usize].parent;return if parent==0{NO_CLASS}else{parent-1};}
    o.class
}
#[cfg(op_object)]
fn iv_owner(v:Value)->Option<usize> {
    // Root class variables use the preceding owner slot; main is a distinct object.
    if v==V_SELF{return Some(MAX_OBJECTS+MAX_CLASSES+MAX_HASHES+1);}
    if is_user_object(v){Some(user_object_index(v))}else if is_user_class(v){Some(MAX_OBJECTS+user_class_index(v))}else if collection_class(v)!=0 && is_hash(v){Some(MAX_OBJECTS+MAX_CLASSES+as_hash(v))}else{None}
}
#[cfg(any(op_instance_variable_get,op_instance_variable_set,op_instance_variable_defined,op_instance_variables))]
fn ivar_reflection_enabled(h:u32)->bool {
    #[cfg(op_instance_variable_get)] if h==H_IVAR_GET{return true;}
    #[cfg(op_instance_variable_set)] if h==H_IVAR_SET{return true;}
    #[cfg(op_instance_variable_defined)] if h==H_IVAR_DEFINED{return true;}
    #[cfg(op_instance_variables)] if h==H_IVARS{return true;}
    false
}
#[cfg(any(op_instance_variable_get,op_instance_variable_set,op_instance_variable_defined,op_instance_variables))]
fn valid_ivar_name(name:Value)->bool {
    let n=str_len(name);
    n>=2 && str_byte(name,0)==b'@'
        && (str_byte(name,1)==b'_'||str_byte(name,1).is_ascii_alphabetic()||str_byte(name,1)>=128)
        && (2..n).all(|i|{let b=str_byte(name,i);b==b'_'||b.is_ascii_alphanumeric()||b>=128})
}
#[cfg(op_attr)]
fn attr_call(m:Method,recv:Value,argc:usize,kw:usize,arg:Value,ivars:&mut [IvarEntry;MAX_IVARS],used:&mut usize)->Result<Value,i64> {
    let owner=iv_owner(recv).ok_or(ERR_BASE+710)?;
    if kw!=0||argc!=if m.irep==IREP_ATTR{0}else{1}{return Err(ERR_BASE+28);}
    if m.irep==IREP_ATTR{Ok(iv_get(owner,m.attr_ivar,ivars,*used))}else{if !iv_set(owner,m.attr_ivar,arg,ivars,used){return Err(ERR_BASE+114);}Ok(arg)}
}
#[cfg(op_object)]
fn iv_copy(src:Value,dst:Value,ivars:&mut [IvarEntry;MAX_IVARS],used:&mut usize)->bool {
    let (Some(from),Some(to))=(iv_owner(src),iv_owner(dst))else{return true;};
    let count=*used;
    for i in 0..count{let entry=ivars[i];if entry.obj as usize==from && !iv_set(to,entry.hash,entry.value,ivars,used){return false;}}
    true
}
#[cfg(op_object)]
fn iv_get(obj: usize, hash: u32, ivars: &[IvarEntry; MAX_IVARS], used: usize) -> Value {
    let mut i=0usize; while i<used { let e=ivars[i]; if e.obj as usize==obj && e.hash==hash { return e.value; } i+=1; } V_NIL
}
#[cfg(op_object)]
fn iv_set(obj: usize, hash: u32, value: Value, ivars: &mut [IvarEntry; MAX_IVARS], used: &mut usize) -> bool {
    let mut i=0usize; while i<*used { if ivars[i].obj as usize==obj && ivars[i].hash==hash { ivars[i].value=value; return true; } i+=1; }
    if *used>=MAX_IVARS { return false; }
    ivars[*used]=IvarEntry{obj:obj as u8,hash,value}; *used+=1; true
}

fn hash_new(
    regs: &[Value; MAX_REGS * MAX_FRAMES], depth: usize, src: usize, pairs: usize,
    objs: &mut HashObjects, obj_count: &mut usize,
    elems: &mut HashValues, elem_used: &mut usize,
) -> Option<Value> {
    if *obj_count >= MAX_HASHES || pairs > 127 { return None; }
    let need = pairs.checked_mul(2)?;
    if !elems.reserve(*elem_used+need) { return None; }
    let start=*elem_used;
    let mut unique=0usize;
    for i in 0..pairs {let key=reg_get(regs,depth,src+i*2);let value=reg_get(regs,depth,src+i*2+1);let found=(0..unique).find(|&j|value_eq(hash_elem_get(elems,start+j*2),key));
        if let Some(j)=found{hash_elem_set(elems,start+j*2+1,value);}else{hash_elem_set(elems,start+unique*2,hash_stored_key(key));hash_elem_set(elems,start+unique*2+1,value);unique+=1;}}
    let h=*obj_count; hash_set_obj(objs,h,HashObj{start:start as u32,len:unique as u32});
    *obj_count+=1; *elem_used+=need; Some(v_hash(h))
}

#[cfg(op_hashcat)]
fn hash_concat(
    dst: Value, src: Value,
    objs: &mut HashObjects, count: usize,
    elems: &mut HashValues, elem_used: &mut usize,
) -> bool {
    if !is_hash(dst) || !is_hash(src) { return false; }
    let dh=as_hash(dst); let sh=as_hash(src);
    if dh>=count || sh>=count { return false; }
    let d=hash_get_obj(objs,dh); let sr=hash_get_obj(objs,sh);
    let max_pairs=(d.len as usize).saturating_add(sr.len as usize);
    if !elems.reserve(*elem_used+max_pairs*2) { return false; }
    let start=*elem_used; let mut out=0usize; let mut i=0usize;
    while i<d.len as usize {
        let p=d.start as usize+i*2;
        hash_elem_copy(elems,p,start+out*2);
        hash_elem_copy(elems,p+1,start+out*2+1);
        out+=1; i+=1;
    }
    i=0;
    while i<sr.len as usize {
        let p=sr.start as usize+i*2; let key=hash_elem_get(elems,p); let val=hash_elem_get(elems,p+1);
        let mut found=None; let mut j=0usize;
        while j<out { if value_eq(hash_elem_get(elems,start+j*2),key) { found=Some(j); break; } j+=1; }
        if let Some(j)=found { hash_elem_set(elems,start+j*2+1,val); }
        else { hash_elem_copy(elems,p,start+out*2); hash_elem_copy(elems,p+1,start+out*2+1); out+=1; }
        i+=1;
    }
    hash_set_obj(objs,dh,HashObj{start:start as u32,len:out as u32});
    *elem_used += out*2; true
}

#[cfg(op_kwrest)]
fn hash_new_kwrest(
    depth: usize,
    kw_count: &[u8; MAX_FRAMES], kw_keys: &[u32; MAX_FRAMES * MAX_KEYWORDS], kw_vals: &[Value; MAX_FRAMES * MAX_KEYWORDS],
    declared_count: &[u8; MAX_FRAMES], declared: &[u32; MAX_FRAMES * MAX_KEYWORDS],
    objs: &mut HashObjects, obj_count: &mut usize,
    elems: &mut HashValues, elem_used: &mut usize,
) -> Option<Value> {
    if *obj_count >= MAX_HASHES { return None; }
    let mut pairs=0usize; let mut i=0usize;
    while i<kw_count[depth] as usize {
        let kh=kw_keys[depth*MAX_KEYWORDS+i]; let mut known=false; let mut j=0usize;
        while j<declared_count[depth] as usize { if declared[depth*MAX_KEYWORDS+j]==kh { known=true; break; } j+=1; }
        if !known { pairs+=1; }
        i+=1;
    }
    if !elems.reserve(*elem_used+pairs*2) { return None; }
    let start=*elem_used; let mut w=0usize; i=0;
    while i<kw_count[depth] as usize {
        let kh=kw_keys[depth*MAX_KEYWORDS+i]; let mut known=false; let mut j=0usize;
        while j<declared_count[depth] as usize { if declared[depth*MAX_KEYWORDS+j]==kh { known=true; break; } j+=1; }
        if !known { hash_elem_set(elems,start+w,v_symbol(kh)); hash_elem_set(elems,start+w+1,kw_vals[depth*MAX_KEYWORDS+i]); w+=2; }
        i+=1;
    }
    let h=*obj_count; hash_set_obj(objs,h,HashObj{start:start as u32,len:pairs as u32}); *obj_count+=1; *elem_used+=pairs*2; Some(v_hash(h))
}

#[cfg(op_keywords)]
fn kw_copy_call(
    regs: &[Value; MAX_REGS * MAX_FRAMES], caller_depth: usize, a: usize, pos_slots: usize, kwc: usize, callee_depth: usize,
    counts: &mut [u8; MAX_FRAMES], keys: &mut [u32; MAX_FRAMES * MAX_KEYWORDS], vals: &mut [Value; MAX_FRAMES * MAX_KEYWORDS],
    used: &mut [u8; MAX_FRAMES], declared_count: &mut [u8; MAX_FRAMES], declared: &mut [u32; MAX_FRAMES * MAX_KEYWORDS], kwrest_reg: &mut [u8; MAX_FRAMES], kw_declared_total: &mut [u8; MAX_FRAMES],
) -> bool {
    if kwc>MAX_KEYWORDS { return false; }
    counts[callee_depth]=kwc as u8; used[callee_depth]=0; declared_count[callee_depth]=0; kwrest_reg[callee_depth]=255; kw_declared_total[callee_depth]=0;
    let mut i=0usize; while i<MAX_KEYWORDS { keys[callee_depth*MAX_KEYWORDS+i]=0; vals[callee_depth*MAX_KEYWORDS+i]=V_NIL; declared[callee_depth*MAX_KEYWORDS+i]=0; i+=1; }
    i=0; while i<kwc { let kv=reg_get(regs,caller_depth,a+1+pos_slots+i*2); let kh=match symbol_hash_value(kv){Some(h)=>h,None=>return false}; keys[callee_depth*MAX_KEYWORDS+i]=kh; vals[callee_depth*MAX_KEYWORDS+i]=reg_get(regs,caller_depth,a+2+pos_slots+i*2); i+=1; }
    true
}

#[cfg(all(op_keywords,op_kw_splat,op_hash))]
fn kw_copy_hash(
    hv: Value, callee_depth: usize,
    counts: &mut [u8; MAX_FRAMES], keys: &mut [u32; MAX_FRAMES * MAX_KEYWORDS], vals: &mut [Value; MAX_FRAMES * MAX_KEYWORDS],
    used: &mut [u8; MAX_FRAMES], declared_count: &mut [u8; MAX_FRAMES], declared: &mut [u32; MAX_FRAMES * MAX_KEYWORDS], kwrest_reg: &mut [u8; MAX_FRAMES], kw_declared_total: &mut [u8; MAX_FRAMES],
    objs: &HashObjects, elems: &HashValues, obj_count: usize,
) -> bool {
    if !is_hash(hv) { return false; } let h=as_hash(hv); if h>=obj_count { return false; }
    let o=hash_get_obj(objs,h); if o.len as usize>MAX_KEYWORDS { return false; }
    counts[callee_depth]=o.len as u8; used[callee_depth]=0; declared_count[callee_depth]=0; kwrest_reg[callee_depth]=255; kw_declared_total[callee_depth]=0;
    let mut i=0usize; while i<MAX_KEYWORDS { keys[callee_depth*MAX_KEYWORDS+i]=0; vals[callee_depth*MAX_KEYWORDS+i]=V_NIL; declared[callee_depth*MAX_KEYWORDS+i]=0; i+=1; }
    i=0; while i<o.len as usize {
        let p=o.start as usize+i*2; let kh=match symbol_hash_value(hash_elem_get(elems,p)){Some(x)=>x,None=>return false};
        keys[callee_depth*MAX_KEYWORDS+i]=kh; vals[callee_depth*MAX_KEYWORDS+i]=hash_elem_get(elems,p+1); i+=1;
    }
    true
}

#[cfg(op_keywords)]
fn kw_forward_frame(
    from: usize, to: usize,
    counts: &mut [u8; MAX_FRAMES], keys: &mut [u32; MAX_FRAMES * MAX_KEYWORDS], vals: &mut [Value; MAX_FRAMES * MAX_KEYWORDS],
    used: &mut [u8; MAX_FRAMES], declared_count: &mut [u8; MAX_FRAMES], declared: &mut [u32; MAX_FRAMES * MAX_KEYWORDS], kwrest_reg: &mut [u8; MAX_FRAMES], kw_declared_total: &mut [u8; MAX_FRAMES],
) -> bool {
    let n=counts[from] as usize; if n>MAX_KEYWORDS { return false; }
    counts[to]=n as u8; used[to]=0; declared_count[to]=0; kwrest_reg[to]=255; kw_declared_total[to]=0;
    let mut i=0usize; while i<MAX_KEYWORDS {
        if i<n { keys[to*MAX_KEYWORDS+i]=keys[from*MAX_KEYWORDS+i]; vals[to*MAX_KEYWORDS+i]=vals[from*MAX_KEYWORDS+i]; }
        else { keys[to*MAX_KEYWORDS+i]=0; vals[to*MAX_KEYWORDS+i]=V_NIL; }
        declared[to*MAX_KEYWORDS+i]=0; i+=1;
    }
    true
}

#[cfg(op_keywords)]
fn kw_find(depth: usize, hash: u32, counts: &[u8; MAX_FRAMES], keys: &[u32; MAX_FRAMES * MAX_KEYWORDS]) -> Option<usize> {
    let mut i=0usize; while i<counts[depth] as usize { if keys[depth*MAX_KEYWORDS+i]==hash { return Some(i); } i+=1; } None
}

#[cfg(op_keywords)]
fn kw_record_decl(depth: usize, hash: u32, counts: &mut [u8; MAX_FRAMES], vals: &mut [u32; MAX_FRAMES * MAX_KEYWORDS]) -> bool {
    let mut i=0usize; while i<counts[depth] as usize { if vals[depth*MAX_KEYWORDS+i]==hash { return true; } i+=1; }
    let n=counts[depth] as usize; if n>=MAX_KEYWORDS { return false; } vals[depth*MAX_KEYWORDS+n]=hash; counts[depth]+=1; true
}

fn str_eq_lit(v: Value, lit: &[u8]) -> bool {
    if !is_str(v) || str_len(v) != lit.len() { return false; }
    let mut i=0usize; while i<lit.len() { if str_byte(v,i)!=lit[i] { return false; } i+=1; } true
}

#[cfg(op_integer_pow)]
fn power_multiply(a:i64,b:i64)->Result<i64,i64> {
    let x=if a<0{(-a) as u64}else{a as u64};let y=if b<0{(-b) as u64}else{b as u64};
    let limit=if (a<0)!=(b<0){1u64<<60}else{(1u64<<60)-1};
    if y!=0 && x>limit/y{return Err(ERR_BASE+267);}
    Ok(a.wrapping_mul(b))
}
#[cfg(op_integer_pow)]
fn integer_power(mut base:i64,mut exponent:u64)->Result<i64,i64> {
    let mut result=1i64;
    while exponent!=0 {
        if exponent&1!=0 {result=power_multiply(result,base)?;}
        exponent>>=1;
        if exponent!=0 {base=power_multiply(base,base)?;}
    }Ok(result)
}
#[cfg(op_integer_pow)]
fn integer_negative_power(base:i64,mut magnitude:u64)->f64 {
    let mut factor=1.0/(base as f64);let mut result=1.0;
    while magnitude!=0 {if magnitude&1!=0{result*=factor;}magnitude>>=1;if magnitude!=0{factor*=factor;}}
    result
}

#[cfg(all(op_range,op_iteration))]
fn range_integer_sum(begin:i64,end:i64,exclude:bool,initial:i64)->Result<i64,i64> {
    let last=end-if exclude{1}else{0};if begin>last{return Ok(initial);}
    let mut a=last-begin+1;let mut b=begin+last;
    if a&1==0{a/=2;}else{b/=2;}
    let x=a as u64;let y=if b<0{(-b) as u64}else{b as u64};
    let limit=if b<0{1u64<<63}else{i64::MAX as u64};
    if x!=0 && y>limit/x{return Err(ERR_BASE+267);}
    let term=a.wrapping_mul(b);
    if (initial>0 && term>i64::MAX-initial)||(initial<0 && term<i64::MIN-initial){return Err(ERR_BASE+267);}
    let total=term.wrapping_add(initial);
    if total<INT_MIN_VALUE||total>INT_MAX_VALUE{return Err(ERR_BASE+267);}Ok(total)
}

#[cfg(op_float_class)] const H_FLOAT_CLASS:u32=1283547685;
#[cfg(op_symbol_class)] const H_SYMBOL_CLASS:u32=974151409;
#[cfg(op_float_constants)] const H_FLOAT_INF:u32=2265671865;
#[cfg(op_float_constants)] const H_FLOAT_NAN:u32=2982919898;
#[cfg(op_float_constants)] const H_FLOAT_EPS:u32=2412570109;
#[cfg(op_float_finite)] const H_FLOAT_FINITE_Q:u32=819472059;
#[cfg(any(op_float_infinite,chiburu_core_64))] const H_FLOAT_INFINITE_Q:u32=1344482102;
#[cfg(op_float_nan)] const H_FLOAT_NAN_Q:u32=1664858719;

#[cfg(op_iteration)] const H_ITER_HASH:u32=2471808766;
#[cfg(op_iteration)] const H_ITER_KEY:u32=165262337;
#[cfg(op_hash_to_h)] const H_HASH_TO_H:u32=770414443;
#[cfg(op_hash_flatten_fallback)] const H_HASH_FLATTEN:u32=3321249737;
#[cfg(op_puts)] const H_PUTS:u32=2624049703;

#[cfg(op_array_copy)] const H_ARY_DUP:u32=3543200294;
#[cfg(op_array_query)] const H_ARY_INCLUDE:u32=333158536;
#[cfg(op_array_flatten_bang)] const H_ARY_FLATTEN_SELF:u32=2326174264;
const H_ARY_EQ:u32=2431966415;

#[cfg(op_attr)] const H_ATTR_READER:u32=4024360920;
#[cfg(op_attr)] const H_ATTR_WRITER:u32=3547421880;
#[cfg(op_attr)] const H_ATTR_ACCESSOR:u32=613321540;

fn const_value(hash: u32) -> Value {
    match hash {
        #[cfg(op_float_class)] H_FLOAT_CLASS => v_native(6001),
        #[cfg(op_string_new)] H_STRING_CLASS => v_native(6002),
        #[cfg(op_symbol_class)] H_SYMBOL_CLASS => v_native(6003),
        #[cfg(any(op_hash_class,op_hash_default_state))] H_HASH_CLASS => v_native(6005),
        #[cfg(any(op_array_initialize,op_array_class_index,op_array_class_include))] 382270662 => v_native(6004),
        H_UZUMIBI => v_native(N_UZUMIBI),
        H_APP => v_native(N_APP_CLASS),
        #[cfg(op_object)] 1697156914 => v_native(18),
        #[cfg(op_message)] 2092201794 => v_native(113),
        #[cfg(op_message)] 3968109301 => v_native(114),
        #[cfg(op_message)] 3832473100 => v_native(115),
        #[cfg(op_message)] 1080682772 => v_native(116),
        #[cfg(op_message)] 1613310110 => v_native(117),
        #[cfg(op_message)] 3555383970 => v_native(118),
        #[cfg(op_message)] 4184425516 => v_native(119),
        #[cfg(op_catch)] 3293939880 => v_native(120),
        #[cfg(op_method_object)] 2560804688 => v_native(6020),
        #[cfg(op_method_object)] 2703893063 => v_native(6021),
        #[cfg(op_object)] H_OBJECT => v_native(N_OBJECT_CLASS),
        H_RANDOM => v_native(N_RANDOM),
        H_JSON => v_native(N_JSON),
        #[cfg(op_uzumibi)] H_RUBY_ENGINE => v_str(false, 0, 5),
        #[cfg(op_uzumibi)] H_RUBY_VERSION => v_str(false, 5, 5),
        #[cfg(op_message)] H_RUNTIME_ERROR => v_native(N_RUNTIME_CLASS),
        #[cfg(op_message)] 1290007831 => v_native(104),
        #[cfg(op_message)] 3608374288 => v_native(105),
        #[cfg(op_message)] 355238489 => v_native(106),
        #[cfg(op_message)] 3749342522 => v_native(111),
        #[cfg(op_message)] 2449177174 => v_native(107),
        #[cfg(op_message)] 1244416819 => v_native(108),
        #[cfg(op_message)] 788370324 => v_native(109),
        #[cfg(op_message)] 3949433899 => v_native(110),

        #[cfg(op_exception)] H_STANDARD_ERROR => v_native(N_STDERR_CLASS),
        #[cfg(op_exception)] H_ARGUMENT_ERROR => v_native(N_ARGERR_CLASS),
        #[cfg(op_enumerator)] 4185506156 => v_native(121),
        #[cfg(op_exception)] H_NO_MATCHING_PATTERN_ERROR => v_native(N_NOMATCH_CLASS),
        #[cfg(op_closure)] H_PROC_CONST => v_native(N_PROC_CLASS),
        _ => {#[cfg(op_reflect)] {return reflect_const(hash);} #[cfg(not(op_reflect))] {V_NIL}},
    }
}

fn member_const(recv: Value, hash: u32) -> Value {
    if !is_native(recv) || native_id(recv) != N_UZUMIBI { return V_NIL; }
    match hash {
        H_ROUTER => v_native(N_ROUTER),
        H_ACCESS => v_native(N_ACCESS),
        H_FETCH => v_native(N_FETCH),
        H_QUEUE => v_native(N_QUEUE),
        H_KV => v_native(N_KV),
        _ => V_NIL,
    }
}

#[cfg(any(op_array_and,op_array_or))]
fn array_contains(v:Value,x:Value,objs:&ArrayObjects,elems:&ArrayValues)->bool {
    let o=arr_get(objs,as_array(v));let mut i=0;
    while i<o.len as usize{if value_eq(elem_get(elems,o.start as usize+i),x){return true;}i+=1;}false
}

fn array_new(
    regs: &[Value; MAX_REGS * MAX_FRAMES], depth: usize, src: usize, count: usize,
    objs: &mut ArrayObjects, obj_count: &mut usize,
    elems: &mut ArrayValues, elem_used: &mut usize,
) -> Option<Value> {
    if *obj_count >= MAX_ARRAYS { return None; }
    let mut cap = if count < 4 { 4 } else { count };
    if cap > ARRAY_ELEMS || !elems.reserve(*elem_used+cap) { return None; }
    let start = *elem_used;
    let mut i=0usize;
    while i<count { elem_set(elems,start+i,reg_get(regs,depth,src+i)); i+=1; }
    while i<cap { elem_set(elems,start+i,V_NIL); i+=1; }
    let h=*obj_count; arr_set(objs,h,ArrayObj{start:start as u32,len:count as u32,cap:cap as u32});
    *obj_count += 1; *elem_used += cap;
    Some(v_array(h))
}

fn array_push(v: Value, x: Value, objs: &mut ArrayObjects, elems: &mut ArrayValues, elem_used: &mut usize) -> bool {
    if !is_array(v) { return false; }
    let h=as_array(v); if h>=MAX_ARRAYS { return false; }
    let mut o=arr_get(objs,h);
    if o.len == o.cap {
        let old=o.cap as usize; let mut newcap=if old<4 {4} else {old*2};
        if newcap>ARRAY_ELEMS || !elems.reserve(*elem_used+newcap) { return false; }
        let ns=*elem_used; let mut i=0usize;
        while i<o.len as usize { elem_set(elems,ns+i,elem_get(elems,o.start as usize+i)); i+=1; }
        o.start=ns as u32; o.cap=newcap as u32; *elem_used += newcap;
    }
    elem_set(elems,o.start as usize+o.len as usize,x); o.len+=1; arr_set(objs,h,o); true
}

#[cfg(op_setidx)]
fn array_store(v: Value, index: i64, value: Value, objs: &mut ArrayObjects, elems: &mut ArrayValues, used: &mut usize) -> bool {
    if !is_array(v) || as_array(v)>=MAX_ARRAYS {return false;}
    let h=as_array(v); let o=arr_get(objs,h);
    let i=if index<0 {index+o.len as i64} else {index};
    if i<0 || i>=ARRAY_ELEMS as i64 {return false;}
    while (arr_get(objs,h).len as i64)<=i {if !array_push(v,V_NIL,objs,elems,used){return false;}}
    let o=arr_get(objs,h); elem_set(elems,o.start as usize+i as usize,value);true
}

fn hash_find_entry(o:HashObj,value:Value,value_side:bool,elems:&HashValues)->Option<usize>{
    let side=usize::from(value_side);
    (0..o.len as usize).find(|&i|value_eq(hash_elem_get(elems,o.start as usize+2*i+side),value))
}
fn hash_find_key(o:HashObj,key:Value,elems:&HashValues)->Option<usize>{
    hash_find_entry(o,key,false,elems)
}
fn hash_find_value(o:HashObj,value:Value,elems:&HashValues)->Option<usize>{
    hash_find_entry(o,value,true,elems)
}

#[cfg(op_hash)]
fn hash_store(v: Value, key: Value, value: Value, objs: &mut HashObjects, count: usize, elems: &mut HashValues, used: &mut usize) -> bool {
    if !is_hash(v) || as_hash(v)>=count {return false;}
    let h=as_hash(v);let o=hash_get_obj(objs,h);let n=o.len as usize;
    if let Some(i)=hash_find_key(o,key,elems){hash_elem_set(elems,o.start as usize+2*i+1,value);return true;}
    // Append in place when this hash occupies the tail of the element arena.
    if o.start as usize+n*2==*used {
        if !elems.reserve(*used+2){return false;}
        hash_elem_set(elems,*used,hash_stored_key(key));hash_elem_set(elems,*used+1,value);
        hash_set_obj(objs,h,HashObj{start:o.start,len:(n+1) as u32});*used+=2;return true;
    }
    let start=*used;if !elems.reserve(start+2*(n+1)){return false;}
    for i in 0..n*2 {hash_elem_copy(elems,o.start as usize+i,start+i);}
    hash_elem_set(elems,start+2*n,hash_stored_key(key));hash_elem_set(elems,start+2*n+1,value);
    hash_set_obj(objs,h,HashObj{start:start as u32,len:(n+1) as u32});*used+=2*(n+1);true
}

#[cfg(any(chiburu_core_53,chiburu_core_54,chiburu_core_57,chiburu_core_58))]
fn array_ruby_equality(v:Value,objs:&ArrayObjects,elems:&ArrayValues)->bool{
    let mut todo=ArrayBits::EMPTY;let mut seen=ArrayBits::EMPTY;todo.insert(as_array(v));
    while let Some(id)=todo.pop(){if seen.has(id){continue;}seen.insert(id);let o=arr_get(objs,id);
        for i in 0..o.len as usize{let value=elem_get(elems,o.start as usize+i);if is_user_object(value)||is_hash(value){return true;}if is_array(value)&&!seen.has(as_array(value)){todo.insert(as_array(value));}}
    }false
}
#[cfg(any(op_integer_mod,op_numeric_divmod,op_numeric_mod,op_numeric_div,op_numeric_ceildiv))]
fn integer_floor_divmod(x:i64,y:i64)->Result<(i64,i64),i64>{
    if y==0{return Err(ERR_BASE+31);}
    let mut q=x/y;let mut r=x%y;if r!=0&&(x<0)!=(y<0){q-=1;r+=y;}Ok((q,r))
}

fn integer_bit(value:i64,index:i64)->Value {v_int(if index<0{0}else if index>=61{if value<0{1}else{0}}else{(value>>(index as u32))&1})}

fn array_index(v: Value, idx: i64, objs: &ArrayObjects, elems: &ArrayValues) -> Option<Value> {
    if !is_array(v) { return None; }
    let h=as_array(v); if h>=MAX_ARRAYS { return None; }
    let o=arr_get(objs,h); let mut i=idx; if i<0 { i += o.len as i64; }
    if i<0 || i>=o.len as i64 { return Some(V_NIL); }
    Some(elem_get(elems,o.start as usize+i as usize))
}

#[cfg(op_string)]
fn str_upcase(v: Value, used: &mut usize) -> Option<Value> {
    if !is_str(v) { return None; } let n=str_len(v); if !arena_reserve(*used,n){return None;} let start=*used;
    let mut i=0usize; while i<n { let b=str_byte(v,i); unsafe { *arena_ptr().add(start+i)=if b>=b'a'&&b<=b'z'{b-32}else{b}; } i+=1; }
    *used+=n; Some(v_str(false,start,n))
}

// Bounded graph comparison: each pair of Array identities is visited once.
#[cfg(op_array)]
fn array_value_equal(a:Value,b:Value,objs:&ArrayObjects,elems:&ArrayValues,#[cfg(op_float)] floats:&[f64;MAX_FLOATS])->bool {
    if value_eq(a,b){return true;}
    #[cfg(op_float)] if let Some(equal)=mixed_numeric_equal(a,b,false,floats){return equal;}
    if !is_array(a)||!is_array(b){return false;}
    let mut seen=array_pairs(objs.len());let mut pending=array_pairs(objs.len());
    let x=as_array(a);let y=as_array(b);pending[x].insert(y);seen[x].insert(y);
    loop {
        let mut pair=None;for (x,bits) in pending.iter_mut().enumerate(){if let Some(y)=bits.pop(){pair=Some((x,y));break;}}
        let Some((x,y))=pair else{break;};let x=arr_get(objs,x);let y=arr_get(objs,y);
        if x.len!=y.len{return false;}
        for i in 0..x.len as usize {
            let a=elem_get(elems,x.start as usize+i);let b=elem_get(elems,y.start as usize+i);
            if value_eq(a,b){continue;}
            if is_array(a)&&is_array(b) {
                let x=as_array(a);let y=as_array(b);if !seen[x].has(y) {seen[x].insert(y);pending[x].insert(y);}continue;
            }
            #[cfg(op_float)] if let Some(equal)=mixed_numeric_equal(a,b,false,floats){if equal{continue;}}
            return false;
        }
    }true
}
#[cfg(all(op_array,op_range))]
fn range_to_array(range:RangeObj,objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64> {
    if range.end==V_NIL{return Err(ERR_BASE+287);}
    if !is_int(range.begin)||!is_int(range.end){return Err(ERR_BASE+268);}
    let begin=as_int(range.begin);let end=as_int(range.end);
    let n=end.saturating_sub(begin).saturating_add(if range.exclude{0}else{1}).max(0) as u64;
    if n>ARRAY_ELEMS as u64{return Err(ERR_BASE+141);}
    let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);for i in 0..n as usize{values[i]=v_int(begin+i as i64);}
    array_from_values(&values[..n as usize],objs,count,elems,used)
}

#[cfg(op_array)]
fn array_from_values(values:&[Value],objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64> {
    if *count>=MAX_ARRAYS||!elems.reserve(*used+values.len()){return Err(ERR_BASE+141);}
    let id=*count;let start=*used;for (i,v) in values.iter().enumerate(){elem_set(elems,start+i,*v);}
    arr_set(objs,id,ArrayObj{start:start as u32,len:values.len() as u32,cap:values.len() as u32});*count+=1;*used+=values.len();Ok(v_array(id))
}
#[cfg(op_array)]
fn array_plus(a:Value,b:Value,objs:&mut ArrayObjects,count:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64> {
    if !is_array(b){return Err(ERR_BASE+268);}let a=arr_get(objs,as_array(a));let b=arr_get(objs,as_array(b));let n=a.len as usize+b.len as usize;
    if n>ARRAY_ELEMS{return Err(ERR_BASE+141);}let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);
    for i in 0..a.len as usize{values[i]=elem_get(elems,a.start as usize+i);}for i in 0..b.len as usize{values[a.len as usize+i]=elem_get(elems,b.start as usize+i);}
    array_from_values(&values[..n],objs,count,elems,used)
}
fn skip_pool(mut p: usize, len: usize) -> Option<usize> {
    if p + 2 > len { return None; }
    let n = be16(p) as usize; p += 2;
    let mut i = 0;
    while i < n {
        if p >= len { return None; }
        let typ = byte(p); p += 1;
        match typ {
            0 | 2 => {
                if p + 2 > len { return None; }
                let n = be16(p) as usize; p += 2;
                if p + n + 1 > len { return None; }
                p += n + 1;
            }
            1 => { if p + 4 > len { return None; } p += 4; }
            3 | 5 => { if p + 8 > len { return None; } p += 8; }
            7 => {
                if p + 2 > len { return None; }
                let n = be16(p) as usize; p += 2;
                if p + n > len { return None; }
                p += n;
            }
            _ => return None,
        }
        i += 1;
    }
    Some(p)
}

#[cfg(op_float)]
fn pool_number(ir: Irep, idx: usize, len: usize) -> Option<(u8,u64)> {
    if idx >= ir.plen as usize { return None; }
    let mut p=ir.pool_pos as usize; let mut i=0usize;
    while i<=idx {
        if p>=len { return None; } let typ=byte(p); p+=1;
        match typ {
            0|2 => { if p+2>len{return None;} let n=be16(p) as usize; p+=2; if p+n+1>len{return None;} if i==idx{return None;} p+=n+1; }
            1 => { if p+4>len{return None;} if i==idx{return Some((1,(be32(p) as i32 as i64) as u64));} p+=4; }
            3|5 => {
                if p+8>len{return None;}
                if i==idx {
                    let mut raw=0u64; let mut k=0usize; while k<8 { raw |= (byte(p+k) as u64) << (k*8); k+=1; }
                    if typ==3 {raw=((be32(p) as u64)<<32)|be32(p+4) as u64;}
                    return Some((typ,raw));
                }
                p+=8;
            }
            7 => { if p+2>len{return None;} let n=be16(p) as usize; p+=2; if p+n>len{return None;} if i==idx{return None;} p+=n; }
            _=>return None,
        }
        i+=1;
    }
    None
}

fn load_ireps(len: usize, out: &mut [Irep; MAX_IREPS]) -> i32 {
    if len < 28 || len > MAX_PROGRAM { return -1; }
    if byte(0) != b'R' || byte(1) != b'I' || byte(2) != b'T' || byte(3) != b'E' { return -2; }
    if byte(4) != b'0' || byte(5) != b'4' || byte(6) != b'0' || byte(7) != b'0' { return -15; }
    let mut p = 20usize;
    while p + 8 <= len {
        let sec = be32(p + 4) as usize;
        if sec < 8 || p + sec > len { return -3; }
        if byte(p) == b'I' && byte(p+1) == b'R' && byte(p+2) == b'E' && byte(p+3) == b'P' {
            if sec < 12 { return -4; }
            let end = p + sec;
            let mut q = p + 12;
            let mut n = 0usize;
            while q < end {
                if q + 16 > end || n >= MAX_IREPS { return -5; }
                let recsz = be32(q) as usize;
                if recsz < 18 || q + recsz > end { return -6; }
                let nregs = be16(q + 6) as usize;
                let rlen = be16(q + 8) as usize;
                let clen = be16(q + 10) as usize;
                let ilen = be32(q + 12) as usize;
                if nregs > MAX_REGS || rlen > 255 { return -7; }
                let code = q + 16;
                let after_code = code + ilen;
                if after_code > q + recsz { return -8; }
                let pool = after_code + clen * 13;
                if pool + 2 > q + recsz { return -9; }
                let plen = be16(pool);
                let sym_len_pos = match skip_pool(pool, q + recsz) { Some(x) => x, None => return -10 };
                if sym_len_pos + 2 > q + recsz { return -11; }
                let slen = be16(sym_len_pos);
                irep_set(out, n, Irep {
                    code: code as u32, ilen: ilen as u32, pool_pos: (pool + 2) as u32, sym_pos: (sym_len_pos + 2) as u32, catch_pos: after_code as u32,
                    plen, slen, clen: clen as u8, nregs: nregs as u8, rlen: rlen as u8, subtree_end: 0,
                });
                n += 1;
                q += recsz;
            }
            if n == 0 { return -12; }
            let next = link_subtree(out, n, 0);
            if next != n { return -13; }
            return n as i32;
        }
        p += sec;
    }
    -14
}

fn link_subtree(ireps: &mut [Irep; MAX_IREPS], count: usize, idx: usize) -> usize {
    if idx >= count { return count + 1; }
    let mut next = idx + 1;
    let rlen = irep_get(ireps, idx).rlen as usize;
    let mut i = 0;
    while i < rlen {
        next = link_subtree(ireps, count, next);
        if next > count { return next; }
        i += 1;
    }
    let mut ir = irep_get(ireps, idx);
    ir.subtree_end = next as IrepId;
    irep_set(ireps, idx, ir);
    next
}

#[cfg(op_lexical_reflect_state)]
fn lexical_parent(ireps:&[Irep;MAX_IREPS],index:usize)->Option<usize>{
    (0..index).rev().find(|&i|irep_get(ireps,i).subtree_end as usize>index)
}

fn child_index(ireps: &[Irep; MAX_IREPS], count: usize, parent: usize, ordinal: usize) -> Option<usize> {
    let p = irep_get(ireps, parent);
    if ordinal >= p.rlen as usize { return None; }
    let mut idx = parent + 1;
    let mut i = 0;
    while i < ordinal {
        if idx >= count { return None; }
        idx = irep_get(ireps, idx).subtree_end as usize;
        i += 1;
    }
    if idx < count { Some(idx) } else { None }
}

fn pool_str(ir: Irep, idx: usize, len: usize) -> Option<Value> {
    if idx >= ir.plen as usize { return None; }
    let mut p = ir.pool_pos as usize;
    let mut i = 0usize;
    while i <= idx {
        if p >= len { return None; }
        let typ = byte(p); p += 1;
        match typ {
            0 | 2 => {
                if p + 2 > len { return None; }
                let n = be16(p) as usize; p += 2;
                if p + n + 1 > len { return None; }
                if i == idx { return Some(v_str(true, p, n)); }
                p += n + 1;
            }
            1 => { if p + 4 > len { return None; } if i == idx { return None; } p += 4; }
            3 | 5 => { if p + 8 > len { return None; } if i == idx { return None; } p += 8; }
            7 => {
                if p + 2 > len { return None; }
                let n = be16(p) as usize; p += 2;
                if p + n > len { return None; }
                if i == idx { return None; }
                p += n;
            }
            _ => return None,
        }
        i += 1;
    }
    None
}

#[inline(always)]
fn str_byte(v: Value, i: usize) -> u8 {
    let off = str_off(v) + i;
    if str_program(v) { byte(off) } else { unsafe { *arena_ptr().add(off) } }
}

fn str_eq(a: Value, b: Value) -> bool {
    let n = str_len(a);
    if n != str_len(b) { return false; }
    let mut i = 0usize;
    while i < n { if str_byte(a, i) != str_byte(b, i) { return false; } i += 1; }
    true
}

#[inline(always)]
fn string_hash_range(v:Value,start:usize,end:usize)->u32{
    let mut h=2166136261u32;
    for i in start..end{h=(h^str_byte(v,i) as u32).wrapping_mul(16777619);}
    h
}
#[inline(always)]
fn string_hash_value(v:Value)->u32{string_hash_range(v,0,str_len(v))}

#[cfg(any(op_array_hash,op_range_hash))]
fn hash_value_bits(v:Value,floats:&[f64;MAX_FLOATS])->u64{
    if is_float(v){let f=floats[float_index(v)];if f==0.0{0}else{f.to_bits()}}else{v}
}

fn value_eq(a: Value, b: Value) -> bool {
    #[cfg(op_time)] if is_time(a)&&is_time(b){return time_value(a).micros==time_value(b).micros;}
    if a==b { return true; }
    if is_str(a) && is_str(b) { return str_eq(a,b); }
    false
}

#[cfg(op_float)]
fn mixed_numeric_equal(a:Value,b:Value,strict:bool,floats:&[f64;MAX_FLOATS])->Option<bool>{
    if !(is_float(a)||is_float(b)){return None;}
    if strict&&!(is_float(a)&&is_float(b)){return Some(false);}
    if !(is_int(a)||is_float(a))||!(is_int(b)||is_float(b)){return Some(false);}
    let x=if is_int(a){as_int(a) as f64}else{floats[float_index(a)]};
    let y=if is_int(b){as_int(b) as f64}else{floats[float_index(b)]};
    Some(x==y)
}

fn hash_lookup(v: Value, key: Value, objs: &HashObjects, elems: &HashValues, count: usize) -> Option<Value> {
    if !is_hash(v) { return None; }
    let h=as_hash(v); if h>=count { return None; }
    let o=hash_get_obj(objs,h);
    if let Some(i)=hash_find_key(o,key,elems){return Some(hash_elem_get(elems,o.start as usize+i*2+1));}
    #[cfg(op_hash_default_state)] {return Some(unsafe{core::ptr::addr_of!(HASH_DEFAULTS).cast::<Value>().add(h).read()});}
    Some(V_NIL)
}

// Match mruby's MRB_UTF8_STRING unit boundaries, including malformed input.
fn str_unit_width(v:Value,offset:usize)->usize {
    let first=str_byte(v,offset);
    let width=match first {0xc0..=0xdf=>2,0xe0..=0xef=>3,0xf0..=0xf7=>4,_=>1};
    if offset+width>str_len(v){return 1;}
    for index in 1..width {if str_byte(v,offset+index)&0xc0!=0x80{return 1;}}
    width
}
fn str_char_len(v: Value) -> usize {
    let mut offset=0;let mut count=0;
    while offset<str_len(v){offset+=str_unit_width(v,offset);count+=1;}
    count
}

#[cfg(op_array_repeat)]
fn array_repeat(v:Value,count:Value,#[cfg(op_float)] floats:&[f64;MAX_FLOATS],objs:&mut ArrayObjects,objects:&mut usize,elems:&mut ArrayValues,used:&mut usize)->Result<Value,i64>{
    let count=value_integer(count,#[cfg(op_float)] floats)?;if count<0{return Err(ERR_BASE+28);}
    let o=arr_get(objs,as_array(v));let n=o.len as usize;
    if n!=0&&count as u64>(ARRAY_ELEMS/n) as u64{return Err(ERR_BASE+141);}
    let total=if n==0{0}else{n*count as usize};let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);
    for i in 0..total{values[i]=elem_get(elems,o.start as usize+i%n);}
    array_from_values(&values[..total],objs,objects,elems,used)
}

#[cfg(op_string_repeat)]
fn str_repeat(v:Value,count:Value,#[cfg(op_float)] floats:&[f64;MAX_FLOATS],used:&mut usize)->Result<Value,i64> {
    let count=value_integer(count,#[cfg(op_float)] floats)?;if count<0{return Err(ERR_BASE+28);}
    let size=str_len(v);let start=*used;
    if size==0 || count==0{return Ok(v_str(false,start,0));}
    // Check the original 61-bit count before converting to wasm32 usize.
    if count as u64>(STRING_MAX/size) as u64{return Err(ERR_BASE+272);}
    let total=size*count as usize;if !arena_reserve(start,total){return Err(ERR_BASE+272);}let mut i=0;
    while i<total{unsafe{*arena_ptr().add(start+i)=str_byte(v,i%size);}i+=1;}
    *used+=total;Ok(v_str(false,start,total))
}

fn str_concat(a:Value,b:Value,used:&mut usize)->Option<Value>{
    let raw=str_concat_raw(a,b,used)?;
    #[cfg(op_string_mut)] {return Some(string_handle(raw));}
    #[cfg(not(op_string_mut))] Some(raw)
}
fn str_concat_raw(a: Value, b: Value, used: &mut usize) -> Option<Value> {
    let na = str_len(a); let nb = str_len(b); let n = na.checked_add(nb)?;
    if n > STRING_MAX || !arena_reserve(*used,n) { return None; }
    let start = *used;
    let mut i = 0usize;
    while i < na { unsafe { *arena_ptr().add(start+i) = str_byte(a,i); } i += 1; }
    let mut j = 0usize;
    while j < nb { unsafe { *arena_ptr().add(start+na+j) = str_byte(b,j); } j += 1; }
    *used += n;
    Some(raw_str(false,start,n))
}


fn arena_put_bytes(src: *const u8, n: usize, used: &mut usize) -> Option<Value> {
    if n > STRING_MAX || !arena_reserve(*used,n) { return None; }
    let start=*used; let mut i=0usize;
    while i<n { unsafe { *arena_ptr().add(start+i)=*src.add(i); } i+=1; }
    *used+=n; Some(v_str(false,start,n))
}
fn arena_put_lit(lit: &[u8], used: &mut usize) -> Option<Value> { arena_put_bytes(lit.as_ptr(),lit.len(),used) }
#[cfg(op_uzumibi)]
fn arena_put_input(off: usize, n: usize, used: &mut usize) -> Option<Value> {
    if off+n>INPUT_SIZE { return None; }
    unsafe { arena_put_bytes(core::ptr::addr_of!(REQUEST_INPUT).cast::<u8>().add(off),n,used) }
}
#[cfg(op_string)]
fn int_to_str(v:i64,used:&mut usize)->Option<Value>{
    let raw=int_to_str_raw(v,used)?;
    #[cfg(op_string_mut)] {return Some(string_handle(raw));}
    #[cfg(not(op_string_mut))] Some(raw)
}
#[cfg(op_string)]
fn int_to_str_raw(v: i64, used: &mut usize) -> Option<Value> {
    let mut tmp=[0u8;24]; let mut end=tmp.len();
    let neg=v<0; let mut x=if neg { v.wrapping_neg() as u64 } else { v as u64 };
    if x==0 { end-=1; tmp[end]=b'0'; }
    while x>0 { end-=1; tmp[end]=b'0'+(x%10) as u8; x/=10; }
    if neg { end-=1; tmp[end]=b'-'; }
    if !arena_reserve(*used,tmp.len()-end) { return None; }
    let start=*used; let mut i=end; while i<tmp.len() { unsafe { *arena_ptr().add(*used)=tmp[i]; } *used+=1; i+=1; }
    Some(raw_str(false,start,tmp.len()-end))
}

#[cfg(any(op_string_to_i,op_uzumibi))]
fn str_parse_int(v:Value,mut base:i64)->Result<i64,i64> {
    if base<0 || base==1 || base>36{return Err(ERR_BASE+269);}
    let n=str_len(v);let mut i=0usize;
    while i<n && matches!(str_byte(v,i),b' '|b'\t'|b'\n'|b'\r'|0x0b|0x0c){i+=1;}
    let neg=i<n && str_byte(v,i)==b'-';if i<n && (neg || str_byte(v,i)==b'+'){i+=1;}
    let prefix=if i+1<n && str_byte(v,i)==b'0'{match str_byte(v,i+1){b'x'|b'X'=>16,b'b'|b'B'=>2,b'o'|b'O'=>8,b'd'|b'D'=>10,_=>0}}else{0};
    if base==0 {base=if prefix!=0{prefix}else if i<n && str_byte(v,i)==b'0'{8}else{10};}
    if prefix==base {i+=2;}
    let limit=if neg{1u64<<60}else{(1u64<<60)-1};let mut value=0u64;let mut any=false;
    while i<n {
        let mut c=str_byte(v,i);
        if c==b'_' {if !any || i+1>=n{break;}i+=1;c=str_byte(v,i);}
        let digit=match c{b'0'..=b'9'=>(c-b'0') as i64,b'a'..=b'z'=>(c-b'a'+10) as i64,b'A'..=b'Z'=>(c-b'A'+10) as i64,_=>-1};
        if digit<0 || digit>=base{break;}
        if value>(limit-digit as u64)/(base as u64){return Err(ERR_BASE+267);}
        value=value*(base as u64)+digit as u64;any=true;i+=1;
    }
    Ok(if neg{-(value as i64)}else{value as i64})
}
#[cfg(any(op_string_index,op_string_set,op_string_byteslice,op_string_bytesplice))]
fn str_char_offset(v:Value,wanted:usize)->usize {
    if string_binary(v){return wanted.min(str_len(v));}
    let mut i=0usize;let mut count=0usize;let n=str_len(v);
    while i<n && count<wanted {i+=str_unit_width(v,i);count+=1;}
    i
}
#[cfg(op_string_index)]
fn str_slice_chars(v:Value,mut start:i64,count:i64,single:bool)->Value {
    let n=str_char_len(v) as i64;if start<0{start+=n;}
    if start<0 || start>n || count<0 || (single && start==n){return V_NIL;}
    let end=start+count.min(n-start);let a=str_char_offset(v,start as usize);let b=str_char_offset(v,end as usize);
    v_str(str_program(v),str_off(v)+a,b-a)
}
#[cfg(op_string_index)]
fn str_aref(v:Value,mut index:Value,mut count:Option<Value>,#[cfg(op_float)] floats:&[f64;MAX_FLOATS],#[cfg(op_range)] ranges:&[RangeObj;MAX_RANGES])->Result<Value,i64> {
    #[cfg(op_float)] {if is_float(index){index=v_int(value_integer(index,floats)?);}if let Some(x)=count{if is_float(x){count=Some(v_int(value_integer(x,floats)?));}}}
    if let Some(length)=count {if !is_int(index)||!is_int(length){return Err(ERR_BASE+270);}return Ok(str_slice_chars(v,as_int(index),as_int(length),false));}
    if is_int(index){return Ok(str_slice_chars(v,as_int(index),1,true));}
    if is_str(index){let n=str_len(v);let m=str_len(index);if m<=n{for i in 0..=n-m{let mut same=true;for j in 0..m{if str_byte(v,i+j)!=str_byte(index,j){same=false;break;}}if same{return Ok(v_str(str_program(v),str_off(v)+i,m));}}}return Ok(V_NIL);}
    #[cfg(op_range)] if is_range(index) {
        let r=ranges[(native_id(index)-N_RANGE_BASE) as usize];let n=str_char_len(v) as i64;
        let (start,count)=range_slice_span(r,n,#[cfg(op_float)] floats)?;
        return Ok(str_slice_chars(v,start,count,false));
    }
    Err(ERR_BASE+270)
}
#[cfg(all(op_uzumibi,op_hash))]
fn hash_single(key: Value, val: Value, objs: &mut HashObjects, obj_count: &mut usize,
               elems: &mut HashValues, elem_used: &mut usize) -> Option<Value> {
    if *obj_count>=MAX_HASHES || !elems.reserve(*elem_used+2) { return None; }
    let start=*elem_used; hash_elem_set(elems,start,key); hash_elem_set(elems,start+1,val);
    let h=*obj_count; hash_set_obj(objs,h,HashObj{start:start as u32,len:1}); *obj_count+=1; *elem_used+=2; Some(v_hash(h))
}
#[cfg(all(op_uzumibi,op_hash))]
fn hash_empty(objs: &mut HashObjects, obj_count: &mut usize) -> Option<Value> {
    if *obj_count>=MAX_HASHES { return None; }
    let h=*obj_count; hash_set_obj(objs,h,HashObj{start:0,len:0}); *obj_count+=1; Some(v_hash(h))
}
#[cfg(op_uzumibi)]
fn kv_set(key: Value, val: Value) -> bool {
    if !is_str(key)||!is_str(val) { return false; }
    let kn=str_len(key); let vn=str_len(val); if kn>KV_SIZE||vn>KV_SIZE { return false; }
    unsafe {
        let mut i=0usize; while i<kn { KV_KEY[i]=str_byte(key,i); i+=1; }
        i=0; while i<vn { KV_VALUE[i]=str_byte(val,i); i+=1; }
        KV_KEY_LEN=kn; KV_VALUE_LEN=vn; KV_PRESENT=true;
    }
    true
}
#[cfg(op_uzumibi)]
fn kv_get(key: Value, used: &mut usize) -> Option<Value> {
    if !is_str(key) { return None; }
    unsafe {
        if !KV_PRESENT || str_len(key)!=KV_KEY_LEN { return Some(V_NIL); }
        let mut i=0usize; while i<KV_KEY_LEN { if str_byte(key,i)!=KV_KEY[i] { return Some(V_NIL); } i+=1; }
        arena_put_bytes(core::ptr::addr_of!(KV_VALUE).cast::<u8>(),KV_VALUE_LEN,used)
    }
}

fn sym_hash(ir: Irep, idx: usize, len: usize) -> Option<u32> {
    #[cfg(op_iteration)] let len=if ir.code as usize>=MAX_PROGRAM {MAX_PROGRAM+ITER_BYTES.len()}else{len};
    if idx >= ir.slen as usize { return None; }
    let mut p = ir.sym_pos as usize;
    let mut i = 0usize;
    while i <= idx {
        if p + 2 > len { return None; }
        let n = be16(p) as usize; p += 2;
        if p + n + 1 > len { return None; }
        if i == idx {
            let mut h = 2166136261u32;
            let mut j = 0usize;
            while j < n {
                h = (h ^ byte(p + j) as u32).wrapping_mul(16777619);
                j += 1;
            }
            return Some(h);
        }
        p += n + 1;
        i += 1;
    }
    None
}

fn symbol_name_by_hash(ireps: &[Irep], ni: usize, hash: u32, len: usize) -> Option<Value> {
    let mut ii=0usize;
    while ii<ni {
        // Primitive spellings are private to the trusted body. Do not let its
        // separate byte region terminate the public symbol scan.
        #[cfg(op_micro_array)] if ii==ni-ITER_IREPS.len()-1 {ii+=1;continue;}
        let ir=irep_get(ireps,ii); let mut p=ir.sym_pos as usize; let mut i=0usize;
        #[cfg(op_iteration)] let len=if ir.code as usize>=MAX_PROGRAM {MAX_PROGRAM+ITER_BYTES.len()}else{len};
        while i<ir.slen as usize {
            if p+2>len{return None;} let n=be16(p) as usize; p+=2; if p+n+1>len{return None;}
            let mut h=2166136261u32; let mut j=0usize; while j<n { h=(h ^ byte(p+j) as u32).wrapping_mul(16777619); j+=1; }
            if h==hash { return Some(v_str(true,p,n)); }
            p+=n+1; i+=1;
        }
        ii+=1;
    }
    #[cfg(op_proc_parameters)] {
        if let Some(name)=proc_lvar_symbol(hash,0,len){return Some(name);}
        #[cfg(op_iteration)] if let Some(name)=proc_lvar_symbol(hash,MAX_PROGRAM,MAX_PROGRAM+ITER_BYTES.len()){return Some(name);}
    }
    #[cfg(any(op_method_list_methods,op_method_list_private_methods,op_method_list_protected_methods,op_method_list_public_methods,op_method_list_singleton_methods,op_method_list_instance_methods,op_method_list_private_instance_methods,op_method_list_protected_instance_methods,op_method_list_public_instance_methods))] if let Some(name)=builtin_symbol_name(hash){return Some(name);}
    #[cfg(op_intern)] unsafe {
        for i in 0..DYNAMIC_SYMBOL_COUNT {let (h,v)=core::ptr::addr_of!(DYNAMIC_SYMBOLS).cast::<(u32,Value)>().add(i).read();if h==hash{return Some(v);}}
    }
    None
}

#[cfg(op_intern)]
fn intern_value(value:Value,ireps:&[Irep;MAX_IREPS],ni:usize,len:usize)->Result<Value,i64>{
    if !is_str(value){return Err(ERR_BASE+268);}
    let hash=string_hash_value(value);
    if let Some(name)=symbol_name_by_hash(ireps,ni,hash,len){if !str_eq(name,value){return Err(ERR_BASE+275);}}
    else{unsafe{
        if DYNAMIC_SYMBOL_COUNT>=32{return Err(ERR_BASE+274);}
        core::ptr::addr_of_mut!(DYNAMIC_SYMBOLS).cast::<(u32,Value)>().add(DYNAMIC_SYMBOL_COUNT).write((hash,string_raw(value)));DYNAMIC_SYMBOL_COUNT+=1;
    }}
    Ok(v_symbol(hash))
}

fn method_lookup_exact(methods: &[Method; MAX_METHODS], n: usize, class: ClassKey, hash: u32) -> Option<Method> {
    let mut i=0usize; while i<n { let m=meth_get(methods,i); if m.class==class && m.hash==hash{return Some(m);} i+=1; } None
}

#[cfg(all(op_object,not(op_mixin)))]
fn method_lookup(methods: &[Method; MAX_METHODS], n: usize, classes: &[UserClass; MAX_CLASSES], mut class: ClassKey, hash: u32) -> Option<Method> {
    loop {
        let mut i = 0usize;
        while i < n {
            let m = meth_get(methods, i);
            if m.class == class && m.hash == hash { return Some(m); }
            i += 1;
        }
        if class == 0 { return None; }
        #[cfg(op_sclass)] let singleton = (class & SINGLETON_FLAG) != 0;
        #[cfg(not(op_sclass))] let singleton = false;
        #[cfg(op_sclass)] let base = if singleton { class & !SINGLETON_FLAG } else { class };
        #[cfg(not(op_sclass))] let base = class;
        if base == 0 { return None; }
        let ci = (base - 1) as usize;
        if ci >= MAX_CLASSES { return None; }
        let parent = classes[ci].parent;
        #[cfg(op_sclass)] { class = if singleton && parent != 0 { SINGLETON_FLAG | parent } else { parent }; }
        #[cfg(not(op_sclass))] { class = parent; }
    }
}

#[cfg(op_mixin)]
fn chain_push_module(classes: &[UserClass; MAX_CLASSES], key: ClassKey, out: &mut [ClassKey; MAX_LOOKUP_CHAIN], used: &mut usize, depth: usize) -> bool {
    if key==0 || depth>MAX_MIXINS || *used>=MAX_LOOKUP_CHAIN { return false; }
    let i=(key-1) as usize; if i>=MAX_CLASSES { return false; }
    let c=classes[i];
    let mut j=c.prepend_count as usize;
    while j>0 { j-=1; if !chain_push_module(classes,c.prepends[j],out,used,depth+1){return false;} }
    if *used>=MAX_LOOKUP_CHAIN{return false;} out[*used]=key; *used+=1;
    let mut j=c.include_count as usize;
    while j>0 { j-=1; if !chain_push_module(classes,c.includes[j],out,used,depth+1){return false;} }
    true
}

#[cfg(op_mixin)]
fn build_lookup_chain(classes: &[UserClass; MAX_CLASSES], mut key: ClassKey, out: &mut [ClassKey; MAX_LOOKUP_CHAIN]) -> Option<usize> {
    let mut used=0usize; let mut guard=0usize;
    #[cfg(op_sclass)]
    if (key & SINGLETON_FLAG) != 0 {
        while key!=0 {
            if guard>=MAX_CLASSES { return None; } guard+=1;
            let base=key & !SINGLETON_FLAG; if base==0{return None;}
            let i=(base-1) as usize; if i>=MAX_CLASSES{return None;}
            if used>=MAX_LOOKUP_CHAIN{return None;} out[used]=key; used+=1;
            #[cfg(op_extend)] for j in (0..classes[i].singleton_include_count as usize).rev(){if !chain_push_module(classes,classes[i].singleton_includes[j],out,&mut used,0){return None;}}
            let parent=classes[i].parent;
            key=if parent==0 {0} else {SINGLETON_FLAG | parent};
        }
        if used>=MAX_LOOKUP_CHAIN{return None;} out[used]=0; used+=1;
        return Some(used);
    }
    while key!=0 {
        if guard>=MAX_CLASSES { return None; } guard+=1;
        let i=(key-1) as usize; if i>=MAX_CLASSES{return None;} let c=classes[i];
        let mut j=c.prepend_count as usize;
        while j>0 { j-=1; if !chain_push_module(classes,c.prepends[j],out,&mut used,0){return None;} }
        if used>=MAX_LOOKUP_CHAIN{return None;} out[used]=key;used+=1;
        let mut j=c.include_count as usize;
        while j>0 { j-=1; if !chain_push_module(classes,c.includes[j],out,&mut used,0){return None;} }
        key=c.parent;
    }
    #[cfg(op_module_root_mixins)] if let Some(c)=classes.iter().find(|c|c.root_mixins){
        for j in (0..c.prepend_count as usize).rev(){if !chain_push_module(classes,c.prepends[j],out,&mut used,0){return None;}}
        if used>=MAX_LOOKUP_CHAIN{return None;}out[used]=0;used+=1;
        for j in (0..c.include_count as usize).rev(){if !chain_push_module(classes,c.includes[j],out,&mut used,0){return None;}}return Some(used);
    }
    // Object/top-level methods remain visible when mixin lookup is enabled.
    if used>=MAX_LOOKUP_CHAIN{return None;} out[used]=0; used+=1;
    Some(used)
}

#[cfg(op_mixin)]
fn method_lookup(methods: &[Method; MAX_METHODS], n: usize, classes: &[UserClass; MAX_CLASSES], class: ClassKey, hash: u32) -> Option<Method> {
    let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN]; let used=build_lookup_chain(classes,class,&mut chain)?;
    let mut c=0usize; while c<used { let owner=chain[c]; let mut i=0usize; while i<n { let m=meth_get(methods,i); if m.class==owner && m.hash==hash{return Some(m);} i+=1; } #[cfg(op_enumerator)] if let Some(m)=enumerator_builtin_method(classes,owner,hash){return Some(m);} #[cfg(op_set)] if let Some(m)=set_builtin_method(classes,owner,hash){return Some(m);} c+=1; }
    None
}

#[cfg(op_mixin)]
fn method_lookup_after(methods: &[Method; MAX_METHODS], n: usize, classes: &[UserClass; MAX_CLASSES], class: ClassKey, owner: ClassKey, hash: u32) -> Option<Method> {
    let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN]; let used=build_lookup_chain(classes,class,&mut chain)?;
    let mut seen=false; let mut c=0usize;
    while c<used { let k=chain[c]; if seen { let mut i=0usize; while i<n { let m=meth_get(methods,i); if m.class==k && m.hash==hash{return Some(m);} i+=1; } #[cfg(op_enumerator)] if let Some(m)=enumerator_builtin_method(classes,k,hash){return Some(m);} #[cfg(op_set)] if let Some(m)=set_builtin_method(classes,k,hash){return Some(m);} } else if k==owner { seen=true; } c+=1; }
    None
}

#[cfg(op_object)]
fn receiver_method(recv:Value,hash:u32,methods:&[Method;MAX_METHODS],n:usize,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES])->Option<Method>{
    #[cfg(all(op_hash_singleton,op_sclass))] if is_hash(recv){let owner=unsafe{HASH_SINGLETON_OWNER[as_hash(recv)]};if owner!=255{if let Some(m)=method_lookup_exact(methods,n,object_singleton_key(owner as usize),hash){return Some(m);}}}
    #[cfg(op_host_bridge)] if is_user_class(recv){if let Some(m)=method_lookup_exact(methods,n,singleton_key_from_index(user_class_index(recv)),hash){return Some(m);}}
    for (i,c) in classes.iter().enumerate(){if c.attached_valid&&c.attached==recv{if let Some(m)=method_lookup(methods,n,classes,(i+1) as ClassKey,hash){return Some(m);}}}
    #[cfg(op_native_methods)] if let Some(key)=native_receiver_key(recv){if let Some(m)=method_lookup_exact(methods,n,key,hash){if m.irep!=IREP_NATIVE_ALIAS&&m.irep!=IREP_HOST{return Some(m);}}}
    let mut key=collection_class(recv);
    if is_user_object(recv){let oi=user_object_index(recv);let c=objects[oi].class;key=if c==NO_CLASS{0}else{c+1};
        #[cfg(op_sclass)] if let Some(m)=method_lookup_exact(methods,n,object_singleton_key(oi),hash){return Some(m);}
    }
    #[cfg(op_sclass)] if is_user_class(recv){key=singleton_key_from_index(user_class_index(recv));}
    if let Some(m)=method_lookup(methods,n,classes,key,hash){return Some(m);}
    // Kernel instance methods are inherited by Object, including later definitions.
    #[cfg(op_mixin)]
    for (i,c) in classes.iter().enumerate(){
        if c.hash==268012536&&c.namespace==0&&c.is_module!=0{
            return method_lookup(methods,n,classes,(i+1) as ClassKey,hash);
        }
    }
    None
}
#[cfg(not(op_object))]
fn method_lookup(methods: &[Method; MAX_METHODS], n: usize, class: ClassKey, hash: u32) -> Option<Method> {
    let mut i=0usize;
    while i<n { let m=meth_get(methods,i); if m.class==class && m.hash==hash { return Some(m); } i+=1; }
    None
}

// A native Object body snapshot uses the reserved native-alias IREP sentinel.
// body=true marks these two native adapters; Ruby method bodies are nil or Proc.
#[cfg(all(op_alias,op_reflect))]
fn object_builtin_method(hash:u32)->Option<Method>{
    if !matches!(hash,H_TO_S|211395095){return None;}
    Some(Method{#[cfg(op_method_visibility_state)]visibility:0,body:V_TRUE,hash,irep:IREP_NATIVE_ALIAS,class:0,#[cfg(op_attr)]attr_ivar:0,origin_hash:hash,origin_class:0})
}

#[inline(always)] fn method_origin_hash(m:Method)->u32 {#[cfg(op_alias)] {m.origin_hash} #[cfg(not(op_alias))] {m.hash}}
#[inline(always)] fn method_origin_class(m:Method)->ClassKey {#[cfg(op_alias)] {m.origin_class} #[cfg(not(op_alias))] {m.class}}

fn method_define(methods: &mut [Method; MAX_METHODS], n: &mut usize, class: ClassKey, hash: u32, irep: usize) -> bool {
    let mut i = 0usize;
    while i < *n {
        let m=meth_get(methods,i);
        if m.class == class && m.hash == hash {
            meth_set(methods, i, Method { #[cfg(op_method_visibility_state)] visibility:0, body:V_NIL, hash, irep: irep as IrepId, class, #[cfg(op_attr)] attr_ivar:0, #[cfg(op_alias)] origin_hash:hash, #[cfg(op_alias)] origin_class:class });
            return true;
        }
        i += 1;
    }
    if *n >= MAX_METHODS { return false; }
    meth_set(methods, *n, Method { #[cfg(op_method_visibility_state)] visibility:0, body:V_NIL, hash, irep: irep as IrepId, class, #[cfg(op_attr)] attr_ivar:0, #[cfg(op_alias)] origin_hash:hash, #[cfg(op_alias)] origin_class:class });
    *n += 1;
    true
}

#[inline(always)]
fn jmp_pc(pc: usize, raw: u16, ilen: usize) -> Option<usize> {
    let x = pc as isize + (raw as i16) as isize;
    if x < 0 || x as usize > ilen { None } else { Some(x as usize) }
}


#[cfg(op_exception)]
fn catch_target(ir: Irep, pos: usize) -> Option<usize> {
    // Prefer the narrowest matching region so nested rescue/ensure behaves like mruby.
    let mut best=None; let mut best_span=usize::MAX; let mut i=0usize;
    while i < ir.clen as usize {
        let p=ir.catch_pos as usize+i*13;
        let typ=byte(p); let begin=be32(p+1) as usize; let end=be32(p+5) as usize; let target=be32(p+9) as usize;
        if (typ==0 || typ==1) && pos>=begin && pos<end {
            let span=end.saturating_sub(begin);
            if span<best_span { best=Some(target); best_span=span; }
        }
        i+=1;
    }
    best
}

#[cfg(op_exception)]
fn ensure_target(ir: Irep, pos: usize) -> Option<usize> {
    let mut best=None; let mut best_span=usize::MAX; let mut i=0usize;
    while i < ir.clen as usize {
        let p=ir.catch_pos as usize+i*13;
        let typ=byte(p); let begin=be32(p+1) as usize; let end=be32(p+5) as usize; let target=be32(p+9) as usize;
        if typ==1 && pos>=begin && pos<end {
            let span=end.saturating_sub(begin);
            if span<best_span { best=Some(target); best_span=span; }
        }
        i+=1;
    }
    best
}

#[cfg(op_exception)]
fn unwind_ensure_target(ireps: &[Irep; MAX_IREPS], frame_irep: &[IrepId; MAX_FRAMES], frame_pc: &[u32; MAX_FRAMES],
                        mut depth: usize, final_depth: u8, current_pos: usize) -> Option<(usize,usize)> {
    let mut pos=current_pos;
    loop {
        if final_depth!=UNWIND_OUTSIDE && depth<=final_depth as usize { return None; }
        let ir=irep_get(ireps,frame_irep[depth] as usize);
        if let Some(t)=ensure_target(ir,pos) { return Some((depth,t)); }
        if depth==0 { return None; }
        depth-=1;
        pos=(frame_pc[depth] as usize).saturating_sub(1);
    }
}

#[cfg(op_exception)]
#[inline(always)]
fn exc_class(v: Value) -> u64 {
    if !is_native(v) { return 0; }
    #[cfg(op_message)] if native_id(v)>=N_MESSAGE_BASE && native_id(v)<N_MESSAGE_BASE+704{return 100+(native_id(v)-N_MESSAGE_BASE)/32;}
    match native_id(v) { N_ARGERR_EXC => N_ARGERR_CLASS, N_NOMATCH_EXC => N_NOMATCH_CLASS, N_STDERR_EXC => N_STDERR_CLASS, _ => 0 }
}

#[cfg(op_exception)]
#[inline(always)]
fn rescue_match(exc: Value, klass: Value) -> bool {
    if !is_native(klass) { return false; }
    let ec=exc_class(exc); let kc=native_id(klass);
    ec!=0 && (ec==kc || kc==107 || (kc==115 && (ec==116 || ec==119)) || (kc==105 && ec==104) || (kc==N_STDERR_CLASS && (ec==N_ARGERR_CLASS || ec==N_NOMATCH_CLASS || ec==103 || ec==104 || ec==105 || ec==106 || ec==108 || ec==109 || ec==110 || ec==111 || ec==113 || ec==114 || ec==117 || ec==118 || ec==120 || ec==121)) || (kc==101 && ec==120) || (kc==103 && ec==110) || (kc==108 && (ec==111 || ec==121)) || (kc==109 && ec==114))
}

#[cfg(op_closure)]
fn env_alloc(regs: &[Value; MAX_REGS * MAX_FRAMES], depth: usize, nregs: usize, parent: u16,
             env_values: &mut [Value; MAX_ENVS * MAX_REGS], env_parent: &mut [u16; MAX_ENVS], env_count: &mut usize) -> Option<usize> {
    if *env_count>=MAX_ENVS { return None; }
    let e=*env_count; *env_count+=1; env_parent[e]=parent;
    let mut rr=0usize; while rr<nregs { env_values[e*MAX_REGS+rr]=reg_get(regs,depth,rr); rr+=1; }
    Some(e)
}

#[cfg(op_closure)]
fn env_at(mut e: u16, mut level: usize, parents: &[u16; MAX_ENVS]) -> Option<usize> {
    while level>0 { if e==NO_ENV { return None; } e=parents[e as usize]; level-=1; }
    if e==NO_ENV { None } else { Some(e as usize) }
}

#[cfg(op_closure)]
fn env_sync_from_frame(regs: &[Value; MAX_REGS * MAX_FRAMES], depth: usize, nregs: usize, env: usize, env_values: &mut [Value; MAX_ENVS * MAX_REGS]) {
    let mut r=0usize; while r<nregs { env_values[env*MAX_REGS+r]=reg_get(regs,depth,r); r+=1; }
}
#[cfg(op_closure)]
fn env_sync_to_frame(regs: &mut [Value; MAX_REGS * MAX_FRAMES], depth: usize, nregs: usize, env: usize, env_values: &[Value; MAX_ENVS * MAX_REGS]) {
    let mut r=0usize; while r<nregs { let v=env_values[env*MAX_REGS+r]; reg_set(regs,depth,r,v); r+=1; }
}


#[inline(always)]
fn normalize_opcode(raw: u8) -> u8 {
    match raw {
        0..=35 => raw,
        36 => 200, // GETIDX0
        37 => 36, 38 => 37, 39 => 38, 40 => 39, 41 => 40, 42 => 41,
        43 => 42, 44 => 43, 45 => 44,
        46 => 211, // MATCHERR
        47 => 45, 48 => 201, 49 => 46, 50 => 47, 51 => 202, 52 => 48, 53 => 49,
        54 => 212, // BLKCALL
        55 => 50, 56 => 51, 57 => 52, 58 => 53, 59 => 54, 60 => 55, 61 => 56, 62 => 57,
        63 => 203, 64 => 204, 65 => 205, 66 => 206,
        67 => 58, 68 => 59, 69 => 60, 70 => 61, 71 => 62, 72 => 63,
        73 => 207, 74 => 208,
        75 => 64, 76 => 65, 77 => 66, 78 => 67, 79 => 68, 80 => 69, 81 => 70,
        82 => 71, 83 => 72, 84 => 73, 85 => 74, 86 => 75, 87 => 76, 88 => 77, 89 => 78, 90 => 79,
        91 => 80, 92 => 81, 93 => 82, 94 => 83, 95 => 84, 96 => 85, 97 => 86, 98 => 87, 99 => 88,
        100 => 89, 101 => 90, 102 => 91, 103 => 92, 104 => 93, 105 => 94, 106 => 95,
        107 => 209, 108 => 210,
        109 => 96, 110 => 97, 111 => 98, 112 => 99, 113 => 100, 114 => 101, 115 => 102, 116 => 103, 117 => 104, 118 => 105,
        _ => raw,
    }
}


#[cfg(op_range)]
#[derive(Clone,Copy)]
struct RangeObj {begin:Value,end:Value,exclude:bool}
fn is_range(v:Value)->bool {
    #[cfg(op_range)] { is_native(v) && native_id(v)>=N_RANGE_BASE && native_id(v)<N_RANGE_BASE+MAX_RANGES as u64 }
    #[cfg(not(op_range))] { let _=v; false }
}
#[cfg(any(op_range,op_array_min,op_array_max,op_array_minmax,op_compare))]
fn range_cmp(a:Value,b:Value,#[cfg(op_float)] floats:&[f64;MAX_FLOATS])->Option<i8> {
    if a==V_NIL && b==V_NIL {return Some(0);}
    if is_int(a)&&is_int(b) {let x=as_int(a);let y=as_int(b);return Some(if x<y{-1}else if x>y{1}else{0});}
    #[cfg(op_float)] if (is_int(a)||is_float(a)) && (is_int(b)||is_float(b)) {
        let x=if is_int(a){as_int(a) as f64}else{floats[float_index(a)]};
        let y=if is_int(b){as_int(b) as f64}else{floats[float_index(b)]};
        // mruby cmpnum uses < / > then 0, including NaN.
        return Some(if x<y{-1}else if x>y{1}else{0});
    }
    #[cfg(op_string)] if is_str(a)&&is_str(b) {
        let n=str_len(a).min(str_len(b));for i in 0..n {let x=str_byte(a,i);let y=str_byte(b,i);if x!=y{return Some(if x<y{-1}else{1});}}
        return Some(if str_len(a)<str_len(b){-1}else if str_len(a)>str_len(b){1}else{0});
    }
    None
}


#[cfg(any(op_range_include,op_range_member,op_range_case_equal))]
fn range_contains(r:RangeObj,value:Value,#[cfg(op_float)] floats:&[f64;MAX_FLOATS])->bool {
    let lower=r.begin==V_NIL || matches!(range_cmp(r.begin,value,#[cfg(op_float)] floats),Some(-1)|Some(0));
    let upper=if r.end==V_NIL && r.begin!=V_NIL {true}else{let c=range_cmp(r.end,value,#[cfg(op_float)] floats);c==Some(1)||(!r.exclude && c==Some(0))};
    lower&&upper
}


#[cfg(op_symbol_inspect)]
fn symbol_inspect(v:Value,used:&mut usize)->Option<Value> {
    let n=str_len(v);let mut plain=n>0;let mut begin=0usize;
    if n>0 && (str_byte(v,0)==b'@'||str_byte(v,0)==b'$'){begin=1;if n>1 && str_byte(v,0)==b'@' && str_byte(v,1)==b'@'{begin=2;}}
    if begin>=n{plain=false;}else{let b=str_byte(v,begin);plain=plain && (b.is_ascii_alphabetic()||b==b'_');}
    for i in begin+1..n {let b=str_byte(v,i);if !(b.is_ascii_alphanumeric()||b==b'_'||(begin==0 && !str_byte(v,0).is_ascii_uppercase() && i+1==n && matches!(b,b'?'|b'!'|b'='))){plain=false;}}
    if n>=2 && str_byte(v,0)==b'$' {
        let c=str_byte(v,1);
        if n==2 && b"~*$?!@/\\;,.=:<>\"&`'+0-".contains(&c){plain=true;}
        if c>=b'1'&&c<=b'9' && (2..n).all(|i|str_byte(v,i).is_ascii_digit()){plain=true;}
        if n==3 && c==b'-' && (str_byte(v,2).is_ascii_alphanumeric()||str_byte(v,2)==b'_'){plain=true;}
    }
    for op in [b"||".as_slice(),b"&&",b"`",b"+".as_slice(),b"-",b"*",b"/",b"%",b"**",b"==",b"===",b"!=",b"<",b">",b"<=",b">=",b"<=>",b"<<",b">>",b"&",b"|",b"^",b"~",b"!",b"[]",b"[]=",b"+@",b"-@",b"=~",b"!~"]{if str_eq_lit(v,op){plain=true;}}
    let mut bytes=ByteBuffer::new(0,STRING_MAX);let mut count=0usize;bytes[count]=b':';count+=1;
    if !plain{bytes[count]=b'"';count+=1;}
    for i in 0..n {
        let c=str_byte(v,i);let escape=if !plain{match c{b'\n'=>Some(b'n'),b'\r'=>Some(b'r'),b'\t'=>Some(b't'),0x0b=>Some(b'v'),0x0c=>Some(b'f'),0x08=>Some(b'b'),0x07=>Some(b'a'),0x1b=>Some(b'e'),b'"'=>Some(b'"'),b'\\'=>Some(b'\\'),_=>None}}else{None};
        if !bytes.reserve(count+5){return None;}
        if let Some(e)=escape{bytes[count]=b'\\';bytes[count+1]=e;count+=2;}
        else if !plain && (c<32||c==127){let hex=b"0123456789ABCDEF";bytes[count]=b'\\';bytes[count+1]=b'x';bytes[count+2]=hex[(c>>4) as usize];bytes[count+3]=hex[(c&15) as usize];count+=4;}
        else {if !plain && c==b'#' && i+1<n && matches!(str_byte(v,i+1),b'{'|b'$'|b'@'){bytes[count]=b'\\';count+=1;}bytes[count]=c;count+=1;}
    }
    if !plain{bytes[count]=b'"';count+=1;}arena_put_bytes(bytes.as_ptr(),count,used)
}
#[cfg(op_split)]
fn split_space(c:u8)->bool{matches!(c,b' '|b'\t'|b'\n'|b'\r'|0x0b|0x0c)}
#[cfg(op_split)]
fn string_split(v:Value,sep:Value,limit:i64,out:Value,objs:&mut ArrayObjects,elems:&mut ArrayValues,used:&mut usize)->bool {
    let n=str_len(v);if n==0{return true;}
    if limit==1{return array_push(out,v,objs,elems,used);}
    let space=sep==V_NIL || str_eq_lit(sep,b" ");let m=if space{0}else{str_len(sep)};
    let mut start=0usize;let mut i=0usize;let mut pieces=0i64;
    if space{while start<n && split_space(str_byte(v,start)){start+=1;}i=start;}
    while i<n {
        if limit>0 && pieces==limit-1{break;}
        let mut end=i;let mut next=i;
        if space {
            if !split_space(str_byte(v,i)){i+=1;continue;}next=i+1;while next<n && split_space(str_byte(v,next)){next+=1;}
        }else if m==0 {
            end=i+1;while end<n && (str_byte(v,end)&0xc0)==0x80{end+=1;}next=end;
        }else{
            if i+m>n{break;}let mut same=true;for j in 0..m{if str_byte(v,i+j)!=str_byte(sep,j){same=false;break;}}if !same{i+=1;continue;}next=i+m;
        }
        if !array_push(out,v_str(str_program(v),str_off(v)+start,end-start),objs,elems,used){return false;}pieces+=1;start=next;i=next;
    }
    if start<n || limit!=0 {if !array_push(out,v_str(str_program(v),str_off(v)+start,n-start),objs,elems,used){return false;}}
    if limit==0 {let h=as_array(out);let mut o=arr_get(objs,h);while o.len>0 && str_len(elem_get(elems,o.start as usize+o.len as usize-1))==0{o.len-=1;}arr_set(objs,h,o);}
    true
}

#[cfg(all(op_message,op_object))]
fn method_error_text(recv:Value,h:u32,super_call:bool,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES],ireps:&[Irep;MAX_IREPS],ni:usize,len:usize,used:&mut usize)->Result<Value,i64>{
    let name=symbol_name_by_hash(ireps,ni,h,len).ok_or(ERR_BASE+272)?;
    let cname=if is_user_object(recv){let c=object_visible_class(objects[user_object_index(recv)],classes);if c==NO_CLASS{arena_put_lit(b"Object",used)}else{#[cfg(op_reflect)]{class_text(c as usize,classes,ireps,ni,len,used,0)}#[cfg(not(op_reflect))]{symbol_name_by_hash(ireps,ni,classes[c as usize].hash,len)}}}else{arena_put_lit(if is_str(recv){b"String"}else if is_array(recv){b"Array"}else if is_hash(recv){b"Hash"}else if is_int(recv){b"Integer"}else{b"Object"},used)}.ok_or(ERR_BASE+272)?;
    let mut message=arena_put_lit(if super_call{b"no superclass method '"}else{b"undefined method '"},used).ok_or(ERR_BASE+272)?;
    let middle=arena_put_lit(b"' for ",used).ok_or(ERR_BASE+272)?;
    for part in [name,middle,cname]{message=str_concat(message,part,used).ok_or(ERR_BASE+272)?;}Ok(message)
}

#[cfg(op_def_hooks)] fn definition_hook(target:Value,classes:&[UserClass;MAX_CLASSES])->(Value,u32){
    if is_user_sclass(target){return (v_user_class(user_sclass_index(target)),884374535);}
    if is_user_class(target){let c=classes[user_class_index(target)];if c.attached_valid{return (c.attached,884374535);}}
    (target,3518072525)
}
#[cfg(op_native_methods)] include!("native_methods.rs");
#[cfg(any(op_method_list_methods,op_method_list_private_methods,op_method_list_protected_methods,op_method_list_public_methods,op_method_list_singleton_methods,op_method_list_instance_methods,op_method_list_private_instance_methods,op_method_list_protected_instance_methods,op_method_list_public_instance_methods))] include!("method_names.rs");
#[cfg(any(op_method_list_methods,op_method_list_private_methods,op_method_list_protected_methods,op_method_list_public_methods,op_method_list_singleton_methods,op_method_list_instance_methods,op_method_list_private_instance_methods,op_method_list_protected_instance_methods,op_method_list_public_instance_methods))] include!("method_lists.rs");

#[cfg(op_reflect)] const N_REFLECT_BASE:u64=6000;
#[cfg(op_reflect)] const REFLECT_NAMES:[&[u8];20]=[b"Integer",b"Float",b"String",b"Symbol",b"Array",b"Hash",b"NilClass",b"TrueClass",b"FalseClass",b"Proc",b"Range",b"Class",b"Module",b"Object",b"RuntimeError",b"ArgumentError",b"NoMatchingPatternError",b"StandardError",b"Kernel",b"Numeric"];
#[cfg(op_reflect)] fn reflect_const(h:u32)->Value {let i=match h {3651752933=>0,1283547685=>1,1615808600=>2,974151409=>3,382270662=>4,1324570353=>5,2872542772=>6,3863403999=>7,1001041488=>8,1394460417=>9,2735859570=>10,1358527903=>11,3304874173=>12,3851314394=>13,2382550963=>14,1651291552=>15,313074965=>16,1935988238=>17,268012536=>18,2153040648=>19,_=>return V_NIL};v_native(N_REFLECT_BASE+i)}
#[cfg(op_reflect)] fn reflect_class(v:Value,objects:&[UserObject;MAX_OBJECTS],classes:&[UserClass;MAX_CLASSES])->Value {
    #[cfg(op_time)] if is_time(v){return unsafe{TIME_CLASS};}
    #[cfg(op_method_object)] if is_method_object(v){return v_native(if method_object(v).unbound{6021}else{6020});}
    #[cfg(op_proc_subclass)] if is_closure(v){let c=unsafe{PROC_CLASSES[closure_env(v)]};if c!=0{return v_user_class((c-1) as usize);}}
    let ck=collection_class(v);if ck!=0{return v_user_class((ck-1) as usize);}
    if is_user_object(v){let c=object_visible_class(objects[user_object_index(v)],classes);return if c==NO_CLASS{v_native(N_OBJECT_CLASS)}else{v_user_class(c as usize)};}
    if is_user_class(v){
        #[cfg(op_mixin)] if classes[user_class_index(v)].is_module!=0{return v_native(N_REFLECT_BASE+12);}
        return v_native(N_REFLECT_BASE+11);
    }
    #[cfg(op_exception)] if exc_class(v)!=0{return v_native(exc_class(v));}
    if v==v_native(N_REFLECT_BASE+18){return v_native(N_REFLECT_BASE+12);}if v==V_SELF{return v_native(N_OBJECT_CLASS);}if is_int(v){return v_native(N_REFLECT_BASE);}
    #[cfg(op_float)] if is_float(v){return v_native(N_REFLECT_BASE+1);}
    if is_str(v){return v_native(N_REFLECT_BASE+2);}if v==V_TRUE{return v_native(N_REFLECT_BASE+7);}if v==V_FALSE{return v_native(N_REFLECT_BASE+8);}if v==V_NIL{return v_native(N_REFLECT_BASE+6);}
    if symbol_hash_value(v).is_some(){return v_native(N_REFLECT_BASE+3);}if is_array(v){return v_native(N_REFLECT_BASE+4);}if is_hash(v){return v_native(N_REFLECT_BASE+5);}if v&TAG_MASK==TAG_PROC{return v_native(N_REFLECT_BASE+9);}
    #[cfg(op_range)] if is_range(v){return v_native(N_REFLECT_BASE+10);}
    if is_native(v) && (native_id(v)==N_OBJECT_CLASS || native_id(v)==18 || (native_id(v)>=100&&native_id(v)<=121) || (native_id(v)>=N_REFLECT_BASE && native_id(v)<N_REFLECT_BASE+if cfg!(op_method_object){22}else{20})){return v_native(N_REFLECT_BASE+11);}
    v_native(N_OBJECT_CLASS)
}

#[cfg(all(any(op_type_is_a,op_type_instance_of),op_reflect,op_object))]
fn type_query_class_arg(v:Value)->bool {
    is_user_class(v) || v==v_native(N_OBJECT_CLASS) || (is_native(v) && ((native_id(v)>=N_REFLECT_BASE && native_id(v)<N_REFLECT_BASE+if cfg!(op_method_object){22}else{20}) || (native_id(v)>=100&&native_id(v)<=121)))
}
#[cfg(any(op_type_is_a,op_type_ancestors))]
fn type_query_receiver_key(v:Value,objects:&[UserObject;MAX_OBJECTS])->ClassKey {
    if is_user_class(v){(user_class_index(v)+1) as ClassKey}else if is_user_object(v){let c=objects[user_object_index(v)].class;if c==NO_CLASS{0}else{c+1}}else{0}
}

#[cfg(op_reflect)] fn reflect_builtin(v:Value,h:u32)->bool {
    #[cfg(op_time)] if time_supports(v,h){return true;}
    #[cfg(op_enumerator)] if matches!(h,3162168620|735793880){return true;}
    #[cfg(op_method_object)] if is_method_object(v){let m=method_object(v);if matches!(h,MO_OWNER|MO_NAME|MO_ARITY|MO_PARAMETERS|MO_SOURCE_LOCATION|MO_SUPER_METHOD|MO_CLONE|MO_DUP|MO_INSPECT|MO_TO_S|2431966415|416126566|2428715011){return true;}if m.unbound{if matches!(h,MO_BIND|MO_BIND_CALL){return true;}}else if matches!(h,MO_RECEIVER|MO_UNBIND|MO_CALL|H_INDEX_GET|MO_TO_PROC|MO_LL|MO_RR){return true;}}
    #[cfg(op_method_object)] if h==MO_METHOD{return true;}

    #[cfg(any(op_method_list_methods,op_method_list_private_methods,op_method_list_protected_methods,op_method_list_public_methods,op_method_list_singleton_methods,op_method_list_instance_methods,op_method_list_private_instance_methods,op_method_list_protected_instance_methods,op_method_list_public_instance_methods))] if method_list_enabled(h){if let Some((instance,_))=method_list_kind(h){if !instance||is_user_class(v)||is_user_sclass(v)||is_native(v){return true;}}}
    #[cfg(any(op_local_variables,op_module_nesting))] if ({#[cfg(op_local_variables)]{h==3250162034}#[cfg(not(op_local_variables))]{false}} || {#[cfg(op_module_nesting)]{v==v_native(6012)&&h==4257841101}#[cfg(not(op_module_nesting))]{false}}){return true;}
    #[cfg(op_define_singleton)] if h==3964204940{return true;}
    #[cfg(op_singleton_query)] if h==892786729{return true;}
    #[cfg(op_global_list)] if h==3336193172{return true;}
    #[cfg(any(op_module_constants,op_module_included_modules))] if is_user_class(v)&&(
        {#[cfg(op_module_constants)]{h==2914248034}#[cfg(not(op_module_constants))]{false}} ||
        {#[cfg(op_module_included_modules)]{h==139087111}#[cfg(not(op_module_included_modules))]{false}}
    ){return true;}
    #[cfg(any(op_cv_defined,op_cv_get,op_cv_set,op_cv_list,op_cv_remove))] if is_user_class(v)&&(
        {#[cfg(op_cv_defined)]{h==2039371807}#[cfg(not(op_cv_defined))]{false}} ||
        {#[cfg(op_cv_get)]{h==4202148527}#[cfg(not(op_cv_get))]{false}} ||
        {#[cfg(op_cv_set)]{h==2358292923}#[cfg(not(op_cv_set))]{false}} ||
        {#[cfg(op_cv_list)]{h==2619791337}#[cfg(not(op_cv_list))]{false}} ||
        {#[cfg(op_cv_remove)]{h==3755878567}#[cfg(not(op_cv_remove))]{false}}
    ){return true;}
    #[cfg(any(op_instance_variable_get,op_instance_variable_set,op_instance_variable_defined,op_instance_variables))] if ivar_reflection_enabled(h){return true;}
    #[cfg(op_instance_exec)] if matches!(h,3291384602|3330729133){return true;}
    #[cfg(op_sprintf)] if (is_str(v)&&h==537692064)||matches!(h,1893913417|3114108242){return true;}
    #[cfg(any(op_proc_lambda_query,op_proc_to_proc,op_proc_call_alias,op_proc_inspect))] if is_closure(v)&&(
        {#[cfg(op_proc_lambda_query)]{h==3398578767}#[cfg(not(op_proc_lambda_query))]{false}} ||
        {#[cfg(op_proc_to_proc)]{h==1672610821}#[cfg(not(op_proc_to_proc))]{false}} ||
        {#[cfg(op_proc_call_alias)]{matches!(h,595054838|1821831854)}#[cfg(not(op_proc_call_alias))]{false}} ||
        {#[cfg(op_proc_inspect)]{matches!(h,211395095|H_TO_S)}#[cfg(not(op_proc_inspect))]{false}}
    ){return true;}
    #[cfg(op_proc_parameters)] if is_closure(v)&&h==1218784985{return true;}
    #[cfg(any(chiburu_core_228,chiburu_core_232,chiburu_core_234))] if is_closure(v)&&(
        {#[cfg(chiburu_core_228)]{h==2235724788}#[cfg(not(chiburu_core_228))]{false}} ||
        {#[cfg(chiburu_core_232)]{h==2516001605}#[cfg(not(chiburu_core_232))]{false}} ||
        {#[cfg(chiburu_core_234)]{h==335308493}#[cfg(not(chiburu_core_234))]{false}}
    ){return true;}
    #[cfg(any(chiburu_core_218,chiburu_core_219,chiburu_core_220,chiburu_core_221,chiburu_core_222))] if
        ({#[cfg(chiburu_core_218)]{h==2868333218}#[cfg(not(chiburu_core_218))]{false}} ||
         v==V_NIL && (
          {#[cfg(chiburu_core_219)]{h==619415872}#[cfg(not(chiburu_core_219))]{false}} ||
          {#[cfg(chiburu_core_220)]{h==770414443}#[cfg(not(chiburu_core_220))]{false}} ||
          {#[cfg(chiburu_core_221)]{h==753636824}#[cfg(not(chiburu_core_221))]{false}} ||
          {#[cfg(chiburu_core_222)]{h==736859205}#[cfg(not(chiburu_core_222))]{false}}
         )){return true;}
    if (is_array(v)||is_hash(v)||is_range(v))&&enum_ext_core(h).is_some(){return true;}
    #[cfg(op_hash_deconstruct)] if is_hash(v)&&h==HASH_DECONSTRUCT{return true;}
    #[cfg(any(op_numeric_lt,op_numeric_le,op_numeric_gt,op_numeric_ge))] if (is_int(v)||is_float(v)) && (
        {#[cfg(op_numeric_lt)]{h==957132539}#[cfg(not(op_numeric_lt))]{false}} ||
        {#[cfg(op_numeric_le)]{h==2499223986}#[cfg(not(op_numeric_le))]{false}} ||
        {#[cfg(op_numeric_gt)]{h==990687777}#[cfg(not(op_numeric_gt))]{false}} ||
        {#[cfg(op_numeric_ge)]{h==284975636}#[cfg(not(op_numeric_ge))]{false}}
    ){return true;}
    #[cfg(any(op_numeric_div,op_integer_zero,op_float_zero,op_integer_nonzero,op_float_nonzero,op_numeric_pow,op_numeric_gcd,op_numeric_lcm,op_numeric_ceildiv,op_numeric_even,op_numeric_odd,op_numeric_digits,op_numeric_sqrt,op_numeric_bit_length))] if numeric_ext_supports(v,h){return true;}
    #[cfg(op_type_instance_of)] if h==2659429135{return true;}
    if is_array(v)&&array_ext_core(h).is_some(){return true;}
    if is_hash(v)&&hash_ext_core(h).is_some(){return true;}
    if is_str(v)&&string_ext_core(h).is_some(){return true;}
    #[cfg(any(op_string_swapcase,op_string_swapcase_bang,op_string_casecmp,op_string_count_pattern,op_string_delete,op_string_delete_bang,op_string_squeeze,op_string_squeeze_bang,op_string_tr,op_string_tr_bang,op_string_tr_s,op_string_tr_s_bang,op_string_succ,op_string_succ_bang,op_string_dump,op_string_nextchar,op_string_decimal))] if is_str(v)&&string_native_ext_method(h){return true;}
    #[cfg(op_enumerable)] if is_array(v)&&matches!(h,151693739|2901030523|1740784714|2642354096|2614720443|4124019837|2704835779|558918661|2509913260|2163036624|713507632|2399039025|8884370|1868071667|3015168490|3083595508|2212675508|3641267209|2234829510|3146786769){return true;}
    #[cfg(any(op_integer_and,op_integer_or,op_integer_xor))] if matches!(v,V_TRUE|V_FALSE|V_NIL)&&(
        {#[cfg(op_integer_and)]{h==H_AND}#[cfg(not(op_integer_and))]{false}} ||
        {#[cfg(op_integer_or)]{h==H_OR}#[cfg(not(op_integer_or))]{false}} ||
        {#[cfg(op_integer_xor)]{h==H_XOR}#[cfg(not(op_integer_xor))]{false}}
    ){return true;}
    #[cfg(any(op_module_const_defined,op_module_method_defined))] if (is_user_class(v)||v==v_native(N_OBJECT_CLASS)||(is_native(v)&&native_id(v)>=N_REFLECT_BASE&&native_id(v)<N_REFLECT_BASE+20))&&(
        {#[cfg(op_module_const_defined)]{h==2601917851}#[cfg(not(op_module_const_defined))]{false}} ||
        {#[cfg(op_module_method_defined)]{h==1643837071}#[cfg(not(op_module_method_defined))]{false}}
    ){return true;}
    #[cfg(op_compare)] if h==218746724 {if is_int(v)||is_str(v)||(v!=V_TRUE&&symbol_hash_value(v).is_some()){return true;}#[cfg(op_float)] if is_float(v){return true;}}
    #[cfg(op_hash_replace)] if is_hash(v)&&hash_replace_method(h){return true;}
    #[cfg(any(op_array_get,op_array_set,op_array_initialize,op_array_initialize_copy,op_array_eql,op_array_cmp,op_array_hash,op_array_freeze,op_array_frozen))] if is_array(v)&&array_split_method(h){return true;}
    #[cfg(any(op_string_set,op_string_byteslice,op_string_bytesplice,op_string_freeze,op_string_frozen,op_string_inspect))] if is_str(v)&&string_access_method(h){return true;}
    #[cfg(op_string_hash)] if is_str(v)&&h==3469047761{return true;}
    #[cfg(any(op_string_hash,op_string_scan_index,op_string_scan_rindex,chiburu_core_31,chiburu_core_32,chiburu_core_33))] if is_str(v)&&string_scan_public_method(h){return true;}
    #[cfg(op_array_hash)] if h==3469047761&&(is_int(v)||is_float(v)||matches!(v,V_NIL|V_TRUE|V_FALSE)||symbol_hash_value(v).is_some()){return true;}
    if is_int(v)&&h==2428715011{return true;}
    #[cfg(op_encoding_literal)] if h==1910285976{return true;}
    if matches!(h,902031794|909359796){return true;}if h==2235359088||h==H_CLASS||h==H_RESPOND||h==H_NIL_Q{return true;}
    if h==2431966415 && matches!(v,V_TRUE|V_FALSE|V_NIL){return true;}
    #[cfg(op_extend)] if h==H_EXTEND&&is_user_object(v){return true;}
    #[cfg(op_public_send)] if matches!(h,H_PUBLIC_SEND|951658451|1919010991){return true;}
    #[cfg(op_loop)] if h==H_LOOP&&(v==V_SELF||is_user_object(v)){return true;}
    #[cfg(op_message)] if exc_class(v)!=0 && (h==H_MESSAGE||h==H_TO_S){return true;}
    if (is_str(v) && canonical_string_method(h)==H_TO_S) ||
       (matches!(h,H_TO_S|211395095) &&
        (is_int(v)||is_user_object(v)||is_user_class(v)||v==V_SELF||v==V_NIL||v==V_TRUE||v==V_FALSE||symbol_hash_value(v).is_some()||
         (is_native(v)&&(native_id(v)==N_OBJECT_CLASS||(native_id(v)>=N_REFLECT_BASE&&native_id(v)<N_REFLECT_BASE+20))))) {return true;}
    if h==H_NEW && (is_user_class(v)||(is_native(v)&&native_id(v)==N_OBJECT_CLASS)){return true;}
    if (is_str(v)||is_array(v)||is_hash(v))&&(h==HASH_LENGTH||h==HASH_SIZE){return true;}
    if is_str(v)&&matches!(h,HASH_BYTESIZE|H_PLUS){return true;}
    #[cfg(op_string_index)] if is_str(v)&&canonical_string_method(h)==H_INDEX_GET{return true;}
    #[cfg(op_string_to_i)] if is_str(v)&&h==H_BASIC_TO_I{return true;}
    #[cfg(op_split)] if is_str(v)&&h==H_SPLIT{return true;}
    #[cfg(op_integer_negate)] if is_int(v)&&h==H_NEGATE{return true;}
    #[cfg(op_integer_positive)] if is_int(v)&&h==H_POSITIVE{return true;}
    #[cfg(op_integer_bit)] if is_int(v)&&h==H_INDEX_GET{return true;}
    #[cfg(all(op_float,op_float_negate))] if is_float(v)&&h==H_NEGATE{return true;}
    #[cfg(all(op_float,op_float_positive))] if is_float(v)&&h==H_POSITIVE{return true;}
    #[cfg(op_array_pack)] if is_array(v)&&h==1666399712{return true;}
    #[cfg(op_string_unpack)] if is_str(v)&&h==830357043{return true;}
    #[cfg(op_string_unpack1)] if is_str(v)&&h==3954941222{return true;}
    #[cfg(op_integer_inspect)] if is_int(v)&&h==H_INSPECT{return true;}
    #[cfg(op_nil_inspect)] if v==V_NIL&&h==H_INSPECT{return true;}
    #[cfg(op_bool_inspect)] if matches!(v,V_TRUE|V_FALSE)&&h==H_INSPECT{return true;}
    #[cfg(op_symbol_inspect)] if v!=V_TRUE && symbol_hash_value(v).is_some() && h==H_INSPECT{return true;}
    #[cfg(op_attr)] if is_user_class(v)&&matches!(h,H_ATTR_READER|H_ATTR_WRITER|H_ATTR_ACCESSOR){return true;}
    #[cfg(any(op_array_copy,op_array_query,op_array_flatten_bang,op_array_equal,op_array_concat))] if is_array(v)&&array_extra_method(h){return true;}
    #[cfg(any(chiburu_core_52,op_hash_key_query))] if is_hash(v)&&canonical_hash_method(h)==759847593{return true;}
    #[cfg(any(op_hash_to_h,op_hash_clear,op_hash_copy,op_hash_key,op_hash_values,op_hash_merge_fallback,op_hash_flatten_fallback))] if is_hash(v)&&hash_extra_method(h){return true;}
    #[cfg(all(op_hash,op_iteration))] if is_hash(v)&&canonical_hash_method(h)==H_EACH{return true;}
    #[cfg(op_hash_class)] if v==v_native(6005)&&hash_class_method(h){return true;}
    #[cfg(op_hash_keys)] if is_hash(v)&&h==H_KEYS{return true;}
    #[cfg(any(op_array_at,op_array_clear,op_array_delete_at,op_array_first,op_array_last,op_array_pop,op_array_shift,op_array_unshift))] if is_array(v)&&array_extra_method(h){return true;}
    #[cfg(op_array)] if is_array(v)&&(canonical_array_method(h)==H_INDEX_GET||canonical_array_method(h)==H_PUSH_METHOD||h==HASH_PUSH){return true;}
    #[cfg(op_hash)] if is_hash(v)&&h==H_INDEX_GET{return true;}
    #[cfg(op_string_repeat)] if is_str(v)&&h==H_STR_REPEAT{return true;}
    #[cfg(op_integer_chr)] if is_int(v)&&h==H_CHR{return true;}
    #[cfg(op_clamp)] if h==H_CLAMP {if is_int(v)||is_str(v)||(v!=V_TRUE&&symbol_hash_value(v).is_some()){return true;}#[cfg(op_float)] if is_float(v){return true;}}
    #[cfg(op_array_and)] if is_array(v)&&h==H_ARY_AND{return true;}
    #[cfg(op_array_or)] if is_array(v)&&h==H_ARY_OR{return true;}
    #[cfg(op_array_uniq_bang)] if is_array(v)&&h==H_ARY_UNIQ_SELF{return true;}
    #[cfg(op_encoding_query)] if is_str(v)&&h==ENCODING_HASH{return true;}
    #[cfg(op_encoding_force)] if is_str(v)&&h==FORCE_ENCODING_HASH{return true;}
    #[cfg(op_encoding_valid)] if is_str(v)&&h==VALID_ENCODING_HASH{return true;}
    #[cfg(any(op_string_start_with,op_string_end_with,op_string_include))] if is_str(v)&&string_query_method(h){return true;}
    #[cfg(any(op_string_b,op_string_dup))] if is_str(v)&&string_copy_method(h){return true;}
    #[cfg(any(op_string_bytes,op_string_chars))] if is_str(v)&&string_parts_method(h){return true;}
    #[cfg(op_string_parse)] if is_str(v)&&string_parse_method(h){return true;}
    #[cfg(any(op_string_upcase,op_string_downcase,op_string_upcase_bang,op_string_downcase_bang))] if is_str(v)&&string_case_method(h){return true;}
    #[cfg(any(op_string_append,op_string_clear,op_string_setbyte,op_string_slice_bang,op_string_lstrip_bang,op_string_rstrip_bang,op_string_strip_bang))] if is_str(v)&&string_mutate_method(h){return true;}
    #[cfg(op_intern)] if (is_str(v)&&canonical_string_method(h)==H_INTERN)||((v!=V_TRUE&&symbol_hash_value(v).is_some())&&matches!(h,H_TO_SYM|H_INTERN)){return true;}
    #[cfg(op_string_new)] if v==v_native(6002)&&h==H_NEW{return true;}
    #[cfg(any(op_array_min,op_array_max,op_array_minmax))] if is_array(v) && (
        {#[cfg(op_array_min)]{h==H_ARY_MIN}#[cfg(not(op_array_min))]{false}} ||
        {#[cfg(op_array_max)]{h==H_ARY_MAX}#[cfg(not(op_array_max))]{false}} ||
        {#[cfg(op_array_minmax)]{h==H_ARY_MINMAX}#[cfg(not(op_array_minmax))]{false}}
    ){return true;}
    #[cfg(op_count)] if is_array(v)&&h==H_COUNT{return true;}
    #[cfg(op_find)] if is_array(v)&&h==H_FIND{return true;}
    #[cfg(op_float_finite)] if is_float(v)&&h==H_FLOAT_FINITE_Q{return true;}
    #[cfg(op_float_infinite)] if is_float(v)&&h==H_FLOAT_INFINITE_Q{return true;}
    #[cfg(op_float_nan)] if is_float(v)&&h==H_FLOAT_NAN_Q{return true;}
    #[cfg(any(op_numeric_ceil,op_numeric_floor,op_numeric_round,op_numeric_truncate,op_numeric_next,op_numeric_succ,op_numeric_radix,op_numeric_quo,op_numeric_divmod,op_numeric_mod,chiburu_core_64))] if numeric_supports(v,h){return true;}
    #[cfg(any(chiburu_core_63,chiburu_core_64))] if (is_int(v)||is_float(v))&&(
        {#[cfg(chiburu_core_64)]{h==3343129103}#[cfg(not(chiburu_core_64))]{false}} ||
        {#[cfg(chiburu_core_63)]{is_int(v)&&h==797823401}#[cfg(not(chiburu_core_63))]{false}}
    ){return true;}
    #[cfg(op_integer_pow)] if (is_int(v)||is_float(v))&&h==H_POWER{return true;}
    #[cfg(op_reduce)] if is_array(v)&&h==H_REDUCE{return true;}
    #[cfg(op_symbol_all_symbols)] if v==v_native(6003)&&h==1831510226{return true;}
    #[cfg(op_symbol_length)] if v!=V_TRUE&&symbol_hash_value(v).is_some()&&matches!(h,HASH_LENGTH|HASH_SIZE){return true;}
    #[cfg(op_symbol_empty)] if v!=V_TRUE&&symbol_hash_value(v).is_some()&&h==H_EMPTY_Q{return true;}
    #[cfg(any(chiburu_core_279,chiburu_core_280,chiburu_core_281,chiburu_core_282,chiburu_core_283))] if v!=V_TRUE&&symbol_hash_value(v).is_some()&&(
        (cfg!(chiburu_core_279)&&h==4026674147) ||
        (cfg!(chiburu_core_280)&&h==3558484193) ||
        (cfg!(chiburu_core_281)&&h==3056763724) ||
        (cfg!(chiburu_core_282)&&h==2454262403) ||
        (cfg!(chiburu_core_283)&&h==84442612)
    ){return true;}
    #[cfg(any(chiburu_core_268,chiburu_core_270,chiburu_core_271,chiburu_core_273,chiburu_core_275,chiburu_core_276,chiburu_core_278))] if is_range(v)&&(
        {#[cfg(chiburu_core_268)]{h==1216469057}#[cfg(not(chiburu_core_268))]{false}} ||
        {#[cfg(chiburu_core_270)]{h==1675745305}#[cfg(not(chiburu_core_270))]{false}} ||
        {#[cfg(chiburu_core_271)]{h==3381609815}#[cfg(not(chiburu_core_271))]{false}} ||
        {#[cfg(chiburu_core_273)]{h==3617776409}#[cfg(not(chiburu_core_273))]{false}} ||
        {#[cfg(chiburu_core_275)]{h==3485366445}#[cfg(not(chiburu_core_275))]{false}} ||
        {#[cfg(chiburu_core_276)]{h==1012922005}#[cfg(not(chiburu_core_276))]{false}} ||
        {#[cfg(chiburu_core_278)]{h==597743964}#[cfg(not(chiburu_core_278))]{false}}
    ){return true;}
    #[cfg(any(op_range_eq,op_range_eql))] if is_range(v)&&(
        {#[cfg(op_range_eq)]{h==2431966415}#[cfg(not(op_range_eq))]{false}} ||
        {#[cfg(op_range_eql)]{h==416126566}#[cfg(not(op_range_eql))]{false}}
    ){return true;}
    #[cfg(op_range_hash)] if is_range(v)&&h==3469047761{return true;}
    #[cfg(any(op_range_dup,op_range_clone))] if is_range(v)&&(
        {#[cfg(op_range_dup)]{h==3543200294}#[cfg(not(op_range_dup))]{false}} ||
        {#[cfg(op_range_clone)]{h==730356610}#[cfg(not(op_range_clone))]{false}}
    ){return true;}
    #[cfg(any(op_range_to_s,op_range_inspect))] if is_range(v)&&(
        {#[cfg(op_range_to_s)]{h==H_TO_S}#[cfg(not(op_range_to_s))]{false}} ||
        {#[cfg(op_range_inspect)]{h==211395095}#[cfg(not(op_range_inspect))]{false}}
    ){return true;}
    #[cfg(any(op_range_first,op_range_last))] if is_range(v)&&(
        {#[cfg(op_range_first)]{h==1216469057}#[cfg(not(op_range_first))]{false}} ||
        {#[cfg(op_range_last)]{h==1675745305}#[cfg(not(op_range_last))]{false}}
    ){return true;}
    #[cfg(op_hash_to_a)] if is_hash(v)&&h==619415872{return true;}
    #[cfg(op_range_to_a)] if is_range(v)&&h==619415872{return true;}
    #[cfg(op_range_begin)] if is_range(v)&&h==H_RANGE_BEGIN{return true;}
    #[cfg(op_range_end)] if is_range(v)&&h==H_RANGE_END{return true;}
    #[cfg(op_range_exclude_end)] if is_range(v)&&h==H_RANGE_EXCLUDE{return true;}
    #[cfg(op_range_include)] if is_range(v)&&h==H_RANGE_INCLUDE{return true;}
    #[cfg(op_range_member)] if is_range(v)&&h==H_RANGE_MEMBER{return true;}
    #[cfg(op_range_case_equal)] if is_range(v)&&h==H_RANGE_CASE{return true;}
    #[cfg(all(op_range,op_iteration))] if is_range(v)&&matches!(h,H_EACH|H_MAP|H_SUM){return true;}
    #[cfg(op_string)] if is_str(v)&&h==H_UPCASE{return true;}
    #[cfg(any(op_string_ord,op_string_lstrip,op_string_rstrip,op_string_strip))] if is_str(v) && (
        {#[cfg(op_string_ord)]{h==H_STR_ORD}#[cfg(not(op_string_ord))]{false}} ||
        {#[cfg(op_string_lstrip)]{h==H_STR_LSTRIP}#[cfg(not(op_string_lstrip))]{false}} ||
        {#[cfg(op_string_rstrip)]{h==H_STR_RSTRIP}#[cfg(not(op_string_rstrip))]{false}} ||
        {#[cfg(op_string_strip)]{h==H_STR_STRIP}#[cfg(not(op_string_strip))]{false}}
    ){return true;}
    #[cfg(op_string_getbyte)] if is_str(v)&&h==H_STR_GETBYTE{return true;}
    #[cfg(op_array_join)] if is_array(v)&&h==H_JOIN{return true;}
    #[cfg(op_array_text)] if is_array(v)&&matches!(h,H_TO_S|H_INSPECT){return true;}
    #[cfg(op_hash_text)] if is_hash(v)&&matches!(h,H_TO_S|H_INSPECT){return true;}
    #[cfg(op_array_repeat)] if is_array(v)&&h==789356349{return true;}
    #[cfg(op_float_text)] if is_float(v)&&matches!(h,H_TO_S|211395095){return true;}
    #[cfg(op_iteration)] if (is_array(v)&&(h==H_EACH||h==H_MAP||h==H_SUM))||(is_int(v)&&h==H_TIMES){return true;}
    #[cfg(all(op_integer_mod,not(op_numeric_mod)))] if is_int(v)&&h==H_MOD{return true;}
    #[cfg(any(op_integer_and,op_integer_or,op_integer_xor,op_integer_not))] if is_int(v)&&(
        {#[cfg(op_integer_and)]{h==H_AND}#[cfg(not(op_integer_and))]{false}} ||
        {#[cfg(op_integer_or)]{h==H_OR}#[cfg(not(op_integer_or))]{false}} ||
        {#[cfg(op_integer_xor)]{h==H_XOR}#[cfg(not(op_integer_xor))]{false}} ||
        {#[cfg(op_integer_not)]{h==H_NOT}#[cfg(not(op_integer_not))]{false}}
    ){return true;}
    #[cfg(any(op_integer_lshift,op_integer_rshift))] if is_int(v)&&(
        {#[cfg(op_integer_lshift)]{h==H_LSHIFT}#[cfg(not(op_integer_lshift))]{false}} ||
        {#[cfg(op_integer_rshift)]{h==H_RSHIFT}#[cfg(not(op_integer_rshift))]{false}}
    ){return true;}
    #[cfg(any(op_basic_to_i,op_integer_abs))] if is_int(v)&&(
        {#[cfg(op_basic_to_i)]{h==H_BASIC_TO_I}#[cfg(not(op_basic_to_i))]{false}} ||
        {#[cfg(op_integer_abs)]{h==H_ABS}#[cfg(not(op_integer_abs))]{false}}
    ){return true;}
    #[cfg(op_integer_to_f)] if is_int(v)&&h==H_TO_F{return true;}
    #[cfg(all(op_float_to_i,op_float))] if is_float(v)&&h==H_BASIC_TO_I{return true;}
    #[cfg(all(op_float_to_f,op_float))] if is_float(v)&&h==H_TO_F{return true;}
    false
}

#[cfg(op_message)] fn exception_default(class:u64,used:&mut usize)->Option<Value>{arena_put_lit(match class{100=>b"StandardError",101=>b"ArgumentError",102=>b"NoMatchingPatternError",104=>b"NoMethodError",105=>b"NameError",106=>b"TypeError",107=>b"Exception",108=>b"IndexError",109=>b"RangeError",110=>b"FrozenError",111=>b"KeyError",113=>b"LocalJumpError",114=>b"FloatDomainError",115=>b"ScriptError",116=>b"SyntaxError",117=>b"RegexpError",118=>b"ZeroDivisionError",119=>b"NotImplementedError",120=>b"UncaughtThrowError",121=>b"StopIteration",_=>b"RuntimeError"},used)}
#[cfg(op_message)] fn argument_error_text(given:usize,min:usize,max:usize,used:&mut usize)->Option<Value>{
    let mut out=arena_put_lit(b"wrong number of arguments (given ",used)?;
    let count=int_to_str(given as i64,used)?;let sep=arena_put_lit(b", expected ",used)?;let low=int_to_str(min as i64,used)?;
    for part in [count,sep,low]{out=str_concat(out,part,used)?;}
    if max==255{let suffix=arena_put_lit(b"+",used)?;out=str_concat(out,suffix,used)?;}
    else if min!=max{let dots=arena_put_lit(b"..",used)?;let high=int_to_str(max as i64,used)?;out=str_concat(out,dots,used)?;out=str_concat(out,high,used)?;}
    let end=arena_put_lit(b")",used)?;str_concat(out,end,used)
}
#[cfg(op_message)] fn exception_new(class:u64,message:Value,messages:&mut[Value;32],count:&mut usize)->Option<Value>{if *count>=32{return None;}let i=*count;*count+=1;messages[i]=message;Some(v_native(N_MESSAGE_BASE+(class-100)*32+i as u64))}

// Match state follows Ruby method scopes; captured blocks retain the defining slot.
#[cfg(op_regexp_backref)]
fn backref_env(depth:usize,block:&[bool;MAX_FRAMES],own:&[u16;MAX_FRAMES],up:&[u16;MAX_FRAMES],roots:&[usize;MAX_ENVS])->Option<usize>{
 let e=if block[depth]{up[depth]}else{own[depth]};
 if e==NO_ENV{None}else{Some(roots[e as usize])}
}

fn execute(len: usize, ireps: &[Irep; MAX_IREPS], ni: usize) -> i64 {
    #[cfg(op_proc_subclass)] unsafe{PROC_CLASSES=[0;MAX_ENVS];}
    #[cfg(op_intern)] unsafe {DYNAMIC_SYMBOL_COUNT=0;}
    #[cfg(op_globals)] let mut global_keys=[0u32;32];
    #[cfg(op_globals)] let mut global_vals=[V_NIL;32];
    #[cfg(op_globals)] let mut global_count=0usize;
    #[cfg(op_range)] let mut ranges=[RangeObj{begin:V_NIL,end:V_NIL,exclude:false};MAX_RANGES];
    #[cfg(op_range)] let mut range_count=0usize;
    #[cfg(op_message)] let mut exception_messages=[V_NIL;32];
    #[cfg(op_exception_details)] let mut exception_names=[V_NIL;32];
    #[cfg(op_exception_details)] let mut exception_args=[V_NIL;32];
    #[cfg(op_exception_backtrace)] let mut exception_raised=[false;32];
    #[cfg(op_exception_details)] let mut exception_defaulted=[false;32];
    #[cfg(op_exception_details)] let mut next_exception_name=V_NIL;
    #[cfg(op_exception_details)] let mut next_exception_args=V_NIL;
    #[cfg(op_message)] let mut exception_count=0usize;
    let mut regs = [V_NIL; MAX_REGS * MAX_FRAMES];
    #[cfg(op_method_visibility_state)] let mut visibility_values=[0u8;MAX_ENVS];
    #[cfg(op_method_visibility_state)] let mut visibility_count=1usize;
    #[cfg(all(op_method_visibility_state,op_instance_exec))] let mut top_exec_visibility=usize::MAX;
    #[cfg(op_method_visibility_state)] let mut frame_visibility=[0usize;MAX_FRAMES];
    #[cfg(op_method_visibility_state)] let mut env_visibility=[0usize;MAX_ENVS];
    #[cfg(op_method_visibility_state)] let mut env_target=[V_CLASS;MAX_ENVS];
    #[cfg(op_regexp_backref)] let mut backref_frames=[V_NIL;MAX_FRAMES];
    #[cfg(op_regexp_backref)] let mut backref_blocks=[false;MAX_FRAMES];
    #[cfg(op_regexp_backref)] let mut backref_roots=[0usize;MAX_ENVS];
    #[cfg(op_regexp_backref)] let mut backref_values=[V_NIL;MAX_ENVS];
    let mut frame_irep = [0 as IrepId; MAX_FRAMES];
    let mut frame_pc = [0u32; MAX_FRAMES];
    let mut frame_ret = [0u8; MAX_FRAMES];
    #[cfg(op_kernel_hooks)] let mut frame_return_filter=[0u8;MAX_FRAMES];
    let mut frame_argc = [0u8; MAX_FRAMES];
    #[cfg(op_super)] let mut frame_orig_args = [V_NIL; MAX_REGS * MAX_FRAMES];
    #[cfg(op_keywords)] let mut frame_kw_count = [0u8; MAX_FRAMES];
    #[cfg(op_keywords)] let mut frame_kw_keys = [0u32; MAX_FRAMES * MAX_KEYWORDS];
    #[cfg(op_keywords)] let mut frame_kw_vals = [V_NIL; MAX_FRAMES * MAX_KEYWORDS];
    #[cfg(op_keywords)] let mut frame_kw_used = [0u8; MAX_FRAMES];
    #[cfg(op_keywords)] let mut frame_kw_declared_count = [0u8; MAX_FRAMES];
    #[cfg(op_keywords)] let mut frame_kw_declared = [0u32; MAX_FRAMES * MAX_KEYWORDS];
    #[cfg(op_keywords)] let mut frame_kwrest_reg = [255u8; MAX_FRAMES];
    #[cfg(op_keywords)] let mut frame_kw_declared_total = [0u8; MAX_FRAMES];
    let mut frame_target = [V_CLASS; MAX_FRAMES];
    #[cfg(op_object)] let mut irep_scopes=[0 as ClassKey;MAX_IREPS];
    #[cfg(op_lexical_reflect_state)] let mut lexical_owners=[V_NIL;MAX_IREPS];
    #[cfg(op_lexical_reflect_state)] let mut lexical_boundaries=[false;MAX_IREPS];
    #[cfg(op_const_store)] let mut constants=[EMPTY_CONSTANT;32];
    #[cfg(op_const_store)] let mut constant_count=0usize;
    #[cfg(op_object)] let mut frame_new_result = [V_NIL; MAX_FRAMES];
    #[cfg(op_object)] let mut frame_method_class = [0 as ClassKey; MAX_FRAMES];
    #[cfg(op_object)] let mut frame_method_hash = [0u32; MAX_FRAMES];
    #[cfg(op_mixin)] let mut frame_lookup_class = [0 as ClassKey; MAX_FRAMES];
    #[cfg(op_closure)] let mut frame_upenv = [NO_ENV; MAX_FRAMES];
    #[cfg(op_closure)] let mut frame_own_env = [NO_ENV; MAX_FRAMES];
    #[cfg(op_closure)] let mut frame_proc = [V_NIL; MAX_FRAMES];
    #[cfg(op_closure)] let mut frame_token = [0u16; MAX_FRAMES];
    #[cfg(op_instance_exec)] let mut frame_native_block = [false; MAX_FRAMES];
    #[cfg(op_closure)] let mut next_frame_token = 2u16;
    #[cfg(op_blkpush)] let mut frame_block = [V_NIL; MAX_FRAMES];
    #[cfg(op_kernel_blocks)] let mut frame_block_query=[false;MAX_FRAMES];
    #[cfg(op_kernel_blocks)] let mut env_block_query=[false;MAX_ENVS];
    #[cfg(op_closure)] let mut env_values = [V_NIL; MAX_ENVS * MAX_REGS];
    #[cfg(op_closure)] let mut env_parent = [NO_ENV; MAX_ENVS];
    #[cfg(op_closure)] let mut env_count = 0usize;
    #[cfg(op_exception)] let mut pending_exc = V_NIL;
    #[cfg(op_exception)] let mut pending_unwind = false;
    #[cfg(op_exception)] let mut pending_unwind_owner = 0usize;
    #[cfg(op_exception)] let mut pending_unwind_value = V_NIL;
    #[cfg(op_exception)] let mut pending_unwind_final = UNWIND_OUTSIDE;
    #[cfg(op_exception)] let mut pending_unwind_ret = 0u8;
    #[cfg(all(op_exception,op_inherited,op_dynamic_class))] let mut pending_class_completion=false;
    let mut methods = [EMPTY_METHOD; MAX_METHODS];
    let mut method_count = 0usize;
    #[cfg(op_object)] let mut user_classes = [EMPTY_USER_CLASS; MAX_CLASSES];
    #[cfg(op_object)] let mut user_class_count = 0usize;
    #[cfg(op_object)] let mut user_objects = [EMPTY_USER_OBJECT; MAX_OBJECTS];
    #[cfg(op_object)] let mut user_object_count = 0usize;
    #[cfg(op_object)] let mut ivars = [EMPTY_IVAR; MAX_IVARS];
    #[cfg(op_object)] let mut ivar_count = 0usize;
    #[cfg(op_host_bridge)] unsafe {
        user_classes=HOST_CLASSES;user_class_count=HOST_CLASS_COUNT;
        for i in 0..HOST_METHOD_COUNT{let h=HOST_METHODS[i];let mut m=EMPTY_METHOD;m.hash=h.hash;m.class=h.owner;m.irep=IREP_HOST;
            #[cfg(op_alias)] {m.origin_class=h.owner;m.origin_hash=h.hash;}
            methods[method_count]=m;method_count+=1;
        }
    }
    #[cfg(op_struct)] let struct_base={
        if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}
        let i=user_class_count;user_class_count+=1;user_classes[i]=EMPTY_USER_CLASS;
        user_classes[i].hash=H_STRUCT;i
    };
    #[cfg(op_time)] {let ci=match class_get_or_add(&mut user_classes,&mut user_class_count,3756319748,0,false,0){Some(i)=>i,None=>return ERR_BASE+118};unsafe{TIME_CLASS=v_user_class(ci);}}
    #[cfg(op_set)] include!("set_init.rs");
    #[cfg(op_enumerator)] include!("enumerator_init.rs");
    #[cfg(op_data)] let data_base=include!("data_init.rs");
    #[cfg(op_struct)] let mut struct_inspecting=[false;MAX_OBJECTS];
    let mut arena_used_now = 0usize;
    #[cfg(any(op_encoding_class,op_encoding_query))] let encoding_values=include!("encoding_values.rs");
    #[cfg(op_encoding_class)] include!("encoding_init.rs");
    #[cfg(op_float)] let mut floats = [0.0f64; MAX_FLOATS];
    #[cfg(op_float)] let mut float_count = 0usize;
    #[cfg(op_float_constants)] let mut float_constants=[usize::MAX;3];
    #[cfg(op_uzumibi)]
    let mut rng_state = 1u32;
    #[cfg(op_uzumibi)]
    {
        unsafe {
            *arena_ptr().add(0)=b'm'; *arena_ptr().add(1)=b'r'; *arena_ptr().add(2)=b'u'; *arena_ptr().add(3)=b'b'; *arena_ptr().add(4)=b'y';
            *arena_ptr().add(5)=b'3'; *arena_ptr().add(6)=b'.'; *arena_ptr().add(7)=b'3'; *arena_ptr().add(8)=b'.'; *arena_ptr().add(9)=b'0';
        }
        arena_used_now=10;
    }
    #[cfg(any(op_method_list_methods,op_method_list_private_methods,op_method_list_protected_methods,op_method_list_public_methods,op_method_list_singleton_methods,op_method_list_instance_methods,op_method_list_private_instance_methods,op_method_list_protected_instance_methods,op_method_list_public_instance_methods))] {
        if !arena_reserve(METHOD_NAME_BASE,METHOD_NAME_BYTES.len()){return ERR_BASE+50;}
        unsafe{core::ptr::copy_nonoverlapping(METHOD_NAME_BYTES.as_ptr(),arena_ptr().add(METHOD_NAME_BASE),METHOD_NAME_BYTES.len());}
        arena_used_now=METHOD_NAME_BASE+METHOD_NAME_BYTES.len();
    }
    #[cfg(op_array)]
    let mut array_objs = ArrayObjects::new(EMPTY_ARRAY,MAX_ARRAYS);
    #[cfg(op_array)]
    let mut array_obj_count = 0usize;
    #[cfg(op_array)]
    let mut array_elems = ArrayValues::new(V_NIL,ARRAY_ELEMS);
    #[cfg(op_array)]
    let mut array_elem_used = 0usize;
    #[cfg(op_hash)]
    let mut hash_objs = HashObjects::new(EMPTY_HASH,MAX_HASHES);
    #[cfg(op_hash)]
    let mut hash_obj_count = 0usize;
    #[cfg(op_hash)]
    let mut hash_elems = HashValues::new(V_NIL,HASH_ELEMS);
    #[cfg(op_hash)]
    let mut hash_elem_used = 0usize;
    #[cfg(op_block)]
    let mut routes = [EMPTY_ROUTE; MAX_ROUTES];
    #[cfg(op_block)]
    let mut routes_used = 0usize;
    #[cfg(op_block)]
    let mut response_status_now = 0i32;
    #[cfg(op_block)]
    let mut response_headers = V_NIL;
    #[cfg(op_block)]
    let mut response_body = V_NIL;
    #[cfg(op_block)]
    let mut dispatched = false;
    let mut depth = 0usize;
    frame_irep[0] = 0; frame_target[0]=V_CLASS;
    #[cfg(op_closure)] { frame_token[0]=1; frame_proc[0]=V_NIL; }
    reg_set(&mut regs, 0, 0, V_SELF);

    #[cfg(op_enum_external)] let enum_contexts=unsafe {
        let pointer=core::ptr::addr_of_mut!(ENUM_CONTEXTS).cast::<EnumContext>();
        for i in 0..MAX_ENUM_CONTEXTS+1 {pointer.add(i).write(EMPTY_ENUM_CONTEXT);}
        &mut *pointer.cast::<[EnumContext;MAX_ENUM_CONTEXTS+1]>()
    };
    #[cfg(op_enum_external)] let mut enum_current=0usize;

    'vm: loop {
        #[cfg(op_regexp_backref)] macro_rules! backref_get {($d:expr)=>{{let d=$d;backref_env(d,&backref_blocks,&frame_own_env,&frame_upenv,&backref_roots).map(|e|backref_values[e]).unwrap_or(backref_frames[d])}};}
        #[cfg(op_regexp_backref)] macro_rules! backref_set {($d:expr,$v:expr)=>{{let d=$d;let v=$v;if let Some(e)=backref_env(d,&backref_blocks,&frame_own_env,&frame_upenv,&backref_roots){backref_values[e]=v;}else{backref_frames[d]=v;}}};}
        #[cfg(op_string_mut)] unsafe {if STRING_FAILED{return ERR_BASE+279;}}
        let ii = frame_irep[depth] as usize;
        if ii >= ni { return ERR_BASE + 20; }
        let ir = irep_get(ireps, ii);
        let mut pc = frame_pc[depth] as usize;
        let ilen = ir.ilen as usize;
        if pc >= ilen { return ERR_BASE + 21; }
        let code = ir.code as usize;
        let op_pc = pc;
    #[cfg(op_message)] macro_rules! raise_vm {
        ($class:expr,$message:expr,$error:expr) => {{
            let message=$message;pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;}
            pending_exc=match exception_new($class,message,&mut exception_messages,&mut exception_count){Some(v)=>v,None=>return ERR_BASE+274};
            #[cfg(op_exception_details)] {let i=((native_id(pending_exc)-N_MESSAGE_BASE)%32) as usize;exception_names[i]=next_exception_name;exception_args[i]=next_exception_args;next_exception_name=V_NIL;next_exception_args=V_NIL;}
            #[cfg(op_exception_backtrace)] {let i=((native_id(pending_exc)-N_MESSAGE_BASE)%32) as usize;exception_raised[i]=true;}
            unsafe{LAST_ERROR_CLASS=$class as u32;LAST_ERROR_MESSAGE=message;}
            let mut d=depth;let mut pos=op_pc;let mut found=None;
            loop{let hir=irep_get(ireps,frame_irep[d] as usize);if let Some(t)=catch_target(hir,pos){found=Some((d,t));break;}if d==0{break;}d-=1;pos=(frame_pc[d] as usize).saturating_sub(1);}
            if let Some((d,t))=found{depth=d;frame_pc[d]=t as u32;continue 'vm;}return ERR_BASE+$error;
        }};
    }

        #[cfg(all(op_object,op_closure))] macro_rules! invoke_ruby {
            ($method:expr,$receiver:expr,$args:expr,$dest:expr,$resume:expr)=>{invoke_ruby!($method,$receiver,$args,$dest,$resume,0);};
            ($method:expr,$receiver:expr,$args:expr,$dest:expr,$resume:expr,$filter:expr)=>{{
                let method=$method;let receiver=$receiver;let args:&[Value]=$args;let dest=$dest;let resume=$resume;
                #[cfg(op_attr)] if method.irep>=IREP_ATTR_WRITE{let v=match attr_call(method,receiver,args.len(),0,args.first().copied().unwrap_or(V_NIL),&mut ivars,&mut ivar_count){Ok(v)=>v,Err(e)=>return e};reg_set(&mut regs,depth,dest,v);frame_pc[depth]=resume as u32;continue 'vm;}
                if depth+1>=MAX_FRAMES{return ERR_BASE+27;}
                if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                frame_pc[depth]=resume as u32;let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;}next_frame_token=advance_frame_token(next_frame_token);
                #[cfg(op_kernel_hooks)]{frame_return_filter[nd]=$filter;}
                frame_proc[nd]=if is_closure(method.body){closure_set_strict(method.body,true)}else{V_NIL};#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;}frame_upenv[nd]=if is_closure(method.body){closure_env(method.body) as u16}else{NO_ENV};frame_own_env[nd]=NO_ENV;
                frame_irep[nd]=method.irep;frame_pc[nd]=0;frame_ret[nd]=dest as u8;frame_argc[nd]=args.len() as u8;frame_target[nd]=frame_target[depth];frame_new_result[nd]=V_NIL;frame_method_class[nd]=method_origin_class(method);frame_method_hash[nd]=method_origin_hash(method);
                #[cfg(op_mixin)]{frame_lookup_class[nd]=if is_user_class(receiver){singleton_key_from_index(user_class_index(receiver))}else if is_user_object(receiver){let c=user_objects[user_object_index(receiver)].class;if c==NO_CLASS{0}else{c+1}}else{collection_class(receiver)};}
                #[cfg(op_blkpush)]{frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;}}#[cfg(op_keywords)]{frame_kw_count[nd]=0;frame_kw_used[nd]=0;frame_kw_declared_count[nd]=0;frame_kwrest_reg[nd]=255;frame_kw_declared_total[nd]=0;}
                reg_set(&mut regs,nd,0,receiver);for i in 0..args.len(){reg_set(&mut regs,nd,i+1,args[i]);#[cfg(op_super)]orig_arg_set(&mut frame_orig_args,nd,i,args[i]);}depth=nd;continue 'vm;
            }};
        }
        macro_rules! string_result {
            ($result:expr) => {{match $result {Ok(v)=>v,Err(e)=>{
                #[cfg(op_message)] {let class=match e-ERR_BASE {268|270=>106,28|269=>101,286=>108,287|267=>109,288=>110,289=>111,278=>105,290=>114,291=>103,_=>0};
                    if class!=0 {let message=exception_default(class,&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(class,message,e-ERR_BASE);}}
                return e;
            }}}};
        }
        macro_rules! raise_arity {
            ($given:expr,$min:expr,$max:expr) => {{
                #[cfg(op_message)] {let message=argument_error_text($given,$min,$max,&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,message,28);}
                return ERR_BASE+28;
            }};
        }
        #[cfg(op_inherited)] macro_rules! call_inherited {
            ($class:expr,$dest:expr,$resume:expr) => {{
                let created=$class;let dest=$dest;let resume=$resume;
                let parent=user_classes[user_class_index(created)].parent;
                if parent!=0 {
                    let receiver=v_user_class((parent-1) as usize);
                    if let Some(method)=receiver_method(receiver,H_INHERITED,&methods,method_count,&user_objects,&user_classes) {
                        #[cfg(op_attr)] if method.irep>=IREP_ATTR_WRITE {if let Err(e)=attr_call(method,receiver,1,0,created,&mut ivars,&mut ivar_count){return e;}frame_pc[depth]=resume as u32;reg_set(&mut regs,depth,dest,created);continue;}
                        if method.irep>=IREP_UNDEF{return ERR_BASE+26;}
                        if depth+1>=MAX_FRAMES{return ERR_BASE+27;}
                        if frame_own_env[depth]!=NO_ENV{let caller=irep_get(ireps,frame_irep[depth] as usize);env_sync_from_frame(&regs,depth,caller.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                        frame_pc[depth]=resume as u32;let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}
                        frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;}next_frame_token=advance_frame_token(next_frame_token);frame_proc[nd]=V_NIL;#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;}
                        frame_irep[nd]=method.irep;frame_pc[nd]=0;frame_ret[nd]=dest as u8;frame_argc[nd]=1;
                        frame_target[nd]=receiver;frame_new_result[nd]=created;frame_method_class[nd]=method_origin_class(method);frame_method_hash[nd]=method_origin_hash(method);
                        frame_lookup_class[nd]=singleton_key_from_index((parent-1) as usize);frame_upenv[nd]=NO_ENV;frame_own_env[nd]=NO_ENV;frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;}
                        #[cfg(op_keywords)]{frame_kw_count[nd]=0;frame_kw_used[nd]=0;frame_kw_declared_count[nd]=0;frame_kwrest_reg[nd]=255;frame_kw_declared_total[nd]=0;}
                        reg_set(&mut regs,nd,0,receiver);reg_set(&mut regs,nd,1,created);
                        #[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,0,created);
                        depth=nd;continue;
                    }
                }
            }};
        }
        #[cfg(op_probe_stats)] unsafe{LAST_ARRAY_ELEMS=array_elem_used as u32;LAST_ARRAY_OBJECTS=array_obj_count as u32;}
        let raw_op = byte(code + pc); pc += 1;
        let op = normalize_opcode(raw_op);
        #[cfg(op_micro_array)] let op=if op==36&&is_array(reg_get(&regs,depth,byte(code+pc) as usize)){214}else{op};
        #[cfg(op_dynamic_class)] let op=if matches!(op,57|58)&&is_closure(frame_proc[depth])&&closure_strict(frame_proc[depth])&&is_user_class(frame_new_result[depth]){56}else{op};
        // Explicit return in an ordinary method has no Proc home to unwind.
        // Reuse RETURN so ensure, initializer results, and top-level values agree.
        #[cfg(op_return_blk)] let op=if op==57 && frame_proc[depth]==V_NIL{56}else{op};

        #[cfg(all(op_object,op_send))] let op=if matches!(op,35|36|66){
            let a=byte(code+pc) as usize;let v=reg_get(&regs,depth,a);let h=if op==35{H_INDEX_GET}else if op==36{H_INDEX_SET}else{H_ARY_EQ};
            if {#[cfg(op_struct)]{struct_class(v,&user_objects,&user_classes).is_some()}#[cfg(not(op_struct))]{false}} || (op==66&&is_array(v)&&{#[cfg(any(chiburu_core_57,chiburu_core_58))]{array_ruby_equality(v,&array_objs,&array_elems)}#[cfg(not(any(chiburu_core_57,chiburu_core_58)))]{false}})||(is_hash(v)&&((op==35&&cfg!(chiburu_core_35))||(op==36&&cfg!(chiburu_core_51))||(op==66&&cfg!(chiburu_core_53))))||(op==35&&(is_user_class(v)||{#[cfg(op_closure)]{is_closure(v)}#[cfg(not(op_closure))]{false}}))||((is_user_object(v)||collection_class(v)!=0)&&receiver_method(v,h,&methods,method_count,&user_objects,&user_classes).is_some()){if op==35{213}else if op==36{214}else{215}}else if cfg!(chiburu_core_112)&&op==35&&v==v_native(6005){213}else{op}
        }else{op};

        #[cfg(op_method_object)] let op=if matches!(op,35|66)&&is_method_object(reg_get(&regs,depth,byte(code+pc) as usize)){if op==35{213}else{215}}else{op};
        #[cfg(chiburu_core_78)] let op=if op==62&&is_array(reg_get(&regs,depth,byte(code+pc) as usize)){220}else{op};
        // Comparison opcodes must use Ruby lookup for user-defined operators.
        #[cfg(all(op_object,op_send))] let op=if matches!(op,67|68|69|70){
            let a=byte(code+pc) as usize;let v=reg_get(&regs,depth,a);
            let h=match op{67=>957132539,68=>2499223986,69=>990687777,_=>284975636};
            let class_compare=match op{
                67=>cfg!(op_class_lt),68=>cfg!(op_class_le),69=>cfg!(op_class_gt),70=>cfg!(op_class_ge),_=>false
            };
            if (class_compare&&{#[cfg(any(op_class_lt,op_class_le,op_class_gt,op_class_ge))]{class_ext_receiver(v)}#[cfg(not(any(op_class_lt,op_class_le,op_class_gt,op_class_ge)))]{false}}) || (is_hash(v)&&hash_ext_core(h).is_some()) || ((is_user_object(v)||collection_class(v)!=0)&&receiver_method(v,h,&methods,method_count,&user_objects,&user_classes).is_some()){op+149}else{op}
        }else{op};

        match op {
            #[cfg(op_range)]
            89 | 90 => { // RITE0400 RANGE_INC / RANGE_EXC B
                let a=byte(code+pc) as usize;pc+=1;
                let begin=reg_get(&regs,depth,a);let end=reg_get(&regs,depth,a+1);
                if let Some(i)=(0..range_count).find(|&i|ranges[i].begin==begin && ranges[i].end==end && ranges[i].exclude==(op==90)){reg_set(&mut regs,depth,a,v_native(N_RANGE_BASE+i as u64));frame_pc[depth]=pc as u32;continue;}
                if range_count>=MAX_RANGES{return ERR_BASE+265;}
                let mut numeric=is_int(begin)&&is_int(end);
                #[cfg(op_float)] {numeric=(is_int(begin)||is_float(begin))&&(is_int(end)||is_float(end));}
                if begin!=V_NIL && end!=V_NIL && !numeric && range_cmp(begin,end,#[cfg(op_float)] &floats).is_none(){return ERR_BASE+266;}
                ranges[range_count]=RangeObj{begin,end,exclude:op==90};reg_set(&mut regs,depth,a,v_native(N_RANGE_BASE+range_count as u64));range_count+=1;
            }
            #[cfg(op_nop)]
            0 => {} // NOP
            #[cfg(op_move)]
            1 => { // MOVE BB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2;
                let v=reg_get(&regs, depth, b); reg_set(&mut regs, depth, a, v);
            }
            #[cfg(op_float)]
            2 => { // LOADL BB -- distinguish integer and Float pool entries
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2;
                let (typ,raw)=match pool_number(ir,b,len){Some(x)=>x,None=>return ERR_BASE+253};
                if typ==1 || typ==3 {
                    let n=raw as i64;if n<INT_MIN_VALUE || n>INT_MAX_VALUE{string_result!(Err::<Value,i64>(ERR_BASE+267));}
                    reg_set(&mut regs,depth,a,v_int(n));
                } else {
                    let fi=if let Some(i)=(0..float_count).find(|&i|floats[i].to_bits()==raw){i}else{if float_count>=MAX_FLOATS{return ERR_BASE+254;}let i=float_count;float_count+=1;floats[i]=f64::from_bits(raw);i};reg_set(&mut regs,depth,a,v_float(fi));
                }
            }
            #[cfg(op_loadi)]
            3 => { // LOADI BB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as i64; pc+=2;
                reg_set(&mut regs, depth, a, v_int(b));
            }
            #[cfg(op_loadineg)]
            4 => { // LOADINEG BB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as i64; pc+=2;
                reg_set(&mut regs, depth, a, v_int(-b));
            }
            #[cfg(op_load_small)]
            5 => { let a=byte(code+pc) as usize; pc+=1; reg_set(&mut regs, depth, a, v_int(-1)); }
            #[cfg(op_load_small)]
            6..=13 => {
                let a=byte(code+pc) as usize; pc+=1;
                reg_set(&mut regs, depth, a, v_int((op - 6) as i64));
            }
            #[cfg(op_loadi16)]
            14 => { // LOADI16 BS
                let a=byte(code+pc) as usize; let b=be16(code+pc+1) as i16 as i64; pc+=3;
                reg_set(&mut regs, depth, a, v_int(b));
            }
            #[cfg(op_loadi32)]
            15 => { // LOADI32 BSS
                let a=byte(code+pc) as usize;
                let hi=be16(code+pc+1) as u32; let lo=be16(code+pc+3) as u32; pc+=5;
                reg_set(&mut regs, depth, a, v_int(((hi<<16)|lo) as i32 as i64));
            }
            #[cfg(op_loadsym)]
            16 => { // LOADSYM BB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2;
                let h=match sym_hash(ir,b,len){Some(x)=>x,None=>return ERR_BASE+47};
                reg_set(&mut regs,depth,a,v_symbol(h));
            }
            #[cfg(op_special)]
            17 => { let a=byte(code+pc) as usize; pc+=1; reg_set(&mut regs, depth, a, V_NIL); }
            #[cfg(op_special)]
            18 => { let a=byte(code+pc) as usize; pc+=1; let v=reg_get(&regs, depth, 0); reg_set(&mut regs, depth, a, v); }
            #[cfg(op_special)]
            19 => { let a=byte(code+pc) as usize; pc+=1; reg_set(&mut regs, depth, a, V_TRUE); }
            #[cfg(op_special)]
            20 => { let a=byte(code+pc) as usize; pc+=1; reg_set(&mut regs, depth, a, V_FALSE); }
            #[cfg(op_globals)]
            21 | 22 => { // GETGV/SETGV: per-execution table shared by all frames
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let h=match sym_hash(ir,si,len){Some(v)=>v,None=>return ERR_BASE+255};
                #[cfg(op_regexp_backref)] if h==1404838967{
                    if op==21{reg_set(&mut regs,depth,a,backref_get!(depth));}else{
                      let value=reg_get(&regs,depth,a);
                      let mut valid=value==V_NIL;
                      if is_user_object(value){let ci=user_objects[user_object_index(value)].class;let mut class=if ci==NO_CLASS{0}else{ci as usize+1};for _ in 0..user_class_count{if class==0||class>user_class_count{break;}let c=user_classes[class-1];if c.hash==3569410230{valid=true;break;}class=c.parent as usize;}}
                      if !valid{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                      backref_set!(depth,value);
                    }
                    frame_pc[depth]=pc as u32;continue;
                }
                let found=(0..global_count).find(|&i|global_keys[i]==h);
                if op==21 { reg_set(&mut regs,depth,a,found.map(|i|global_vals[i]).unwrap_or(V_NIL)); }
                else {
                    let i=if let Some(i)=found {i} else {if global_count==32{return ERR_BASE+256;} let i=global_count; global_count+=1; global_keys[i]=h;i};
                    global_vals[i]=reg_get(&regs,depth,a);
                }
            }
            #[cfg(op_const_store)]
            30 | 32 => {
                let a=byte(code+pc) as usize;let si=byte(code+pc+1) as usize;pc+=2;
                let h=match sym_hash(ir,si,len){Some(h)=>h,None=>return ERR_BASE+48};
                let scope=if op==30{irep_scopes[ii]}else{let owner=reg_get(&regs,depth,a+1);if is_user_class(owner){(user_class_index(owner)+1) as ClassKey}else if owner==v_native(N_OBJECT_CLASS){0}else{return ERR_BASE+268;}};
                let value=reg_get(&regs,depth,a);if is_user_class(value){let c=&mut user_classes[user_class_index(value)];if c.hash==0{c.hash=h;c.namespace=scope;}}
                if !constant_set(&mut constants,&mut constant_count,scope,h,value){return ERR_BASE+282;}
            }
            #[cfg(op_const)]
            29 => { // GETCONST BB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+48};
                let mut found=None;
                #[cfg(op_object)] {
                    let mut scope=irep_scopes[ii];
                    loop {
                        #[cfg(op_const_store)] {found=constant_get(&constants,constant_count,scope,h);}
                        if found.is_none(){found=class_find(&user_classes,user_class_count,h,scope).map(v_user_class);}
                        if found.is_some()||scope==0{break;}scope=user_classes[(scope-1) as usize].namespace;
                    }
                }
                #[cfg(all(op_const_store,op_mixin,op_sclass))] if found.is_none(){
                    let target=frame_target[depth];let key=if is_user_sclass(target){singleton_key_from_index(user_sclass_index(target))}else{irep_scopes[ii]};let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=build_lookup_chain(&user_classes,key,&mut chain).unwrap_or(0);
                    for &raw in &chain[..n]{let scope=raw&!SINGLETON_FLAG;found=constant_get(&constants,constant_count,scope,h).or_else(||class_find(&user_classes,user_class_count,h,scope).map(v_user_class));if found.is_some(){break;}}
                }
                #[cfg(op_enumerable)] if found.is_none() && h==2267647635 {found=class_get_or_add(&mut user_classes,&mut user_class_count,h,0,true,0).map(v_user_class);}
                #[cfg(op_comparable)] if found.is_none() && h==3886320809 {
                    let ci=match class_get_or_add(&mut user_classes,&mut user_class_count,h,0,true,0){Some(i)=>i,None=>return ERR_BASE+118};
                    let base=ni-ITER_IREPS.len();
                    for (index,mh) in [957132539,2499223986,2431966415,990687777,284975636,4071981808].iter().enumerate(){
                        if !method_define(&mut methods,&mut method_count,(ci+1) as ClassKey,*mh,base+core_index(68+index)){return ERR_BASE+36;}
                    }
                    #[cfg(op_clamp)] if !method_define(&mut methods,&mut method_count,(ci+1) as ClassKey,H_CLAMP,base+core_index(284)){return ERR_BASE+36;}
                    found=Some(v_user_class(ci));
                }
                let value=found.unwrap_or_else(||const_value(h));
                if found.is_none()&&value==V_NIL {
                    #[cfg(op_message)] {let message=arena_put_lit(b"uninitialized constant",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,message,284);}
                    #[cfg(not(op_message))] {return ERR_BASE+284;}
                }
                reg_set(&mut regs,depth,a,value);
            }
            #[cfg(op_const)]
            31 => { // GETMCNST BB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+49};
                let recv=reg_get(&regs,depth,a);
                #[cfg(all(op_object,op_mixin))] if is_user_class(recv)||recv==v_native(N_OBJECT_CLASS){
                    let scope=if is_user_class(recv){(user_class_index(recv)+1) as ClassKey}else{0};let mut found=None;
                    let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=match build_lookup_chain(&user_classes,scope,&mut chain){Some(n)=>n,None=>return ERR_BASE+130};
                    for &key in &chain[..n]{
                        #[cfg(op_const_store)] {found=constant_get(&constants,constant_count,key,h);}
                        if found.is_none(){found=class_find(&user_classes,user_class_count,h,key).map(v_user_class);}
                        if found.is_some(){break;}
                    }
                    let value=match found{Some(v)=>v,None=>{#[cfg(op_message)]{let message=arena_put_lit(b"uninitialized constant",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,message,284);}return ERR_BASE+284;}};
                    reg_set(&mut regs,depth,a,value);frame_pc[depth]=pc as u32;continue;
                }
                #[cfg(op_float_constants)] if recv==v_native(6001) {
                    let k=match h {H_FLOAT_INF=>Some(0),H_FLOAT_NAN=>Some(1),H_FLOAT_EPS=>Some(2),_=>None};
                    if let Some(k)=k {
                        let mut fi=float_constants[k];
                        if fi==usize::MAX {
                            if float_count>=MAX_FLOATS{return ERR_BASE+254;}
                            fi=float_count;float_count+=1;float_constants[k]=fi;
                            floats[fi]=match k {0=>f64::INFINITY,1=>f64::NAN,_=>f64::EPSILON};
                        }
                        reg_set(&mut regs,depth,a,v_float(fi));frame_pc[depth]=pc as u32;continue;
                    }
                }
                reg_set(&mut regs,depth,a,member_const(recv,h));
            }
            #[cfg(op_class_vars)]
            27 | 28 => { // GETCV / SETCV BB, resolved from the lexical definition scope.
                let a=byte(code+pc) as usize;let si=byte(code+pc+1) as usize;pc+=2;
                let hash=match sym_hash(ir,si,len){Some(h)=>h,None=>return ERR_BASE+111};
                let scope=irep_scopes[ii];let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];
                let count=match build_lookup_chain(&user_classes,scope,&mut chain){Some(n)=>n,None=>return ERR_BASE+130};
                let owner_for=|key:ClassKey|if key==0{MAX_OBJECTS+MAX_CLASSES+MAX_HASHES}else{MAX_OBJECTS+key as usize-1};
                let mut found=None;
                for key in &chain[..count]{
                    let owner=owner_for(*key);
                    for i in 0..ivar_count{if ivars[i].obj as usize==owner && ivars[i].hash==hash{found=Some((i,*key));break;}}
                    // mruby reads the last matching ancestor but writes the first.
                    if op==28 && found.is_some(){break;}
                }
                if op==27{
                    let value=match found{Some((i,_))=>ivars[i].value,None=>{
                        let mut message=arena_put_lit(b"uninitialized class variable ",&mut arena_used_now).unwrap_or(V_NIL);
                        if let Some(name)=symbol_name_by_hash(ireps,ni,hash,len){message=str_concat(message,name,&mut arena_used_now).unwrap_or(message);}
                        raise_vm!(105,message,285);
                    }};
                    reg_set(&mut regs,depth,a,value);
                }else{
                    let key=found.map(|(_,key)|key).unwrap_or(scope);
                    if key!=0 && user_classes[(key-1) as usize].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    if !iv_set(owner_for(key),hash,reg_get(&regs,depth,a),&mut ivars,&mut ivar_count){return ERR_BASE+114;}
                }
            }
            #[cfg(op_object)]
            25 => { // GETIV BB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let selfv=reg_get(&regs,depth,0);let owner=match iv_owner(selfv){Some(o)=>o,None=>return ERR_BASE+711};
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+111};
                reg_set(&mut regs,depth,a,iv_get(owner,h,&ivars,ivar_count));
            }
            #[cfg(op_object)]
            26 => { // SETIV BB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let selfv=reg_get(&regs,depth,0);let owner=match iv_owner(selfv){Some(o)=>o,None=>return ERR_BASE+112};
                #[cfg(op_data)] if data_class(selfv,&user_objects,&user_classes).is_some(){let message=arena_put_lit(b"cannot set instance variable",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,message,28);}
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+113};
                if !iv_set(owner,h,reg_get(&regs,depth,a),&mut ivars,&mut ivar_count) { return ERR_BASE+114; }
            }
            #[cfg(op_upvar)]
            33 => { // GETUPVAR BBB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; let c=byte(code+pc+2) as usize; pc+=3;
                #[cfg(op_closure)] { let e=match env_at(frame_upenv[depth],c,&env_parent){Some(x)=>x,None=>return ERR_BASE+91}; reg_set(&mut regs,depth,a,env_values[e*MAX_REGS+b]); }
                #[cfg(not(op_closure))] { return ERR_BASE+91; }
            }
            #[cfg(op_upvar)]
            34 => { // SETUPVAR BBB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; let c=byte(code+pc+2) as usize; pc+=3;
                #[cfg(op_closure)] { let e=match env_at(frame_upenv[depth],c,&env_parent){Some(x)=>x,None=>return ERR_BASE+92}; env_values[e*MAX_REGS+b]=reg_get(&regs,depth,a); }
                #[cfg(not(op_closure))] { return ERR_BASE+92; }
            }
            #[cfg(op_jmpuw)]
            41 => { // JMPUW S: leave protected regions, running their ensure handlers.
                let raw=be16(code+pc);pc+=2;
                let destination=match jmp_pc(pc,raw,ilen){Some(x)=>x,None=>return ERR_BASE+23};
                if let Some(target)=jump_ensure_target(ir,op_pc,destination){pending_exc=v_jump(destination);pc=target;}
                else {pc=destination;}
            }
            #[cfg(op_exception)]
            42 => { let a=byte(code+pc) as usize; pc+=1; reg_set(&mut regs,depth,a,pending_exc); pending_exc=V_NIL; }
            #[cfg(op_exception)]
            43 => { let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2; let ex=reg_get(&regs,depth,a); let kl=reg_get(&regs,depth,b); let ok=rescue_match(ex,kl); reg_set(&mut regs,depth,b,v_bool(ok)); }
            #[cfg(op_exception)]
            44 => { // RAISEIF B; V_UNWIND resumes a pending non-local control transfer after ensure
                let a=byte(code+pc) as usize; pc+=1; let x=reg_get(&regs,depth,a);
                if x!=V_NIL {
                    #[cfg(op_jmpuw)] if let Some(destination)=jump_destination(x) {
                        if destination>ilen{return ERR_BASE+23;}
                        if let Some(target)=jump_ensure_target(ir,op_pc,destination){pending_exc=x;frame_pc[depth]=target as u32;}
                        else {pending_exc=V_NIL;frame_pc[depth]=destination as u32;}
                        continue;
                    }
                    if x==V_UNWIND && pending_unwind {
                        #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                        if let Some((d,t))=unwind_ensure_target(ireps,&frame_irep,&frame_pc,depth,pending_unwind_final,op_pc) {
                            pending_exc=V_UNWIND; pending_unwind_owner=d; depth=d; frame_pc[d]=t as u32; continue;
                        }
                        let ret=pending_unwind_value; let fd=pending_unwind_final; let rr=pending_unwind_ret as usize;
                        #[cfg(all(op_inherited,op_dynamic_class))] let class_completed=pending_class_completion;
                        pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=V_NIL;
                        if fd==UNWIND_OUTSIDE {
                            unsafe { LAST_ARENA_USED=arena_used_now as u32; }
                            #[cfg(op_array)] unsafe { LAST_ARRAY_ELEMS=array_elem_used as u32; LAST_ARRAY_OBJECTS=array_obj_count as u32; }
                            #[cfg(op_string)] unsafe { LAST_RESULT=ret; }
                            if is_int(ret){return as_int(ret);} if ret==V_TRUE{return 1;} if ret==V_FALSE||ret==V_NIL{return 0;}
                            #[cfg(op_string)] if is_str(ret){return 0;}
                            #[cfg(op_float)] if is_float(ret){let fi=float_index(ret);if fi>=float_count{return ERR_BASE+254;}unsafe{LAST_FLOAT_BITS=floats[fi].to_bits();}return 0;}
                            return ERR_BASE+29;
                        }
                        depth=fd as usize;
                        #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV { let pir=irep_get(ireps,frame_irep[depth] as usize); env_sync_to_frame(&mut regs,depth,pir.nregs as usize,frame_own_env[depth] as usize,&env_values); }
                        reg_set(&mut regs,depth,rr,ret);
                        #[cfg(all(op_inherited,op_dynamic_class))] if class_completed{call_inherited!(ret,rr,frame_pc[depth] as usize);}
                        continue;
                    }
                    pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=x;
                    let mut d=depth; let mut pos=op_pc; let mut found=None;
                    loop { let hir=irep_get(ireps,frame_irep[d] as usize); if let Some(t)=catch_target(hir,pos){found=Some((d,t));break;} if d==0{break;} d-=1; pos=(frame_pc[d] as usize).saturating_sub(1); }
                    if let Some((d,t))=found {depth=d;frame_pc[d]=t as u32;continue;} #[cfg(op_message)] unsafe{LAST_ERROR_CLASS=exc_class(pending_exc) as u32;LAST_ERROR_MESSAGE=if native_id(pending_exc)>=N_MESSAGE_BASE{exception_messages[((native_id(pending_exc)-N_MESSAGE_BASE)%32) as usize]}else{V_NIL};} return ERR_BASE+93;
                }
            }
            #[cfg(op_lambda)]
            86 => {
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2; let child=match child_index(ireps,ni,ii,b){Some(x)=>x,None=>return ERR_BASE+94};
                #[cfg(op_object)] {irep_scopes[child]=irep_scopes[ii];}
                #[cfg(op_closure)] { let e=if frame_own_env[depth]!=NO_ENV {frame_own_env[depth] as usize} else {let ne=match env_alloc(&regs,depth,ir.nregs as usize,frame_upenv[depth],&mut env_values,&mut env_parent,&mut env_count){Some(x)=>x,None=>return ERR_BASE+95};#[cfg(op_regexp_backref)]{let root=backref_env(depth,&backref_blocks,&frame_own_env,&frame_upenv,&backref_roots);backref_roots[ne]=root.unwrap_or(ne);if root.is_none(){backref_values[ne]=backref_frames[depth];}}frame_own_env[depth]=ne as u16;#[cfg(op_kernel_blocks)]{env_block_query[ne]=frame_block_query[depth];}#[cfg(op_method_visibility_state)]{env_visibility[ne]=frame_visibility[depth];env_target[ne]=frame_target[depth];}ne}; reg_set(&mut regs,depth,a,v_closure(child,e,frame_token[depth],frame_token[depth],true,false)); }
                #[cfg(not(op_closure))] { reg_set(&mut regs,depth,a,v_proc(child)); }
            }
            #[cfg(op_array)]
            71 => { // ARRAY BB: dst/source register, count
                let a=byte(code+pc) as usize; let count=byte(code+pc+1) as usize; pc+=2;
                let v=match array_new(&regs,depth,a,count,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(x)=>x,None=>return ERR_BASE+45};
                reg_set(&mut regs,depth,a,v);
            }
            #[cfg(op_array)]
            72 => { // ARRAY2 BBB: dst, source, count
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; let count=byte(code+pc+2) as usize; pc+=3;
                let v=match array_new(&regs,depth,b,count,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(x)=>x,None=>return ERR_BASE+46};
                reg_set(&mut regs,depth,a,v);
            }
            #[cfg(op_arycat)]
            73 => { // ARYCAT B: append R[a+1] to R[a]
                let a=byte(code+pc) as usize; pc+=1; let dst=reg_get(&regs,depth,a); let mut src=reg_get(&regs,depth,a+1);
                // Splat copies an Array; appending must not modify the source.
                if is_array(src){
                    let o=arr_get(&array_objs,as_array(src));let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);
                    for i in 0..o.len as usize{values[i]=elem_get(&array_elems,o.start as usize+i);}
                    src=string_result!(array_from_values(&values[..o.len as usize],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                }else if src==V_NIL{
                    src=string_result!(array_from_values(&[],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                }else{
                    #[cfg(op_range)] if is_range(src){
                        src=string_result!(range_to_array(ranges[(native_id(src)-N_RANGE_BASE) as usize],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                    }
                    if !is_array(src){
                        #[cfg(all(op_case_splat,op_object,op_closure))] {
                            let index=ni-ITER_IREPS.len()+core_index(252);
                            let m=Method{#[cfg(op_method_visibility_state)] visibility:0,body:V_NIL,hash:0,irep:index as IrepId,class:0,#[cfg(op_attr)]attr_ivar:0,#[cfg(op_alias)]origin_hash:0,#[cfg(op_alias)]origin_class:0};
                            invoke_ruby!(m,src,&[],a+1,op_pc);
                        }
                        if !is_int(src)&&!is_str(src)&&src!=V_TRUE&&src!=V_FALSE&&symbol_hash_value(src).is_none(){return ERR_BASE+142;}
                        src=string_result!(array_from_values(&[src],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                    }
                }
                if dst==V_NIL { reg_set(&mut regs,depth,a,src); }
                else {
                    if !is_array(dst) { return ERR_BASE+143; }
                    let sh=as_array(src); if sh>=array_obj_count{return ERR_BASE+144;} let so=arr_get(&array_objs,sh); let mut k=0usize;
                    while k<so.len as usize { let x=elem_get(&array_elems,so.start as usize+k); if !array_push(dst,x,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+145;} k+=1; }
                    reg_set(&mut regs,depth,a,dst);
                }
            }
            #[cfg(op_intern_opcode)]
            79 => { // INTERN B
                let a=byte(code+pc) as usize;pc+=1;
                let symbol=string_result!(intern_value(reg_get(&regs,depth,a),ireps,ni,len));
                reg_set(&mut regs,depth,a,symbol);
            }
            #[cfg(op_pool_symbol)]
            80 => { // SYMBOL BB: intern a literal pool String
                let a=byte(code+pc) as usize;let b=byte(code+pc+1) as usize;pc+=2;
                let value=match pool_str(ir,b,len){Some(v)=>v,None=>return ERR_BASE+38};
                let symbol=string_result!(intern_value(value,ireps,ni,len));
                reg_set(&mut regs,depth,a,symbol);
            }
            #[cfg(op_arypush)]
            74 => { // ARYPUSH BB: append the following argument registers
                let a=byte(code+pc) as usize;let n=byte(code+pc+1) as usize;pc+=2;if a+n>=MAX_REGS{return ERR_BASE+28;}let v=reg_get(&regs,depth,a);if !is_array(v){return ERR_BASE+268;}
                for i in 0..n{if !array_push(v,reg_get(&regs,depth,a+1+i),&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}}
            }
            #[cfg(op_string)]
            81 => { // STRING BB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2;
                let v=match pool_str(ir,b,len){Some(x)=>x,None=>return ERR_BASE+38};
                reg_set(&mut regs,depth,a,v);
            }
            #[cfg(op_string)]
            82 => { // STRCAT B
                let a=byte(code+pc) as usize; pc+=1;
                let x=reg_get(&regs,depth,a); let y=reg_get(&regs,depth,a+1);
                #[cfg(all(op_object,op_closure))] if is_user_object(y)||receiver_method(y,H_TO_S,&methods,method_count,&user_objects,&user_classes).is_some(){
                    let mm=match receiver_method(y,H_TO_S,&methods,method_count,&user_objects,&user_classes){Some(m) if m.irep!=IREP_UNDEF=>m,_=>return ERR_BASE+50};
                    invoke_ruby!(mm,y,&[],a+1,pc-2);
                }
                if !is_str(x) { return ERR_BASE+50; }
                #[cfg(op_object)] let y=if is_user_class(y){match symbol_name_by_hash(ireps,ni,user_classes[user_class_index(y)].hash,len){Some(v)=>v,None=>return ERR_BASE+50}}else{y};
                #[cfg(op_range_to_s)] let y=if is_range(y){string_result!(range_text(ranges[(native_id(y)-N_RANGE_BASE) as usize],false,&floats,&mut arena_used_now))}else{y};
                #[cfg(op_float_text)] let y=if is_float(y){string_result!(float_text(floats[float_index(y)],&mut arena_used_now))}else{y};
                #[cfg(any(op_array_text,op_hash_text))] let y=if (cfg!(op_array_text)&&is_array(y))||(cfg!(op_hash_text)&&is_hash(y)){string_result!(collection_text(y,false,V_NIL,&array_objs,&array_elems,&hash_objs,&hash_elems,ireps,ni,len,#[cfg(op_float_text)] &floats,&mut arena_used_now))}else{y};
                let yy=if is_str(y) { y } else if matches!(y,V_TRUE|V_FALSE|V_NIL){match arena_put_lit(if y==V_TRUE{b"true"}else if y==V_FALSE{b"false"}else{b""},&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+50}} else if is_int(y) { match int_to_str_raw(as_int(y),&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+50} } else if y!=V_TRUE && symbol_hash_value(y).is_some() {match symbol_name_by_hash(ireps,ni,symbol_hash_value(y).unwrap(),len){Some(v)=>v,None=>return ERR_BASE+50}} else { return ERR_BASE+50; };
                let raw=match str_concat_raw(x,yy,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+51};
                #[cfg(op_string_mut)] let v=if x&STRING_HANDLE!=0 {unsafe{(&mut *core::ptr::addr_of_mut!(STRING_OBJECTS)).as_mut_ptr().add(((x>>3)&0x0fff_ffff) as usize).write(raw);}x}else{string_handle(raw)};
                #[cfg(not(op_string_mut))] let v=raw;
                reg_set(&mut regs,depth,a,v);
            }
            #[cfg(op_hash)]
            83 => { // HASH BB: b is pair count
                let a=byte(code+pc) as usize; let pairs=byte(code+pc+1) as usize; pc+=2;
                let v=match hash_new(&regs,depth,a,pairs,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52};
                reg_set(&mut regs,depth,a,v);
            }
            #[cfg(op_hashadd)]
            84 => { // HASHADD BB: append pairs in R[a+1]..R[a+2*b].
                let a=byte(code+pc) as usize;let pairs=byte(code+pc+1) as usize;pc+=2;
                let dst=reg_get(&regs,depth,a);
                if !is_hash(dst){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                if a+1+pairs*2>ir.nregs as usize||a+1+pairs*2>MAX_REGS{return ERR_BASE+107;}
                if pairs!=0{
                    let entries=match array_new(&regs,depth,a+1,pairs*2,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(v)=>v,None=>return ERR_BASE+45};
                    let index=ni-ITER_IREPS.len()+core_index(256);
                    let m=Method{#[cfg(op_method_visibility_state)]visibility:0,body:V_NIL,hash:0,irep:index as IrepId,class:0,#[cfg(op_attr)]attr_ivar:0,#[cfg(op_alias)]origin_hash:0,#[cfg(op_alias)]origin_class:0};
                    invoke_ruby!(m,dst,&[entries],a,pc);
                }
            }
            #[cfg(op_hashcat)]
            85 => { // HASHCAT B: R[a] << R[a+1]
                let a=byte(code+pc) as usize; pc+=1;
                let dst=reg_get(&regs,depth,a); let src=reg_get(&regs,depth,a+1);
                if !hash_concat(dst,src,&mut hash_objs,hash_obj_count,&mut hash_elems,&mut hash_elem_used) { return ERR_BASE+152; }
            }
            #[cfg(any(op_block,op_block_make))]
            87 => { // BLOCK BB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2;
                let child=match child_index(ireps,ni,ii,b){Some(x)=>x,None=>return ERR_BASE+53};
                #[cfg(op_object)] {irep_scopes[child]=irep_scopes[ii];}
                #[cfg(op_closure)] { let e=if frame_own_env[depth]!=NO_ENV {frame_own_env[depth] as usize} else {let ne=match env_alloc(&regs,depth,ir.nregs as usize,frame_upenv[depth],&mut env_values,&mut env_parent,&mut env_count){Some(x)=>x,None=>return ERR_BASE+98};#[cfg(op_regexp_backref)]{let root=backref_env(depth,&backref_blocks,&frame_own_env,&frame_upenv,&backref_roots);backref_roots[ne]=root.unwrap_or(ne);if root.is_none(){backref_values[ne]=backref_frames[depth];}}frame_own_env[depth]=ne as u16;#[cfg(op_kernel_blocks)]{env_block_query[ne]=frame_block_query[depth];}#[cfg(op_method_visibility_state)]{env_visibility[ne]=frame_visibility[depth];env_target[ne]=frame_target[depth];}ne}; reg_set(&mut regs,depth,a,v_closure(child,e,frame_token[depth],if is_closure(frame_proc[depth]) && !closure_strict(frame_proc[depth]) {closure_return_home(frame_proc[depth])}else{frame_token[depth]},false,false)); }
                #[cfg(not(op_closure))] { reg_set(&mut regs,depth,a,v_proc(child)); }
            }
            #[cfg(op_oclass)]
            91 => {let a=byte(code+pc) as usize;pc+=1;reg_set(&mut regs,depth,a,v_native(N_OBJECT_CLASS));}
            #[cfg(op_class)]
            92 => { // CLASS BB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+54};
                if h==H_APP && !cfg!(op_real_host) { reg_set(&mut regs,depth,a,v_native(N_APP_CLASS)); }
                else {
                    #[cfg(op_object)] {
                        let sv=reg_get(&regs,depth,a+1);                        let outer=reg_get(&regs,depth,a);
                        if outer!=V_NIL&&outer!=V_SELF&&outer!=v_native(N_OBJECT_CLASS)&&!is_user_class(outer)&&!is_user_sclass(outer){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        let ns=definition_namespace(outer,irep_scopes[ii]);
                        #[cfg(op_native_methods)] if ns==0&&sv==V_NIL{let builtin=reflect_const(h);if is_native(builtin)&&(6000..6009).contains(&native_id(builtin)){reg_set(&mut regs,depth,a,builtin);frame_pc[depth]=pc as u32;continue;}}
                        if sv!=V_NIL&&sv!=v_native(N_OBJECT_CLASS)&&!(is_native(sv)&&native_id(sv)>=6000&&native_id(sv)<=6010)&&!is_user_class(sv){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        if is_user_class(sv)&&user_classes[user_class_index(sv)].is_module!=0{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        #[cfg(op_const_store)] if let Some(v)=constant_get(&constants,constant_count,ns,h){if !is_user_class(v){string_result!(Err::<Value,i64>(ERR_BASE+268));}}
                        if let Some(old)=class_find(&user_classes,user_class_count,h,ns){let oldc=user_classes[old];
                            let requested=if is_user_class(sv){(user_class_index(sv)+1) as ClassKey}else{0};
                            let native=if is_native(sv)&&native_id(sv)>=6000&&native_id(sv)<=6010{(native_id(sv)-6000) as u8}else{0};
                            if oldc.is_module!=0||(sv!=V_NIL&&(oldc.parent!=requested||oldc.native_base!=native)){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        }

                        let parent=if is_user_class(sv) { (user_class_index(sv)+1) as ClassKey } else { 0 };
                        #[cfg(op_inherited)] let old_count=user_class_count;
                        let ci=match class_get_or_add(&mut user_classes,&mut user_class_count,h,parent,false,definition_namespace(reg_get(&regs,depth,a),irep_scopes[ii])){Some(x)=>x,None=>return ERR_BASE+55};
                        {user_classes[ci].native_base=if sv==v_native(6009){9}else if sv==v_native(6002){2}else if sv==v_native(6004){4}else if sv==v_native(6005){5}else if is_user_class(sv){user_classes[user_class_index(sv)].native_base}else{0};}
                        reg_set(&mut regs,depth,a,v_user_class(ci));
                        #[cfg(op_inherited)] if ci==old_count{call_inherited!(v_user_class(ci),a,pc);}
                    }
                    #[cfg(not(op_object))] { return ERR_BASE+55; }
                }
            }
            #[cfg(op_module)]
            93 => { // MODULE BB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+126};
                #[cfg(op_object)] {
                    let outer=reg_get(&regs,depth,a);if !(outer==V_NIL||outer==V_SELF||outer==V_CLASS||outer==v_native(N_OBJECT_CLASS)||is_user_class(outer)||is_user_sclass(outer)){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let ci=match class_get_or_add(&mut user_classes,&mut user_class_count,h,0,true,definition_namespace(reg_get(&regs,depth,a),irep_scopes[ii])){Some(x)=>x,None=>return ERR_BASE+127};
                    #[cfg(op_kernel_command)] if h==268012536&&user_classes[ci].namespace==0 {
                        let owner=(ci+1) as ClassKey;
                        if method_lookup_exact(&methods,method_count,owner,3842779839).is_none(){
                            let entry=ni-ITER_IREPS.len()+core_index(255);
                            if !method_define(&mut methods,&mut method_count,owner,3842779839,entry){return ERR_BASE+36;}
                        }
                    }
                    reg_set(&mut regs,depth,a,v_user_class(ci));
                }
                #[cfg(not(op_object))] { return ERR_BASE+128; }
            }
            #[cfg(op_exec)]
            94 => { // EXEC BB
                let a=byte(code+pc) as usize; let child_ord=byte(code+pc+1) as usize; pc+=2;
                let child=match child_index(ireps,ni,ii,child_ord){Some(x)=>x,None=>return ERR_BASE+56};
                if depth+1>=MAX_FRAMES { return ERR_BASE+57; }
                #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                frame_pc[depth]=pc as u32;
                let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;} #[cfg(op_closure)] { frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;} next_frame_token=advance_frame_token(next_frame_token); frame_proc[nd]=V_NIL;#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;} } frame_irep[nd]=child as IrepId; frame_pc[nd]=0; frame_ret[nd]=a as u8; frame_argc[nd]=0;
                #[cfg(op_lexical_reflect_state)] {lexical_owners[child]=reg_get(&regs,depth,a);lexical_boundaries[child]=true;}
                let recv0=reg_get(&regs,depth,a); frame_target[nd]=recv0;#[cfg(op_method_visibility_state)]{if visibility_count>=MAX_ENVS{return ERR_BASE+98;}frame_visibility[nd]=visibility_count;visibility_count+=1;}
                #[cfg(op_object)] {irep_scopes[child]=if is_user_class(recv0){(user_class_index(recv0)+1) as ClassKey}else if is_user_sclass(recv0){(user_sclass_index(recv0)+1) as ClassKey}else{irep_scopes[ii]};}
                #[cfg(op_object)] { frame_new_result[nd]=V_NIL; }
                #[cfg(op_closure)] { frame_upenv[nd]=NO_ENV; frame_own_env[nd]=NO_ENV; }
                reg_set(&mut regs,nd,0,recv0); depth=nd; continue;
            }
            #[cfg(op_setidx)]
            36 => { // SETIDX B: call []=, built-ins return assigned value
                let a=byte(code+pc) as usize;pc+=1;
                let av=reg_get(&regs,depth,a);let iv=reg_get(&regs,depth,a+1);let x=reg_get(&regs,depth,a+2);
                let mut handled=false;

                #[cfg(any(op_array_freeze,op_array_frozen))] if is_array(av)&&array_frozen(av){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                #[cfg(op_array_set)] if is_array(av){string_result!(array_index_dispatch(av,H_INDEX_SET,&[iv,x],#[cfg(op_array_index_range)] &ranges,#[cfg(op_array_index_float)] &floats,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));handled=true;}
                #[cfg(op_array)] if !handled&&is_array(av) && is_int(iv) {if !array_store(av,as_int(iv),x,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+257;}handled=true;}
                #[cfg(any(op_hash_freeze,op_hash_frozen))] if is_hash(av)&&hash_frozen(av){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                #[cfg(op_hash)] if is_hash(av) {if !hash_store(av,iv,x,&mut hash_objs,hash_obj_count,&mut hash_elems,&mut hash_elem_used){return ERR_BASE+258;}handled=true;}
                #[cfg(op_string_set)] if is_str(av){string_result!(string_access(av,ACCESS_SET,&[iv,x],#[cfg(op_range)] &ranges,#[cfg(op_float)] &floats,&mut arena_used_now));handled=true;}
                if handled {reg_set(&mut regs,depth,a,x);}
                else {
                    #[cfg(op_object)] {
                        if !is_user_object(av) { return ERR_BASE+242; }
                        let oi=user_object_index(av); if oi>=user_object_count{return ERR_BASE+117;}
                        let class_key=if user_objects[oi].class==NO_CLASS {0}else{user_objects[oi].class+1};
                        #[cfg(op_sclass)] let mm=method_lookup_exact(&methods,method_count,object_singleton_key(oi),H_INDEX_SET).or_else(||method_lookup(&methods,method_count,&user_classes,class_key,H_INDEX_SET));
                        #[cfg(not(op_sclass))] let mm=method_lookup(&methods,method_count,&user_classes,class_key,H_INDEX_SET);
                        let mm=match mm{Some(x)=>x,None=>return ERR_BASE+242};
                        if depth+1>=MAX_FRAMES{return ERR_BASE+27;}
                        #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV {env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                        frame_pc[depth]=pc as u32; let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}
                        #[cfg(op_closure)] {frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;}next_frame_token=advance_frame_token(next_frame_token);frame_proc[nd]=V_NIL;#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;}}
                        #[cfg(op_keywords)] {frame_kw_count[nd]=0;frame_kw_used[nd]=0;frame_kw_declared_count[nd]=0;frame_kwrest_reg[nd]=255;frame_kw_declared_total[nd]=0;}
                        frame_irep[nd]=mm.irep;frame_pc[nd]=0;frame_ret[nd]=a as u8;frame_argc[nd]=2;frame_target[nd]=frame_target[depth];
                        frame_new_result[nd]=V_NIL;frame_method_class[nd]=method_origin_class(mm);frame_method_hash[nd]=method_origin_hash(mm);
                        #[cfg(op_mixin)] {frame_lookup_class[nd]=class_key;}
                        #[cfg(op_closure)] {frame_upenv[nd]=NO_ENV;frame_own_env[nd]=NO_ENV;}
                        #[cfg(op_blkpush)] {frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;}}
                        reg_set(&mut regs,nd,0,av);reg_set(&mut regs,nd,1,iv);reg_set(&mut regs,nd,2,x);#[cfg(op_super)] {orig_arg_set(&mut frame_orig_args,nd,0,iv);orig_arg_set(&mut frame_orig_args,nd,1,x);}
                        depth=nd;continue;
                    }
                    #[cfg(not(op_object))] {return ERR_BASE+242;}
                }
            }
            #[cfg(op_assign)]
            76 => { // AREF BBB: multiple-assignment indexing, scalar supplies first value
                let a=byte(code+pc) as usize;let b=byte(code+pc+1) as usize;let c=byte(code+pc+2) as usize;pc+=3;
                let v=reg_get(&regs,depth,b);
                let x=if is_array(v) {match array_index(v,c as i64,&array_objs,&array_elems){Some(x)=>x,None=>return ERR_BASE+259}} else if c==0 {v} else {V_NIL};
                reg_set(&mut regs,depth,a,x);
            }
            #[cfg(op_assign)]
            78 => { // APOST BBB: fresh rest array followed by trailing values
                let a=byte(code+pc) as usize;let pre=byte(code+pc+1) as usize;let post=byte(code+pc+2) as usize;pc+=3;
                if a+post>=MAX_REGS{return ERR_BASE+260;}
                let src=reg_get(&regs,depth,a);
                let n=if is_array(src){arr_get(&array_objs,as_array(src)).len as usize}else{1};
                let middle=n.saturating_sub(pre+post);
                let rest=match array_new(&regs,depth,0,0,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(v)=>v,None=>return ERR_BASE+261};
                for i in 0..middle {let x=if is_array(src){array_index(src,(pre+i) as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{src};if !array_push(rest,x,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+261;}}
                let tail=if n>pre+post {n-post}else{pre};
                for i in 0..post {let index=tail+i;let x=if index>=n {V_NIL}else if is_array(src){array_index(src,index as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{src};reg_set(&mut regs,depth,a+1+i,x);}
                reg_set(&mut regs,depth,a,rest);
            }
            #[cfg(op_getidx)]
            35 => { // GETIDX B: Array/Hash/String subset
                let a=byte(code+pc) as usize; pc+=1;
                let av=reg_get(&regs,depth,a); let iv=reg_get(&regs,depth,a+1);
                let mut out: Option<Value>=if is_int(av)&&is_int(iv){Some(integer_bit(as_int(av),as_int(iv)))}else{None};
                #[cfg(op_array)]
                { if is_array(av) && is_int(iv) { out=array_index(av,as_int(iv),&array_objs,&array_elems); } }
                #[cfg(op_hash)]
                { if out.is_none() && is_hash(av) { out=hash_lookup(av,iv,&hash_objs,&hash_elems,hash_obj_count); } }
                #[cfg(op_array_get)] if is_array(av){out=Some(string_result!(array_index_dispatch(av,H_INDEX_GET,&[iv],#[cfg(op_array_index_range)] &ranges,#[cfg(op_array_index_float)] &floats,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used)));}
                #[cfg(op_string_index)] if is_str(av){out=Some(string_result!(str_aref(av,iv,None,#[cfg(op_float)] &floats,#[cfg(op_range)] &ranges)));}
                let v=match out {Some(x)=>x,None=>return ERR_BASE+42};
                reg_set(&mut regs,depth,a,v);
            }
            #[cfg(op_getidx)]
            200 => { // RITE0400 GETIDX0 BB: R[a] = R[b][0]
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2;
                let av=reg_get(&regs,depth,b);
                #[cfg(op_object)] let mut index_method=receiver_method(av,H_INDEX_GET,&methods,method_count,&user_objects,&user_classes);
                #[cfg(all(op_object,op_enumerable,chiburu_core_35))] if index_method.is_none()&&is_hash(av){index_method=Some(Method { #[cfg(op_method_visibility_state)] visibility:0, body:V_NIL, hash:H_INDEX_GET,irep:(ni-ITER_IREPS.len()+core_index(35)) as IrepId,class:0,#[cfg(op_attr)] attr_ivar:0,#[cfg(op_alias)] origin_hash:H_INDEX_GET,#[cfg(op_alias)] origin_class:0});}
                let mut out: Option<Value>=if is_int(av){Some(integer_bit(as_int(av),0))}else{None};
                #[cfg(op_struct)] if index_method.is_none(){if let Some(ci)=struct_class(av,&user_objects,&user_classes){
                    let key=match array_index(user_classes[ci].struct_members,0,&array_objs,&array_elems){Some(key)=>key,None=>{let msg=arena_put_lit(b"offset outside struct",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(108,msg,277);}};
                    out=Some(iv_get(user_object_index(av),symbol_hash_value(key).unwrap(),&ivars,ivar_count));
                }}
                #[cfg(op_array)]
                { if is_array(av) { out=array_index(av,0,&array_objs,&array_elems); } }
                #[cfg(op_hash)]
                { if out.is_none() && is_hash(av) { out=hash_lookup(av,v_int(0),&hash_objs,&hash_elems,hash_obj_count); } }
                #[cfg(op_string_index)] if is_str(av){out=Some(str_slice_chars(av,0,1,true));}
                #[cfg(op_object)] if index_method.is_some(){out=None;}
                if let Some(v)=out { reg_set(&mut regs,depth,a,v); }
                else {
                    #[cfg(op_object)] {
                        let class_key=if is_user_object(av){let c=user_objects[user_object_index(av)].class;if c==NO_CLASS{0}else{c+1}}else{collection_class(av)};
                        let mm=match index_method{Some(x)=>x,None=>return ERR_BASE+242};
                        if depth+1>=MAX_FRAMES{return ERR_BASE+27;}
                        #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV {env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                        frame_pc[depth]=pc as u32; let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}
                        #[cfg(op_closure)] {frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;}next_frame_token=advance_frame_token(next_frame_token);frame_proc[nd]=V_NIL;#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;}}
                        #[cfg(op_keywords)] {frame_kw_count[nd]=0;frame_kw_used[nd]=0;frame_kw_declared_count[nd]=0;frame_kwrest_reg[nd]=255;frame_kw_declared_total[nd]=0;}
                        frame_irep[nd]=mm.irep;frame_pc[nd]=0;frame_ret[nd]=a as u8;frame_argc[nd]=1;frame_target[nd]=frame_target[depth];
                        frame_new_result[nd]=V_NIL;frame_method_class[nd]=method_origin_class(mm);frame_method_hash[nd]=method_origin_hash(mm);
                        #[cfg(op_mixin)] {frame_lookup_class[nd]=class_key;}
                        #[cfg(op_closure)] {frame_upenv[nd]=NO_ENV;frame_own_env[nd]=NO_ENV;}
                        #[cfg(op_blkpush)] {frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;}}
                        reg_set(&mut regs,nd,0,av);reg_set(&mut regs,nd,1,v_int(0));#[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,0,v_int(0));
                        depth=nd;continue;
                    }
                    #[cfg(not(op_object))] {return ERR_BASE+242;}
                }
            }
            #[cfg(op_jmp)]
            37 => { // JMP S
                let off=be16(code+pc); pc+=2;
                pc = match jmp_pc(pc,off,ilen) { Some(x)=>x, None=>return ERR_BASE+22 };
            }
            #[cfg(op_branch)]
            38 | 39 | 40 => { // JMPIF/JMPNOT/JMPNIL BS
                let a=byte(code+pc) as usize; let off=be16(code+pc+1); pc+=3;
                let v=reg_get(&regs, depth, a);
                let take = if op==38 { !falsy(v) } else if op==39 { falsy(v) } else { v==V_NIL };
                if take { pc=match jmp_pc(pc,off,ilen){Some(x)=>x,None=>return ERR_BASE+23}; }
            }
            #[cfg(op_exception)]
            211 => { // RITE0400 MATCHERR B
                let a=byte(code+pc) as usize; pc+=1;
                if falsy(reg_get(&regs,depth,a)) {
                    pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=v_native(N_NOMATCH_EXC);
                    #[cfg(op_message)] {let message=match arena_put_lit(b"pattern not matched",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};raise_vm!(102,message,247);}
                    let mut d=depth; let mut pos=op_pc; let mut found=None;
                    loop {
                        let hir=irep_get(ireps,frame_irep[d] as usize);
                        if let Some(t)=catch_target(hir,pos){found=Some((d,t));break;}
                        if d==0{break;} d-=1; pos=(frame_pc[d] as usize).saturating_sub(1);
                    }
                    if let Some((d,t))=found { depth=d; frame_pc[d]=t as u32; continue; }
                    return ERR_BASE+247;
                }
            }
            #[cfg(op_send)]
            45 | 46 | 47 | 48 | 201 | 202 | 213 | 214 | 215 | 216 | 217 | 218 | 219 | 220 => { // 3.3 SEND family + RITE0400 SSEND0/SEND0
                let a=byte(code+pc) as usize; let si=if op>=213{0}else{byte(code+pc+1) as usize};
                let zero_send = op==201 || op==202;
                let c=if op>=213{if op==214{2}else{1}}else if zero_send {0} else {byte(code+pc+2)}; pc+=if op>=213{1}else if zero_send {2} else {3};
                #[cfg(op_micro_array)] if ii==ni-ITER_IREPS.len()-1 {
                    if !matches!(op,45|201)||si>=MICRO_ARITY.len()||c!=MICRO_ARITY[si]||a+c as usize>=ir.nregs as usize||a+c as usize>=MAX_REGS{return ERR_BASE+262;}
                    let mut args=[V_NIL;3];for i in 0..c as usize{args[i]=reg_get(&regs,depth,a+1+i);}
                    let result=string_result!(micro_array_primitive(si,&args,&mut array_objs,array_obj_count,&mut array_elems,&mut array_elem_used,&floats,float_count));
                    reg_set(&mut regs,depth,a,result);frame_pc[depth]=pc as u32;continue;
                }
                let argc_raw=(c & 15) as usize;
                let mut kw_raw=(c >> 4) as usize;
                let mut kwstar=kw_raw==15;
                let mut kwc=if kwstar {0} else {kw_raw};
                let mut argc=argc_raw; let mut packed_args=false;
                if argc_raw==15 {
                    #[cfg(op_splat_call)] { let av=reg_get(&regs,depth,a+1); if !is_array(av){return ERR_BASE+147;} let ah=as_array(av); if ah>=array_obj_count{return ERR_BASE+148;} argc=arr_get(&array_objs,ah).len as usize; packed_args=true; }
                    #[cfg(not(op_splat_call))] { return ERR_BASE+149; }
                }
                #[cfg(not(op_keywords))] if kw_raw != 0 { return ERR_BASE + 24; }
                let mut pos_slots=if packed_args {1usize} else {argc};
                let kw_slots=if kwstar {1usize} else {kwc*2};
                let mut hash=if op==213{H_INDEX_GET}else if op==214{H_INDEX_SET}else if op==215{H_ARY_EQ}else if op==216{957132539}else if op==217{2499223986}else if op==218{990687777}else if op==219{284975636}else if op==220{H_MINUS}else{match sym_hash(ir,si,len){Some(h)=>h,None=>return ERR_BASE+25}};
                let has_block=op==46 || op==48;
                #[cfg(op_blkpush)] let mut passed_block=if has_block { reg_get(&regs,depth,a+1+pos_slots+kw_slots) } else {V_NIL};
                #[cfg(op_enumerable)] if passed_block!=V_TRUE && symbol_hash_value(passed_block).is_some(){
                    if env_count>=MAX_ENVS{return ERR_BASE+98;}let e=env_count;env_count+=1;env_parent[e]=NO_ENV;env_values[e*MAX_REGS]=passed_block;
                    passed_block=v_closure(ni-ITER_IREPS.len()+core_index(44),e,0,0,true,false);
                }
                #[cfg(all(op_object,op_closure))] if has_block&&passed_block!=V_NIL&&!is_closure(passed_block){
                    let candidate=receiver_method(passed_block,1672610821,&methods,method_count,&user_objects,&user_classes);
                    #[cfg(op_method_object)] let candidate=candidate.or_else(||if is_method_object(passed_block){Some(Method{irep:(ni-ITER_IREPS.len()+core_index(260)) as IrepId,..EMPTY_METHOD})}else{None});
                    let m=match candidate{Some(m)=>m,None=>{string_result!(Err::<Value,i64>(ERR_BASE+268));return ERR_BASE+268;}};
                    invoke_ruby!(m,passed_block,&[],a+1+pos_slots+kw_slots,op_pc);
                }
                let mut recv=if op==45 || op==46 || op==201 {reg_get(&regs,depth,0)} else {reg_get(&regs,depth,a)};
                #[cfg(op_alias)] let mut native_object_alias=false;
                #[cfg(all(op_method_missing,op_public_send))] let mut missing_name=V_NIL;
                #[cfg(op_method_visibility_state)] let bypass_visibility=matches!(hash,951658451|1919010991);
                #[cfg(op_public_send)] while matches!(hash,H_PUBLIC_SEND|951658451|1919010991) {
                    if argc>MAX_REGS{return ERR_BASE+28;}
                    if receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_some(){if argc>=MAX_REGS{return ERR_BASE+28;}break;}
                    if argc==0{raise_arity!(argc,1,255);}
                    let name=if packed_args {array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    if name==V_TRUE{return ERR_BASE+268;}
                    #[cfg(op_method_missing)] {missing_name=name;}
                    hash=if is_str(name){string_hash_value(name)}else{match symbol_hash_value(name){Some(h)=>h,None=>return ERR_BASE+268}};
                    if packed_args {
                        let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);if argc-1>ARRAY_ELEMS{return ERR_BASE+141;}let old=reg_get(&regs,depth,a+1);
                        for i in 1..argc{values[i-1]=array_index(old,i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}
                        let rest=match array_from_values(&values[..argc-1],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Ok(v)=>v,Err(e)=>return e};reg_set(&mut regs,depth,a+1,rest);
                    }else{
                        for i in 0..argc-1+kw_slots{let value=reg_get(&regs,depth,a+2+i);reg_set(&mut regs,depth,a+1+i,value);}pos_slots-=1;
                    }
                    argc-=1;
                }
                #[cfg(all(op_alias,op_reflect))] if let Some(m)=receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes){
                    if m.irep==IREP_NATIVE_ALIAS&&m.body==V_TRUE{if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}hash=m.origin_hash;native_object_alias=true;}
                }
                #[cfg(op_enumerator)] include!("enumerator_dispatch.rs");
                #[cfg(chiburu_core_112)] if hash==H_INDEX_GET&&kw_raw!=0&&(recv==v_native(6005)||(is_user_class(recv)&&user_classes[user_class_index(recv)].native_base==5))&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){
                    let hv=if kwstar{reg_get(&regs,depth,a+1+pos_slots)}else{match hash_new(&regs,depth,a+1+pos_slots,kwc,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52}};
                    if packed_args{let args=reg_get(&regs,depth,a+1);if !array_push(args,hv,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}}
                    else{reg_set(&mut regs,depth,a+1+argc,hv);pos_slots+=1;}
                    argc+=1;kw_raw=0;kwc=0;kwstar=false;
                }
                #[cfg(any(chiburu_core_55,chiburu_core_113))] if matches!(canonical_hash_method(hash),3111536167|4214242162)&&kw_raw!=0&&is_hash(recv)&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){
                    let hv=if kwstar{reg_get(&regs,depth,a+1+pos_slots)}else{match hash_new(&regs,depth,a+1+pos_slots,kwc,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52}};
                    if packed_args{let args=reg_get(&regs,depth,a+1);if !array_push(args,hv,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}}
                    else{reg_set(&mut regs,depth,a+1+argc,hv);pos_slots+=1;}
                    argc+=1;kw_raw=0;kwc=0;kwstar=false;
                }
                #[cfg(any(chiburu_core_223,chiburu_core_224,chiburu_core_225,chiburu_core_226,chiburu_core_227,op_sprintf))] if matches!(hash,382270662|1324570353|1615808600|3651752933|1283547685|1893913417|3114108242|2001345891)&&kw_raw!=0&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){
                    let hv=if kwstar{reg_get(&regs,depth,a+1+pos_slots)}else{match hash_new(&regs,depth,a+1+pos_slots,kwc,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52}};
                    if packed_args{let args=reg_get(&regs,depth,a+1);if !array_push(args,hv,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}}
                    else{reg_set(&mut regs,depth,a+1+argc,hv);pos_slots+=1;}
                    argc+=1;kw_raw=0;kwc=0;kwstar=false;
                }
                #[cfg(op_enumerable)] if is_array(recv) && receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none() {
                    hash=match hash {713507632=>2642354096,2399039025=>3751997361,1868071667=>619415872,3015168490=>297952813,3083595508=>2002030311,2212675508=>333158536,_=>hash};
                }
                #[cfg(op_collection_subclass)] if is_user_class(recv)&&user_classes[user_class_index(recv)].native_base==4&&hash==H_INDEX_GET&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){
                    if kw_raw!=0||argc>ARRAY_ELEMS{string_result!(Err::<Value,i64>(ERR_BASE+28));}let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);for i in 0..argc{values[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                    let value=string_result!(array_from_values(&values[..argc],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));collection_set_class(value,(user_class_index(recv)+1) as ClassKey);reg_set(&mut regs,depth,a,value);frame_pc[depth]=pc as u32;continue;
                }
                #[cfg(op_native_alias)] if is_user_class(recv)&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){
                    for i in 0..16{let pair=unsafe{core::ptr::addr_of!(NATIVE_CLASS_ALIASES).cast::<(u32,u32)>().add(i).read()};if pair.0==hash{hash=pair.1;break;}}
                }
                #[cfg(all(op_hash,op_iteration))] if is_hash(recv)&&canonical_hash_method(hash)==H_EACH&&hash!=H_EACH&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){hash=H_EACH;}
                #[cfg(op_string_append)] if is_str(recv)&&hash==4124019837&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){hash=2516001605;}
                #[cfg(op_type_is_a)] if hash==334989838&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){hash=HASH_IS_A;}
                #[cfg(op_kernel_fail)] if hash==508790637&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){hash=H_RAISE;}
                let mut handled=false;
                let mut micro_write=false;
                let mut captured_native=false;
                #[cfg(op_method_object)] let mut forced_method:Option<Method>=None;
                #[cfg(op_method_object)] include!("method_object_dispatch.rs");
                #[cfg(op_regexp_backref)] if !handled&&(hash==3584927907||hash==1670596855){
                    let set=hash==1670596855;let expected=if set{1}else{0};
                    if argc!=expected||kw_raw!=0{raise_arity!(argc,expected,expected);}
                    let caller=depth.saturating_sub(1);
                    let value=if set{let v=reg_get(&regs,depth,a+1);backref_set!(caller,v);v}else{backref_get!(caller)};
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                let do_builtin=true;
                #[cfg(op_method_object)] let do_builtin=forced_method.is_none();
                if do_builtin {
                #[cfg(op_time)] if !handled&&time_supports(recv,hash){
                    if kw_raw!=0||argc>7{raise_arity!(argc,0,7);}let mut args=[V_NIL;7];
                    for i in 0..argc{let mut arg=reg_get(&regs,depth,a+1+i);#[cfg(op_splat_call)] if packed_args{arg=array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}args[i]=arg;}
                    let result=string_result!(time_call(recv,hash,&args[..argc],&mut floats,&mut float_count,&mut arena_used_now));reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_native_methods)] if !captured_native&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none(){
                    if let Some(owner)=native_receiver_key(recv){
                        if method_lookup_exact(&methods,method_count,owner,hash).is_some(){
                            let resolved=native_method_resolve(owner,hash,&methods,method_count);
                            if let Some((target,h))=resolved {
                                hash=h;
                                if target==82&&hash==H_TO_S {
                                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                                    let id=(owner-64) as usize;let prefix=string_result!(arena_put_lit(b"#<",&mut arena_used_now).ok_or(ERR_BASE+272));let name=string_result!(arena_put_lit(REFLECT_NAMES[id],&mut arena_used_now).ok_or(ERR_BASE+272));let end=string_result!(arena_put_lit(b">",&mut arena_used_now).ok_or(ERR_BASE+272));let value=string_result!(str_concat_raw(prefix,name,&mut arena_used_now).ok_or(ERR_BASE+272));let value=string_result!(str_concat_raw(value,end,&mut arena_used_now).ok_or(ERR_BASE+272));reg_set(&mut regs,depth,a,value);handled=true;
                                }
                            }else{
                                let message=string_result!(method_error_text(recv,hash,false,&user_objects,&user_classes,ireps,ni,len,&mut arena_used_now));raise_vm!(104,message,26);
                            }
                        }
                    }
                }

                #[cfg(any(op_instance_variable_get,op_instance_variable_set,op_instance_variable_defined,op_instance_variables))] if ivar_reflection_enabled(hash)
                    && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    let need=if hash==H_IVAR_SET{2}else if hash==H_IVARS{0}else{1};
                    if argc!=need||kw_raw!=0{raise_arity!(argc,need,need);}
                    let owner=iv_owner(recv);
                    let value=if hash==H_IVARS {
                        let mut names=[V_NIL;MAX_IVARS];let mut count=0;
                        for entry in &ivars[..ivar_count] {
                            if owner==Some(entry.obj as usize) {
                                // Struct member storage shares this table, but is not an ivar.
                                if let Some(name)=symbol_name_by_hash(ireps,ni,entry.hash,len) {
                                    if valid_ivar_name(name){names[count]=v_symbol(entry.hash);count+=1;}
                                }
                            }
                        }
                        string_result!(array_from_values(&names[..count],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))
                    }else{
                        let key=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                        let name=if is_str(key){key}else if key!=V_TRUE {
                            string_result!(symbol_hash_value(key).and_then(|h|symbol_name_by_hash(ireps,ni,h,len)).ok_or(ERR_BASE+268))
                        }else{string_result!(Err::<Value,i64>(ERR_BASE+268))};
                        if !valid_ivar_name(name){string_result!(Err::<Value,i64>(ERR_BASE+278));}
                        let ih=string_hash_value(name);
                        if hash==H_IVAR_SET {
                            #[cfg(op_data)] if data_class(recv,&user_objects,&user_classes).is_some(){let message=arena_put_lit(b"cannot set instance variable",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,message,28);}
                            if user_value_frozen(recv,&user_objects,&user_classes){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                            let owner=string_result!(owner.ok_or(ERR_BASE+28));
                            // Keep a stable name even when the caller later mutates its String.
                            if symbol_name_by_hash(ireps,ni,ih,len).is_none(){
                                let empty=v_str(false,0,0);
                                let stable=string_result!(str_concat_raw(empty,name,&mut arena_used_now).ok_or(ERR_BASE+272));
                                string_result!(intern_value(stable,ireps,ni,len));
                            }
                            let value=if packed_args{array_index(reg_get(&regs,depth,a+1),1,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+2)};
                            if !iv_set(owner,ih,value,&mut ivars,&mut ivar_count){return ERR_BASE+114;}
                            value
                        }else if hash==H_IVAR_GET{owner.map(|o|iv_get(o,ih,&ivars,ivar_count)).unwrap_or(V_NIL)}
                        else{v_bool(ivars[..ivar_count].iter().any(|e|owner==Some(e.obj as usize)&&e.hash==ih))}
                    };
                    reg_set(&mut regs,depth,a,value);handled=true;
                }

                #[cfg(any(op_method_list_methods,op_method_list_private_methods,op_method_list_protected_methods,op_method_list_public_methods,op_method_list_singleton_methods,op_method_list_instance_methods,op_method_list_private_instance_methods,op_method_list_protected_instance_methods,op_method_list_public_instance_methods))] if !handled&&method_list_enabled(hash)&&method_list_kind(hash).is_some()&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc>1||kw_raw!=0{raise_arity!(argc,0,1);}
                    let inherit=argc==0||!falsy(if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)});
                    let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);
                    let count=string_result!(method_list(recv,hash,inherit,&methods,method_count,&user_objects,&user_classes,&mut values));
                    let result=string_result!(array_from_values(&values[..count],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,result);handled=true;
                }

                #[cfg(any(op_local_variables,op_module_nesting))] if !handled&&({#[cfg(op_local_variables)]{hash==3250162034}#[cfg(not(op_local_variables))]{false}} || {#[cfg(op_module_nesting)]{hash==4257841101&&recv==v_native(6012)}#[cfg(not(op_module_nesting))]{false}})&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);let mut used=0;let mut current=Some(ii);
                    while let Some(index)=current {
                        if hash==3250162034{
                            string_result!(lexical_local_names(irep_get(ireps,index),len,&mut values,&mut used));
                            if lexical_boundaries[index]{break;}
                        }else{
                            let owner=lexical_owners[index];
                            if owner!=V_NIL&&(used==0||values[used-1]!=owner){if used>=ARRAY_ELEMS{return ERR_BASE+141;}values[used]=owner;used+=1;}
                        }
                        current=lexical_parent(ireps,index);
                    }
                    let value=string_result!(array_from_values(&values[..used],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,value);handled=true;
                }

                #[cfg(op_define_singleton)] if !handled&&hash==3964204940&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
                    if is_int(recv)||(recv!=V_TRUE&&symbol_hash_value(recv).is_some())||{#[cfg(op_float)]{is_float(recv)}#[cfg(not(op_float))]{false}}{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    if stored_value_frozen(recv,&user_objects,&user_classes){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    let name=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let symbol=if is_str(name){let stable=string_result!(str_concat_raw(v_str(false,0,0),name,&mut arena_used_now).ok_or(ERR_BASE+272));string_result!(intern_value(stable,ireps,ni,len))}else if name!=V_TRUE&&symbol_hash_value(name).is_some(){name}else{string_result!(Err::<Value,i64>(ERR_BASE+268))};
                    let body=passed_block;if !is_closure(body){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let owner=if is_user_class(recv){singleton_key_from_index(user_class_index(recv))}else{
                        let ci=if let Some(i)=(0..user_class_count).find(|&i|user_classes[i].attached_valid&&user_classes[i].attached==recv){i}else{
                            if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}let i=user_class_count;user_class_count+=1;let mut c=EMPTY_USER_CLASS;c.attached=recv;c.attached_valid=true;
                            if is_user_object(recv){let parent=user_objects[user_object_index(recv)].class;c.parent=if parent==NO_CLASS{0}else{parent+1};}
                            user_classes[i]=c;i
                        };(ci+1) as ClassKey
                    };
                    let mh=symbol_hash_value(symbol).unwrap();if !method_define(&mut methods,&mut method_count,owner,mh,as_proc(body)){return ERR_BASE+36;}
                    for i in 0..method_count{let mut m=meth_get(&methods,i);if m.class==owner&&m.hash==mh{m.body=body;meth_set(&mut methods,i,m);break;}}
                    reg_set(&mut regs,depth,a,symbol);handled=true;
                    #[cfg(op_def_hooks)] if let Some(m)=receiver_method(recv,884374535,&methods,method_count,&user_objects,&user_classes).filter(|m|m.irep!=IREP_UNDEF){invoke_ruby!(m,recv,&[symbol],a,pc,3);}
                }

                #[cfg(op_singleton_query)] if !handled&&hash==892786729&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    let value=if is_user_class(recv){v_user_sclass(user_class_index(recv))}else if is_user_sclass(recv){recv}
                    else if matches!(recv,V_NIL|V_TRUE|V_FALSE){reflect_class(recv,&user_objects,&user_classes)}else{
                        if is_int(recv)||symbol_hash_value(recv).is_some()||{#[cfg(op_float)]{is_float(recv)}#[cfg(not(op_float))]{false}}{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        let ci=if let Some(i)=(0..user_class_count).find(|&i|user_classes[i].attached_valid&&user_classes[i].attached==recv){i}else{
                            if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}let i=user_class_count;user_class_count+=1;let mut c=EMPTY_USER_CLASS;c.attached=recv;c.attached_valid=true;
                            c.frozen=stored_value_frozen(recv,&user_objects,&user_classes);
                            user_classes[i]=c;i
                        };v_user_class(ci)
                    };reg_set(&mut regs,depth,a,value);handled=true;
                }

                #[cfg(op_global_list)] if !handled&&hash==3336193172&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    let mut values=[V_NIL;32];for i in 0..global_count{values[i]=v_symbol(global_keys[i]);}
                    let value=string_result!(array_from_values(&values[..global_count],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,value);handled=true;
                }

                #[cfg(any(op_module_constants,op_module_included_modules))] if !handled&&is_user_class(recv)&&(
                    {#[cfg(op_module_constants)]{hash==2914248034}#[cfg(not(op_module_constants))]{false}} ||
                    {#[cfg(op_module_included_modules)]{hash==139087111}#[cfg(not(op_module_included_modules))]{false}}
                )&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    let constants_call={#[cfg(op_module_constants)]{hash==2914248034}#[cfg(not(op_module_constants))]{false}};
                    if kw_raw!=0||argc>if constants_call{1}else{0}{raise_arity!(argc,0,if constants_call{1}else{0});}
                    let key=(user_class_index(recv)+1) as ClassKey;let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];
                    let mut count=string_result!(build_lookup_chain(&user_classes,key,&mut chain).ok_or(ERR_BASE+130));
                    if constants_call&&argc==1{let inherit=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};if matches!(inherit,V_NIL|V_FALSE){chain[0]=key;count=1;}}
                    let mut values=[V_NIL;32+MAX_CLASSES];let mut used=0;
                    for &scope in &chain[..count] {
                        if scope==0{continue;}
                        if !constants_call {
                            if scope!=key&&user_classes[scope as usize-1].is_module!=0{let value=v_user_class(scope as usize-1);if !values[..used].contains(&value){values[used]=value;used+=1;}}
                        }else{
                            for entry in &constants[..constant_count]{if entry.scope==scope{let value=v_symbol(entry.hash);if !values[..used].contains(&value){values[used]=value;used+=1;}}}
                            for c in &user_classes[..user_class_count]{if c.namespace==scope&&c.hash!=0{let value=v_symbol(c.hash);if !values[..used].contains(&value){values[used]=value;used+=1;}}}
                        }
                    }
                    let value=string_result!(array_from_values(&values[..used],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,value);handled=true;
                }

                #[cfg(any(op_cv_defined,op_cv_get,op_cv_set,op_cv_list,op_cv_remove))] if !handled&&is_user_class(recv)&&(
                    {#[cfg(op_cv_defined)]{hash==2039371807}#[cfg(not(op_cv_defined))]{false}} ||
                    {#[cfg(op_cv_get)]{hash==4202148527}#[cfg(not(op_cv_get))]{false}} ||
                    {#[cfg(op_cv_set)]{hash==2358292923}#[cfg(not(op_cv_set))]{false}} ||
                    {#[cfg(op_cv_list)]{hash==2619791337}#[cfg(not(op_cv_list))]{false}} ||
                    {#[cfg(op_cv_remove)]{hash==3755878567}#[cfg(not(op_cv_remove))]{false}}
                )&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    let need=if hash==2619791337{0}else if hash==2358292923{2}else{1};
                    if kw_raw!=0||(if hash==2619791337{argc>1}else{argc!=need}){raise_arity!(argc,need,if hash==2619791337{1}else{need});}
                    let scope=(user_class_index(recv)+1) as ClassKey;
                    let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let mut count=string_result!(build_lookup_chain(&user_classes,scope,&mut chain).ok_or(ERR_BASE+130));
                    let owner_for=|key:ClassKey|if key==0{MAX_OBJECTS+MAX_CLASSES+MAX_HASHES}else{MAX_OBJECTS+key as usize-1};
                    let value=if hash==2619791337 {
                        if argc==1{let inherit=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};if matches!(inherit,V_NIL|V_FALSE){chain[0]=scope;count=1;}}
                        let mut names=[V_NIL;MAX_IVARS];let mut used=0;
                        for key in &chain[..count]{for entry in &ivars[..ivar_count]{
                            if entry.obj as usize==owner_for(*key){if let Some(name)=symbol_name_by_hash(ireps,ni,entry.hash,len){
                                if str_len(name)>2&&str_byte(name,0)==b'@'&&str_byte(name,1)==b'@'{let sym=v_symbol(entry.hash);if !names[..used].contains(&sym){names[used]=sym;used+=1;}}
                            }}
                        }}
                        string_result!(array_from_values(&names[..used],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))
                    }else{
                                                let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                        let name=if is_str(arg){arg}else if arg!=V_TRUE{string_result!(symbol_hash_value(arg).and_then(|h|symbol_name_by_hash(ireps,ni,h,len)).ok_or(ERR_BASE+268))}else{string_result!(Err::<Value,i64>(ERR_BASE+268))};
                        let n=str_len(name);if !(n>=3&&str_byte(name,0)==b'@'&&str_byte(name,1)==b'@'&&(str_byte(name,2)==b'_'||str_byte(name,2).is_ascii_alphabetic()||str_byte(name,2)>=128)&&(3..n).all(|i|{let b=str_byte(name,i);b==b'_'||b.is_ascii_alphanumeric()||b>=128})){string_result!(Err::<Value,i64>(ERR_BASE+278));}
                        if hash==3755878567&&user_classes[user_class_index(recv)].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                        let h=string_hash_value(name);
                        let mut found=None;for key in &chain[..count]{if let Some(i)=(0..ivar_count).find(|&i|ivars[i].obj as usize==owner_for(*key)&&ivars[i].hash==h){found=Some((i,*key));if hash!=4202148527{break;}}}
                        if hash==2039371807{v_bool(found.is_some())}
                        else if hash==2358292923 {
                            let key=found.map(|(_,k)|k).unwrap_or(scope);
                            if key!=0&&user_classes[key as usize-1].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                            if symbol_name_by_hash(ireps,ni,h,len).is_none(){let stable=string_result!(str_concat_raw(v_str(false,0,0),name,&mut arena_used_now).ok_or(ERR_BASE+272));string_result!(intern_value(stable,ireps,ni,len));}
                            let value=if packed_args{array_index(reg_get(&regs,depth,a+1),1,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+2)};
                            if !iv_set(owner_for(key),h,value,&mut ivars,&mut ivar_count){return ERR_BASE+114;}value
                        }else{
                            let (i,key)=string_result!(found.ok_or(ERR_BASE+278));let value=ivars[i].value;
                            if hash==3755878567 {if key!=scope{string_result!(Err::<Value,i64>(ERR_BASE+278));}ivar_count-=1;ivars[i]=ivars[ivar_count];}value
                        }
                    };
                    reg_set(&mut regs,depth,a,value);handled=true;
                }

                #[cfg(op_data)] include!("data_dispatch.rs");
                #[cfg(op_struct)] include!("struct_dispatch.rs");
                #[cfg(op_native_alias)] if hash==2959606505 {
                    if argc!=2||kw_raw!=0||packed_args{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let new_hash=match symbol_hash_value(reg_get(&regs,depth,a+1)){Some(x)=>x,None=>{string_result!(Err::<Value,i64>(ERR_BASE+268));0}};
                    let old_hash=match symbol_hash_value(reg_get(&regs,depth,a+2)){Some(x)=>x,None=>{string_result!(Err::<Value,i64>(ERR_BASE+268));0}};
                    if recv==v_native(6011)&&old_hash==H_NEW {
                        let mut found=false;for i in 0..16{unsafe{let p=core::ptr::addr_of_mut!(NATIVE_CLASS_ALIASES).cast::<(u32,u32)>().add(i);let pair=p.read();if pair.0==0||pair.0==new_hash{p.write((new_hash,old_hash));found=true;break;}}}if !found{return ERR_BASE+36;}
                    }else if let Some(owner)=native_class_key(recv){
                        let (target_owner,target_hash)=string_result!(native_method_resolve(owner,old_hash,&methods,method_count).ok_or(ERR_BASE+278));
                        if !method_define(&mut methods,&mut method_count,owner,new_hash,IREP_NATIVE_ALIAS as usize){return ERR_BASE+36;}
                        for i in 0..method_count{let mut m=meth_get(&methods,i);if m.class==owner&&m.hash==new_hash{m.origin_hash=target_hash;m.origin_class=target_owner;meth_set(&mut methods,i,m);break;}}
                    }else if is_user_class(recv)||is_user_sclass(recv){
                        let owner=if is_user_class(recv){(user_class_index(recv)+1) as ClassKey}else{singleton_key_from_index(user_sclass_index(recv))};
                        let mut m=match method_lookup(&methods,method_count,&user_classes,owner,old_hash){Some(x)=>x,None=>{string_result!(Err::<Value,i64>(ERR_BASE+285));return ERR_BASE+285;}};
                        m.hash=new_hash;m.class=owner;
                        let mut slot=method_count;for i in 0..method_count{let old=meth_get(&methods,i);if old.hash==new_hash&&old.class==owner{slot=i;break;}}
                        if slot==method_count{if method_count>=MAX_METHODS{return ERR_BASE+36;}method_count+=1;}meth_set(&mut methods,slot,m);
                    }else{return ERR_BASE+268;}
                    reg_set(&mut regs,depth,a,recv);handled=true;
                }
                let mut use_builtin=true;
                #[cfg(op_collection_subclass)] {use_builtin=collection_class(recv)==0||(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none());}
                #[cfg(op_micro_array)] { micro_write=use_builtin&&is_array(recv)&&hash==H_INDEX_SET&&argc==2&&kw_raw==0&&{
                    let index=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    !is_range(index)
                }&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()); }
                if use_builtin {
                #[cfg(any(op_array_freeze,op_array_frozen))] if is_array(recv)&&array_frozen(recv)&&array_mutator(hash){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                #[cfg(op_extend)] if !handled&&hash==H_EXTEND&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    let mut immutable=is_int(recv)||matches!(recv,V_TRUE|V_FALSE|V_NIL)||symbol_hash_value(recv).is_some();
                    #[cfg(op_float)]{immutable=immutable||is_float(recv);}
                    #[cfg(op_class_vars)] if is_user_object(recv)&&user_objects[user_object_index(recv)].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    if immutable{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                }
                #[cfg(op_extend)] if !handled&&hash==H_EXTEND&&recv==V_SELF&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc==0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut modules=[0 as ClassKey;MAX_MIXINS];if argc>MAX_MIXINS{return ERR_BASE+130;}
                    for i in 0..argc{let mut m=reg_get(&regs,depth,a+1+i);#[cfg(op_splat_call)] if packed_args{m=array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}if !is_user_class(m)||user_classes[user_class_index(m)].is_module==0{string_result!(Err::<Value,i64>(ERR_BASE+268));}modules[i]=(user_class_index(m)+1) as ClassKey;}
                    let ci=if let Some(i)=user_classes[..user_class_count].iter().position(|c|c.attached_valid&&c.attached==recv){i}else{if user_class_count>=MAX_CLASSES{return ERR_BASE+712;}let i=user_class_count;user_class_count+=1;let mut c=EMPTY_USER_CLASS;c.attached=recv;c.attached_valid=true;user_classes[i]=c;i};
                    for i in (0..argc).rev(){if !mixin_add(&mut user_classes,(ci+1) as ClassKey,modules[i],false){return ERR_BASE+130;}}
                    reg_set(&mut regs,depth,a,recv);handled=true;
                }
                #[cfg(op_extend)] if hash==H_EXTEND && is_user_object(recv) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc==0||kw_raw!=0{return ERR_BASE+28;}let oi=user_object_index(recv);if oi>=user_object_count{return ERR_BASE+117;}
                    let mut modules=[0 as ClassKey;MAX_MIXINS];if argc>MAX_MIXINS{return ERR_BASE+130;}
                    for i in 0..argc{
                        let mut m=reg_get(&regs,depth,a+1+i);
                        #[cfg(op_splat_call)] if packed_args{m=array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}
                        if !is_user_class(m)||user_classes[user_class_index(m)].is_module==0{return ERR_BASE+268;}modules[i]=(user_class_index(m)+1) as ClassKey;
                    }
                    let ci=if user_objects[oi].extended==0 {
                        if user_class_count>=MAX_CLASSES{return ERR_BASE+713;}let ci=user_class_count;
                        let mut c=EMPTY_USER_CLASS;c.parent=if user_objects[oi].class==NO_CLASS{0}else{user_objects[oi].class+1};
                        user_classes[ci]=c;user_class_count+=1;user_objects[oi].class=ci as ClassKey;user_objects[oi].extended=1;ci
                    }else{user_objects[oi].class as usize};
                    let before=user_classes[ci];
                    for i in (0..argc).rev(){if !mixin_add(&mut user_classes,(ci+1) as ClassKey,modules[i],false){user_classes[ci]=before;return ERR_BASE+130;}}
                    reg_set(&mut regs,depth,a,recv);handled=true;
                }
                #[cfg(op_reflect)] if !handled&&is_int(recv)&&hash==2428715011 {
                    if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}
                    let rhs=reg_get(&regs,depth,a+1);let mut same=is_int(rhs)&&as_int(recv)==as_int(rhs);
                    #[cfg(op_float)] if is_float(rhs){same=as_int(recv) as f64==floats[float_index(rhs)];}
                    reg_set(&mut regs,depth,a,v_bool(!same));handled=true;
                }
                #[cfg(op_compare)] if !handled&&hash==218746724&&recv!=V_TRUE&&symbol_hash_value(recv).is_some()&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
                    let rhs=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let cmp=if rhs!=V_TRUE{symbol_hash_value(rhs).and_then(|h|symbol_name_by_hash(ireps,ni,h,len)).and_then(|right|symbol_name_by_hash(ireps,ni,symbol_hash_value(recv).unwrap(),len).and_then(|left|range_cmp(left,right,#[cfg(op_float)] &floats)))}else{None};
                    reg_set(&mut regs,depth,a,cmp.map(|v|v_int(v as i64)).unwrap_or(V_NIL));handled=true;
                }
                #[cfg(op_compare)] if !handled && hash==218746724 && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    let mut supported=is_int(recv)||is_str(recv);#[cfg(op_float)] {supported|=is_float(recv);}
                    if supported {
                        if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}
                        let rhs=reg_get(&regs,depth,a+1);let cmp=range_cmp(recv,rhs,#[cfg(op_float)] &floats);
                        reg_set(&mut regs,depth,a,cmp.map(|v|v_int(v as i64)).unwrap_or(V_NIL));handled=true;
                    }
                }
                #[cfg(any(op_integer_and,op_integer_or,op_integer_xor))] if !handled && matches!(recv,V_TRUE|V_FALSE|V_NIL) && (
                    {#[cfg(op_integer_and)]{hash==H_AND}#[cfg(not(op_integer_and))]{false}} ||
                    {#[cfg(op_integer_or)]{hash==H_OR}#[cfg(not(op_integer_or))]{false}} ||
                    {#[cfg(op_integer_xor)]{hash==H_XOR}#[cfg(not(op_integer_xor))]{false}}
                ) {
                    if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}
                    let rhs=reg_get(&regs,depth,a+1);let right=rhs!=V_NIL&&rhs!=V_FALSE;let left=recv==V_TRUE;
                    let bit_and={#[cfg(op_integer_and)]{hash==H_AND}#[cfg(not(op_integer_and))]{false}};
                    let bit_or={#[cfg(op_integer_or)]{hash==H_OR}#[cfg(not(op_integer_or))]{false}};
                    let value=if bit_and{left&&right}else if bit_or{left||right}else{left!=right};
                    reg_set(&mut regs,depth,a,v_bool(value));handled=true;
                }
                #[cfg(any(op_module_const_defined,op_module_const_get,op_module_const_set,op_module_remove_const))] if !handled&&(
                    {#[cfg(op_module_const_defined)]{hash==2601917851}#[cfg(not(op_module_const_defined))]{false}} ||
                    {#[cfg(op_module_const_get)]{hash==CONST_GET}#[cfg(not(op_module_const_get))]{false}} ||
                    {#[cfg(op_module_const_set)]{hash==CONST_SET}#[cfg(not(op_module_const_set))]{false}} ||
                    {#[cfg(op_module_remove_const)]{hash==REMOVE_CONST}#[cfg(not(op_module_remove_const))]{false}}
                )&&(is_user_class(recv)||recv==v_native(N_OBJECT_CLASS)||(is_native(recv)&&native_id(recv)>=6000&&native_id(recv)<6020))&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if kw_raw!=0||packed_args||argc==0||argc>2||(hash==CONST_SET&&argc!=2)||(hash==REMOVE_CONST&&argc!=1){raise_arity!(argc,if hash==CONST_SET{2}else{1},if hash==REMOVE_CONST{1}else{2});}
                    let arg=reg_get(&regs,depth,a+1);let name=if is_str(arg){arg}else{match symbol_hash_value(arg).and_then(|h|symbol_name_by_hash(ireps,ni,h,len)){Some(v)=>v,None=>{string_result!(Err::<Value,i64>(ERR_BASE+268));V_NIL}}};
                    let mut owner=recv;let mut offset=0;let size=str_len(name);let mut result=V_NIL;
                    if size>=2&&str_byte(name,0)==b':'&&str_byte(name,1)==b':'&&hash!=CONST_SET&&hash!=REMOVE_CONST{owner=v_native(N_OBJECT_CLASS);offset=2;}
                    loop{
                        let start=offset;while offset<size&&str_byte(name,offset)!=b':'{offset+=1;}let end=offset;
                        let valid=start<end&&str_byte(name,start).is_ascii_uppercase()&&(start+1..end).all(|i|{let c=str_byte(name,i);c.is_ascii_alphanumeric()||c==b'_'||c>=128});
                        if !valid||((hash==CONST_SET||hash==REMOVE_CONST)&&end!=size){let prefix=arena_put_lit(b"wrong constant name ",&mut arena_used_now).unwrap_or(V_NIL);let msg=str_concat(prefix,name,&mut arena_used_now).unwrap_or(prefix);raise_vm!(105,msg,284);}
                        let ch=string_hash_range(name,start,end);
                        let key=if is_user_class(owner){(user_class_index(owner)+1) as ClassKey}else{0};
                        if hash==CONST_SET||hash==REMOVE_CONST{
                            #[cfg(op_class_vars)] if key!=0&&user_classes[key as usize-1].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                            if hash==CONST_SET{result=reg_get(&regs,depth,a+2);if !constant_set(&mut constants,&mut constant_count,key,ch,result){return ERR_BASE+282;}if is_user_class(result){let c=&mut user_classes[user_class_index(result)];if c.hash==0{c.hash=ch;c.namespace=key;}}}
                            else if let Some(i)=(0..constant_count).find(|&i|constants[i].scope==key&&constants[i].hash==ch){result=constants[i].value;constant_count-=1;constants[i]=constants[constant_count];}
                            else if let Some(i)=class_find(&user_classes,user_class_count,ch,key){result=v_user_class(i);user_classes[i].hash=0;}
                            else{let msg=arena_put_lit(b"constant name not defined",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,msg,284);}
                            break;
                        }
                        let inherit=argc==1||!falsy(reg_get(&regs,depth,a+2));let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=if inherit{match build_lookup_chain(&user_classes,key,&mut chain){Some(n)=>n,None=>return ERR_BASE+130}}else{chain[0]=key;1};let mut found=None;
                        for &scope in &chain[..n]{if scope==0&&key!=0&&user_classes[key as usize-1].is_module!=0{continue;}found=constant_get(&constants,constant_count,scope,ch).or_else(||class_find(&user_classes,user_class_count,ch,scope).map(v_user_class));if found.is_none()&&scope==0{let v=const_value(ch);if v!=V_NIL{found=Some(v);}}if found.is_some(){break;}}
                        if let Some(value)=found{result=value;}else if hash==2601917851{result=V_FALSE;break;}else{
                            if end==size{if let Some(m)=receiver_method(owner,CONST_MISSING,&methods,method_count,&user_objects,&user_classes){invoke_ruby!(m,owner,&[v_symbol(ch)],a,pc);}}
                            let prefix=arena_put_lit(b"uninitialized constant ",&mut arena_used_now).unwrap_or(V_NIL);let msg=str_concat(prefix,name,&mut arena_used_now).unwrap_or(prefix);raise_vm!(105,msg,284);
                        }
                        if end==size{if hash==2601917851{result=V_TRUE;}break;}
                        if end+1>=size||str_byte(name,end+1)!=b':'{let msg=arena_put_lit(b"wrong constant name path",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,msg,284);}
                        if !is_user_class(result)&&result!=v_native(N_OBJECT_CLASS){string_result!(Err::<Value,i64>(ERR_BASE+268));}owner=result;offset=end+2;
                    }
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_module_method_defined)] if !handled && hash==1643837071 && (is_user_class(recv)||recv==v_native(N_OBJECT_CLASS)||(is_native(recv)&&native_id(recv)>=N_REFLECT_BASE&&native_id(recv)<N_REFLECT_BASE+20)) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc==0||argc>if hash==2601917851{2}else{1}||kw_raw!=0||packed_args{return ERR_BASE+28;}
                    let arg=reg_get(&regs,depth,a+1);
                    let name=if is_str(arg){arg}else if arg!=V_TRUE{match symbol_hash_value(arg).and_then(|h|symbol_name_by_hash(ireps,ni,h,len)){Some(v)=>v,None=>return ERR_BASE+268}}else{return ERR_BASE+268};
                    let h=string_hash_value(name);
                    let key=if is_user_class(recv){(user_class_index(recv)+1) as ClassKey}else{0};
                    let yes=if hash==2601917851 {
                        // Qualified constant paths are not implemented.
                        if (0..str_len(name)).any(|i|str_byte(name,i)==b':'){return ERR_BASE+285;}
                        if str_len(name)==0||!str_byte(name,0).is_ascii_uppercase()||(1..str_len(name)).any(|i|{let b=str_byte(name,i);!(b.is_ascii_alphanumeric()||b==b'_'||b>=128)}){let message=arena_put_lit(b"wrong constant name",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,message,284);}
                        let inherit=argc==1||{let v=reg_get(&regs,depth,a+2);v!=V_NIL&&v!=V_FALSE};
                        let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=if inherit{match build_lookup_chain(&user_classes,key,&mut chain){Some(n)=>n,None=>return ERR_BASE+130}}else{chain[0]=key;1};
                        let module=is_user_class(recv)&&user_classes[user_class_index(recv)].is_module!=0;
                        let native=key==0&&recv!=v_native(N_OBJECT_CLASS);
                        let mut found=false;
                        for &scope in &chain[..n]{
                            if scope==0&&(module||(native&&!inherit)){continue;}
                            if constant_get(&constants,constant_count,scope,h).is_some()||class_find(&user_classes,user_class_count,h,scope).is_some()||(scope==0&&const_value(h)!=V_NIL){found=true;break;}
                        }
                        found
                    }else{
                        let method=method_lookup(&methods,method_count,&user_classes,key,h);
                        if let Some(m)=method {m.irep!=IREP_UNDEF}else{
                            let sample=if is_user_class(recv){V_SELF}else{match native_id(recv){6000=>v_int(0),6002=>v_str(false,0,0),6003=>v_symbol(1),6004=>TAG_ARRAY,6005=>TAG_HASH,6006=>V_NIL,6007=>V_TRUE,6008=>V_FALSE,_=>V_SELF}};
                            reflect_builtin(sample,h)
                        }
                    };
                    reg_set(&mut regs,depth,a,v_bool(yes));handled=true;
                }
                #[cfg(all(op_object,op_closure))] if !handled&&hash==3904971070&&(is_user_class(recv)||is_user_sclass(recv)){
                    if argc<1||argc>2||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let name=reg_get(&regs,depth,a+1);let mh=match symbol_hash_value(name){Some(h)=>h,None=>{string_result!(Err::<Value,i64>(ERR_BASE+268));0}};
                    let body=if argc==2{reg_get(&regs,depth,a+2)}else{passed_block};if !is_closure(body){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let owner=if is_user_class(recv){(user_class_index(recv)+1) as ClassKey}else{singleton_key_from_index(user_sclass_index(recv))};
                    if !method_define(&mut methods,&mut method_count,owner,mh,as_proc(body)){return ERR_BASE+36;}
                    for i in 0..method_count{let mut m=meth_get(&methods,i);if m.class==owner&&m.hash==mh{m.body=body;meth_set(&mut methods,i,m);break;}}
                    reg_set(&mut regs,depth,a,name);handled=true;
                    #[cfg(op_def_hooks)] {let (receiver,hook)=definition_hook(recv,&user_classes);if let Some(m)=receiver_method(receiver,hook,&methods,method_count,&user_objects,&user_classes).filter(|m|m.irep!=IREP_UNDEF){invoke_ruby!(m,receiver,&[name],a,pc,3);}}
                }
                #[cfg(op_extend)] if !handled&&hash==H_EXTEND&&is_user_class(recv){
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}let module=reg_get(&regs,depth,a+1);
                    if !is_user_class(module)||user_classes[user_class_index(module)].is_module==0{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let ci=user_class_index(recv);let mk=(user_class_index(module)+1) as ClassKey;let c=&mut user_classes[ci];let n=c.singleton_include_count as usize;
                    if !c.singleton_includes[..n].contains(&mk){if n>=MAX_MIXINS{return ERR_BASE+130;}c.singleton_includes[n]=mk;c.singleton_include_count+=1;}
                    reg_set(&mut regs,depth,a,recv);if let Some(m)=receiver_method(module,260928096,&methods,method_count,&user_objects,&user_classes){invoke_ruby!(m,module,&[recv],a+1,pc);}handled=true;
                }
                #[cfg(any(op_module_include,op_module_prepend))] if !handled&&({#[cfg(op_module_include)]{hash==INCLUDE_ONE}#[cfg(not(op_module_include))]{false}}||{#[cfg(op_module_prepend)]{hash==PREPEND_ONE}#[cfg(not(op_module_prepend))]{false}})&&(is_user_class(recv)||recv==v_native(N_OBJECT_CLASS)){
                    if argc!=1{string_result!(Err::<Value,i64>(ERR_BASE+28));}let module=reg_get(&regs,depth,a+1);
                    if !is_user_class(module)||user_classes[user_class_index(module)].is_module==0{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let ci=if is_user_class(recv){user_class_index(recv)}else if let Some(i)=(0..user_class_count).find(|&i|user_classes[i].root_mixins){i}else{if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}let i=user_class_count;user_class_count+=1;user_classes[i]=EMPTY_USER_CLASS;user_classes[i].root_mixins=true;i};
                    if user_classes[ci].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    let mk=(user_class_index(module)+1) as ClassKey;let ck=(ci+1) as ClassKey;let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=build_lookup_chain(&user_classes,mk,&mut chain).unwrap_or(0);
                    if mk==ck||chain[..n].contains(&ck){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let prepend={#[cfg(op_module_prepend)]{hash==PREPEND_ONE}#[cfg(not(op_module_prepend))]{false}};
                    if !mixin_add(&mut user_classes,ck,mk,prepend){return ERR_BASE+130;}reg_set(&mut regs,depth,a,recv);handled=true;
                }
                #[cfg(op_module_include_query)] if !handled&&hash==INCLUDE_QUERY&&is_user_class(recv){
                    if argc!=1{string_result!(Err::<Value,i64>(ERR_BASE+28));}let module=reg_get(&regs,depth,a+1);if !is_user_class(module)||user_classes[user_class_index(module)].is_module==0{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=build_lookup_chain(&user_classes,(user_class_index(recv)+1) as ClassKey,&mut chain).unwrap_or(0);let yes=recv!=module&&chain[..n].contains(&((user_class_index(module)+1) as ClassKey));reg_set(&mut regs,depth,a,v_bool(yes));handled=true;
                }
                #[cfg(all(op_method_visibility_state,any(op_method_private,op_method_protected,op_method_public,op_method_module_function)))] if !handled&&(
                    {#[cfg(op_method_private)]{hash==PRIVATE}#[cfg(not(op_method_private))]{false}} ||
                    {#[cfg(op_method_protected)]{hash==PROTECTED}#[cfg(not(op_method_protected))]{false}} ||
                    {#[cfg(op_method_public)]{hash==PUBLIC}#[cfg(not(op_method_public))]{false}} ||
                    {#[cfg(op_method_module_function)]{hash==MODULE_FUNCTION}#[cfg(not(op_method_module_function))]{false}}
                )&&(is_user_class(recv)||is_user_sclass(recv)){
                    let visibility=if {#[cfg(op_method_private)]{hash==PRIVATE}#[cfg(not(op_method_private))]{false}}{1}
                        else if {#[cfg(op_method_protected)]{hash==PROTECTED}#[cfg(not(op_method_protected))]{false}}{2}
                        else if {#[cfg(op_method_module_function)]{hash==MODULE_FUNCTION}#[cfg(not(op_method_module_function))]{false}}{3}else{0};
                    let owner=if is_user_class(recv){(user_class_index(recv)+1) as ClassKey}else{singleton_key_from_index(user_sclass_index(recv))};
                    if argc==0{visibility_values[frame_visibility[depth]]=visibility;}else{
                        for i in 0..argc{let name=reg_get(&regs,depth,a+1+i);let h=match symbol_hash_value(name){Some(h)=>h,None=>{string_result!(Err::<Value,i64>(ERR_BASE+268));0}};
                            let mut m=match method_lookup(&methods,method_count,&user_classes,owner,h){Some(m)=>m,None=>{let msg=arena_put_lit(b"method not defined",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,msg,284);}};m.class=owner;m.visibility=if visibility==3{1}else{visibility};
                            let j=(0..method_count).find(|&j|{let x=meth_get(&methods,j);x.class==owner&&x.hash==h}).unwrap_or(method_count);if j==method_count{if method_count>=MAX_METHODS{return ERR_BASE+36;}method_count+=1;}meth_set(&mut methods,j,m);
                            if visibility==3{m.class=singleton_key_from_index(user_class_index(recv));m.visibility=0;let j=(0..method_count).find(|&j|{let x=meth_get(&methods,j);x.class==m.class&&x.hash==h}).unwrap_or(method_count);if j==method_count{if method_count>=MAX_METHODS{return ERR_BASE+36;}method_count+=1;}meth_set(&mut methods,j,m);}
                        }
                    }reg_set(&mut regs,depth,a,recv);handled=true;
                }
                #[cfg(all(op_method_hooks,any(op_method_remove,op_method_undef)))] if !handled&&(
                    {#[cfg(op_method_remove)]{hash==REMOVE_METHOD}#[cfg(not(op_method_remove))]{false}} ||
                    {#[cfg(op_method_undef)]{hash==UNDEF_METHOD}#[cfg(not(op_method_undef))]{false}}
                )&&(is_user_class(recv)||is_user_sclass(recv)||native_class_key(recv).is_some())&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    let remove={#[cfg(op_method_remove)]{hash==REMOVE_METHOD}#[cfg(not(op_method_remove))]{false}};
                    let ci=if is_user_class(recv){user_class_index(recv)}else if is_user_sclass(recv){user_sclass_index(recv)}else{MAX_CLASSES};
                    if remove&&ci<MAX_CLASSES&&user_classes[ci].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    if kw_raw!=0||argc>=MAX_REGS{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut args=[V_NIL;MAX_REGS];for i in 0..argc{args[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                    let index=if remove{245}else{247};let method=Method{irep:(ni-ITER_IREPS.len()+core_index(index)) as IrepId,..EMPTY_METHOD};
                    invoke_ruby!(method,recv,&args[..argc],a,pc);
                }
                #[cfg(op_method_hooks)] if !handled&&matches!(hash,3142654947|4225434523)&&(is_user_class(recv)||is_user_sclass(recv)||native_class_key(recv).is_some())&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}reg_set(&mut regs,depth,a,V_NIL);handled=true;
                }
                #[cfg(op_method_hooks)] if !handled&&matches!(hash,3764662410|1915379198)&&native_class_key(recv).is_some(){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
                    let owner=native_class_key(recv).unwrap();let name=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let symbol=if is_str(name){let stable=string_result!(str_concat_raw(v_str(false,0,0),name,&mut arena_used_now).ok_or(ERR_BASE+272));string_result!(intern_value(stable,ireps,ni,len))}else if name!=V_TRUE&&symbol_hash_value(name).is_some(){name}else{string_result!(Err::<Value,i64>(ERR_BASE+268))};
                    let h=symbol_hash_value(symbol).unwrap();let own=method_lookup_exact(&methods,method_count,owner,h);
                    if hash==1915379198{
                        if native_method_resolve(owner,h,&methods,method_count).is_none(){string_result!(Err::<Value,i64>(ERR_BASE+278));}
                        if !method_define(&mut methods,&mut method_count,owner,h,IREP_UNDEF as usize){return ERR_BASE+36;}
                    }else{
                        if own.is_some_and(|m|m.irep==IREP_HOST)|| (own.is_none()&&!native_owns(owner,h)){string_result!(Err::<Value,i64>(ERR_BASE+278));}
                        // Removing a runtime override exposes ancestors, never the replaced builtin.
                        if !method_define(&mut methods,&mut method_count,owner,h,IREP_HOST as usize){return ERR_BASE+36;}
                    }
                    reg_set(&mut regs,depth,a,symbol);handled=true;
                }
                #[cfg(op_method_hooks)] if !handled&&matches!(hash,3764662410|1915379198)&&(is_user_class(recv)||is_user_sclass(recv)){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
                    let ci=if is_user_class(recv){user_class_index(recv)}else{user_sclass_index(recv)};
                    if user_classes[ci].frozen{string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    let owner=if is_user_class(recv){(ci+1) as ClassKey}else{singleton_key_from_index(ci)};
                    let name=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let symbol=if is_str(name){let stable=string_result!(str_concat_raw(v_str(false,0,0),name,&mut arena_used_now).ok_or(ERR_BASE+272));string_result!(intern_value(stable,ireps,ni,len))}else if name!=V_TRUE&&symbol_hash_value(name).is_some(){name}else{string_result!(Err::<Value,i64>(ERR_BASE+268))};
                    let h=symbol_hash_value(symbol).unwrap();
                    if hash==1915379198 {
                        if method_lookup(&methods,method_count,&user_classes,owner,h).is_none_or(|m|m.irep==IREP_UNDEF){string_result!(Err::<Value,i64>(ERR_BASE+278));}
                        if !method_define(&mut methods,&mut method_count,owner,h,IREP_UNDEF as usize){return ERR_BASE+36;}
                    }else{
                        let slot=string_result!((0..method_count).find(|&j|{let m=meth_get(&methods,j);m.class==owner&&m.hash==h}).ok_or(ERR_BASE+278));
                        method_count-=1;let last=meth_get(&methods,method_count);meth_set(&mut methods,slot,last);
                    }
                    reg_set(&mut regs,depth,a,symbol);handled=true;
                }
                #[cfg(op_attr)] if hash==279460018{hash=H_ATTR_READER;}
                #[cfg(op_attr)] if matches!(hash,H_ATTR_READER|H_ATTR_WRITER|H_ATTR_ACCESSOR) {
                    let mut owner=if is_user_class(recv){Some((user_class_index(recv)+1) as ClassKey)}else{None};
                    #[cfg(op_sclass)] if is_user_sclass(recv){owner=Some(singleton_key_from_index(user_sclass_index(recv)));}
                    if let Some(owner)=owner {
                        if kw_raw!=0{return ERR_BASE+28;}
                        for k in 0..argc {
                            let mut name=reg_get(&regs,depth,a+1+k);
                            #[cfg(op_splat_call)] if packed_args{name=array_index(reg_get(&regs,depth,a+1),k as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}
                            if name==V_NIL{continue;}
                            if !is_str(name){name=match symbol_hash_value(name).and_then(|h|symbol_name_by_hash(ireps,ni,h,len)){Some(v)=>v,None=>return ERR_BASE+268};}
                            let n=str_len(name);if n==0{string_result!(Err::<Value,i64>(ERR_BASE+278));}
                            let mut mh=2166136261u32;let mut ih=(2166136261u32^b'@' as u32).wrapping_mul(16777619);
                            for j in 0..n {
                                let b=str_byte(name,j);if !(b==b'_'||b.is_ascii_alphabetic()||(j>0&&b.is_ascii_digit())){string_result!(Err::<Value,i64>(ERR_BASE+278));}
                                mh=(mh^b as u32).wrapping_mul(16777619);ih=(ih^b as u32).wrapping_mul(16777619);
                            }
                            #[cfg(all(op_attr,op_intern))] if symbol_name_by_hash(ireps,ni,ih,len).is_none(){
                                let prefix=string_result!(arena_put_lit(b"@",&mut arena_used_now).ok_or(ERR_BASE+272));
                                let full=string_result!(str_concat_raw(prefix,name,&mut arena_used_now).ok_or(ERR_BASE+272));
                                string_result!(intern_value(full,ireps,ni,len));
                            }
                            for writer in 0..2 {
                                if (writer==0&&hash==H_ATTR_WRITER)||(writer==1&&hash==H_ATTR_READER){continue;}
                                let h=if writer==0{mh}else{(mh^b'=' as u32).wrapping_mul(16777619)};
                                if !method_define(&mut methods,&mut method_count,owner,h,if writer==0{IREP_ATTR as usize}else{IREP_ATTR_WRITE as usize}){return ERR_BASE+36;}
                                for i in 0..method_count{let mut m=meth_get(&methods,i);if m.class==owner&&m.hash==h{m.attr_ivar=ih;meth_set(&mut methods,i,m);break;}}
                            }
                        }
                        reg_set(&mut regs,depth,a,V_NIL);handled=true;
                    }
                }
                #[cfg(op_iteration)] if ir.code as usize>=MAX_PROGRAM && matches!(hash,H_ITER_SIZE|H_ITER_GET|H_ITER_HASH|H_ITER_KEY) {
                    if argc!=if matches!(hash,H_ITER_SIZE|H_ITER_HASH){0}else{1} || kw_raw!=0{return ERR_BASE+28;}
                    let mut index=0i64;
                    if matches!(hash,H_ITER_GET|H_ITER_KEY){let v=reg_get(&regs,depth,a+1);if !is_int(v){return ERR_BASE+268;}index=as_int(v);}
                    let mut result=if hash==H_ITER_HASH {Some(v_bool(is_hash(recv)))}else{None};
                    if hash!=H_ITER_HASH && is_array(recv) {
                        result=Some(if hash==H_ITER_SIZE{v_int(arr_get(&array_objs,as_array(recv)).len as i64)}else{array_index(recv,index,&array_objs,&array_elems).unwrap_or(V_NIL)});
                    }
                    #[cfg(op_range)] if hash!=H_ITER_HASH && is_range(recv) {
                        let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];
                        if !is_int(r.begin)||!is_int(r.end){return ERR_BASE+268;}
                        let begin=as_int(r.begin);let end=as_int(r.end);let count=(end-begin+if r.exclude{0}else{1}).max(0);
                        if count>INT_MAX_VALUE{return ERR_BASE+267;}
                        result=Some(if hash==H_ITER_SIZE{v_int(count)}else if index<0||index>=count{V_NIL}else{v_int(begin+index)});
                    }
                    #[cfg(op_hash)] if hash!=H_ITER_HASH && is_hash(recv) {
                        let o=hash_get_obj(&hash_objs,as_hash(recv));
                        result=Some(if hash==H_ITER_SIZE {v_int(o.len as i64)}else if index<0 || index>=o.len as i64 {V_NIL}else {hash_elem_get(&hash_elems,o.start as usize+2*index as usize+if hash==H_ITER_KEY{0}else{1})});
                    }
                    if let Some(v)=result{reg_set(&mut regs,depth,a,v);handled=true;}
                }
                #[cfg(op_range_new)] if !handled && recv==v_native(6010) && hash==H_NEW {
                    if argc<2||argc>3||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut args=[V_NIL;3];for j in 0..argc{let mut arg=reg_get(&regs,depth,a+j+1);#[cfg(op_splat_call)] if packed_args{arg=array_index(reg_get(&regs,depth,a+1),j as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}args[j]=arg;}
                    if args[0]!=V_NIL&&args[1]!=V_NIL&&range_cmp(args[0],args[1],&floats).is_none(){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    if range_count>=MAX_RANGES{return ERR_BASE+265;}let i=range_count;range_count+=1;ranges[i]=RangeObj{begin:args[0],end:args[1],exclude:argc==3&&!falsy(args[2])};
                    reg_set(&mut regs,depth,a,v_native(N_RANGE_BASE+i as u64));handled=true;
                }
                #[cfg(any(op_range_initialize,op_range_initialize_copy))] if !handled && is_range(recv)&&(
                    {#[cfg(op_range_initialize)]{hash==3465713227}#[cfg(not(op_range_initialize))]{false}} ||
                    {#[cfg(op_range_initialize_copy)]{hash==1234590049}#[cfg(not(op_range_initialize_copy))]{false}}
                ){
                    string_result!(Err::<Value,i64>(ERR_BASE+278));
                }
                #[cfg(any(op_range_eq,op_range_eql))] if !handled && is_range(recv)&&(
                    {#[cfg(op_range_eq)]{hash==2431966415}#[cfg(not(op_range_eq))]{false}} ||
                    {#[cfg(op_range_eql)]{hash==416126566}#[cfg(not(op_range_eql))]{false}}
                ){
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut arg=reg_get(&regs,depth,a+1);#[cfg(op_splat_call)] if packed_args{arg=array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    reg_set(&mut regs,depth,a,v_bool(range_equal(recv,arg,hash==416126566,&ranges,&floats)));handled=true;
                }
                #[cfg(op_range_hash)] if !handled && is_range(recv)&&hash==3469047761{
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];reg_set(&mut regs,depth,a,v_int(range_hash(r,&floats) as i64));handled=true;
                }
                #[cfg(any(op_range_dup,op_range_clone))] if !handled && is_range(recv)&&(
                    {#[cfg(op_range_dup)]{hash==3543200294}#[cfg(not(op_range_dup))]{false}} ||
                    {#[cfg(op_range_clone)]{hash==730356610}#[cfg(not(op_range_clone))]{false}}
                ){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];if range_count>=MAX_RANGES{return ERR_BASE+265;}let i=range_count;range_count+=1;ranges[i]=r;reg_set(&mut regs,depth,a,v_native(N_RANGE_BASE+i as u64));handled=true;
                }
                #[cfg(any(op_range_to_s,op_range_inspect))] if !handled && is_range(recv)&&(
                    {#[cfg(op_range_to_s)]{hash==H_TO_S}#[cfg(not(op_range_to_s))]{false}} ||
                    {#[cfg(op_range_inspect)]{hash==211395095}#[cfg(not(op_range_inspect))]{false}}
                ){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];let value=string_result!(range_text(r,hash==211395095,&floats,&mut arena_used_now));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_range_first,op_range_last))] if !handled && is_range(recv)&&(
                    {#[cfg(op_range_first)]{hash==1216469057}#[cfg(not(op_range_first))]{false}} ||
                    {#[cfg(op_range_last)]{hash==1675745305}#[cfg(not(op_range_last))]{false}}
                ){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];reg_set(&mut regs,depth,a,if hash==1216469057{r.begin}else{r.end});handled=true;
                }
                #[cfg(op_range_to_a)] if !handled && is_range(recv)&&hash==619415872{
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];let value=string_result!(range_to_array(r,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_range_begin)] if !handled && is_range(recv) && hash==H_RANGE_BEGIN {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];reg_set(&mut regs,depth,a,r.begin);handled=true;
                }
                #[cfg(op_range_end)] if !handled && is_range(recv) && hash==H_RANGE_END {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];reg_set(&mut regs,depth,a,r.end);handled=true;
                }
                #[cfg(op_range_exclude_end)] if !handled && is_range(recv) && hash==H_RANGE_EXCLUDE {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];reg_set(&mut regs,depth,a,v_bool(r.exclude));handled=true;
                }
                #[cfg(op_range_include)] if !handled && is_range(recv) && hash==H_RANGE_INCLUDE {
                    if argc!=1 || kw_raw!=0{return ERR_BASE+28;}
                    let mut value=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args {value=array_index(value,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];reg_set(&mut regs,depth,a,v_bool(range_contains(r,value,#[cfg(op_float)] &floats)));handled=true;
                }
                #[cfg(op_range_member)] if !handled && is_range(recv) && hash==H_RANGE_MEMBER {
                    if argc!=1 || kw_raw!=0{return ERR_BASE+28;}
                    let mut value=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args {value=array_index(value,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];reg_set(&mut regs,depth,a,v_bool(range_contains(r,value,#[cfg(op_float)] &floats)));handled=true;
                }
                #[cfg(op_range_case_equal)] if !handled && is_range(recv) && hash==H_RANGE_CASE {
                    if argc!=1 || kw_raw!=0{return ERR_BASE+28;}
                    let mut value=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args {value=array_index(value,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let r=ranges[(native_id(recv)-N_RANGE_BASE) as usize];reg_set(&mut regs,depth,a,v_bool(range_contains(r,value,#[cfg(op_float)] &floats)));handled=true;
                }
                #[cfg(op_range)] if !handled && is_range(recv) {
                    let i=(native_id(recv)-N_RANGE_BASE) as usize;if i>=range_count{return ERR_BASE+265;}let r=ranges[i];
                    #[cfg(op_iteration)] if hash==H_SUM && !has_block {
                        if argc>1||kw_raw!=0{return ERR_BASE+28;}
                        let mut initial=if argc==0{v_int(0)}else{reg_get(&regs,depth,a+1)};
                        #[cfg(op_splat_call)] if argc==1&&packed_args{initial=array_index(initial,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                        if is_int(r.begin)&&is_int(r.end)&&is_int(initial){
                            let n=match range_integer_sum(as_int(r.begin),as_int(r.end),r.exclude,as_int(initial)){Ok(n)=>n,Err(e)=>return e};
                            reg_set(&mut regs,depth,a,v_int(n));handled=true;
                        }
                    }
                }
                #[cfg(op_blkpush)] if matches!(hash,H_BLOCK_GIVEN|3038468176) && {#[cfg(op_object)]{(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none())}#[cfg(not(op_object))]{true}} {
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let given=frame_block[depth]!=V_NIL;#[cfg(op_kernel_blocks)] let given=frame_block_query[depth];
                    reg_set(&mut regs,depth,a,v_bool(given));handled=true;
                }
                #[cfg(op_exception)]
                if hash==H_RAISE && argc<=2 {
                    pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;}
                    let previous_exc=pending_exc;
                    let cls=if argc==2 {reg_get(&regs,depth,a+1)} else {v_native(N_STDERR_CLASS)};
                    let eid=if is_native(cls)&&native_id(cls)==N_ARGERR_CLASS {N_ARGERR_EXC}else{N_STDERR_EXC}; pending_exc=v_native(eid);
                    #[cfg(op_message)] {
                        let arg=reg_get(&regs,depth,a+1);
                        if argc==0 {
                            pending_exc=if exc_class(previous_exc)!=0{previous_exc}else{let message=string_result!(exception_default(N_RUNTIME_CLASS,&mut arena_used_now).ok_or(ERR_BASE+272));string_result!(exception_new(N_RUNTIME_CLASS,message,&mut exception_messages,&mut exception_count).ok_or(ERR_BASE+274))};
                        } else if argc==1 && exc_class(arg)!=0 && !(is_native(arg)&&native_id(arg)>=100&&native_id(arg)<=121) {pending_exc=arg;}
                        else {
                            if (argc==2 && !(is_native(arg)&&native_id(arg)>=100&&native_id(arg)<=121)) || (argc==1 && !is_str(arg) && !(is_native(arg)&&native_id(arg)>=100&&native_id(arg)<=121)){return ERR_BASE+268;}
                            let class=if is_native(arg) && native_id(arg)>=100 && native_id(arg)<=121{native_id(arg)}else{N_RUNTIME_CLASS};
                            let message=if argc==2{reg_get(&regs,depth,a+2)}else if is_str(arg){arg}else{match exception_default(class,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272}};
                            if !is_str(message){return ERR_BASE+268;}
                            pending_exc=match exception_new(class,message,&mut exception_messages,&mut exception_count){Some(v)=>v,None=>return ERR_BASE+274};
                        }
                    }
                    #[cfg(op_exception_backtrace)] if native_id(pending_exc)>=N_MESSAGE_BASE&&exc_class(pending_exc)!=0{exception_raised[((native_id(pending_exc)-N_MESSAGE_BASE)%32) as usize]=true;}
                    let mut d=depth; let mut pos=op_pc; let mut found=None; loop {let hir=irep_get(ireps,frame_irep[d] as usize);if let Some(t)=catch_target(hir,pos){found=Some((d,t));break;}if d==0{break;}d-=1;pos=(frame_pc[d] as usize).saturating_sub(1);} if let Some((d,t))=found{depth=d;frame_pc[d]=t as u32;continue;} #[cfg(op_message)] unsafe{LAST_ERROR_CLASS=exc_class(pending_exc) as u32;LAST_ERROR_MESSAGE=if native_id(pending_exc)>=N_MESSAGE_BASE{exception_messages[((native_id(pending_exc)-N_MESSAGE_BASE)%32) as usize]}else{V_NIL};} return ERR_BASE+96;
                }
                #[cfg(op_closure)] if is_closure(recv){
                    if hash==H_INDEX_GET{hash=H_CALL;}
                    #[cfg(op_proc_parameters)] if hash==1218784985{
                        if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                        let value=string_result!(proc_parameters(recv,irep_get(ireps,as_proc(recv)),ireps,ni,len,&mut arena_used_now,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,value);handled=true;
                    }
                    #[cfg(any(op_proc_lambda_query,op_proc_to_proc,op_proc_call_alias,op_proc_inspect))] {
                        #[cfg(op_proc_inspect)] if hash==211395095 || hash==H_TO_S {
                            if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                            // There is no retained debug section in the compiled VM image.
                            let mut text=[0u8;40];let prefix=b"#<Proc:0x";text[..prefix.len()].copy_from_slice(prefix);let mut len=prefix.len();
                            let id=(closure_env(recv)<<8)|as_proc(recv);let digits=b"0123456789abcdef";let mut shift=usize::BITS as usize-4;let mut started=false;
                            loop{let d=(id>>shift)&15;if d!=0||started||shift==0{text[len]=digits[d];len+=1;started=true;}if shift==0{break;}shift-=4;}
                            text[len..len+4].copy_from_slice(b" -:-");len+=4;
                            if closure_strict(recv){text[len..len+9].copy_from_slice(b" (lambda)");len+=9;}text[len]=b'>';len+=1;
                            let value=string_result!(arena_put_bytes(text.as_ptr(),len,&mut arena_used_now).ok_or(ERR_BASE+272));reg_set(&mut regs,depth,a,value);handled=true;
                        }
                        #[cfg(op_proc_call_alias)] if matches!(hash,595054838|1821831854){hash=H_CALL;}
                        #[cfg(any(op_proc_lambda_query,op_proc_to_proc))] if
                            ({#[cfg(op_proc_lambda_query)]{hash==3398578767}#[cfg(not(op_proc_lambda_query))]{false}} ||
                             {#[cfg(op_proc_to_proc)]{hash==1672610821}#[cfg(not(op_proc_to_proc))]{false}}) {
                            if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                            #[cfg(op_proc_lambda_query)] if hash==3398578767{reg_set(&mut regs,depth,a,v_bool(closure_strict(recv)));handled=true;}
                            #[cfg(op_proc_to_proc)] if hash==1672610821{reg_set(&mut regs,depth,a,recv);handled=true;}
                        }
                    }
                    if hash==1050066298||hash==3469047761{
                        if argc!=0||kw_raw!=0{return ERR_BASE+28;}
                        let n=if hash==3469047761{((closure_env(recv)<<8)|as_proc(recv)) as i64}else{
                            let proc_ir=irep_get(ireps,as_proc(recv));let at=proc_ir.code as usize;
                            if normalize_opcode(byte(at))!=52{0}else{let raw=((byte(at+1) as u32)<<16)|((byte(at+2) as u32)<<8)|byte(at+3) as u32;let required=((raw>>18)&31)+((raw>>7)&31);let optional=(raw>>13)&31;let rest=(raw>>12)&1;if rest!=0||(closure_strict(recv)&&optional!=0){-(required as i64)-1}else{required as i64}}
                        };reg_set(&mut regs,depth,a,v_int(n));handled=true;
                    }
                }
                #[cfg(op_enumerable)] if hash==1672610821 && recv!=V_TRUE && symbol_hash_value(recv).is_some(){
                    if argc!=0||kw_raw!=0{return ERR_BASE+28;}if env_count>=MAX_ENVS{return ERR_BASE+98;}let e=env_count;env_count+=1;env_parent[e]=NO_ENV;env_values[e*MAX_REGS]=recv;
                    reg_set(&mut regs,depth,a,v_closure(ni-ITER_IREPS.len()+core_index(44),e,0,0,true,false));frame_pc[depth]=pc as u32;continue;
                }
                #[cfg(op_sprintf)] if !handled&&hash==1762183403{
                    if argc!=5||kw_raw!=0{raise_arity!(argc,5,5);}
                    let v=reg_get(&regs,depth,a+1);let k=reg_get(&regs,depth,a+2);let w=reg_get(&regs,depth,a+3);let p=reg_get(&regs,depth,a+4);let f=reg_get(&regs,depth,a+5);
                    if !is_int(k)||!is_int(w)||!is_int(p)||!is_int(f){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let value=string_result!(sprintf_field(v,as_int(k) as u8,as_int(w),as_int(p),as_int(f),&floats,&mut arena_used_now));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_kernel_method_name)] if !handled&&hash==2971961688&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}let h=frame_method_hash[depth];reg_set(&mut regs,depth,a,if h==0{V_NIL}else{v_symbol(h)});handled=true;
                }
                #[cfg(op_kernel_callee_name)] if !handled&&hash==398363555&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}let h=frame_method_hash[depth];reg_set(&mut regs,depth,a,if h==0{V_NIL}else{v_symbol(h)});handled=true;
                }
                #[cfg(op_kernel_parse_integer)] if !handled&&hash==2230878591&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=2||kw_raw!=0{raise_arity!(argc,2,2);}let v=reg_get(&regs,depth,a+1);if !is_str(v){string_result!(Err::<Value,i64>(ERR_BASE+268));}let b=reg_get(&regs,depth,a+2);if !is_int(b){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let value=string_result!(kernel_integer(v,as_int(b)));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_kernel_parse_float)] if !handled&&hash==1853592571&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}let v=reg_get(&regs,depth,a+1);if !is_str(v){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let value=string_result!(kernel_float(v,&mut floats,&mut float_count));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_instance_exec)] if !handled&&(hash==3291384602 || {#[cfg(any(op_class_exec,op_module_exec))]{
                    ((cfg!(op_class_exec)&&hash==481355737)||(cfg!(op_module_exec)&&hash==17891379))&&class_ext_receiver(recv)
                }#[cfg(not(any(op_class_exec,op_module_exec)))]{false}})&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if !is_closure(passed_block){let message=arena_put_lit(b"no block given",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,message,28);}
                    if argc>=MAX_REGS{raise_arity!(argc,0,MAX_REGS-1);}
                    if depth+1>=MAX_FRAMES{return ERR_BASE+97;}
                    if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                    let nd=depth+1;frame_pc[depth]=pc as u32;
                    frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}next_frame_token=advance_frame_token(next_frame_token);frame_proc[nd]=passed_block;#[cfg(op_regexp_backref)]{backref_blocks[nd]=true;}frame_native_block[nd]=true;
                    #[cfg(op_kernel_hooks)] {frame_return_filter[nd]=0;}
                    frame_irep[nd]=as_proc(passed_block) as IrepId;frame_pc[nd]=0;frame_ret[nd]=a as u8;frame_argc[nd]=argc as u8;
                    frame_target[nd]=recv;frame_new_result[nd]=V_NIL;frame_method_class[nd]=0;frame_method_hash[nd]=0;
                    #[cfg(op_method_visibility_state)] {frame_visibility[nd]=env_visibility[closure_env(passed_block)];
                        if hash!=3291384602&&closure_home(passed_block)==1{
                            if top_exec_visibility==usize::MAX{if visibility_count>=MAX_ENVS{return ERR_BASE+98;}top_exec_visibility=visibility_count;visibility_count+=1;visibility_values[top_exec_visibility]=1;}
                            frame_visibility[nd]=top_exec_visibility;
                        }
                    }
                    #[cfg(op_mixin)] {frame_lookup_class[nd]=0;}
                    frame_upenv[nd]=closure_env(passed_block) as u16;frame_own_env[nd]=NO_ENV;frame_block[nd]=V_NIL;
                    #[cfg(op_kernel_blocks)] {frame_block_query[nd]=env_block_query[closure_env(passed_block)];}
                    let kwok=if kwstar{kw_copy_hash(reg_get(&regs,depth,a+1+pos_slots),nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total,&hash_objs,&hash_elems,hash_obj_count)}else{kw_copy_call(&regs,depth,a,pos_slots,kwc,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total)};
                    if !kwok{return ERR_BASE+131;}
                    reg_set(&mut regs,nd,0,recv);
                    for k in 0..argc{let v=if packed_args{array_index(reg_get(&regs,depth,a+1),k as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+k)};reg_set(&mut regs,nd,k+1,v);}
                    depth=nd;continue;
                }
                #[cfg(all(op_object,op_closure))] if !handled&&matches!(hash,627254710|514047560|3330729133)&&(hash==3330729133||is_user_class(recv)||is_user_sclass(recv))&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0||!is_closure(passed_block){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    if depth+1>=MAX_FRAMES{return ERR_BASE+27;}
                    if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                    let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}frame_pc[depth]=pc as u32;frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=true;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;}next_frame_token=advance_frame_token(next_frame_token);frame_proc[nd]=passed_block;#[cfg(op_regexp_backref)]{backref_blocks[nd]=true;}
                    frame_irep[nd]=as_proc(passed_block) as IrepId;frame_pc[nd]=0;frame_ret[nd]=a as u8;frame_argc[nd]=1;frame_target[nd]=recv;#[cfg(op_method_visibility_state)]{if visibility_count>=MAX_ENVS{return ERR_BASE+98;}frame_visibility[nd]=visibility_count;visibility_count+=1;}frame_new_result[nd]=V_NIL;frame_method_class[nd]=0;frame_method_hash[nd]=0;
                    #[cfg(op_mixin)]{frame_lookup_class[nd]=0;}frame_upenv[nd]=closure_env(passed_block) as u16;frame_own_env[nd]=NO_ENV;frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=env_block_query[closure_env(passed_block)];}
                    #[cfg(op_keywords)]{frame_kw_count[nd]=0;frame_kw_used[nd]=0;frame_kw_declared_count[nd]=0;frame_kwrest_reg[nd]=255;frame_kw_declared_total[nd]=0;}
                    #[cfg(op_sclass)] if hash==3330729133 {
                        if is_user_class(recv){frame_target[nd]=v_user_sclass(user_class_index(recv));}
                        else if !is_int(recv)&&!(recv!=V_TRUE&&symbol_hash_value(recv).is_some())&& !{#[cfg(op_float)]{is_float(recv)}#[cfg(not(op_float))]{false}} {
                            let ci=if let Some(i)=(0..user_class_count).find(|&i|user_classes[i].attached_valid&&user_classes[i].attached==recv){i}else{
                                if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}let i=user_class_count;user_class_count+=1;let mut c=EMPTY_USER_CLASS;c.attached=recv;c.attached_valid=true;
                                #[cfg(op_class_vars)] if is_user_object(recv){c.frozen=user_objects[user_object_index(recv)].frozen;}user_classes[i]=c;i
                            };frame_target[nd]=v_user_class(ci);
                        }else{frame_target[nd]=V_NIL;}
                    }
                    reg_set(&mut regs,nd,0,recv);reg_set(&mut regs,nd,1,recv);depth=nd;continue;
                }
                #[cfg(op_closure)]
                if hash==H_CALL && is_closure(recv) {
                    if argc>=MAX_REGS{return ERR_BASE+28;}
                    if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                    let mut callee=as_proc(recv); #[cfg(op_enumerable)] if callee==ni-ITER_IREPS.len()+core_index(44) && closure_home(recv)==0 && argc!=1{callee=ni-ITER_IREPS.len()+core_index(43);} if depth+1>=MAX_FRAMES{return ERR_BASE+97;} frame_pc[depth]=pc as u32; let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}
                    #[cfg(op_closure)] { frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;} next_frame_token=advance_frame_token(next_frame_token); frame_proc[nd]=recv;#[cfg(op_regexp_backref)]{backref_blocks[nd]=true;} }
                    #[cfg(op_keywords)] {
                        let kwok = if kwstar {
                            #[cfg(all(op_kw_splat,op_hash))] { let hv=reg_get(&regs,depth,a+1+pos_slots); kw_copy_hash(hv,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total,&hash_objs,&hash_elems,hash_obj_count) }
                            #[cfg(not(all(op_kw_splat,op_hash)))] { false }
                        } else { kw_copy_call(&regs,depth,a,pos_slots,kwc,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total) };
                        if !kwok { string_result!(Err::<Value,i64>(ERR_BASE+28)); }
                    }
                    frame_irep[nd]=callee as IrepId;frame_pc[nd]=0;frame_ret[nd]=a as u8;frame_argc[nd]=argc as u8;frame_target[nd]=frame_target[depth];#[cfg(op_object)]{frame_new_result[nd]=V_NIL;}frame_upenv[nd]=closure_env(recv) as u16;#[cfg(op_method_visibility_state)]{frame_visibility[nd]=env_visibility[closure_env(recv)];frame_target[nd]=env_target[closure_env(recv)];}frame_own_env[nd]=NO_ENV;#[cfg(op_blkpush)]{frame_block[nd]=passed_block;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=env_block_query[closure_env(recv)];}}reg_set(&mut regs,nd,0,env_values[closure_env(recv)*MAX_REGS]);let mut k=0usize;while k<argc{let av=if packed_args { #[cfg(op_splat_call)] { let ar=reg_get(&regs,depth,a+1); match array_index(ar,k as i64,&array_objs,&array_elems){Some(v)=>v,None=>return ERR_BASE+151} } #[cfg(not(op_splat_call))] {V_NIL} } else {reg_get(&regs,depth,a+1+k)};reg_set(&mut regs,nd,k+1,av);#[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,k,av);k+=1;}depth=nd;continue;
                }

                #[cfg(op_kernel_proc)] if !handled && hash==3963498465 && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    if !is_closure(passed_block){let message=arena_put_lit(b"tried to create Proc object without a block",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,message,28);}
                    reg_set(&mut regs,depth,a,closure_set_orphan(closure_set_strict(passed_block,false),true));handled=true;
                }
                #[cfg(op_closure)]
                if !handled && has_block && argc==0 && hash==H_LAMBDA {
                    #[cfg(op_blkpush)] {
                        if !is_closure(passed_block) { return ERR_BASE+160; }
                        reg_set(&mut regs,depth,a,closure_set_strict(passed_block,true)); handled=true;
                    }
                    #[cfg(not(op_blkpush))] { return ERR_BASE+160; }
                }

                #[cfg(op_uzumibi)]
                {
                    if !handled && hash==H_DEBUG_CONSOLE { reg_set(&mut regs,depth,a,V_NIL); handled=true; }
                    if !handled && is_native(recv) && native_id(recv)==N_REQUEST && argc==0 {
                        let request_kind=unsafe { REQUEST_KIND };
                        let input_a_len=unsafe { REQUEST_A_LEN };
                        let input_b_len=unsafe { REQUEST_B_LEN };
                        if hash==H_PARAMS {
                            #[cfg(op_hash)] {
                                let keyhash=if request_kind==RK_RAND { H_SEED } else { H_KEY };
                                let sval=match arena_put_input(0,input_a_len,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+170};
                                let hv=match hash_single(v_symbol(keyhash),sval,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+171};
                                reg_set(&mut regs,depth,a,hv); handled=true;
                            }
                        } else if hash==H_BODY {
                            let sv=if request_kind==RK_KV_POST { match arena_put_input(input_a_len,input_b_len,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+172} } else { match arena_put_lit(b"",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+172} };
                            reg_set(&mut regs,depth,a,sv); handled=true;
                        } else if hash==H_HEADERS {
                            #[cfg(op_hash)] {
                                let k=match arena_put_lit(b"user-agent",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+173};
                                let v=match arena_put_lit(b"chiburu",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+173};
                                let hv=match hash_single(k,v,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+174};
                                reg_set(&mut regs,depth,a,hv); handled=true;
                            }
                        } else if hash==H_COOKIE {
                            #[cfg(op_hash)] {
                                let hv=if request_kind==RK_USERS {
                                    let k=match arena_put_lit(b"CF_Authorization",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+175};
                                    let v=match arena_put_input(0,input_a_len,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+175};
                                    match hash_single(k,v,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+175}
                                } else { match hash_empty(&mut hash_objs,&mut hash_obj_count){Some(v)=>v,None=>return ERR_BASE+175} };
                                reg_set(&mut regs,depth,a,hv); handled=true;
                            }
                        }
                    }
                }

                #[cfg(op_block)]
                {
                    if has_block && is_native(recv) && native_id(recv)==N_APP_CLASS && argc==1 && (hash==H_GET || hash==H_POST) {
                        let path=reg_get(&regs,depth,a+1);
                        let blk=reg_get(&regs,depth,a+argc+1);
                        if !is_str(path) || (blk & TAG_MASK)!=TAG_PROC || routes_used>=MAX_ROUTES { return ERR_BASE+58; }
                        route_set(&mut routes,routes_used,Route{path,irep:as_proc(blk) as IrepId,method:if hash==H_GET{0}else{1}});
                        routes_used+=1; reg_set(&mut regs,depth,a,V_NIL); handled=true;
                    }
                    if !handled && is_native(recv) && native_id(recv)==N_RESPONSE && argc==1 {
                        let x=reg_get(&regs,depth,a+1);
                        if hash==H_STATUS_SET {
                            if !is_int(x) { return ERR_BASE+59; } response_status_now=as_int(x) as i32; handled=true;
                        } else if hash==H_HEADERS_SET {
                            if !is_hash(x) { return ERR_BASE+60; } response_headers=x; handled=true;
                        } else if hash==H_BODY_SET {
                            if !is_str(x) { return ERR_BASE+61; } response_body=x; handled=true;
                        }
                        if handled { reg_set(&mut regs,depth,a,x); }
                    }
                }

                #[cfg(op_uzumibi)]
                if !handled && is_native(recv) && native_id(recv)==N_RESPONSE && hash==H_RETURN && argc==3 {
                    let st=reg_get(&regs,depth,a+1); let hd=reg_get(&regs,depth,a+2); let bd=reg_get(&regs,depth,a+3);
                    if !is_int(st)||!is_hash(hd)||!is_str(bd){return ERR_BASE+176;}
                    response_status_now=as_int(st) as i32; response_headers=hd; response_body=bd; reg_set(&mut regs,depth,a,recv); handled=true;
                }

                if !handled && is_native(recv) {
                    let id=native_id(recv);
                    #[cfg(op_sclass)] if hash==H_NEW&&(is_user_sclass(recv)||(is_user_class(recv)&&user_classes[user_class_index(recv)].attached_valid)){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    #[cfg(op_data)] if recv==v_user_class(data_base)&&hash==H_NEW{let msg=arena_put_lit(b"undefined method 'new' for Data",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,msg,26);}
                    #[cfg(op_dynamic_class)]
                    if ((matches!(id,6011|6012) || {#[cfg(op_struct)]{recv==v_user_class(struct_base)}#[cfg(not(op_struct))]{false}}) && hash==H_NEW) || {#[cfg(op_data)]{recv==v_user_class(data_base)&&hash==H_DATA_DEFINE&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()}#[cfg(not(op_data))]{false}} {
                        let building_data={#[cfg(op_data)]{recv==v_user_class(data_base)&&hash==H_DATA_DEFINE&&receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()}#[cfg(not(op_data))]{false}};
                        let building_struct={#[cfg(op_struct)]{recv==v_user_class(struct_base)}#[cfg(not(op_struct))]{false}};
                        if !building_struct && !building_data && (argc>if id==6012{0}else{1} || kw_raw!=0) {string_result!(Err::<Value,i64>(ERR_BASE+28));}
                        let mut superclass=if argc==0{v_native(N_OBJECT_CLASS)}else{reg_get(&regs,depth,a+1)};
                        #[cfg(op_splat_call)] if packed_args && argc==1{superclass=array_index(superclass,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                        #[cfg(op_struct)] if building_struct{superclass=v_user_class(struct_base);}
                        #[cfg(op_data)] if building_data{superclass=recv;}
                        let parent=if is_user_class(superclass){
                            let ci=user_class_index(superclass);
                            if user_classes[ci].is_module!=0{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                            (ci+1) as ClassKey
                        }else if superclass==v_native(N_OBJECT_CLASS)||superclass==v_native(6004)||superclass==v_native(6005)||superclass==v_native(6009)||superclass==v_native(6019){0}
                        else{string_result!(Err::<Value,i64>(ERR_BASE+268));0};
                        if passed_block!=V_NIL && !is_closure(passed_block){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}
                        let ci=user_class_count;user_class_count+=1;
                        let mut class=EMPTY_USER_CLASS;class.parent=parent;class.is_module=if id==6012{1}else{0};
                        class.native_base=if parent!=0{user_classes[(parent-1) as usize].native_base}else if superclass==v_native(6004){4}else if superclass==v_native(6005){5}else if superclass==v_native(6009){9}else if superclass==v_native(6019){19}else{0};
                        #[cfg(op_struct)] if building_struct{
                            include!("struct_create.rs");
                        }
                        #[cfg(op_data)] {if parent!=0{class.data_members=user_classes[(parent-1) as usize].data_members;}if building_data{include!("data_create.rs");}}
                        user_classes[ci]=class;
                        let result=v_user_class(ci);
                        if passed_block==V_NIL {reg_set(&mut regs,depth,a,result);#[cfg(op_inherited)] call_inherited!(result,a,pc);handled=true;}
                        else {
                            if depth+1>=MAX_FRAMES{return ERR_BASE+27;}
                            if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                            let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}frame_pc[depth]=pc as u32;
                            frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;}next_frame_token=advance_frame_token(next_frame_token);frame_proc[nd]=passed_block;#[cfg(op_regexp_backref)]{backref_blocks[nd]=true;}
                            frame_irep[nd]=as_proc(passed_block) as IrepId;frame_pc[nd]=0;frame_ret[nd]=a as u8;frame_argc[nd]=1;
                            frame_target[nd]=result;#[cfg(op_method_visibility_state)]{if visibility_count>=MAX_ENVS{return ERR_BASE+98;}frame_visibility[nd]=visibility_count;visibility_count+=1;}frame_new_result[nd]=result;frame_method_class[nd]=0;frame_method_hash[nd]=0;
                            #[cfg(op_mixin)]{frame_lookup_class[nd]=0;}frame_upenv[nd]=closure_env(passed_block) as u16;frame_own_env[nd]=NO_ENV;frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=env_block_query[closure_env(passed_block)];}
                            #[cfg(op_keywords)]{frame_kw_count[nd]=0;frame_kw_used[nd]=0;frame_kw_declared_count[nd]=0;frame_kwrest_reg[nd]=255;frame_kw_declared_total[nd]=0;}
                            reg_set(&mut regs,nd,0,result);reg_set(&mut regs,nd,1,result);
                            #[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,0,result);
                            depth=nd;continue;
                        }
                    }
                    #[cfg(op_object)]
                    if (id==N_OBJECT_CLASS||id==18) && hash==H_NEW && argc==0 {
                        if user_object_count>=MAX_OBJECTS { return ERR_BASE+250; }
                        let oi=user_object_count; user_object_count+=1; user_objects[oi]=UserObject{#[cfg(op_class_vars)] frozen:false,class:NO_CLASS, #[cfg(op_extend)] extended:0};
                        reg_set(&mut regs,depth,a,v_user_object(oi)); handled=true;
                    }
                    #[cfg(op_uzumibi)] {
                        if id==N_RANDOM && hash==H_SRAND && argc==1 {
                            let x=reg_get(&regs,depth,a+1); rng_state=if is_int(x){as_int(x) as u32}else{1}; reg_set(&mut regs,depth,a,v_int(rng_state as i64)); handled=true;
                        } else if id==N_QUEUE && hash==H_SEND && argc==2 {
                            unsafe { QUEUE_SENDS=QUEUE_SENDS.wrapping_add(1); } reg_set(&mut regs,depth,a,V_TRUE); handled=true;
                        } else if id==N_KV && hash==H_SET && argc==2 {
                            let k=reg_get(&regs,depth,a+1); let v=reg_get(&regs,depth,a+2); if !kv_set(k,v){return ERR_BASE+177;} reg_set(&mut regs,depth,a,V_TRUE); handled=true;
                        } else if id==N_KV && hash==H_GET && argc==1 {
                            let k=reg_get(&regs,depth,a+1); let v=match kv_get(k,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+178}; reg_set(&mut regs,depth,a,v); handled=true;
                        } else if id==N_ACCESS && hash==H_GET_IDENTITY && argc==1 {
                            reg_set(&mut regs,depth,a,v_native(N_USER)); handled=true;
                        } else if id==N_USER && argc==0 && (hash==H_EMAIL || hash==H_USER_UUID || hash==H_RAW_DATA) {
                            let lit:&[u8]=if hash==H_EMAIL { b"user@example.test" } else if hash==H_USER_UUID { b"user-uuid-123" } else { b"{}" };
                            let v=match arena_put_lit(lit,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+181}; reg_set(&mut regs,depth,a,v); handled=true;
                        } else if id==N_JSON && hash==H_GENERATE && argc==1 {
                            let v=match arena_put_lit(b"{\"email\":\"user@example.test\"}",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+182}; reg_set(&mut regs,depth,a,v); handled=true;
                        } else if id==N_FETCH && hash==H_FETCH_METHOD && argc==3 {
                            reg_set(&mut regs,depth,a,v_native(N_REMOTE_RESPONSE)); handled=true;
                        } else if id==N_REMOTE_RESPONSE && argc==0 && hash==H_STATUS_CODE {
                            reg_set(&mut regs,depth,a,v_int(200)); handled=true;
                        } else if id==N_REMOTE_RESPONSE && argc==0 && hash==H_HEADERS {
                            #[cfg(op_hash)] {
                                let k=match arena_put_lit(b"content-type",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+183};
                                let v=match arena_put_lit(b"application/json",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+183};
                                let hv=match hash_single(k,v,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+183};
                                reg_set(&mut regs,depth,a,hv); handled=true;
                            }
                        } else if id==N_REMOTE_RESPONSE && argc==0 && hash==H_BODY {
                            let v=match arena_put_lit(b"{\"answer\":\"yes\"}\n",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+184}; reg_set(&mut regs,depth,a,v); handled=true;
                        }
                    }
                    #[cfg(op_closure)]
                    if id==N_PROC_CLASS && hash==H_NEW {
                        if argc!=0||!has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                        #[cfg(op_blkpush)] {
                            if !is_closure(passed_block) { return ERR_BASE+160; }
                            reg_set(&mut regs,depth,a,closure_set_orphan(closure_set_strict(passed_block,false),true)); handled=true;
                        }
                    }
                    #[cfg(op_mixin)]
                    if !handled && is_user_class(recv) && argc==1 && (
                        {#[cfg(not(op_module_include))]{hash==H_INCLUDE}#[cfg(op_module_include)]{false}} ||
                        {#[cfg(not(op_module_prepend))]{hash==H_PREPEND}#[cfg(op_module_prepend)]{false}}
                    ) {
                        let mv=reg_get(&regs,depth,a+1);
                        if !is_user_class(mv) { return ERR_BASE+129; }
                        let ck=(user_class_index(recv)+1) as ClassKey; let mk=(user_class_index(mv)+1) as ClassKey;
                        if !mixin_add(&mut user_classes,ck,mk,hash==H_PREPEND) { return ERR_BASE+130; }
                        reg_set(&mut regs,depth,a,mv); handled=true;
                    }
                    #[cfg(op_object)]
                    if !handled && is_user_class(recv) && hash==H_NEW {
                        let ci=user_class_index(recv);
                        let mut collection=V_NIL;
                        #[cfg(op_collection_subclass)] {
                            if user_classes[ci].native_base==4{collection=string_result!(array_from_values(&[],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));}
                            if user_classes[ci].native_base==5{collection=match hash_new(&regs,depth,0,0,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52};}
                            #[cfg(op_native_class_copy)] if user_classes[ci].native_base==2{collection=v_str(false,arena_used_now,0);}
                            #[cfg(op_native_class_copy)] if user_classes[ci].native_base==10{if range_count>=MAX_RANGES{return ERR_BASE+265;}collection=v_native(N_RANGE_BASE+range_count as u64);ranges[range_count]=RangeObj{begin:V_NIL,end:V_NIL,exclude:false};range_count+=1;}
                            if collection!=V_NIL{collection_set_class(collection,(ci+1) as ClassKey);}
                        }
                        #[cfg(op_proc_subclass)] if user_classes[ci].native_base==9{
                            if !is_closure(passed_block){string_result!(Err::<Value,i64>(ERR_BASE+28));}if env_count>=MAX_ENVS{return ERR_BASE+98;}
                            let e=env_count;env_count+=1;env_parent[e]=NO_ENV;env_values[e*MAX_REGS]=closure_set_orphan(closure_set_strict(passed_block,false),true);unsafe{PROC_CLASSES[e]=(ci+1) as ClassKey;}
                            collection=v_closure(ni-ITER_IREPS.len()+core_index(60),e,frame_token[depth],frame_token[depth],false,true);
                        }
                        #[cfg(op_data)] if user_classes[ci].data_members!=V_NIL{include!("data_arguments.rs");}
                        let obj=if collection!=V_NIL{collection}else{if user_object_count>=MAX_OBJECTS{return ERR_BASE+115;}let oi=user_object_count;user_object_count+=1;user_objects[oi]=UserObject{#[cfg(op_class_vars)] frozen:false,class:ci as ClassKey, #[cfg(op_extend)] extended:0};v_user_object(oi)};
                        #[cfg(op_data)] if user_classes[ci].data_members!=V_NIL && method_lookup(&methods,method_count,&user_classes,(ci+1) as ClassKey,H_INITIALIZE).is_some_and(|m|m.irep as usize==ni-ITER_IREPS.len()+core_index(285)){
                            include!("data_default_initialize.rs");
                        }
                        #[cfg(op_struct)] if user_classes[ci].struct_members!=V_NIL && method_lookup(&methods,method_count,&user_classes,(ci+1) as ClassKey,H_INITIALIZE).is_none(){
                            include!("struct_initialize.rs");
                            reg_set(&mut regs,depth,a,obj);frame_pc[depth]=pc as u32;continue;
                        }
                        let class_key=(ci+1) as ClassKey;
                        if let Some(mm)=method_lookup(&methods,method_count,&user_classes,class_key,H_INITIALIZE) {
                            #[cfg(op_attr)] if mm.irep>=IREP_ATTR_WRITE {
                                let mut arg=if argc>0{reg_get(&regs,depth,a+1)}else{V_NIL};
                                #[cfg(op_splat_call)] if packed_args{arg=array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                                if let Err(e)=attr_call(mm,obj,argc,kw_raw,arg,&mut ivars,&mut ivar_count){return e;}
                                reg_set(&mut regs,depth,a,obj);frame_pc[depth]=pc as u32;continue;
                            }

                            if depth+1>=MAX_FRAMES { return ERR_BASE+27; }
                            #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                            frame_pc[depth]=pc as u32; let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}
                            #[cfg(op_closure)] { frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;} next_frame_token=advance_frame_token(next_frame_token); frame_proc[nd]=if is_closure(mm.body){closure_set_strict(mm.body,true)}else{V_NIL};#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;} }
                            #[cfg(op_keywords)] {
                        let kwok = if kwstar {
                            #[cfg(all(op_kw_splat,op_hash))] { let hv=reg_get(&regs,depth,a+1+pos_slots); kw_copy_hash(hv,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total,&hash_objs,&hash_elems,hash_obj_count) }
                            #[cfg(not(all(op_kw_splat,op_hash)))] { false }
                        } else { kw_copy_call(&regs,depth,a,pos_slots,kwc,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total) };
                        if !kwok { string_result!(Err::<Value,i64>(ERR_BASE+28)); }
                    }
                            frame_irep[nd]=mm.irep; frame_pc[nd]=0; frame_ret[nd]=a as u8; frame_argc[nd]=argc as u8; frame_target[nd]=recv; frame_new_result[nd]=obj;
                            frame_method_class[nd]=method_origin_class(mm); frame_method_hash[nd]=method_origin_hash(mm);
                            #[cfg(op_mixin)] { frame_lookup_class[nd]=class_key; }
                            #[cfg(op_closure)] { frame_upenv[nd]=if is_closure(mm.body){closure_env(mm.body) as u16}else{NO_ENV}; frame_own_env[nd]=NO_ENV; }
                            #[cfg(op_blkpush)] { frame_block[nd]=passed_block;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;} }
                            reg_set(&mut regs,nd,0,obj); let mut k=0usize; while k<argc { let av=if packed_args { #[cfg(op_splat_call)] { let ar=reg_get(&regs,depth,a+1); match array_index(ar,k as i64,&array_objs,&array_elems){Some(v)=>v,None=>return ERR_BASE+151} } #[cfg(not(op_splat_call))] {V_NIL} } else {reg_get(&regs,depth,a+1+k)}; reg_set(&mut regs,nd,k+1,av); #[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,k,av); k+=1; }
                            depth=nd; continue;
                        } else {
                            #[cfg(all(op_collection_subclass,op_hash_default_state))] if user_classes[ci].native_base==5 {
                                if argc>1||kw_raw!=0||(passed_block!=V_NIL&&argc!=0){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                                if passed_block!=V_NIL{if !is_closure(passed_block){string_result!(Err::<Value,i64>(ERR_BASE+268));}hash_default_set_proc(obj,closure_set_orphan(passed_block,true));}
                                if argc==1{let mut value=reg_get(&regs,depth,a+1);#[cfg(op_splat_call)] if packed_args{value=array_index(value,0,&array_objs,&array_elems).unwrap_or(V_NIL);}hash_default_set_value(obj,value);}
                                reg_set(&mut regs,depth,a,obj);frame_pc[depth]=pc as u32;continue;
                            }
                            #[cfg(op_native_class_copy)] if user_classes[ci].native_base==10{
                                if argc<2||argc>3||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                                let mut args=[V_NIL;3];for i in 0..argc{args[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                                if args[0]!=V_NIL&&args[1]!=V_NIL&&range_cmp(args[0],args[1],#[cfg(op_float)] &floats).is_none(){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                                ranges[(native_id(obj)-N_RANGE_BASE) as usize]=RangeObj{begin:args[0],end:args[1],exclude:argc==3&&!falsy(args[2])};reg_set(&mut regs,depth,a,obj);handled=true;
                            }
                            if !handled {
                                #[cfg(op_collection_subclass)] if is_array(obj)||is_str(obj){recv=obj;hash=H_INITIALIZE;reg_set(&mut regs,depth,a,obj);}
                                else{if argc!=0{return ERR_BASE+116;}reg_set(&mut regs,depth,a,obj);handled=true;}
                                #[cfg(not(op_collection_subclass))]{if argc!=0{return ERR_BASE+116;}reg_set(&mut regs,depth,a,obj);handled=true;}
                            }
                        }
                    }
                    if !handled && id==N_APP_CLASS && hash==H_NEW && argc==0 {
                        reg_set(&mut regs,depth,a,v_native(N_APP_INSTANCE)); handled=true;
                    } else if id==N_ACCESS && hash==H_TEAM_SET && argc==1 {
                        let x=reg_get(&regs,depth,a+1); reg_set(&mut regs,depth,a,x); handled=true;
                    }
                }

                #[cfg(op_uzumibi)]
                {
                    if !handled && hash==H_FETCH_ASSETS && argc==0 {
                        response_status_now=200;
                        #[cfg(op_hash)] {
                            let k=match arena_put_lit(b"Content-Type",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+185};
                            let v=match arena_put_lit(b"text/plain",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+185};
                            response_headers=match hash_single(k,v,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+185};
                        }
                        response_body=match arena_put_lit(b"asset-stub\n",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+185};
                        reg_set(&mut regs,depth,a,v_native(N_RESPONSE)); handled=true;
                    }
                    if !handled && hash==H_INSPECT && argc==0 {
                        #[cfg(op_hash)] if is_hash(recv) { let sv=match arena_put_lit(b"{}",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+179}; reg_set(&mut regs,depth,a,sv); handled=true; }
                    }
                    if !handled && hash==H_TO_I && argc==0 && is_str(recv) { let n=match str_parse_int(recv,10){Ok(n)=>n,Err(e)=>return e};reg_set(&mut regs,depth,a,v_int(n)); handled=true; }
                    if !handled && hash==H_RAND && argc==1 {
                        let lim=reg_get(&regs,depth,a+1); if !is_int(lim)||as_int(lim)<=0{return ERR_BASE+180;}
                        rng_state=rng_state.wrapping_mul(1664525).wrapping_add(1013904223); let n=(rng_state as u64 % as_int(lim) as u64) as i64; reg_set(&mut regs,depth,a,v_int(n)); handled=true;
                    }
                }

                #[cfg(op_array_uniq_bang)] if !handled && !micro_write && is_array(recv) && array_ext_core(hash).is_none() && hash==H_ARY_UNIQ_SELF {
                    if kw_raw!=0 || argc!=0{return ERR_BASE+28;}
                    let oi=as_array(recv);let mut o=arr_get(&array_objs,oi);let n=o.len as usize;let mut write=0;
                    for read in 0..n {
                        let x=elem_get(&array_elems,o.start as usize+read);let mut seen=false;
                        for j in 0..write{if value_eq(elem_get(&array_elems,o.start as usize+j),x){seen=true;break;}}
                        if !seen{elem_set(&mut array_elems,o.start as usize+write,x);write+=1;}
                    }
                    for j in write..n{elem_set(&mut array_elems,o.start as usize+j,V_NIL);}
                    o.len=write as u32;arr_set(&mut array_objs,oi,o);let result=if write==n{V_NIL}else{recv};
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(any(op_array_and,op_array_or))] if !handled && !micro_write && is_array(recv) && array_ext_core(hash).is_none() && {
                    #[cfg(all(op_array_and,op_array_or))] {hash==H_ARY_AND||hash==H_ARY_OR}
                    #[cfg(all(op_array_and,not(op_array_or)))] {hash==H_ARY_AND}
                    #[cfg(all(op_array_or,not(op_array_and)))] {hash==H_ARY_OR}
                } {
                    if kw_raw!=0 || argc!=1{return ERR_BASE+28;}
                    let mut rhs=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{rhs=array_index(rhs,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    if !is_array(rhs){return ERR_BASE+268;}
                    let o=arr_get(&array_objs,as_array(recv));let n=o.len as usize;
                    let result=match array_new(&regs,depth,0,0,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(v)=>v,None=>return ERR_BASE+141};
                    let right=arr_get(&array_objs,as_array(rhs));
                    let union={#[cfg(op_array_or)] {hash==H_ARY_OR} #[cfg(not(op_array_or))] {false}};
                    let total=n+if union{right.len as usize}else{0};
                    for i in 0..total {
                        let x=if i<n{elem_get(&array_elems,o.start as usize+i)}else{elem_get(&array_elems,right.start as usize+i-n)};
                        if (union || array_contains(rhs,x,&array_objs,&array_elems)) && !array_contains(result,x,&array_objs,&array_elems) {
                            if !array_push(result,x,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}
                        }
                    }
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_object)] if !handled && hash==2235359088 && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc!=1||kw_raw!=0{return ERR_BASE+28;}
                    let mut rhs=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args {rhs=array_index(rhs,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let mut same=recv==rhs;
                    #[cfg(op_float)] if is_float(recv)&&is_float(rhs){same=floats[float_index(recv)].to_bits()==floats[float_index(rhs)].to_bits();}
                    reg_set(&mut regs,depth,a,if same{V_TRUE}else{V_FALSE});handled=true;
                }
                #[cfg(op_encoding_literal)] if !handled && hash==1910285976 && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc!=0||kw_raw!=0{return ERR_BASE+28;}
                    let value=match arena_put_lit(b"UTF-8",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_string_eql)] if !handled&&hash==416126566&&argc==1&&(is_int(recv)||is_float(recv)){
                    let rhs=reg_get(&regs,depth,a+1);let same=if is_int(recv){is_int(rhs)&&recv==rhs}else{is_float(rhs)&&floats[float_index(recv)]==floats[float_index(rhs)]};
                    reg_set(&mut regs,depth,a,v_bool(same));handled=true;
                }
                #[cfg(op_string_new)] if !handled && recv==v_native(6002) && hash==H_NEW {
                    if argc>1 || kw_raw!=0{return ERR_BASE+28;}
                    let mut arg=if argc==0{V_NIL}else{reg_get(&regs,depth,a+1)};
                    #[cfg(op_splat_call)] if argc==1 && packed_args {arg=array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let value=if argc==0{v_str(false,arena_used_now,0)}else{
                        if !is_str(arg){return ERR_BASE+268;}
                        match str_concat(arg,v_str(false,arena_used_now,0),&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272}
                    };
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_set,op_string_byteslice,op_string_bytesplice,op_string_freeze,op_string_frozen,op_string_inspect))] if !handled&&is_str(recv)&&string_access_method(hash){
                    if argc>5||kw_raw!=0 {string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut args=[V_NIL;5];for i in 0..argc {args[i]=reg_get(&regs,depth,a+1+i);}
                    #[cfg(op_splat_call)] if packed_args{let ar=reg_get(&regs,depth,a+1);for i in 0..argc{args[i]=array_index(ar,i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}}
                    let value=string_result!(string_access(recv,hash,&args[..argc],#[cfg(op_range)] &ranges,#[cfg(op_float)] &floats,&mut arena_used_now));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_string_mut)] if !handled&&is_str(recv)&&string_frozen(recv)&&string_mutator(hash){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                #[cfg(any(op_string_hash,op_string_scan_index,op_string_scan_rindex,op_string_scan_width,op_string_scan_piece,op_string_scan_find,op_string_scan_line,op_string_scan_mode,op_string_scan_expand))] if !handled&&is_str(recv)&&string_scan_method(hash){
                    if kw_raw!=0||packed_args{return ERR_BASE+28;}
                    let arg=if argc>0{reg_get(&regs,depth,a+1)}else{V_NIL};let arg2=if argc>1{reg_get(&regs,depth,a+2)}else{V_NIL};let arg3=if argc>2{reg_get(&regs,depth,a+3)}else{V_NIL};
                    let result=string_scan(recv,hash,argc,arg,arg2,arg3,frame_method_hash[depth],&array_objs,&array_elems,&mut arena_used_now);
                    let value=match result {Ok(v)=>v,Err(e)=>{
                        if e==ERR_BASE+268{let message=arena_put_lit(b"expected String or Integer",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(106,message,268);}
                        if e==ERR_BASE+28{let message=arena_put_lit(b"wrong number of arguments",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,message,28);}
                        return e;
                    }};
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_swapcase,op_string_swapcase_bang,op_string_casecmp,op_string_count_pattern,op_string_delete,op_string_delete_bang,op_string_squeeze,op_string_squeeze_bang,op_string_tr,op_string_tr_bang,op_string_tr_s,op_string_tr_s_bang,op_string_succ,op_string_succ_bang,op_string_dump,op_string_nextchar,op_string_decimal))] if !handled&&is_str(recv)&&string_native_ext_method(hash){
                    if kw_raw!=0||argc>MAX_REGS{raise_arity!(argc,0,MAX_REGS);}
                    let mut args=[V_NIL;MAX_REGS];for i in 0..argc{args[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                    let value=string_result!(string_native_ext(recv,hash,&args[..argc],&mut arena_used_now));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_encoding_query)] if !handled && is_str(recv) && hash==ENCODING_HASH {
                    let value=string_result!(encoding_query(recv,argc,kw_raw as usize,encoding_values));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_encoding_force)] if !handled && is_str(recv) && hash==FORCE_ENCODING_HASH {
                    let arg=if packed_args && argc>0{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let value=string_result!(encoding_force(recv,argc,kw_raw as usize,arg));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_encoding_valid)] if !handled && is_str(recv) && hash==VALID_ENCODING_HASH {
                    let value=string_result!(encoding_valid(recv,argc,kw_raw as usize));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_capitalize,op_string_capitalize_bang,op_string_chop,op_string_chop_bang,op_string_chomp,op_string_chomp_bang,op_string_reverse,op_string_reverse_bang))] if !handled && is_str(recv) && string_core_method(hash) {
                    if kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let arg=if argc>0{if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)}}else{V_NIL};
                    let value=string_result!(string_core_dispatch(recv,hash,argc,arg,&mut arena_used_now));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_eql,op_string_ne))] if !handled && is_str(recv) && string_compare_method(hash) {
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    reg_set(&mut regs,depth,a,string_compare_dispatch(recv,hash,arg));handled=true;
                }
                #[cfg(any(op_string_initialize,op_string_initialize_copy))] if !handled && is_str(recv) && string_init_method(hash) {
                    if argc>1||kw_raw!=0||has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut args=[V_NIL;1];for i in 0..argc{args[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                    let value=string_result!(string_init_dispatch(recv,hash,&args[..argc]));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_string_replace)] if !handled && is_str(recv) && string_replace_method(hash) {
                    if argc!=1||kw_raw!=0||has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let value=string_result!(string_replace_dispatch(recv,arg));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_start_with,op_string_end_with,op_string_include))] if !handled && is_str(recv) && string_ext_core(hash).is_none() && string_query_method(hash) {
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let value=string_result!(string_query_dispatch(recv,hash,arg));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_b,op_string_dup))] if !handled && is_str(recv) && string_copy_method(hash) {
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    reg_set(&mut regs,depth,a,string_copy_dispatch(recv,hash));handled=true;
                }
                #[cfg(any(op_string_bytes,op_string_chars))] if !handled && is_str(recv) && string_ext_core(hash).is_none() && string_parts_method(hash) {
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let value=string_result!(string_parts_dispatch(recv,hash,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_string_parse)] if !handled && is_str(recv) && string_parse_method(hash) {
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let value=string_result!(string_parse_dispatch(recv,&mut floats,&mut float_count));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_upcase,op_string_downcase,op_string_upcase_bang,op_string_downcase_bang))] if !handled && is_str(recv) && string_case_method(hash) {
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let value=string_result!(string_case_dispatch(recv,hash,&mut arena_used_now));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_append,op_string_clear,op_string_setbyte,op_string_slice_bang,op_string_lstrip_bang,op_string_rstrip_bang,op_string_strip_bang))] if !handled && is_str(recv) && string_ext_core(hash).is_none() && string_mutate_method(hash) {
                    let expected=if hash==STRING_APPEND{1}else if hash==STRING_SETBYTE{2}else if hash==STRING_SLICE_BANG{argc}else{0};
                    if kw_raw!=0||argc!=expected||(hash==STRING_SLICE_BANG&&(argc<1||argc>2)){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut arg=if argc>0{reg_get(&regs,depth,a+1)}else{V_NIL};let mut arg2=if argc>1{reg_get(&regs,depth,a+2)}else{V_NIL};
                    #[cfg(op_splat_call)] if packed_args && argc>0{let ar=arg;arg=array_index(ar,0,&array_objs,&array_elems).unwrap_or(V_NIL);if argc>1{arg2=array_index(ar,1,&array_objs,&array_elems).unwrap_or(V_NIL);}}
                    let value=string_result!(string_mutate_dispatch(recv,hash,argc,arg,arg2,&mut arena_used_now));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(chiburu_core_87)] if !handled&&is_array(recv)&&hash==212978842 {
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
                    let index=reg_get(&regs,depth,a+1);if !is_int(index){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let n=arr_get(&array_objs,as_array(recv)).len as i64;
                    let prefix=string_result!(arena_put_lit(b"index ",&mut arena_used_now).ok_or(ERR_BASE+272));
                    let number=string_result!(int_to_str(as_int(index),&mut arena_used_now).ok_or(ERR_BASE+272));
                    let middle=string_result!(arena_put_lit(b" outside of array bounds: ",&mut arena_used_now).ok_or(ERR_BASE+272));
                    let low=string_result!(int_to_str(-n,&mut arena_used_now).ok_or(ERR_BASE+272));let high=string_result!(int_to_str(n,&mut arena_used_now).ok_or(ERR_BASE+272));
                    let dots=string_result!(arena_put_lit(b"...",&mut arena_used_now).ok_or(ERR_BASE+272));let mut msg=prefix;
                    for part in [number,middle,low,dots,high]{msg=string_result!(str_concat(msg,part,&mut arena_used_now).ok_or(ERR_BASE+272));}raise_vm!(108,msg,286);
                }
                #[cfg(op_symbol_all_symbols)] if !handled && recv==v_native(6003) && hash==1831510226 && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    let out=string_result!(array_new(&regs,depth,0,0,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used).ok_or(ERR_BASE+141));
                    for ii in 0..ni {
                        let ir=irep_get(ireps,ii);
                        for k in 0..ir.slen as usize {
                            if let Some(h)=sym_hash(ir,k,len) {
                                let value=v_symbol(h);let ar=arr_get(&array_objs,as_array(out));
                                if !(0..ar.len as usize).any(|j|elem_get(&array_elems,ar.start as usize+j)==value) && !array_push(out,value,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}
                            }
                        }
                    }
                    unsafe {for i in 0..DYNAMIC_SYMBOL_COUNT {
                        let (h,_)=core::ptr::addr_of!(DYNAMIC_SYMBOLS).cast::<(u32,Value)>().add(i).read();
                        let value=v_symbol(h);let ar=arr_get(&array_objs,as_array(out));
                        if !(0..ar.len as usize).any(|j|elem_get(&array_elems,ar.start as usize+j)==value) && !array_push(out,value,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}
                    }}
                    reg_set(&mut regs,depth,a,out);handled=true;
                }
                #[cfg(op_symbol_length)] if !handled && recv!=V_TRUE && symbol_hash_value(recv).is_some() && matches!(hash,HASH_LENGTH|HASH_SIZE) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    let name=string_result!(symbol_name_by_hash(ireps,ni,symbol_hash_value(recv).unwrap(),len).ok_or(ERR_BASE+272));
                    reg_set(&mut regs,depth,a,v_int(str_char_len(name) as i64));handled=true;
                }
                #[cfg(op_symbol_empty)] if !handled && recv!=V_TRUE && symbol_hash_value(recv).is_some() && hash==H_EMPTY_Q && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    let name=string_result!(symbol_name_by_hash(ireps,ni,symbol_hash_value(recv).unwrap(),len).ok_or(ERR_BASE+272));
                    reg_set(&mut regs,depth,a,v_bool(str_len(name)==0));handled=true;
                }
                #[cfg(op_intern)] if !handled && recv!=V_TRUE && symbol_hash_value(recv).is_some() && matches!(hash,H_TO_SYM|H_INTERN) {
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}reg_set(&mut regs,depth,a,recv);handled=true;
                }
                #[cfg(op_intern)] if !handled && is_str(recv) && canonical_string_method(hash)==H_INTERN {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}
                    let symbol=string_result!(intern_value(recv,ireps,ni,len));
                    reg_set(&mut regs,depth,a,symbol);handled=true;
                }
                #[cfg(any(op_array_min,op_array_max,op_array_minmax))] if !handled && is_array(recv) && (
                    {#[cfg(op_array_min)]{hash==H_ARY_MIN}#[cfg(not(op_array_min))]{false}} ||
                    {#[cfg(op_array_max)]{hash==H_ARY_MAX}#[cfg(not(op_array_max))]{false}} ||
                    {#[cfg(op_array_minmax)]{hash==H_ARY_MINMAX}#[cfg(not(op_array_minmax))]{false}}
                ) && enum_ext_core(hash).is_none() && !(has_block && (
                    {#[cfg(op_array_min)]{hash==H_ARY_MIN}#[cfg(not(op_array_min))]{false}} ||
                    {#[cfg(op_array_max)]{hash==H_ARY_MAX}#[cfg(not(op_array_max))]{false}}
                )) {
                    if argc!=0 || kw_raw!=0 || has_block{return ERR_BASE+28;}
                    let o=arr_get(&array_objs,as_array(recv));let n=o.len as usize;
                    let mut min=if n==0{V_NIL}else{elem_get(&array_elems,o.start as usize)};let mut max=min;
                    for i in 1..n {
                        let v=elem_get(&array_elems,o.start as usize+i);
                        if hash!=H_ARY_MAX {let cmp=match range_cmp(min,v,#[cfg(op_float)] &floats){Some(v)=>v,None=>return ERR_BASE+268};if cmp>0{min=v;}}
                        if hash!=H_ARY_MIN {let cmp=match range_cmp(max,v,#[cfg(op_float)] &floats){Some(v)=>v,None=>return ERR_BASE+268};if cmp<0{max=v;}}
                    }
                    let result=if hash==H_ARY_MIN{min}else if hash==H_ARY_MAX{max}else{
                        let ar=match array_new(&regs,depth,0,0,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(v)=>v,None=>return ERR_BASE+141};
                        if !array_push(ar,min,&mut array_objs,&mut array_elems,&mut array_elem_used)||!array_push(ar,max,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}ar
                    };
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_integer_pow)] if !handled && (is_int(recv)||is_float(recv)) && hash==H_POWER {
                    if argc!=1 || kw_raw!=0{return ERR_BASE+28;}
                    let mut rhs=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{rhs=array_index(rhs,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    if is_float(recv) || is_float(rhs) {
                        if !is_int(rhs)&&!is_float(rhs){return ERR_BASE+268;}
                        if float_count>=MAX_FLOATS{return ERR_BASE+254;}
                        let value=libm::pow(if is_float(recv){floats[float_index(recv)]}else{as_int(recv) as f64},if is_float(rhs){floats[float_index(rhs)]}else{as_int(rhs) as f64});
                        let fi=float_count;float_count+=1;floats[fi]=value;
                        reg_set(&mut regs,depth,a,v_float(fi));handled=true;
                    } else {
                    if !is_int(rhs){return ERR_BASE+268;}
                    let exponent=as_int(rhs);let base=as_int(recv);
                    let value=if exponent>=0{match integer_power(base,exponent as u64){Ok(n)=>v_int(n),Err(e)=>return e}}
                    else {
                        if float_count>=MAX_FLOATS{return ERR_BASE+254;}let fi=float_count;float_count+=1;
                        floats[fi]=integer_negative_power(base,(-exponent) as u64);v_float(fi)
                    };
                    reg_set(&mut regs,depth,a,value);handled=true;
                    }
                }
                #[cfg(op_array_push)] if !handled&&is_array(recv)&&canonical_array_method(hash)==H_PUSH_METHOD&&argc!=1 {
                    if kw_raw!=0||argc>ARRAY_ELEMS{string_result!(Err::<Value,i64>(ERR_BASE+28));}let o=arr_get(&array_objs,as_array(recv));let n=o.len as usize;if n+argc>ARRAY_ELEMS{return ERR_BASE+141;}let mut values=ArrayValues::new(V_NIL,ARRAY_ELEMS);for i in 0..n{values[i]=elem_get(&array_elems,o.start as usize+i);}for i in 0..argc{values[n+i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                    string_result!(array_write_values(recv,&values[..n+argc],&mut array_objs,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,recv);handled=true;
                }
                #[cfg(op_array_initialize)] if !handled&&recv==v_native(6004)&&hash==H_NEW {recv=string_result!(array_from_values(&[],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,recv);hash=3465713227;}
                #[cfg(op_array_class_index)] if !handled&&recv==v_native(6004)&&hash==H_INDEX_GET {
                    let mut values=[V_NIL;MAX_REGS];for i in 0..argc{values[i]=reg_get(&regs,depth,a+1+i);}
                    #[cfg(op_splat_call)] if packed_args{let ar=reg_get(&regs,depth,a+1);for i in 0..argc{values[i]=array_index(ar,i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}}
                    let v=string_result!(array_from_values(&values[..argc],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(op_array_class_include)] if !handled&&recv==v_native(6004)&&hash==333158536&&argc==1{let arg=reg_get(&regs,depth,a+1);let yes=is_user_class(arg)&&user_classes[user_class_index(arg)].hash==2267647635;reg_set(&mut regs,depth,a,v_bool(yes));handled=true;}
                #[cfg(op_range_to_a)] if !handled&&is_range(recv)&&hash==619415872 {
                    if argc!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let v=string_result!(range_to_array(ranges[(native_id(recv)-N_RANGE_BASE) as usize],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(any(op_array_get,op_array_set,op_array_initialize,op_array_initialize_copy,op_array_eql,op_array_cmp,op_array_hash,op_array_freeze,op_array_frozen))] if !handled&&!micro_write&&is_array(recv)&&array_split_method(hash)&&array_ext_core(hash).is_none()&&!(hash==416126566&&{#[cfg(any(chiburu_core_57,chiburu_core_58))]{array_ruby_equality(recv,&array_objs,&array_elems)}#[cfg(not(any(chiburu_core_57,chiburu_core_58)))]{false}})&&!(hash==3465713227&&has_block){
                    if argc>3||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}let mut args=[V_NIL;3];for i in 0..argc{args[i]=reg_get(&regs,depth,a+1+i);}
                    #[cfg(op_splat_call)] if packed_args{let ar=reg_get(&regs,depth,a+1);for i in 0..argc{args[i]=array_index(ar,i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);}}
                    let mut v=V_NIL;
                    #[cfg(any(op_array_get,op_array_set))] if array_index_method(hash){v=string_result!(array_index_dispatch(recv,hash,&args[..argc],#[cfg(op_array_index_range)] &ranges,#[cfg(op_array_index_float)] &floats,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));}
                    #[cfg(any(op_array_initialize,op_array_initialize_copy))] if array_init_method(hash){v=string_result!(array_init_dispatch(recv,hash,&args[..argc],&floats,&mut array_objs,&mut array_elems,&mut array_elem_used));}
                    #[cfg(any(op_array_eql,op_array_cmp))] if array_compare_method(hash){v=string_result!(array_compare_dispatch(recv,hash,&args[..argc],&array_objs,&array_elems,&floats));}
                    #[cfg(op_array_hash)] if hash==3469047761{v=string_result!(array_hash_dispatch(recv,&args[..argc],&array_objs,&array_elems,&floats));}
                    #[cfg(any(op_array_freeze,op_array_frozen))] if array_freeze_method(hash){v=string_result!(array_freeze_dispatch(recv,hash,&args[..argc]));}
                    reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(any(op_array_at,op_array_clear,op_array_delete_at,op_array_first,op_array_last,op_array_pop,op_array_shift,op_array_unshift))] if !handled && is_array(recv) && array_api_method(hash) {
                    if kw_raw!=0 || packed_args {string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut args=[V_NIL;MAX_REGS];for i in 0..argc{args[i]=reg_get(&regs,depth,a+1+i);}
                    let args=&args[..argc];let mut result=V_NIL;
                    #[cfg(op_array_at)] if array_at_method(hash){result=string_result!(array_at_dispatch(recv,args,&array_objs,&array_elems));}
                    #[cfg(op_array_clear)] if array_clear_method(hash){result=string_result!(array_clear_dispatch(recv,args,&mut array_objs,&mut array_elems));}
                    #[cfg(op_array_delete_at)] if array_delete_at_method(hash){result=string_result!(array_delete_at_dispatch(recv,args,&mut array_objs,&mut array_elems));}
                    #[cfg(any(op_array_first,op_array_last))] if array_edge_method(hash){result=string_result!(array_edge_dispatch(recv,hash,args,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));}
                    #[cfg(any(op_array_pop,op_array_shift))] if array_pop_shift_method(hash){result=string_result!(array_pop_shift_dispatch(recv,hash,args,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));}
                    #[cfg(op_array_unshift)] if array_unshift_method(hash){result=string_result!(array_unshift_dispatch(recv,args,&mut array_objs,&mut array_elems,&mut array_elem_used));}
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(any(op_array_copy,op_array_query,op_array_flatten_bang,op_array_equal,op_array_concat))] if !handled && !micro_write && is_array(recv) && array_value_method(hash) && array_ext_core(hash).is_none() && !(hash==H_ARY_EQ&&{#[cfg(any(chiburu_core_57,chiburu_core_58))]{array_ruby_equality(recv,&array_objs,&array_elems)}#[cfg(not(any(chiburu_core_57,chiburu_core_58)))]{false}}) {
                    if kw_raw!=0{return ERR_BASE+28;}let mut args=[V_NIL;2];let mut use_argc=argc;
                    if argc>args.len(){return ERR_BASE+28;}for i in 0..argc{args[i]=reg_get(&regs,depth,a+1+i);}
                    #[cfg(op_splat_call)] if packed_args {if argc!=1{return ERR_BASE+28;}let packed=args[0];let o=if is_array(packed){arr_get(&array_objs,as_array(packed))}else{return ERR_BASE+268};if o.len as usize>args.len(){return ERR_BASE+28;}use_argc=o.len as usize;for i in 0..use_argc{args[i]=elem_get(&array_elems,o.start as usize+i);}}
                    let args=&args[..use_argc];let mut result=V_NIL;
                    #[cfg(op_array_copy)] if array_copy_method(hash){result=string_result!(array_copy_dispatch(recv,args,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));}
                    #[cfg(op_array_query)] if array_query_method(hash){result=string_result!(array_query_dispatch(recv,args,&array_objs,&array_elems,#[cfg(op_float)] &floats));}
                    #[cfg(op_array_flatten_bang)] if array_flatten_bang_method(hash){result=string_result!(array_flatten_bang_dispatch(recv,args,&mut array_objs,&mut array_elems,&mut array_elem_used));}
                    #[cfg(op_array_equal)] if array_equal_method(hash){result=string_result!(array_equal_dispatch(recv,args,&array_objs,&array_elems,#[cfg(op_float)] &floats));}
                    #[cfg(op_array_concat)] if array_concat_method(hash){result=string_result!(array_concat_dispatch(recv,args,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));}
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(any(op_hash_to_h,op_hash_clear,op_hash_copy,op_hash_key,op_hash_values,op_hash_merge_fallback,op_hash_flatten_fallback))] if !handled && is_hash(recv) && hash_extra_method(hash) && !hash_core_method(hash) && hash_ext_core(hash).is_none() {
                    if kw_raw!=0||packed_args||has_block{return ERR_BASE+28;}
                    let mut args=[V_NIL;1];if argc>args.len(){return ERR_BASE+28;}for i in 0..argc{args[i]=reg_get(&regs,depth,a+1+i);}let args=&args[..argc];let mut result=recv;
                    #[cfg(op_hash_to_h)] if hash_to_h_method(hash){result=string_result!(hash_to_h_dispatch(recv,args));}
                    #[cfg(op_hash_clear)] if hash_clear_method(hash){result=string_result!(hash_clear_dispatch(recv,args,&mut hash_objs));}
                    #[cfg(op_hash_copy)] if hash_copy_method(hash){result=string_result!(hash_copy_dispatch(recv,args,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used));}
                    #[cfg(op_hash_key)] if hash_key_method(hash){result=string_result!(hash_key_dispatch(recv,args,&hash_objs,&hash_elems));}
                    #[cfg(op_hash_values)] if hash_values_method(hash){result=string_result!(hash_values_dispatch(recv,args,&hash_objs,&hash_elems,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));}
                    #[cfg(op_hash_merge_fallback)] if hash_merge_fallback_method(hash){result=string_result!(hash_merge_fallback_dispatch(recv,hash,args,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used));}
                    #[cfg(op_hash_flatten_fallback)] if hash_flatten_fallback_method(hash){result=string_result!(hash_flatten_fallback_dispatch(recv,args,&hash_objs,&hash_elems,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));}
                    #[cfg(op_collection_subclass)] if result!=recv&&is_hash(result){collection_set_class(result,collection_class(recv));#[cfg(op_hash_copy)] if hash_copy_method(hash)&&!iv_copy(recv,result,&mut ivars,&mut ivar_count){return ERR_BASE+114;}}
                    #[cfg(op_hash_default_state)] if result!=recv&&is_hash(result){hash_default_copy(result,recv);}
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_array_pack)] if !handled && is_array(recv)&&hash==1666399712 {
                    if argc!=1||kw_raw!=0{return ERR_BASE+28;}
                    let mut format=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{format=array_index(format,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    if !is_str(format){return ERR_BASE+268;}
                    let value=string_result!(pack_array(recv,format,&array_objs,&array_elems,&floats,&mut arena_used_now));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_string_unpack,op_string_unpack1))] if !handled && is_str(recv)&&((cfg!(op_string_unpack)&&hash==830357043)||(cfg!(op_string_unpack1)&&hash==3954941222)) {
                    if argc!=1||kw_raw!=0{return ERR_BASE+28;}
                    let mut format=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{format=array_index(format,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    if !is_str(format){return ERR_BASE+268;}
                    let value=string_result!(unpack_string(recv,format,hash==3954941222,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used,&mut floats,&mut float_count,&mut arena_used_now));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_debug_print)] if !handled && hash==4111221743 && (recv==V_SELF||is_user_object(recv)) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc!=1||kw_raw!=0{return ERR_BASE+28;}
                    let mut arg=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{arg=array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let mut bytes=[0u8;4096];let mut used=0;
                    if let Err(e)=debug_format(&user_objects,&user_classes,arg,&mut bytes,&mut used,0,&array_objs,&array_elems,ireps,ni,len,&mut arena_used_now){return e;}
                    if let Err(e)=debug_bytes(b"\n",&mut bytes,&mut used){return e;}
                    unsafe {if STDOUT_LEN+used>4096{return ERR_BASE+276;}core::ptr::copy_nonoverlapping(bytes.as_ptr(),core::ptr::addr_of_mut!(STDOUT_BYTES).cast::<u8>().add(STDOUT_LEN),used);STDOUT_LEN+=used;}
                    reg_set(&mut regs,depth,a,V_NIL);handled=true;
                }
                #[cfg(op_puts)] if !handled && hash==H_PUTS && {#[cfg(op_object)] {(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none())} #[cfg(not(op_object))] {true}} && (recv==V_SELF || {#[cfg(op_object)] {is_user_object(recv)} #[cfg(not(op_object))] {false}}) {
                    if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}
                    let arg=reg_get(&regs,depth,a+1);if !is_str(arg){return ERR_BASE+268;}
                    let n=str_len(arg);let newline=n==0||str_byte(arg,n-1)!=10;
                    unsafe {
                        if STDOUT_LEN+n+newline as usize>4096{return ERR_BASE+276;}
                        for i in 0..n{STDOUT_BYTES[STDOUT_LEN+i]=str_byte(arg,i);}
                        STDOUT_LEN+=n;if newline{STDOUT_BYTES[STDOUT_LEN]=10;STDOUT_LEN+=1;}
                    }
                    reg_set(&mut regs,depth,a,V_NIL);handled=true;
                }
                #[cfg(any(op_hash_freeze,op_hash_frozen))] if !handled && is_hash(recv) {
                    if hash_frozen(recv)&&hash_mutator(hash){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    if hash_freeze_method(hash){
                        let result=string_result!(hash_freeze_dispatch(recv,hash,argc,kw_raw));
                        reg_set(&mut regs,depth,a,result);handled=true;
                    }
                }
                #[cfg(op_hash_shift)] if !handled && is_hash(recv) && hash_shift_method(hash) && receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none() {
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let result=string_result!(hash_shift(recv,&mut hash_objs,&mut hash_elems,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_hash_to_a)] if !handled && is_hash(recv) && hash_to_a_method(hash) && receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none() {
                    if argc!=0||kw_raw!=0||has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let result=string_result!(hash_to_a(recv,&hash_objs,&hash_elems,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_hash_key_query)] if !handled && is_hash(recv) && hash_key_query_method(hash) && receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none() {
                    if argc!=1||kw_raw!=0||has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let key=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    reg_set(&mut regs,depth,a,hash_key_query(recv,key,&hash_objs,&hash_elems));handled=true;
                }
                #[cfg(any(op_hash_assoc,op_hash_rassoc))] if !handled && is_hash(recv) && hash_assoc_method(hash) {
                    if argc!=1||kw_raw!=0||has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let result=string_result!(hash_assoc(recv,hash,arg,&hash_objs,&hash_elems,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_hash_replace)] if !handled && is_hash(recv) && hash_replace_method(hash) {
                    if argc!=1||kw_raw!=0||has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let src=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let result=string_result!(hash_replace(recv,src,&mut hash_objs,&mut hash_elems,&mut hash_elem_used));
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(any(op_hash_default_value,op_hash_default_proc_value,op_hash_default_proc,op_hash_default_set))] if !handled && is_hash(recv) && hash_default_method(hash) {
                    let expected=if hash==2842797657{1}else{0};
                    if argc!=expected||kw_raw!=0||has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut args=[V_NIL;1];for i in 0..argc{args[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                    let result=string_result!(hash_default_dispatch(recv,hash,&args[..argc]));
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_hash_delete)] if !handled && is_hash(recv) && hash_delete_method(hash) {
                    if argc!=1||kw_raw!=0||has_block{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let key=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    reg_set(&mut regs,depth,a,hash_delete(recv,key,&mut hash_objs,&mut hash_elems));handled=true;
                }
                #[cfg(op_hash_default_state)] if !handled && recv==v_native(6005)&&hash==H_NEW {
                    if argc>1||kw_raw!=0||(has_block&&argc!=0){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let v=match hash_new(&regs,depth,0,0,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+52};
                    if has_block{hash_default_set_proc(v,closure_set_orphan(passed_block,true));}
                    if argc==1{hash_default_set_value(v,reg_get(&regs,depth,a+1));}
                    reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(op_hash_code)] if !handled&&is_hash(recv)&&hash==2539981961{
                    if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}let o=hash_get_obj(&hash_objs,as_hash(recv));let arg=reg_get(&regs,depth,a+1);
                    if !is_int(arg)||as_int(arg)<0||as_int(arg)>=o.len as i64{return ERR_BASE+268;}let p=o.start as usize+as_int(arg) as usize*2;
                    reg_set(&mut regs,depth,a,unsafe{HASH_KEY_CODES[p]});handled=true;
                }
                #[cfg(op_hash_code_set)] if !handled&&is_hash(recv)&&hash==2673845842{
                    if argc!=2||kw_raw!=0||packed_args{return ERR_BASE+28;}let o=hash_get_obj(&hash_objs,as_hash(recv));let arg=reg_get(&regs,depth,a+1);
                    if !is_int(arg)||as_int(arg)<0||as_int(arg)>=o.len as i64{return ERR_BASE+268;}let p=o.start as usize+as_int(arg) as usize*2;
                    unsafe{HASH_KEY_CODES[p]=reg_get(&regs,depth,a+2);}reg_set(&mut regs,depth,a,V_NIL);handled=true;
                }
                #[cfg(op_hash_append)] if !handled&&is_hash(recv)&&hash==3709623548{
                    if argc!=3||kw_raw!=0||packed_args{return ERR_BASE+28;}#[cfg(any(op_hash_freeze,op_hash_frozen))] if hash_frozen(recv){return ERR_BASE+288;}
                    let o=hash_get_obj(&hash_objs,as_hash(recv));let key=reg_get(&regs,depth,a+1);let value=reg_get(&regs,depth,a+2);let code=reg_get(&regs,depth,a+3);
                    let n=o.len as usize;let start=if o.start as usize+n*2==hash_elem_used{o.start as usize}else{hash_elem_used};
                    let need=if start==o.start as usize{2}else{2*(n+1)};if !hash_elems.reserve(hash_elem_used+need){return ERR_BASE+258;}
                    if start!=o.start as usize{for i in 0..n*2{hash_elem_copy(&mut hash_elems,o.start as usize+i,start+i);}}
                    hash_elem_set(&mut hash_elems,start+n*2,hash_stored_key(key));hash_elem_set(&mut hash_elems,start+n*2+1,value);unsafe{HASH_KEY_CODES[start+n*2]=code;}
                    hash_set_obj(&mut hash_objs,as_hash(recv),HashObj{start:start as u32,len:(n+1) as u32});hash_elem_used+=need;reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_hash_update)] if !handled&&is_hash(recv)&&hash==3284712781{
                    if argc!=2||kw_raw!=0||packed_args{return ERR_BASE+28;}#[cfg(any(op_hash_freeze,op_hash_frozen))] if hash_frozen(recv){return ERR_BASE+288;}
                    let o=hash_get_obj(&hash_objs,as_hash(recv));let arg=reg_get(&regs,depth,a+1);if !is_int(arg)||as_int(arg)<0||as_int(arg)>=o.len as i64{return ERR_BASE+268;}
                    let p=o.start as usize+as_int(arg) as usize*2;hash_elem_set(&mut hash_elems,p+1,reg_get(&regs,depth,a+2));reg_set(&mut regs,depth,a,V_NIL);handled=true;
                }
                #[cfg(op_hash_replace_entries)] if !handled&&is_hash(recv)&&hash==2533969319{
                    if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}#[cfg(any(op_hash_freeze,op_hash_frozen))] if hash_frozen(recv){return ERR_BASE+288;}
                    let arg=reg_get(&regs,depth,a+1);if !is_hash(arg){return ERR_BASE+268;}let so=hash_get_obj(&hash_objs,as_hash(arg));
                    if !hash_elems.reserve(hash_elem_used+so.len as usize*2){return ERR_BASE+258;}let start=hash_elem_used;
                    for i in 0..so.len as usize*2{hash_elem_copy(&mut hash_elems,so.start as usize+i,start+i);}hash_elem_used+=so.len as usize*2;
                    hash_set_obj(&mut hash_objs,as_hash(recv),HashObj{start:start as u32,len:so.len});reg_set(&mut regs,depth,a,recv);handled=true;
                }
                #[cfg(op_hash_value)] if !handled&&is_hash(recv)&&hash==1796896901{
                    if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}let key=reg_get(&regs,depth,a+1);let value=hash_lookup(recv,key,&hash_objs,&hash_elems,hash_obj_count).unwrap_or(V_NIL);reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_hash_class)] if !handled && recv==v_native(6005) && hash_class_method(hash) {
                    if kw_raw!=0||packed_args||has_block{return ERR_BASE+28;}let args:[Value;0]=[];
                    let result=string_result!(hash_class_dispatch(&regs,depth,&args,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used));
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_method_object)] if !handled && is_str(recv)&&hash==H_PLUS&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}let rhs=reg_get(&regs,depth,a+1);if !is_str(rhs){string_result!(Err::<Value,i64>(ERR_BASE+268));}let v=string_result!(str_concat(recv,rhs,&mut arena_used_now).ok_or(ERR_BASE+272));reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(op_public_send)] if !handled && is_int(recv) && (hash==H_PLUS||hash==H_MINUS){
                    if argc!=1||kw_raw!=0{return ERR_BASE+28;}let arg=if packed_args{
                        #[cfg(op_splat_call)] {array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}
                        #[cfg(not(op_splat_call))] {V_NIL}
                    }else{reg_get(&regs,depth,a+1)};
                    if !is_int(arg){return ERR_BASE+268;}let n=if hash==H_PLUS{as_int(recv).checked_add(as_int(arg))}else{as_int(recv).checked_sub(as_int(arg))};let n=match n{Some(n) if n>=INT_MIN_VALUE&&n<=INT_MAX_VALUE=>n,_=>return ERR_BASE+267};reg_set(&mut regs,depth,a,v_int(n));handled=true;
                }
                #[cfg(op_case_equal)] if !handled && recv!=V_TRUE && symbol_hash_value(recv).is_some() && hash==H_CASE_EQUAL {
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let rhs=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] let rhs=if packed_args{array_index(rhs,0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{rhs};
                    reg_set(&mut regs,depth,a,v_bool(recv==rhs));handled=true;
                }
                #[cfg(op_case_equal)]
                if !handled && hash==H_CASE_EQUAL && argc==1 && is_int(recv) {
                    let rhs=if packed_args {
                        #[cfg(op_splat_call)] { let ar=reg_get(&regs,depth,a+1); match array_index(ar,0,&array_objs,&array_elems){Some(v)=>v,None=>return ERR_BASE+151} }
                        #[cfg(not(op_splat_call))] { V_NIL }
                    } else {reg_get(&regs,depth,a+1)};
                    let mut equal=is_int(rhs) && as_int(recv)==as_int(rhs);
                    #[cfg(op_float)] if is_float(rhs) { let fi=float_index(rhs); if fi>=float_count{return ERR_BASE+254;} equal=(as_int(recv) as f64)==floats[fi]; }
                    reg_set(&mut regs,depth,a,v_bool(equal)); handled=true;
                }
                #[cfg(op_case_equal)] if !handled && hash==H_CASE_EQUAL && argc==1 && (is_str(recv)||matches!(recv,V_TRUE|V_FALSE|V_NIL)||is_user_object(recv)) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    let rhs=if packed_args {
                        #[cfg(op_splat_call)] { array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL) }
                        #[cfg(not(op_splat_call))] { V_NIL }
                    } else { reg_get(&regs,depth,a+1) };
                    if let Some(m)=receiver_method(recv,H_ARY_EQ,&methods,method_count,&user_objects,&user_classes){invoke_ruby!(m,recv,&[rhs],a,pc);}
                    let equal=if is_str(recv)&&is_str(rhs){str_eq(recv,rhs)}else{recv==rhs};
                    reg_set(&mut regs,depth,a,v_bool(equal));handled=true;
                }
                #[cfg(op_hash_deconstruct)] if !handled && hash==HASH_DECONSTRUCT && is_hash(recv) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}reg_set(&mut regs,depth,a,recv);handled=true;
                }
                #[cfg(any(op_numeric_lt,op_numeric_le,op_numeric_gt,op_numeric_ge))] if !handled && (
                    {#[cfg(op_numeric_lt)]{hash==957132539}#[cfg(not(op_numeric_lt))]{false}} ||
                    {#[cfg(op_numeric_le)]{hash==2499223986}#[cfg(not(op_numeric_le))]{false}} ||
                    {#[cfg(op_numeric_gt)]{hash==990687777}#[cfg(not(op_numeric_gt))]{false}} ||
                    {#[cfg(op_numeric_ge)]{hash==284975636}#[cfg(not(op_numeric_ge))]{false}}
                ) && (is_int(recv)||is_float(recv)) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}let rhs=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    if !is_int(rhs)&&!is_float(rhs){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let cmp=if is_int(recv)&&is_int(rhs){Some(as_int(recv).cmp(&as_int(rhs)))}else{let x=if is_int(recv){as_int(recv) as f64}else{floats[float_index(recv)]};let y=if is_int(rhs){as_int(rhs) as f64}else{floats[float_index(rhs)]};x.partial_cmp(&y)};
                    use core::cmp::Ordering::{Less,Equal,Greater};let yes=match hash{957132539=>cmp==Some(Less),2499223986=>matches!(cmp,Some(Less|Equal)),990687777=>cmp==Some(Greater),_=>matches!(cmp,Some(Greater|Equal))};
                    reg_set(&mut regs,depth,a,v_bool(yes));handled=true;
                }
                #[cfg(op_catch)] if !handled&&hash==2054714927&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()) {
                    if argc<1||argc>2||kw_raw!=0{raise_arity!(argc,1,2);}
                    let arg=|i:usize| if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};
                    let tag=arg(0);let value=if argc==2{arg(1)}else{V_NIL};
                    let ci=core_index(257);let found=if ci==usize::MAX{None}else{(1..=depth).rev().find(|&d|frame_irep[d] as usize==ni-ITER_IREPS.len()+ci&&(reg_get(&regs,d,1)==tag||(is_float(tag)&&is_float(reg_get(&regs,d,1))&&floats[float_index(tag)]==floats[float_index(reg_get(&regs,d,1))])))};
                    if let Some(d)=found {
                        if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                        let fd=(d-1) as u8;let rr=frame_ret[d];pending_unwind=false;pending_exc=V_NIL;
                        if let Some((ed,t))=unwind_ensure_target(ireps,&frame_irep,&frame_pc,depth,fd,op_pc){
                            pending_unwind=true;pending_unwind_owner=ed;pending_unwind_value=value;pending_unwind_final=fd;pending_unwind_ret=rr;pending_exc=V_UNWIND;depth=ed;frame_pc[ed]=t as u32;continue;
                        }
                        depth=fd as usize;
                        if frame_own_env[depth]!=NO_ENV{let pir=irep_get(ireps,frame_irep[depth] as usize);env_sync_to_frame(&mut regs,depth,pir.nregs as usize,frame_own_env[depth] as usize,&env_values);}
                        reg_set(&mut regs,depth,rr as usize,value);continue;
                    }
                    let m=Method{#[cfg(op_method_visibility_state)]visibility:0,body:V_NIL,hash:0,irep:(ni-ITER_IREPS.len()+core_index(258)) as IrepId,class:0,#[cfg(op_attr)]attr_ivar:0,#[cfg(op_alias)]origin_hash:0,#[cfg(op_alias)]origin_class:0};
                    invoke_ruby!(m,recv,&[tag,value],a,pc);
                }
                #[cfg(op_catch)] if !handled&&recv==v_native(120)&&matches!(hash,H_NEW|626768054){
                    if argc!=2||kw_raw!=0{raise_arity!(argc,2,2);}let arg=|i:usize|if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};let args=[arg(0),arg(1)];let m=Method{irep:(ni-ITER_IREPS.len()+core_index(266)) as IrepId,..EMPTY_METHOD};invoke_ruby!(m,recv,&args,a,pc);
                }
                #[cfg(op_catch)] if !handled&&hash==1753607632 {
                    if argc!=3||kw_raw!=0{raise_arity!(argc,3,3);}let prefix=string_result!(arena_put_lit(b"uncaught throw ",&mut arena_used_now).ok_or(ERR_BASE+272));let msg=string_result!(str_concat(prefix,reg_get(&regs,depth,a+3),&mut arena_used_now).ok_or(ERR_BASE+272));let value=string_result!(exception_new(120,msg,&mut exception_messages,&mut exception_count).ok_or(ERR_BASE+274));let i=((native_id(value)-N_MESSAGE_BASE)%32) as usize;exception_names[i]=reg_get(&regs,depth,a+1);exception_args[i]=reg_get(&regs,depth,a+2);reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_catch)] if !handled&&hash==2971233168 {
                    if argc!=3||kw_raw!=0{raise_arity!(argc,3,3);}next_exception_name=reg_get(&regs,depth,a+1);next_exception_args=reg_get(&regs,depth,a+2);let prefix=string_result!(arena_put_lit(b"uncaught throw ",&mut arena_used_now).ok_or(ERR_BASE+272));let msg=string_result!(str_concat(prefix,reg_get(&regs,depth,a+3),&mut arena_used_now).ok_or(ERR_BASE+272));raise_vm!(120,msg,93);
                }
                #[cfg(op_exception_details)] if !handled {
                    let ec=exc_class(recv);
                    let slot=if ec!=0&&native_id(recv)>=N_MESSAGE_BASE{Some(((native_id(recv)-N_MESSAGE_BASE)%32) as usize)}else{None};
                    let arg=if argc>0{reg_get(&regs,depth,a+1)}else{V_NIL};
                    #[cfg(op_splat_call)] let arg=if argc>0&&packed_args{array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{arg};
                    if let Some(i)=slot {
                        #[cfg(op_catch)] if ec==120&&matches!(hash,2516003219|1113510858){
                            if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}reg_set(&mut regs,depth,a,if hash==2516003219{exception_names[i]}else{exception_args[i]});handled=true;
                        }
                        if matches!(hash,2431966415|2428715011) {
                            if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}reg_set(&mut regs,depth,a,v_bool(if hash==2431966415{recv==arg}else{recv!=arg}));handled=true;
                        }else if hash==626768054 {
                            if argc>1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                            let result=if argc==0||arg==recv{recv}else{
                                let msg=if arg==V_NIL{string_result!(exception_default(ec,&mut arena_used_now).ok_or(ERR_BASE+272))}else{arg};
                                if !is_str(msg){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                                let value=string_result!(exception_new(ec,msg,&mut exception_messages,&mut exception_count).ok_or(ERR_BASE+274));
                                let j=((native_id(value)-N_MESSAGE_BASE)%32) as usize;exception_names[j]=exception_names[i];exception_args[j]=exception_args[i];exception_defaulted[j]=arg==V_NIL;value
                            };reg_set(&mut regs,depth,a,result);handled=true;
                        }else if hash==3465713227 {
                            if argc>1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                            let msg=if arg==V_NIL{string_result!(exception_default(ec,&mut arena_used_now).ok_or(ERR_BASE+272))}else{arg};
                            if !is_str(msg){string_result!(Err::<Value,i64>(ERR_BASE+268));}exception_messages[i]=msg;exception_defaulted[i]=arg==V_NIL;reg_set(&mut regs,depth,a,recv);handled=true;
                        }else if (hash==2369371622&&matches!(ec,104|105))||(hash==2634721084&&ec==104) {
                            if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}reg_set(&mut regs,depth,a,if hash==2634721084{exception_args[i]}else{exception_names[i]});handled=true;
                        }else if hash==H_INSPECT {
                            if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                            let name=string_result!(exception_default(ec,&mut arena_used_now).ok_or(ERR_BASE+272));let msg=exception_messages[i];
                            let result=if str_len(msg)==0||exception_defaulted[i]{name}else{
                                let mut out=string_result!(arena_put_lit(b"#<",&mut arena_used_now).ok_or(ERR_BASE+272));
                                let sep=string_result!(arena_put_lit(b": ",&mut arena_used_now).ok_or(ERR_BASE+272));let end=string_result!(arena_put_lit(b">",&mut arena_used_now).ok_or(ERR_BASE+272));
                                for part in [name,sep,msg,end]{out=string_result!(str_concat(out,part,&mut arena_used_now).ok_or(ERR_BASE+272));}out
                            };reg_set(&mut regs,depth,a,result);handled=true;
                        }
                        #[cfg(op_exception_backtrace)]
                        if !handled && hash==3349789599 {
                            if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                            let value=if exception_raised[i]{
                                let ar=string_result!(array_new(&regs,depth,0,0,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used).ok_or(ERR_BASE+141));
                                let entry=string_result!(arena_put_lit(b"(unknown):0",&mut arena_used_now).ok_or(ERR_BASE+272));
                                if !array_push(ar,entry,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}ar
                            }else{V_NIL};reg_set(&mut regs,depth,a,value);handled=true;
                        }
                    }else if is_native(recv)&&native_id(recv)>=100&&native_id(recv)<=121&&matches!(hash,H_NEW|626768054) {
                        let class=native_id(recv);let max=if class==104{3}else if class==105{2}else{1};
                        if argc>max||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                        let msg=if arg==V_NIL{string_result!(exception_default(class,&mut arena_used_now).ok_or(ERR_BASE+272))}else{arg};
                        if !is_str(msg){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        let value=string_result!(exception_new(class,msg,&mut exception_messages,&mut exception_count).ok_or(ERR_BASE+274));let i=((native_id(value)-N_MESSAGE_BASE)%32) as usize;
                        exception_defaulted[i]=arg==V_NIL;
                        for n in 1..argc{let item=reg_get(&regs,depth,a+n+1);#[cfg(op_splat_call)] let item=if packed_args{array_index(reg_get(&regs,depth,a+1),n as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{item};if n==1{exception_names[i]=item;}else{exception_args[i]=item;}}
                        reg_set(&mut regs,depth,a,value);handled=true;
                    }
                }
                #[cfg(op_message)] if !handled {
                    let ec=exc_class(recv);
                    if ec!=0 && (hash==H_MESSAGE || hash==H_TO_S){if argc!=0||kw_raw!=0{return ERR_BASE+28;}
                        let msg=if native_id(recv)>=N_MESSAGE_BASE{exception_messages[((native_id(recv)-N_MESSAGE_BASE)%32) as usize]}else{match exception_default(ec,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272}};
                        reg_set(&mut regs,depth,a,msg);handled=true;
                    }else if is_native(recv) && native_id(recv)>=100 && native_id(recv)<=121 && hash==H_NEW {
                        if argc>1||kw_raw!=0{return ERR_BASE+28;}let class=native_id(recv);let msg=if argc==1{reg_get(&regs,depth,a+1)}else{V_NIL};
                        let msg=if argc==0{match exception_default(class,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272}}else if msg==V_NIL{match arena_put_lit(b"",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272}}else{msg};if !is_str(msg){return ERR_BASE+268;}
                        let v=match exception_new(class,msg,&mut exception_messages,&mut exception_count){Some(v)=>v,None=>return ERR_BASE+274};reg_set(&mut regs,depth,a,v);handled=true;
                    }
                }
                #[cfg(all(op_exception,op_case_equal))] if !handled&&hash==H_CASE_EQUAL&&is_native(recv)&&(100..=121).contains(&native_id(recv)) {
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let value=reg_get(&regs,depth,a+1);
                    reg_set(&mut regs,depth,a,v_bool(rescue_match(value,recv)));handled=true;
                }
                #[cfg(all(op_reflect,op_object,op_case_equal))] if !handled && hash==H_CASE_EQUAL && argc==1 && is_native(recv) && native_id(recv)>=N_REFLECT_BASE && native_id(recv)<N_REFLECT_BASE+if cfg!(op_method_object){22}else{20} {
                    let value=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    reg_set(&mut regs,depth,a,v_bool(reflect_class(value,&user_objects,&user_classes)==recv || (recv==v_native(N_REFLECT_BASE+19)&&(is_int(value)||{#[cfg(op_float)]{is_float(value)}#[cfg(not(op_float))]{false}})) || (recv==v_native(N_REFLECT_BASE+5)&&is_hash(value)) || (recv==v_native(N_REFLECT_BASE+4)&&is_array(value))));handled=true;
                }
                #[cfg(all(op_type_instance_of,op_reflect,op_object))] if !handled&&hash==2659429135{
                    if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}
                    let klass=if packed_args{
                        #[cfg(op_array)] {array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}
                        #[cfg(not(op_array))] {return ERR_BASE+28;}
                    }else{reg_get(&regs,depth,a+1)};
                    if !type_query_class_arg(klass){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    reg_set(&mut regs,depth,a,v_bool(reflect_class(recv,&user_objects,&user_classes)==klass));handled=true;
                }
                #[cfg(all(op_type_is_a,op_reflect,op_object,op_mixin))] if !handled && hash==HASH_IS_A {
                    if kw_raw!=0 || packed_args || argc!=1{return ERR_BASE+28;}
                    let klass=reg_get(&regs,depth,a+1);let c=reflect_class(recv,&user_objects,&user_classes);
                    if !type_query_class_arg(klass){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let mut yes=c==klass || klass==v_native(N_OBJECT_CLASS) || klass==v_native(N_REFLECT_BASE+18);
                    if klass==v_native(N_REFLECT_BASE+19){yes=is_int(recv);#[cfg(op_float)]{yes=yes||is_float(recv);}}
                    if is_user_class(klass)&&is_user_object(recv){let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let key=type_query_receiver_key(recv,&user_objects);let n=match build_lookup_chain(&user_classes,key,&mut chain){Some(n)=>n,None=>return ERR_BASE+130};yes=chain[..n].contains(&((user_class_index(klass)+1) as ClassKey));}
                    #[cfg(op_exception)] if exc_class(recv)!=0{yes=yes||rescue_match(recv,klass);}
                    reg_set(&mut regs,depth,a,v_bool(yes));handled=true;
                }
                #[cfg(all(op_type_ancestors,op_reflect,op_object,op_mixin))] if !handled && hash==HASH_ANCESTORS {
                    if kw_raw!=0 || packed_args || argc!=0{return ERR_BASE+28;}
                    if !is_user_class(recv)&&!(is_native(recv)&&native_id(recv)>=6000&&native_id(recv)<6020)&&recv!=v_native(N_OBJECT_CLASS){return ERR_BASE+268;}
                    let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let key=type_query_receiver_key(recv,&user_objects);
                    let n=match build_lookup_chain(&user_classes,key,&mut chain){Some(n)=>n,None=>return ERR_BASE+130};
                    let ar=match array_new(&regs,depth,0,0,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(v)=>v,None=>return ERR_BASE+141};
                    if !is_user_class(recv)&&recv!=v_native(N_OBJECT_CLASS){if !array_push(ar,recv,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}}
                    for &k in &chain[..n]{if k==0&&is_user_class(recv)&&user_classes[user_class_index(recv)].is_module!=0{continue;}let v=if k==0{v_native(N_OBJECT_CLASS)}else{v_user_class(k as usize-1)};if !array_push(ar,v,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+141;}}
                    reg_set(&mut regs,depth,a,ar);handled=true;
                }
                #[cfg(op_hash)] if !handled && is_hash(recv) && canonical_hash_method(hash)==H_INDEX_SET && !cfg!(chiburu_core_51) {
                    if argc!=2||kw_raw!=0||packed_args{return ERR_BASE+28;}let key=reg_get(&regs,depth,a+1);let value=reg_get(&regs,depth,a+2);
                    if !hash_store(recv,key,value,&mut hash_objs,hash_obj_count,&mut hash_elems,&mut hash_elem_used){return ERR_BASE+257;}reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_hash)] if !handled && is_hash(recv) && hash==H_INDEX_GET && !cfg!(chiburu_core_35) {
                    if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}
                    let key=reg_get(&regs,depth,a+1);let value=hash_lookup(recv,key,&hash_objs,&hash_elems,hash_obj_count).unwrap_or(V_NIL);reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_ivar_remove)] if !handled&&hash==2630160830&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let arg=reg_get(&regs,depth,a+1);let name=if is_str(arg){arg}else{match symbol_hash_value(arg).and_then(|h|symbol_name_by_hash(ireps,ni,h,len)){Some(v)=>v,None=>{string_result!(Err::<Value,i64>(ERR_BASE+268));V_NIL}}};
                    let n=str_len(name);let valid=n>=2&&str_byte(name,0)==b'@'&&(str_byte(name,1)==b'_'||str_byte(name,1).is_ascii_alphabetic()||str_byte(name,1)>=128)&&(2..n).all(|i|{let b=str_byte(name,i);b==b'_'||b.is_ascii_alphanumeric()||b>=128});
                    if !valid{string_result!(Err::<Value,i64>(ERR_BASE+278));}
                    if user_value_frozen(recv,&user_objects,&user_classes){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    let owner=match iv_owner(recv){Some(v)=>v,None=>{string_result!(Err::<Value,i64>(ERR_BASE+278));0}};
                    let h=string_hash_value(name);
                    let index=match (0..ivar_count).find(|&i|ivars[i].obj as usize==owner&&ivars[i].hash==h){Some(i)=>i,None=>{string_result!(Err::<Value,i64>(ERR_BASE+278));0}};
                    let value=ivars[index].value;ivar_count-=1;ivars[index]=ivars[ivar_count];reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_class_vars)] if !handled&&matches!(hash,818349986|1644352244) {
                    let mut immutable=is_int(recv)||matches!(recv,V_NIL|V_TRUE|V_FALSE)||symbol_hash_value(recv).is_some();
                    #[cfg(op_float)]{immutable=immutable||is_float(recv);}
                    if immutable{if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}reg_set(&mut regs,depth,a,if hash==818349986{recv}else{V_TRUE});handled=true;}
                }
                #[cfg(op_class_vars)] if !handled&&is_user_object(recv)&&matches!(hash,818349986|1644352244){
                    if argc!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}let oi=user_object_index(recv);
                    if hash==818349986{user_objects[oi].frozen=true;for c in &mut user_classes[..user_class_count]{if c.attached_valid&&c.attached==recv{c.frozen=true;}}reg_set(&mut regs,depth,a,recv);}else{reg_set(&mut regs,depth,a,v_bool(user_objects[oi].frozen));}handled=true;
                }
                #[cfg(op_class_vars)] if !handled && is_user_class(recv) && matches!(hash,818349986|1644352244) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let ci=user_class_index(recv);
                    let value=if hash==818349986{user_classes[ci].frozen=true;recv}else{v_bool(user_classes[ci].frozen)};
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_class_subclasses,op_class_attached_object,op_class_singleton_query,op_class_lt,op_class_le,op_class_gt,op_class_ge,op_class_cmp))] if !handled&&class_ext_receiver(recv)&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    let class_compare_enabled=
                        ({#[cfg(op_class_lt)]{hash==957132539}#[cfg(not(op_class_lt))]{false}} ||
                         {#[cfg(op_class_le)]{hash==2499223986}#[cfg(not(op_class_le))]{false}} ||
                         {#[cfg(op_class_gt)]{hash==990687777}#[cfg(not(op_class_gt))]{false}} ||
                         {#[cfg(op_class_ge)]{hash==284975636}#[cfg(not(op_class_ge))]{false}} ||
                         {#[cfg(op_class_cmp)]{hash==218746724}#[cfg(not(op_class_cmp))]{false}});
                    if class_compare_enabled{
                        if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}let other=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                        let result=string_result!(class_ext_compare(recv,other,hash,&user_classes));reg_set(&mut regs,depth,a,result);handled=true;
                    }else if
                        ({#[cfg(op_class_subclasses)]{hash==1508253303}#[cfg(not(op_class_subclasses))]{false}} ||
                         {#[cfg(op_class_attached_object)]{hash==2059538941}#[cfg(not(op_class_attached_object))]{false}} ||
                         {#[cfg(op_class_singleton_query)]{hash==3679857314}#[cfg(not(op_class_singleton_query))]{false}}){
                        if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                        let value=if hash==3679857314{v_bool(is_user_sclass(recv)||(is_user_class(recv)&&user_classes[user_class_index(recv)].attached_valid))}
                        else if hash==2059538941{
                            if is_user_sclass(recv){v_user_class(user_sclass_index(recv))}else if is_user_class(recv)&&user_classes[user_class_index(recv)].attached_valid{user_classes[user_class_index(recv)].attached}else{string_result!(Err::<Value,i64>(ERR_BASE+268))}
                        }else{
                            if is_user_class(recv)&&user_classes[user_class_index(recv)].is_module!=0{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                            let mut values=[V_NIL;MAX_CLASSES];let mut count=0;
                            for i in 0..user_class_count{let c=user_classes[i];if c.is_module==0&&!c.attached_valid&&!c.root_mixins&&class_ext_parent(v_user_class(i),&user_classes)==recv{values[count]=v_user_class(i);count+=1;}}
                            string_result!(array_from_values(&values[..count],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))
                        };reg_set(&mut regs,depth,a,value);handled=true;
                    }
                }
                #[cfg(op_superclass)] if !handled&&hash==1106005564&&is_native(recv)&&((native_id(recv)>=6000&&native_id(recv)<if cfg!(op_method_object){6022}else{6020})||(native_id(recv)>=100&&native_id(recv)<=121)) {
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let id=native_id(recv);let parent=match id{
                        6000|6001=>6019,6011=>6012,6018=>0,
                        100|115=>107,104=>105,110=>103,111|121=>108,114=>109,116|119=>115,120=>101,107=>N_OBJECT_CLASS,
                        101..=121=>100,_=>N_OBJECT_CLASS
                    };reg_set(&mut regs,depth,a,if parent==0{V_NIL}else{v_native(parent)});handled=true;
                }
                #[cfg(op_superclass)] if !handled&&hash==1106005564&&matches!(recv,v if v==v_native(N_OBJECT_CLASS)||v==v_native(18)){if argc!=0{return ERR_BASE+28;}reg_set(&mut regs,depth,a,if recv==v_native(N_OBJECT_CLASS){v_native(18)}else{V_NIL});handled=true;}
                #[cfg(op_superclass)] if !handled && hash==1106005564 && is_user_class(recv) && user_classes[user_class_index(recv)].is_module==0 && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let class=user_classes[user_class_index(recv)];let parent=if class.parent!=0{v_user_class((class.parent-1) as usize)}else if class.native_base!=0&&{#[cfg(op_native_class_copy)]{!class.copied_native}#[cfg(not(op_native_class_copy))]{true}}{v_native(6000+class.native_base as u64)}else{v_native(N_OBJECT_CLASS)};
                    reg_set(&mut regs,depth,a,parent);handled=true;
                }
                #[cfg(op_array_hash)] if !handled&&hash==3469047761&&(is_int(recv)||is_float(recv)||matches!(recv,V_NIL|V_TRUE|V_FALSE)||symbol_hash_value(recv).is_some())&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}
                    reg_set(&mut regs,depth,a,v_int(array_hash_value(recv,&array_objs,&array_elems,&floats,ArrayBits::EMPTY,0) as i64));handled=true;
                }
                #[cfg(op_reflect)] if !handled&&hash==3469047761&&(recv==V_SELF||is_user_object(recv))&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}reg_set(&mut regs,depth,a,v_int(recv as i64));handled=true;}
                #[cfg(op_kernel_hooks)] if !handled&&hash==2428715011&&(is_user_class(recv)||(is_native(recv)&&native_id(recv)>=6000&&native_id(recv)<6020))&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    if let Some(m)=receiver_method(recv,2431966415,&methods,method_count,&user_objects,&user_classes){invoke_ruby!(m,recv,&[arg],a,pc,2);}
                    reg_set(&mut regs,depth,a,v_bool(recv!=arg));handled=true;
                }
                #[cfg(op_kernel_hooks)] if !handled&&hash==1371725014&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let arg=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    if let Some(m)=receiver_method(recv,1374976418,&methods,method_count,&user_objects,&user_classes){invoke_ruby!(m,recv,&[arg],a,pc,2);}
                    reg_set(&mut regs,depth,a,V_TRUE);handled=true;
                }
                #[cfg(op_reflect)] if !handled&&hash==2369371622&&is_user_class(recv)&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let ci=user_class_index(recv);let name=if user_classes[ci].hash==0||user_classes[ci].attached_valid{V_NIL}else{string_result!(class_text(ci,&user_classes,ireps,ni,len,&mut arena_used_now,0).ok_or(ERR_BASE+272))};
                    reg_set(&mut regs,depth,a,name);handled=true;
                }
                #[cfg(op_reflect)] if !handled && matches!(hash,902031794|909359796) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}reg_set(&mut regs,depth,a,v_int(recv as i64));handled=true;}
                #[cfg(op_reflect)] if !handled {
                    let lookup=|h:u32| receiver_method(recv,h,&methods,method_count,&user_objects,&user_classes);
                    if hash==H_CLASS && lookup(hash).is_none(){if argc!=0||kw_raw!=0{return ERR_BASE+28;}let c=reflect_class(recv,&user_objects,&user_classes);reg_set(&mut regs,depth,a,c);handled=true;}
                    else if hash==H_RESPOND && lookup(hash).is_none(){
                        if argc<1||argc>2||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}let mut arg=if argc>0{reg_get(&regs,depth,a+1)}else{V_NIL};
                        #[cfg(op_splat_call)] if packed_args{arg=array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                        let h=if is_str(arg){string_hash_value(arg)}else if arg!=V_TRUE{match symbol_hash_value(arg){Some(h)=>h,None=>{string_result!(Err::<Value,i64>(ERR_BASE+268));0}}}else{string_result!(Err::<Value,i64>(ERR_BASE+268));0};
                        let responds=lookup(h).map(|m|m.irep!=IREP_UNDEF).unwrap_or_else(||{
                            #[cfg(op_native_methods)] if let Some(owner)=native_receiver_key(recv){if method_lookup_exact(&methods,method_count,owner,h).is_some(){return native_method_resolve(owner,h,&methods,method_count).is_some();}}
                            #[cfg(any(op_class_subclasses,op_class_attached_object,op_class_singleton_query,op_class_exec,op_module_exec,op_class_lt,op_class_le,op_class_gt,op_class_ge,op_class_cmp))] if class_ext_receiver(recv)&&(
                                {#[cfg(op_class_subclasses)]{h==1508253303}#[cfg(not(op_class_subclasses))]{false}} ||
                                {#[cfg(op_class_attached_object)]{h==2059538941}#[cfg(not(op_class_attached_object))]{false}} ||
                                {#[cfg(op_class_singleton_query)]{h==3679857314}#[cfg(not(op_class_singleton_query))]{false}} ||
                                {#[cfg(op_class_exec)]{h==481355737}#[cfg(not(op_class_exec))]{false}} ||
                                {#[cfg(op_module_exec)]{h==17891379}#[cfg(not(op_module_exec))]{false}} ||
                                {#[cfg(op_class_lt)]{h==957132539}#[cfg(not(op_class_lt))]{false}} ||
                                {#[cfg(op_class_le)]{h==2499223986}#[cfg(not(op_class_le))]{false}} ||
                                {#[cfg(op_class_gt)]{h==990687777}#[cfg(not(op_class_gt))]{false}} ||
                                {#[cfg(op_class_ge)]{h==284975636}#[cfg(not(op_class_ge))]{false}} ||
                                {#[cfg(op_class_cmp)]{h==218746724}#[cfg(not(op_class_cmp))]{false}}
                            ){return true;}
                            if enum_ext_receiver_for!(recv,&user_objects,&user_classes)&&enum_ext_core(h).is_some(){return true;}
                            #[cfg(op_data)] {
                                if recv==v_user_class(data_base){if h==H_NEW{return false;}if h==H_DATA_DEFINE{return true;}}
                                if is_user_class(recv)&&user_classes[user_class_index(recv)].data_members!=V_NIL{if h==937576464{return true;}if h==H_DATA_DEFINE{return false;}}
                                if data_class(recv,&user_objects,&user_classes).is_some()&&matches!(h,937576464|770414443){return true;}
                            }
                            #[cfg(op_struct)] {
                                if is_user_class(recv)&&user_classes[user_class_index(recv)].struct_members!=V_NIL&&h==H_STRUCT_MEMBERS{return true;}
                                if let Some(ci)=struct_class(recv,&user_objects,&user_classes){
                                    if struct_core(h).is_some()||matches!(h,H_STRUCT_MEMBERS|H_STRUCT_TO_A|H_STRUCT_VALUES|H_STRUCT_TO_H|H_INDEX_GET|H_INDEX_SET|HASH_SIZE|HASH_LENGTH){return true;}
                                    let members=user_classes[ci].struct_members;let n=arr_get(&array_objs,as_array(members)).len as usize;
                                    for i in 0..n{let mh=symbol_hash_value(array_index(members,i as i64,&array_objs,&array_elems).unwrap()).unwrap();if h==mh||h==(mh^b'=' as u32).wrapping_mul(16777619){return true;}}
                                }
                            }
                            reflect_builtin(recv,h)
                        });
                        #[cfg(op_kernel_hooks)] if !responds{if let Some(m)=lookup(2819962546){let include_private=if argc==2{reg_get(&regs,depth,a+2)}else{V_FALSE};invoke_ruby!(m,recv,&[v_symbol(h),include_private],a,pc,1);}}
                        reg_set(&mut regs,depth,a,v_bool(responds));handled=true;
                    }else if matches!(hash,H_TO_S|211395095) && argc==0 && (lookup(hash).is_none()||{#[cfg(op_alias)]{native_object_alias}#[cfg(not(op_alias))]{false}}) && !{#[cfg(op_struct)]{struct_class(recv,&user_objects,&user_classes).is_some()}#[cfg(not(op_struct))]{false}}{
                        let cname=if is_native(recv) && native_id(recv)>=100 && native_id(recv)<=121 {arena_put_lit(match native_id(recv){100=>b"StandardError",101=>b"ArgumentError",102=>b"NoMatchingPatternError",104=>b"NoMethodError",105=>b"NameError",106=>b"TypeError",107=>b"Exception",108=>b"IndexError",109=>b"RangeError",110=>b"FrozenError",111=>b"KeyError",114=>b"FloatDomainError",115=>b"ScriptError",116=>b"SyntaxError",117=>b"RegexpError",118=>b"ZeroDivisionError",119=>b"NotImplementedError",120=>b"UncaughtThrowError",121=>b"StopIteration",_=>b"RuntimeError"},&mut arena_used_now)}else if is_user_class(recv){class_text(user_class_index(recv),&user_classes,ireps,ni,len,&mut arena_used_now,0)}else if is_native(recv)&&native_id(recv)==N_OBJECT_CLASS{arena_put_lit(b"Object",&mut arena_used_now)}else if is_native(recv)&&native_id(recv)>=N_REFLECT_BASE&&native_id(recv)<N_REFLECT_BASE+20{arena_put_lit(REFLECT_NAMES[(native_id(recv)-N_REFLECT_BASE) as usize],&mut arena_used_now)}else{None};
                        if let Some(name)=cname{reg_set(&mut regs,depth,a,name);handled=true;}
                        else if recv==V_SELF{let name=string_result!(arena_put_lit(b"main",&mut arena_used_now).ok_or(ERR_BASE+272));reg_set(&mut regs,depth,a,name);handled=true;}
                        else if is_user_object(recv){
                            let c=object_visible_class(user_objects[user_object_index(recv)],&user_classes);let name=if c==NO_CLASS{arena_put_lit(b"Object",&mut arena_used_now)}else{symbol_name_by_hash(ireps,ni,user_classes[c as usize].hash,len)};let name=match name{Some(v)=>v,None=>return ERR_BASE+272};
                            let prefix=match arena_put_lit(b"#<",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};let text=match str_concat(prefix,name,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};let suffix=match arena_put_lit(b":0x",&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};let text=match str_concat(text,suffix,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};
                            let id=user_object_index(recv)+1;let hex=b"0123456789abcdef";let bytes=[hex[(id>>4)&15],hex[id&15],b'>'];let suffix=match arena_put_bytes(bytes.as_ptr(),3,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};let text=match str_concat(text,suffix,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};reg_set(&mut regs,depth,a,text);handled=true;
                        }
                    }
                }
                #[cfg(op_hash_keys)] if !handled && hash==H_KEYS && is_hash(recv) {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}let o=hash_get_obj(&hash_objs,as_hash(recv));
                    let ar=match array_new(&regs,depth,0,0,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(v)=>v,None=>return ERR_BASE+271};
                    for j in 0..o.len as usize {if !array_push(ar,hash_elem_get(&hash_elems,o.start as usize+j*2),&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+271;}}
                    reg_set(&mut regs,depth,a,ar);handled=true;
                }
                #[cfg(op_symbol_inspect)] if !handled && hash==H_INSPECT && recv!=V_TRUE {
                    if let Some(h)=symbol_hash_value(recv){if argc!=0 || kw_raw!=0{return ERR_BASE+28;}let name=match symbol_name_by_hash(ireps,ni,h,len){Some(v)=>v,None=>return ERR_BASE+272};let v=match symbol_inspect(name,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};reg_set(&mut regs,depth,a,v);handled=true;}
                }
                #[cfg(op_split)] if !handled && hash==H_SPLIT && is_str(recv) {
                    if argc>2 || kw_raw!=0{return ERR_BASE+28;}if has_block{return ERR_BASE+273;}
                    let mut sep=if argc>0{reg_get(&regs,depth,a+1)}else{V_NIL};let mut lim=if argc==2{reg_get(&regs,depth,a+2)}else{v_int(0)};
                    #[cfg(op_splat_call)] if packed_args {let ar=reg_get(&regs,depth,a+1);if argc>0{sep=array_index(ar,0,&array_objs,&array_elems).unwrap_or(V_NIL);}if argc==2{lim=array_index(ar,1,&array_objs,&array_elems).unwrap_or(V_NIL);}}
                    if (sep!=V_NIL && !is_str(sep))||!is_int(lim){return ERR_BASE+268;}
                    let ar=match array_new(&regs,depth,0,0,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(v)=>v,None=>return ERR_BASE+271};
                    if !string_split(recv,sep,as_int(lim),ar,&mut array_objs,&mut array_elems,&mut array_elem_used){return ERR_BASE+271;}reg_set(&mut regs,depth,a,ar);handled=true;
                }
                #[cfg(any(op_string_ord,op_string_lstrip,op_string_rstrip,op_string_strip))] if !handled && is_str(recv) && (
                    {#[cfg(op_string_ord)]{hash==H_STR_ORD}#[cfg(not(op_string_ord))]{false}} ||
                    {#[cfg(op_string_lstrip)]{hash==H_STR_LSTRIP}#[cfg(not(op_string_lstrip))]{false}} ||
                    {#[cfg(op_string_rstrip)]{hash==H_STR_RSTRIP}#[cfg(not(op_string_rstrip))]{false}} ||
                    {#[cfg(op_string_strip)]{hash==H_STR_STRIP}#[cfg(not(op_string_strip))]{false}}
                ) {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}
                    let n=str_len(recv);
                    #[cfg(op_string_ord)] if hash==H_STR_ORD {
                        if n==0{return ERR_BASE+28;}
                        let value=if string_binary(recv){v_int(str_byte(recv,0) as i64)}else{match str_codepoint(recv,0){Some((ch,_))=>v_int(ch as i64),None=>return ERR_BASE+268}};
                        reg_set(&mut regs,depth,a,value);handled=true;
                    }
                    if !handled {
                        let mut first=0;let mut last=n;
                        while first<n&&matches!(str_byte(recv,first),9..=13|32){first+=1;}
                        while last>0&&matches!(str_byte(recv,last-1),0|9..=13|32){last-=1;}
                        let start=if {#[cfg(op_string_rstrip)]{hash==H_STR_RSTRIP}#[cfg(not(op_string_rstrip))]{false}}{0}else{first};
                        let end=if {#[cfg(op_string_lstrip)]{hash==H_STR_LSTRIP}#[cfg(not(op_string_lstrip))]{false}}{n}else{last.max(start)};
                        reg_set(&mut regs,depth,a,v_str(str_program(recv),str_off(recv)+start,end-start));handled=true;
                    }
                }
                #[cfg(op_string_repeat)] if !handled && is_str(recv) && hash==H_STR_REPEAT {
                    if argc!=1 || kw_raw!=0{return ERR_BASE+28;}
                    let mut arg=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{arg=array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let v=string_result!(str_repeat(recv,arg,#[cfg(op_float)] &floats,&mut arena_used_now));reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(op_integer_chr)] if !handled && is_int(recv) && hash==H_CHR {
                    if argc>1||kw_raw!=0{raise_arity!(argc,0,1);}
                    let mut utf8=false;
                    if argc==1{
                        let enc=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                        if !is_str(enc){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        let mut name=[0u8;16];let n=str_len(enc);if n>name.len(){string_result!(Err::<Value,i64>(ERR_BASE+28));}
                        for i in 0..n{name[i]=str_byte(enc,i).to_ascii_lowercase();}
                        utf8=&name[..n]==b"utf-8";
                        if !utf8&& &name[..n]!=b"ascii-8bit"&& &name[..n]!=b"binary"{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    }
                    let n=as_int(recv);if n<0||n>if utf8{0x10ffff}else{255}{string_result!(Err::<Value,i64>(ERR_BASE+287));}
                    let mut bytes=[0u8;4];
                    let size=if utf8{let ch=string_result!(char::from_u32(n as u32).ok_or(ERR_BASE+287));ch.encode_utf8(&mut bytes).len()}else{bytes[0]=n as u8;1};
                    let value=string_result!(arena_put_lit(&bytes[..size],&mut arena_used_now).ok_or(ERR_BASE+272));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_string_getbyte)] if !handled && is_str(recv) && hash==H_STR_GETBYTE {
                    if argc!=1 || kw_raw!=0{return ERR_BASE+28;}
                    let mut arg=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{arg=array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    if !is_int(arg){return ERR_BASE+268;}
                    let n=str_len(recv);let i=as_int(arg);let i=if i<0{n as i64+i}else{i};
                    let value=if i<0 || i>=n as i64{V_NIL}else{v_int(str_byte(recv,i as usize) as i64)};
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_string_to_i)] if !handled && is_str(recv) && hash==H_BASIC_TO_I {
                    if argc>1 || kw_raw!=0{return ERR_BASE+28;}
                    let mut base=v_int(10);if argc==1 {base=reg_get(&regs,depth,a+1);#[cfg(op_splat_call)] if packed_args{base=array_index(base,0,&array_objs,&array_elems).unwrap_or(V_NIL);}}
                    if !is_int(base){return ERR_BASE+268;}let n=match str_parse_int(recv,as_int(base)){Ok(n)=>n,Err(e)=>return e};reg_set(&mut regs,depth,a,v_int(n));handled=true;
                }
                #[cfg(op_string_index)] if !handled && is_str(recv) && canonical_string_method(hash)==H_INDEX_GET {
                    if argc<1 || argc>2 || kw_raw!=0{return ERR_BASE+28;}
                    let mut index=reg_get(&regs,depth,a+1);let mut count=if argc==2{Some(reg_get(&regs,depth,a+2))}else{None};
                    #[cfg(op_splat_call)] if packed_args {let ar=index;index=array_index(ar,0,&array_objs,&array_elems).unwrap_or(V_NIL);if argc==2{count=Some(array_index(ar,1,&array_objs,&array_elems).unwrap_or(V_NIL));}}
                    let v=string_result!(str_aref(recv,index,count,#[cfg(op_float)] &floats,#[cfg(op_range)] &ranges));reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(any(op_numeric_div,op_integer_zero,op_float_zero,op_integer_nonzero,op_float_nonzero,op_numeric_pow,op_numeric_gcd,op_numeric_lcm,op_numeric_ceildiv,op_numeric_even,op_numeric_odd,op_numeric_digits,op_numeric_sqrt,op_numeric_bit_length))] if !handled&&numeric_ext_supports(recv,hash){
                    if argc>2||kw_raw!=0{raise_arity!(argc,0,2);}let mut args=[V_NIL;2];
                    for i in 0..argc{args[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                    let value=string_result!(numeric_ext(recv,hash,&args[..argc],&mut floats,&mut float_count,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used));
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_numeric_ceil,op_numeric_floor,op_numeric_round,op_numeric_truncate,op_numeric_next,op_numeric_succ,op_numeric_radix,op_numeric_quo,op_numeric_divmod,op_numeric_mod,chiburu_core_64))] if !handled && (is_int(recv)||is_float(recv)) {
                    let arg=if argc==0{V_NIL}else if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    if let Some(result)=numeric_method(recv,hash,argc,kw_raw,arg,&mut floats,&mut float_count,&mut arena_used_now,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){
                        let v=string_result!(result);reg_set(&mut regs,depth,a,v);handled=true;
                    }
                }
                #[cfg(all(op_integer_mod,not(op_numeric_mod)))] if !handled && is_int(recv) && hash==H_MOD {
                    if argc!=1 || kw_raw!=0{return ERR_BASE+28;}
                    let x=as_int(recv);let mut rhs=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args {rhs=array_index(rhs,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    // mruby int_mod returns a zero dividend before inspecting its divisor.
                    let value=if x==0{0}else{if !is_int(rhs){return ERR_BASE+268;}let y=as_int(rhs);match integer_floor_divmod(x,y){Ok((_,r))=>r,Err(e)=>return e}};
                    reg_set(&mut regs,depth,a,v_int(value));handled=true;
                }
                #[cfg(any(op_integer_and,op_integer_or,op_integer_xor,op_integer_not))] if !handled && is_int(recv) && (
                    {#[cfg(op_integer_and)]{hash==H_AND}#[cfg(not(op_integer_and))]{false}} ||
                    {#[cfg(op_integer_or)]{hash==H_OR}#[cfg(not(op_integer_or))]{false}} ||
                    {#[cfg(op_integer_xor)]{hash==H_XOR}#[cfg(not(op_integer_xor))]{false}} ||
                    {#[cfg(op_integer_not)]{hash==H_NOT}#[cfg(not(op_integer_not))]{false}}
                ) {
                    let unary={#[cfg(op_integer_not)]{hash==H_NOT}#[cfg(not(op_integer_not))]{false}};
                    if argc!=if unary{0}else{1} || kw_raw!=0{return ERR_BASE+28;}
                    let x=as_int(recv);let mut rhs=if unary{V_NIL}else{reg_get(&regs,depth,a+1)};
                    #[cfg(op_splat_call)] if !unary && packed_args {rhs=array_index(rhs,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let bit_and={#[cfg(op_integer_and)]{hash==H_AND}#[cfg(not(op_integer_and))]{false}};
                    let bit_or={#[cfg(op_integer_or)]{hash==H_OR}#[cfg(not(op_integer_or))]{false}};
                    let value=if unary{!x}else{if !is_int(rhs){return ERR_BASE+268;}let y=as_int(rhs);if bit_and{x&y}else if bit_or{x|y}else{x^y}};
                    reg_set(&mut regs,depth,a,v_int(value));handled=true;
                }
                #[cfg(any(op_integer_lshift,op_integer_rshift))] if !handled && is_int(recv) && (
                    {#[cfg(op_integer_lshift)]{hash==H_LSHIFT}#[cfg(not(op_integer_lshift))]{false}} ||
                    {#[cfg(op_integer_rshift)]{hash==H_RSHIFT}#[cfg(not(op_integer_rshift))]{false}}
                ) {
                    if argc!=1 || kw_raw!=0{return ERR_BASE+28;}
                    let x=as_int(recv);let mut rhs=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args {rhs=array_index(rhs,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    if !is_int(rhs){return ERR_BASE+268;}let y=as_int(rhs);
                    let left_shift={#[cfg(op_integer_lshift)]{hash==H_LSHIFT}#[cfg(not(op_integer_lshift))]{false}};
                    let width=if left_shift{y}else{-y};
                    let value=if x==0{0}else if width<0{let w=-width;if w>=61{if x<0{-1}else{0}}else{x>>(w as u32)}}else{if width>=61||x>(INT_MAX_VALUE>>(width as u32))||x<(INT_MIN_VALUE>>(width as u32)){string_result!(Err::<Value,i64>(ERR_BASE+267));}x<<(width as u32)};
                    reg_set(&mut regs,depth,a,v_int(value));handled=true;
                }
                #[cfg(any(op_integer_negate,op_integer_positive))] if !handled && is_int(recv) && (
                    {#[cfg(op_integer_negate)]{hash==H_NEGATE}#[cfg(not(op_integer_negate))]{false}} ||
                    {#[cfg(op_integer_positive)]{hash==H_POSITIVE}#[cfg(not(op_integer_positive))]{false}}
                ) {
                    if argc!=0||kw_raw!=0{return ERR_BASE+28;}let n=as_int(recv);
                    if cfg!(op_integer_negate)&&hash==H_NEGATE&&n==INT_MIN_VALUE{return ERR_BASE+267;}
                    reg_set(&mut regs,depth,a,if cfg!(op_integer_negate)&&hash==H_NEGATE{v_int(-n)}else{recv});handled=true;
                }
                #[cfg(op_integer_bit)] if !handled && is_int(recv) && hash==H_INDEX_GET {
                    if argc!=1||kw_raw!=0||packed_args{return ERR_BASE+28;}
                    let i=reg_get(&regs,depth,a+1);if !is_int(i){return ERR_BASE+268;}
                    reg_set(&mut regs,depth,a,integer_bit(as_int(recv),as_int(i)));handled=true;
                }
                #[cfg(op_nil_inspect)] if !handled && hash==H_INSPECT && recv==V_NIL{
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let v=string_result!(arena_put_lit(b"nil",&mut arena_used_now).ok_or(ERR_BASE+272));
                    reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(op_bool_inspect)] if !handled && hash==H_INSPECT && matches!(recv,V_TRUE|V_FALSE){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let v=string_result!(arena_put_lit(if recv==V_TRUE{b"true"}else{b"false"},&mut arena_used_now).ok_or(ERR_BASE+272));
                    reg_set(&mut regs,depth,a,v);handled=true;
                }
                #[cfg(op_integer_inspect)] if !handled && hash==H_INSPECT && is_int(recv){
                    if argc!=0||kw_raw!=0{return ERR_BASE+28;}
                    let value=match int_to_str(as_int(recv),&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(all(op_float,any(op_float_negate,op_float_positive)))] if !handled && is_float(recv) && (
                    {#[cfg(op_float_negate)]{hash==H_NEGATE}#[cfg(not(op_float_negate))]{false}} ||
                    {#[cfg(op_float_positive)]{hash==H_POSITIVE}#[cfg(not(op_float_positive))]{false}}
                ) {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}
                    let fi=float_index(recv);if fi>=float_count{return ERR_BASE+254;}
                    let value=if cfg!(op_float_positive)&&hash==H_POSITIVE{recv}else{
                        if float_count>=MAX_FLOATS{return ERR_BASE+254;}
                        let n=-floats[fi];let out=float_count;float_count+=1;floats[out]=n;v_float(out)
                    };
                    reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(any(op_float_finite,op_float_infinite,op_float_nan))] if !handled && is_float(recv) && (
                    {#[cfg(op_float_finite)]{hash==H_FLOAT_FINITE_Q}#[cfg(not(op_float_finite))]{false}} ||
                    {#[cfg(op_float_infinite)]{hash==H_FLOAT_INFINITE_Q}#[cfg(not(op_float_infinite))]{false}} ||
                    {#[cfg(op_float_nan)]{hash==H_FLOAT_NAN_Q}#[cfg(not(op_float_nan))]{false}}
                ) {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}
                    let fi=float_index(recv);if fi>=float_count{return ERR_BASE+254;}
                    let n=floats[fi];
                    #[cfg(op_float_finite)] if hash==H_FLOAT_FINITE_Q{reg_set(&mut regs,depth,a,v_bool(n.is_finite()));handled=true;}
                    #[cfg(op_float_infinite)] if hash==H_FLOAT_INFINITE_Q{reg_set(&mut regs,depth,a,if n.is_infinite(){v_int(if n<0.0{-1}else{1})}else{V_NIL});handled=true;}
                    #[cfg(op_float_nan)] if hash==H_FLOAT_NAN_Q{reg_set(&mut regs,depth,a,v_bool(n.is_nan()));handled=true;}
                }
                #[cfg(any(op_float_to_i,op_integer_to_f,op_float_to_f))]
                if !handled && (
                    {#[cfg(op_float_to_i)]{hash==H_BASIC_TO_I}#[cfg(not(op_float_to_i))]{false}} ||
                    {#[cfg(any(op_integer_to_f,op_float_to_f))]{hash==H_TO_F}#[cfg(not(any(op_integer_to_f,op_float_to_f)))]{false}}
                ) {
                    if argc!=0 || kw_raw!=0{return ERR_BASE+28;}
                    #[cfg(all(op_integer_to_f,op_float))] if hash==H_TO_F && is_int(recv){
                        if float_count>=MAX_FLOATS{return ERR_BASE+254;}let i=float_count;float_count+=1;floats[i]=as_int(recv) as f64;reg_set(&mut regs,depth,a,v_float(i));handled=true;
                    }
                    #[cfg(all(op_float_to_f,op_float))] if !handled && hash==H_TO_F && is_float(recv){reg_set(&mut regs,depth,a,recv);handled=true;}
                    #[cfg(all(op_float_to_i,op_float))] if !handled && hash==H_BASIC_TO_I && is_float(recv){let i=float_index(recv);if i>=float_count{return ERR_BASE+254;}let n=floats[i];
                        if !n.is_finite(){string_result!(Err::<Value,i64>(ERR_BASE+290));}if n<INT_MIN_VALUE as f64 || n>=-(INT_MIN_VALUE as f64){string_result!(Err::<Value,i64>(ERR_BASE+267));}
                        reg_set(&mut regs,depth,a,v_int(n as i64));handled=true;
                    }
                }
                #[cfg(op_native_class_copy)] if !handled&&matches!(hash,3543200294|730356610)&&is_native(recv)&&matches!(native_id(recv),6002|6004|6005|6010){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}let ci=user_class_count;user_class_count+=1;
                    let mut c=EMPTY_USER_CLASS;c.native_base=(native_id(recv)-6000) as u8;c.copied_native=true;user_classes[ci]=c;
                    reg_set(&mut regs,depth,a,v_user_class(ci));handled=true;
                }
                #[cfg(all(op_object,any(op_basic_dup,op_basic_clone)))] if !handled && (
                    {#[cfg(op_basic_dup)]{hash==3543200294}#[cfg(not(op_basic_dup))]{false}} ||
                    {#[cfg(op_basic_clone)]{hash==730356610}#[cfg(not(op_basic_clone))]{false}}
                ) && argc==0 && !is_array(recv)&&!is_hash(recv)&&!is_str(recv) && (captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                                        if is_user_class(recv){
                        let from=user_class_index(recv);if user_classes[from].attached_valid{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}let to=user_class_count;user_class_count+=1;let mut c=user_classes[from];c.hash=0;c.namespace=0;#[cfg(op_class_vars)] if hash==3543200294{c.frozen=false;}user_classes[to]=c;
                        let n=method_count;for i in 0..n{let mut m=meth_get(&methods,i);let owner=if m.class==(from+1) as ClassKey{Some((to+1) as ClassKey)}else if m.class==singleton_key_from_index(from){Some(singleton_key_from_index(to))}else{None};if let Some(owner)=owner{if method_count>=MAX_METHODS{return ERR_BASE+36;}m.class=owner;#[cfg(op_alias)]{m.origin_class=owner;}meth_set(&mut methods,method_count,m);method_count+=1;}}
                        #[cfg(op_const_store)]{let n=constant_count;for i in 0..n{let e=constants[i];if e.scope==(from+1) as ClassKey&&!constant_set(&mut constants,&mut constant_count,(to+1) as ClassKey,e.hash,e.value){return ERR_BASE+282;}}}
                        let value=v_user_class(to);if !iv_copy(recv,value,&mut ivars,&mut ivar_count){return ERR_BASE+114;}reg_set(&mut regs,depth,a,value);frame_pc[depth]=pc as u32;continue;
                    }
let result=if is_user_object(recv){if user_object_count>=MAX_OBJECTS{return ERR_BASE+115;}let i=user_object_count;user_object_count+=1;user_objects[i]=user_objects[user_object_index(recv)];
                        #[cfg(op_class_vars)] if hash==3543200294{user_objects[i].frozen=false;}
                        #[cfg(op_sclass)] if hash==730356610{let owner=object_singleton_key(user_object_index(recv));let count=method_count;for j in 0..count{let mut m=meth_get(&methods,j);if m.class==owner{if method_count>=MAX_METHODS{return ERR_BASE+36;}m.class=object_singleton_key(i);#[cfg(op_alias)]{m.origin_class=m.class;}meth_set(&mut methods,method_count,m);method_count+=1;}}}
                        let value=v_user_object(i);if !iv_copy(recv,value,&mut ivars,&mut ivar_count){return ERR_BASE+114;}value}else{recv};
                    reg_set(&mut regs,depth,a,result);if let Some(m)=receiver_method(result,1234590049,&methods,method_count,&user_objects,&user_classes){invoke_ruby!(m,result,&[recv],a+1,pc);}handled=true;
                }
                #[cfg(any(op_basic_to_i,op_integer_abs,op_float_abs))]
                if !handled && argc==0 {
                    #[cfg(op_basic_to_i)] if is_int(recv) && hash==H_BASIC_TO_I {reg_set(&mut regs,depth,a,recv);handled=true;}
                    #[cfg(op_integer_abs)] if is_int(recv) && hash==H_ABS {
                        let n=as_int(recv);reg_set(&mut regs,depth,a,v_int(if n<0 {-n}else{n}));handled=true;
                    }
                    #[cfg(all(op_float_abs,op_float))] if is_float(recv) && hash==H_ABS {
                        let fi=float_index(recv);if fi>=float_count || float_count>=MAX_FLOATS{return ERR_BASE+254;}
                        let n=floats[fi];floats[float_count]=if n<0.0 {-n}else{n};reg_set(&mut regs,depth,a,v_float(float_count));float_count+=1;handled=true;
                    }
                }
                #[cfg(any(op_array_empty,op_string_empty,op_hash_empty))]
                if !handled && argc==0 && hash==H_EMPTY_Q {
                    let mut empty=None;
                    #[cfg(all(op_array_empty,op_array))] if is_array(recv){empty=Some(arr_get(&array_objs,as_array(recv)).len==0);}
                    #[cfg(all(op_string_empty,op_string))] if is_str(recv){empty=Some(str_len(recv)==0);}
                    #[cfg(all(op_hash_empty,op_hash))] if is_hash(recv){empty=Some(hash_get_obj(&hash_objs,as_hash(recv)).len==0);}
                    if let Some(v)=empty{reg_set(&mut regs,depth,a,v_bool(v));handled=true;}
                }
                if !handled && hash==H_NIL_Q && argc==0 {
                    reg_set(&mut regs,depth,a,v_bool(recv==V_NIL)); handled=true;
                }
                #[cfg(op_float_text)] if !handled && is_float(recv) && matches!(hash,H_TO_S|211395095){
                    if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let value=string_result!(float_text(floats[float_index(recv)],&mut arena_used_now));reg_set(&mut regs,depth,a,value);handled=true;
                }
                #[cfg(op_string)]
                if !handled && ((is_str(recv)&&canonical_string_method(hash)==H_TO_S)||(!is_str(recv)&&hash==H_TO_S)) && argc==0 {
                    let sv=if is_str(recv) { Some(recv) }
                        else if recv==V_SELF { arena_put_lit(b"main",&mut arena_used_now) }
                        else if recv==V_NIL { arena_put_lit(b"",&mut arena_used_now) }
                        else if recv==V_TRUE { arena_put_lit(b"true",&mut arena_used_now) }
                        else if recv==V_FALSE { arena_put_lit(b"false",&mut arena_used_now) }
                        else if is_int(recv) { int_to_str(as_int(recv),&mut arena_used_now) }
                        else if let Some(h)=symbol_hash_value(recv) { symbol_name_by_hash(ireps,ni,h,len).map(|v|v_str(str_program(v),str_off(v),str_len(v))) }
                        else { None };
                    if let Some(v)=sv { reg_set(&mut regs,depth,a,v); handled=true; }
                }
                #[cfg(op_string)]
                if !handled && hash==H_UPCASE && argc==0 && is_str(recv) {
                    let v=match str_upcase(recv,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+251};
                    reg_set(&mut regs,depth,a,v); handled=true;
                }
                #[cfg(any(op_array_join,op_array_text,op_hash_text))] if !handled && (
                    (cfg!(op_array_join)&&is_array(recv)&&hash==H_JOIN) ||
                    (cfg!(op_array_text)&&is_array(recv)&&matches!(hash,H_TO_S|H_INSPECT)) ||
                    (cfg!(op_hash_text)&&is_hash(recv)&&matches!(hash,H_TO_S|H_INSPECT))
                ){
                    if kw_raw!=0||argc>if hash==H_JOIN{1}else{0}{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut sep=if argc==1{reg_get(&regs,depth,a+1)}else{V_NIL};
                    #[cfg(op_splat_call)] if packed_args&&argc==1{sep=array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let result=string_result!(collection_text(recv,hash==H_JOIN,sep,&array_objs,&array_elems,&hash_objs,&hash_elems,ireps,ni,len,#[cfg(op_float_text)] &floats,&mut arena_used_now));
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                #[cfg(op_array_repeat)] if !handled && is_array(recv) && hash==789356349{
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let mut arg=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{arg=array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    let result=if is_str(arg){string_result!(collection_text(recv,true,arg,&array_objs,&array_elems,&hash_objs,&hash_elems,ireps,ni,len,#[cfg(op_float_text)] &floats,&mut arena_used_now))}else{string_result!(array_repeat(recv,arg,#[cfg(op_float)] &floats,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))};
                    reg_set(&mut regs,depth,a,result);handled=true;
                }

                #[cfg(any(chiburu_core_53,chiburu_core_54,chiburu_core_57,chiburu_core_58))] if !handled && matches!(hash,416126566|2431966415) && !is_hash(recv)&&!is_array(recv)&&!{#[cfg(op_struct)]{hash==2431966415&&struct_class(recv,&user_objects,&user_classes).is_some()}#[cfg(not(op_struct))]{false}}&&(captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()){
                    if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    let rhs=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                    let mut equal=value_eq(recv,rhs);
                    #[cfg(op_float)] {if is_float(recv)&&is_float(rhs){equal=floats[float_index(recv)]==floats[float_index(rhs)];}else if hash==2431966415&&is_int(recv)&&is_float(rhs){equal=as_int(recv) as f64==floats[float_index(rhs)];}else if hash==2431966415&&is_float(recv)&&is_int(rhs){equal=floats[float_index(recv)]==as_int(rhs) as f64;}}
                    reg_set(&mut regs,depth,a,v_bool(equal));handled=true;
                }
                if !handled && hash==2431966415 && matches!(recv,V_TRUE|V_FALSE|V_NIL){
                    if argc!=1||kw_raw!=0{return ERR_BASE+28;}let mut rhs=reg_get(&regs,depth,a+1);
                    #[cfg(op_splat_call)] if packed_args{rhs=array_index(rhs,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                    reg_set(&mut regs,depth,a,v_bool(recv==rhs));handled=true;
                }
                if !handled && hash == HASH_BANG && argc == 0 {
                    let v=reg_get(&regs,depth,a);
                    reg_set(&mut regs,depth,a,v_bool(falsy(v))); handled=true;
                }
                if !handled && (hash == HASH_LENGTH || hash == HASH_SIZE || hash == HASH_BYTESIZE) && !(cfg!(chiburu_core_278)&&is_range(recv)) && argc == 0 && {#[cfg(op_object)]{captured_native||receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes).is_none()}#[cfg(not(op_object))]{true}} {
                    let v=recv;
                    let mut n: Option<usize> = None;
                    #[cfg(op_string)]
                    { if is_str(v) { n = Some(if hash == HASH_BYTESIZE { str_len(v) } else { str_char_len(v) }); } }
                    #[cfg(op_array)]
                    {
                        if n.is_none() && is_array(v) && hash != HASH_BYTESIZE {
                            let h=as_array(v); if h>=array_obj_count { return ERR_BASE+43; }
                            n = Some(arr_get(&array_objs,h).len as usize);
                        }
                    }
                    #[cfg(op_hash)] if n.is_none() && is_hash(v) && hash!=HASH_BYTESIZE {n=Some(hash_get_obj(&hash_objs,as_hash(v)).len as usize);}
                    let n=match n { Some(x)=>x, None=>return ERR_BASE+39 };
                    reg_set(&mut regs,depth,a,v_int(n as i64)); handled=true;
                }
                if !handled && is_array(recv) && (hash == HASH_PUSH || canonical_array_method(hash)==H_PUSH_METHOD) && argc == 1 {
                    #[cfg(op_array)]
                    {
                        let v=recv; let x=reg_get(&regs,depth,a+1);
                        if !array_push(v,x,&mut array_objs,&mut array_elems,&mut array_elem_used) { return ERR_BASE+44; }
                        reg_set(&mut regs,depth,a,v); handled=true;
                    }
                    #[cfg(not(op_array))]
                    { return ERR_BASE+44; }
                }
                #[cfg(op_real_host)] if !handled && hash==H_INSPECT && argc==0 && (is_hash(recv)||is_array(recv)) {
                    let mut out=[0u8;4096];let mut used=0;
                    if let Err(error)=host_inspect(recv,&mut out,&mut used,ArrayBits::EMPTY,HashBits::EMPTY,&array_objs,&array_elems,&hash_objs,&hash_elems,ireps,ni,len){return error;}
                    let result=match arena_put_bytes(out.as_ptr(),used,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272};
                    reg_set(&mut regs,depth,a,result);handled=true;
                }
                }
                } // native dispatch; captured Ruby method bodies bypass it.
                if !handled {
                    let mut class_key=collection_class(recv);
                    #[cfg(op_object)] {
                        if is_user_object(recv) { let oi=user_object_index(recv); if oi>=user_object_count { return ERR_BASE+117; } class_key=if user_objects[oi].class==NO_CLASS {0} else {user_objects[oi].class+1}; }
                        #[cfg(op_sclass)] if is_user_class(recv) { class_key=singleton_key_from_index(user_class_index(recv)); }
                    }
                    #[cfg(op_object)] let mm=receiver_method(recv,hash,&methods,method_count,&user_objects,&user_classes);
                    #[cfg(op_method_object)] let mm=forced_method.or(if captured_native{None}else{mm});
                    #[cfg(not(op_object))] let mm=method_lookup(&methods,method_count,class_key,hash);
                    #[cfg(op_iteration)] let mm={
                        let base=ni-ITER_IREPS.len();
                        let mut sequence=is_array(recv);
                        #[cfg(op_hash)] if is_hash(recv)&&hash==H_EACH {sequence=true;}
                        #[cfg(op_range)] if is_range(recv) && matches!(hash,H_EACH|H_MAP|H_SUM) {
                            let range=ranges[(native_id(recv)-N_RANGE_BASE) as usize];
                            if !is_int(range.begin)||(!is_int(range.end)&&!(cfg!(op_range_each)&&hash==H_EACH&&(range.end==V_NIL||is_float(range.end)))){string_result!(Err::<Value,i64>(ERR_BASE+268));}sequence=true;
                        }
                        let mut core=if sequence && hash==H_EACH {Some(base+core_index(0))} else if is_int(recv) && hash==H_TIMES {Some(base+core_index(1))} else if sequence && hash==H_MAP {Some(base+core_index(2))} else if sequence && hash==H_SUM {Some(base+core_index(3))} else {None};
                        #[cfg(op_range_each)] if is_range(recv)&&hash==H_EACH{core=Some(base+core_index(65));}
                        #[cfg(any(op_array_min,op_array_max))] if is_array(recv)&&has_block&&(
                            {#[cfg(op_array_min)]{hash==H_ARY_MIN}#[cfg(not(op_array_min))]{false}} ||
                            {#[cfg(op_array_max)]{hash==H_ARY_MAX}#[cfg(not(op_array_max))]{false}}
                        )&&mm.is_none(){
                            if argc!=0||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                            core=Some(base+core_index(if hash==H_ARY_MIN{66}else{67}));
                        }
                        let mut optional_block=hash==H_SUM;
                        #[cfg(any(chiburu_core_63,chiburu_core_64))] if mm.is_none() && (is_int(recv)||is_float(recv)) {
                            #[cfg(chiburu_core_63)] if hash==797823401 && is_int(recv){core=Some(base+core_index(63));}
                            #[cfg(chiburu_core_64)] if hash==3343129103{core=Some(base+core_index(64));}
                        }
                        #[cfg(chiburu_core_267)] if mm.is_none()&&recv==V_SELF&&hash==H_INCLUDE{core=Some(base+core_index(267));optional_block=true;}
                        #[cfg(chiburu_core_61)] if mm.is_none()&&(is_user_class(recv)||recv==v_native(N_OBJECT_CLASS))&&hash==H_INCLUDE{core=Some(base+core_index(61));optional_block=true;}
                        #[cfg(chiburu_core_62)] if mm.is_none()&&(is_user_class(recv)||recv==v_native(N_OBJECT_CLASS))&&hash==H_PREPEND{core=Some(base+core_index(62));optional_block=true;}

                        #[cfg(op_loop)] if hash==H_LOOP && (recv==V_SELF||is_user_object(recv)) && mm.is_none(){
                            if argc!=0||kw_raw!=0{return ERR_BASE+28;}core=Some(if cfg!(op_enumerable){base+core_index(7)}else{ni-1});
                            #[cfg(op_enumerator)] if let Some(index)=enumerator_helper(hash){core=Some(base+core_index(index));}
                        }
                        #[cfg(op_count)] if is_array(recv)&&hash==H_COUNT && enum_ext_core(H_COUNT).is_none() {if argc!=0||kw_raw!=0{return ERR_BASE+28;}core=Some(base+core_index(4));optional_block=true;}
                        #[cfg(op_find)] if is_array(recv)&&hash==H_FIND {
                            if argc>1||kw_raw!=0{return ERR_BASE+28;}
                            core=Some(base+core_index(4+if cfg!(op_count){1}else{0}));
                        }
                        #[cfg(op_reduce)] if is_array(recv)&&hash==H_REDUCE {
                            if argc>1||kw_raw!=0{return ERR_BASE+28;}
                            core=Some(base+core_index(4+if cfg!(op_count){1}else{0}+if cfg!(op_find){1}else{0}));
                        }
                        #[cfg(op_enumerable)] if mm.is_none() {
                            let index=match hash {3820294696=>Some(8),297952813=>Some(9),515284001=>Some(10),4161110902=>Some(11),3376076060=>Some(12),3438994214=>Some(13),69978321=>Some(14),1737231443=>Some(15),2705491686=>Some(16),619415872=>Some(17),2234829510=>Some(18),3641267209=>Some(19),3146786769=>Some(20),2642354096=>Some(21),2614720443=>Some(22),4124019837=>Some(23),2704835779=>Some(24),558918661=>Some(25),2509913260=>Some(26),2163036624=>Some(27),151693739=>Some(28),2901030523=>Some(29),1740784714=>Some(30),_=>None};
                            if is_array(recv)&&enum_ext_core(hash).is_none(){if let Some(index)=index{if kw_raw!=0||if matches!(index,28|29){argc>1}else{argc!=if matches!(index,20|23|24|30){1}else{0}}{return ERR_BASE+28;}core=Some(base+core_index(index));optional_block=matches!(index,8|10|11|14|16|17|20|23|24|25|26|27|30)||(matches!(index,28|29)&&argc==1);}}
                            if is_user_object(recv)&&hash==H_MAP {
                                let key=user_objects[user_object_index(recv)].class+1;let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=build_lookup_chain(&user_classes,key,&mut chain).unwrap_or(0);
                                if chain[..n].iter().any(|&k|k!=0&&user_classes[k as usize-1].hash==2267647635){core=Some(base+core_index(41));}
                            }
                        }
                        #[cfg(op_array_initialize)] if is_array(recv)&&hash==3465713227&&mm.is_none(){
                            if argc>2||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                            if argc>0 {let n=reg_get(&regs,depth,a+1);let count=string_result!(value_integer(n,&floats));if count<0{string_result!(Err::<Value,i64>(ERR_BASE+28));}if count>ARRAY_ELEMS as i64{return ERR_BASE+141;}reg_set(&mut regs,depth,a+1,v_int(count));}
                            core=Some(base+core_index(34));optional_block=true;
                        }
                        #[cfg(chiburu_core_59)] if is_int(recv)&&hash==3578233684&&mm.is_none(){if argc!=1||kw_raw!=0{return ERR_BASE+28;}core=Some(base+core_index(59));}
                        #[cfg(any(chiburu_core_57,chiburu_core_58))] if is_array(recv)&&mm.is_none()&&(hash==416126566||(hash==H_ARY_EQ&&array_ruby_equality(recv,&array_objs,&array_elems))){
                            if argc!=1||kw_raw!=0{string_result!(Err::<Value,i64>(ERR_BASE+28));}core=Some(base+core_index(if hash==H_ARY_EQ{57}else{58}));optional_block=true;
                        }
                        if is_hash(recv)&&mm.is_none()&&hash_core_method(hash)&&hash_ext_core(hash).is_none(){
                            let core_hash=canonical_hash_method(hash);
                            let (index,min,max,block)=match core_hash{1267586367=>(50,1,2,false),1459296072=>(51,2,2,false),2431966415=>(53,1,1,false),416126566=>(54,1,1,false),3111536167=>(55,0,255,false),3976445536=>(56,0,0,false),2728147261=>(51,2,2,false),759847593=>(52,1,1,false),297952813=>(45,0,0,true),2234829510=>(46,0,0,true),17212644=>(47,0,0,true),2568710565=>(48,0,0,true),1883744943=>(49,1,1,false),1947613349=>(35,1,1,false),2470140894=>(36,0,1,false),1740784714=>(37,1,1,false),2910765027=>(38,1,2,false),2039784828=>(39,0,0,true),_=>(40,0,0,true)};
                            if argc<min||argc>max||kw_raw!=0{raise_arity!(argc,min,max);}core=Some(base+core_index(index));optional_block=!block;
                        }
                        #[cfg(any(chiburu_core_31,chiburu_core_32,chiburu_core_33))] if is_str(recv)&&mm.is_none(){
                            let index=if cfg!(chiburu_core_31)&&hash==1679098607{Some(31)}
                                else if cfg!(chiburu_core_32)&&hash==2393342327{Some(32)}
                                else if cfg!(chiburu_core_33)&&matches!(hash,3696113941|52694236|469488164|309042655){Some(33)}
                                else{None};
                            if let Some(index)=index {
                                if kw_raw!=0||if index==31{argc!=0}else if index==32{argc>1}else{argc<1||argc>2}{let message=arena_put_lit(b"wrong number of arguments",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,message,28);}
                                if index==33 {
                                    let pattern=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                                    if !is_str(pattern){let message=arena_put_lit(b"pattern must be a String",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(106,message,268);}
                                }
                                core=Some(base+core_index(index));optional_block=index==33&&argc==2;
                            }
                        }
                        #[cfg(any(chiburu_core_53,chiburu_core_54,chiburu_core_57,chiburu_core_58))] if let Some(ci)=core {if [53,54,57,58].iter().any(|&original|core_index(original)!=usize::MAX&&ci==base+core_index(original)){
                            let rhs=if packed_args{array_index(reg_get(&regs,depth,a+1),0,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1)};
                            if (0..=depth).any(|d|frame_irep[d] as usize==ci && reg_get(&regs,d,0)==recv && reg_get(&regs,d,1)==rhs){reg_set(&mut regs,depth,a,V_FALSE);frame_pc[depth]=pc as u32;continue;}
                        }}
                        if is_array(recv)&&mm.is_none(){if let Some((index,min,max))=array_ext_core(hash){
                            if argc<min||argc>max||kw_raw!=0{raise_arity!(argc,min,max);}core=Some(base+core_index(index));optional_block=true;
                        }}
                        #[cfg(chiburu_core_114)] if is_hash(recv)&&hash==1983457721&&mm.is_none() {
                            if kw_raw!=0{raise_arity!(argc,0,255);}
                            let keys=if packed_args{reg_get(&regs,depth,a+1)}else{
                                match array_new(&regs,depth,a+1,argc,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Some(v)=>v,None=>return ERR_BASE+141}
                            };
                            reg_set(&mut regs,depth,a+1,keys);argc=1;packed_args=false;pos_slots=1;
                        }
                        if is_hash(recv)&&mm.is_none(){if let Some((index,min,max))=hash_ext_core(hash){
                            if argc<min||argc>max||kw_raw!=0{raise_arity!(argc,min,max);}core=Some(base+core_index(index));optional_block=true;
                        }}
                        #[cfg(chiburu_core_112)] if hash==H_INDEX_GET && mm.is_none() && (recv==v_native(6005) || (is_user_class(recv)&&user_classes[user_class_index(recv)].native_base==5)){
                            core=Some(base+core_index(112));optional_block=true;
                        }
                        if mm.is_none()&&is_str(recv){if let Some((index,min,max))=string_ext_core(hash){
                            if argc<min||(max!=255&&argc>max)||kw_raw!=0{raise_arity!(argc,min,max);}core=Some(base+core_index(index));optional_block=true;
                        }}
                        #[cfg(any(chiburu_core_159,chiburu_core_160))] if mm.is_none()&&is_range(recv)&&matches!(hash,H_ARY_MIN|H_ARY_MAX) {
                            let range=ranges[(native_id(recv)-N_RANGE_BASE) as usize];
                            if is_str(range.begin)&&is_str(range.end) {
                                let index=if hash==H_ARY_MIN{159}else{160};
                                if core_index(index)!=usize::MAX{if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}core=Some(base+core_index(index));optional_block=true;}
                            }
                        }
                        #[cfg(op_clamp)] if mm.is_none() && hash==H_CLAMP && (is_int(recv)||is_float(recv)||is_str(recv)||(recv!=V_TRUE&&symbol_hash_value(recv).is_some())) {
                            if argc<1||argc>2||kw_raw!=0{raise_arity!(argc,1,2);}core=Some(base+core_index(284));optional_block=true;
                        }
                        #[cfg(any(chiburu_core_279,chiburu_core_280,chiburu_core_281,chiburu_core_282,chiburu_core_283))] if mm.is_none() && recv!=V_TRUE && symbol_hash_value(recv).is_some() {
                            let entry=match hash {
                                #[cfg(chiburu_core_279)] 4026674147 => Some((279,0)),
                                #[cfg(chiburu_core_280)] 3558484193 => Some((280,0)),
                                #[cfg(chiburu_core_281)] 3056763724 => Some((281,0)),
                                #[cfg(chiburu_core_282)] 2454262403 => Some((282,1)),
                                #[cfg(chiburu_core_283)] 84442612 => Some((283,1)),
                                _=>None
                            };
                            if let Some((index,n))=entry {if argc!=n||kw_raw!=0{raise_arity!(argc,n,n);}core=Some(base+core_index(index));optional_block=true;}
                        }
                        #[cfg(any(chiburu_core_268,chiburu_core_270,chiburu_core_271,chiburu_core_273,chiburu_core_275,chiburu_core_276,chiburu_core_277,chiburu_core_278))] if mm.is_none() && is_range(recv) {
                            let entry = match hash {
                                #[cfg(chiburu_core_268)] 1216469057 => Some((268,0,1)),
                                #[cfg(chiburu_core_270)] 1675745305 => Some((270,0,1)),
                                #[cfg(chiburu_core_271)] H_ARY_MIN => Some((if cfg!(chiburu_core_159)&&is_str(ranges[(native_id(recv)-N_RANGE_BASE) as usize].begin)&&is_str(ranges[(native_id(recv)-N_RANGE_BASE) as usize].end){159}else{271},0,0)),
                                #[cfg(chiburu_core_273)] H_ARY_MAX => Some((if cfg!(chiburu_core_160)&&is_str(ranges[(native_id(recv)-N_RANGE_BASE) as usize].begin)&&is_str(ranges[(native_id(recv)-N_RANGE_BASE) as usize].end){160}else{273},0,0)),
                                #[cfg(chiburu_core_275)] 3485366445 => Some((275,1,1)),
                                #[cfg(chiburu_core_276)] 1012922005 => Some((276,1,1)),
                                #[cfg(chiburu_core_277)] 3841347279 => Some((277,3,3)),
                                #[cfg(chiburu_core_278)] 597743964 => Some((278,0,0)),
                                _ => None
                            };
                            if let Some((index,min,max))=entry {if argc<min||argc>max||kw_raw!=0{raise_arity!(argc,min,max);}core=Some(base+core_index(index));optional_block=true;}
                        }
                        #[cfg(op_enumerator)] if mm.is_none() && enum_ext_receiver_for!(recv,&user_objects,&user_classes) {
                            if let Some(index)=enumerator_helper(hash){core=Some(base+core_index(index));optional_block=true;}
                        }
                        if mm.is_none() && core.is_none() && !(cfg!(chiburu_core_268)&&is_range(recv)&&hash==1216469057) && enum_ext_receiver_for!(recv,&user_objects,&user_classes) {
                            if let Some((index,min,max))=enum_ext_core(hash){
                                if argc<min||argc>max||kw_raw!=0{raise_arity!(argc,min,max);}
                                // mruby-array-ext supplies an indexed Array#find. Enumerable#detect
                                // keeps its each-based behavior, including overridden iteration.
                                let index=if index==249 && is_array(recv) && hash==3186656602 {5}else{index};
                                core=Some(base+core_index(index));optional_block=true;
                            }
                        }
                        #[cfg(op_case_splat)] if mm.is_none()&&hash==2220100481 {
                            if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}core=Some(base+core_index(251));optional_block=true;
                        }
                        #[cfg(op_hash_pattern)] if mm.is_none()&&is_hash(recv)&&matches!(hash,2473246887|678036706) {
                            if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}core=Some(base+core_index(if hash==2473246887{253}else{254}));optional_block=true;
                        }
                        #[cfg(op_method_object)] if mm.is_none(){
                            let index=if hash==MO_METHOD{Some(259)}else if is_method_object(recv){match hash{MO_TO_PROC=>Some(260),MO_LL=>Some(262),MO_RR=>Some(264),_=>None}}else{None};
                            if let Some(index)=index{let n=if index==260{0}else{1};if argc!=n||kw_raw!=0{raise_arity!(argc,n,n);}core=Some(base+core_index(index));optional_block=true;}
                        }
                        #[cfg(op_catch)] if mm.is_none()&&hash==1116268876 {
                            if argc>1||kw_raw!=0{raise_arity!(argc,0,1);}
                            if !has_block||passed_block==V_NIL{let msg=arena_put_lit(b"no block given",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,msg,26);}
                            core=Some(base+core_index(257));optional_block=true;
                        }
                        #[cfg(op_kernel_command)] if mm.is_none()&&hash==3842779839 {
                            if argc!=1||kw_raw!=0{raise_arity!(argc,1,1);}core=Some(base+core_index(255));optional_block=true;
                        }
                        #[cfg(any(chiburu_core_218,chiburu_core_219,chiburu_core_220,chiburu_core_221,chiburu_core_222))] if mm.is_none(){
                            let index=if hash==2868333218{#[cfg(chiburu_core_218)]{Some(218)}#[cfg(not(chiburu_core_218))]{None}}else if recv==V_NIL {match hash {
                                #[cfg(chiburu_core_219)] 619415872=>Some(219),
                                #[cfg(chiburu_core_220)] 770414443=>Some(220),
                                #[cfg(chiburu_core_221)] 753636824=>Some(221),
                                #[cfg(chiburu_core_222)] 736859205=>Some(222),
                                _=>None
                            }}else{None};
                            if let Some(index)=index{if argc!=0||kw_raw!=0{raise_arity!(argc,0,0);}core=Some(base+core_index(index));optional_block=true;}
                        }
                        #[cfg(any(chiburu_core_223,chiburu_core_224,chiburu_core_225,chiburu_core_226,chiburu_core_227))] if mm.is_none(){
                            let index=match hash {
                                #[cfg(chiburu_core_223)] 382270662=>Some(223),
                                #[cfg(chiburu_core_224)] 1324570353=>Some(224),
                                #[cfg(chiburu_core_225)] 1615808600=>Some(225),
                                #[cfg(chiburu_core_226)] 3651752933=>Some(226),
                                #[cfg(chiburu_core_227)] 1283547685=>Some(227),
                                _=>None
                            };
                            if let Some(index)=index{let max=if index==226{2}else{1};if argc<1||argc>max||kw_raw!=0{raise_arity!(argc,1,max);}core=Some(base+core_index(index));optional_block=true;}
                        }
                        #[cfg(any(chiburu_core_228,chiburu_core_232,chiburu_core_234))] if mm.is_none()&&is_closure(recv){
                            let entry=match hash{
                                #[cfg(chiburu_core_228)] 2235724788=>Some((228,0,1)),
                                #[cfg(chiburu_core_232)] 2516001605=>Some((232,1,1)),
                                #[cfg(chiburu_core_234)] 335308493=>Some((234,1,1)),
                                _=>None
                            };
                            if let Some((index,min,max))=entry{if argc<min||argc>max||kw_raw!=0{raise_arity!(argc,min,max);}core=Some(base+core_index(index));optional_block=true;}
                        }
                        #[cfg(op_struct)] if mm.is_none() && struct_class(recv,&user_objects,&user_classes).is_some(){
                            if let Some((index,min,max))=struct_core(hash){
                                if argc<min||argc>max||kw_raw!=0{raise_arity!(argc,min,max);}core=Some(base+core_index(index));optional_block=true;
                            }
                        }
                        #[cfg(op_sprintf)] if mm.is_none(){
                            let entry=if is_str(recv)&&hash==537692064{Some((237,1,1))}else if matches!(hash,1893913417|3114108242|2001345891){Some((236,1,255))}else{None};
                            if let Some((index,min,max))=entry{if argc<min||argc>max||kw_raw!=0{raise_arity!(argc,min,max);}core=Some(base+core_index(index));optional_block=true;}
                        }
                        #[cfg(op_micro_array)] if micro_write {core=Some(base-1);optional_block=true;}
                        if mm.is_some() {mm} else if let Some(ci)=core {
                            if ci<base-usize::from(cfg!(op_micro_array))||ci>=ni{return ERR_BASE+262;}
                            if !optional_block && (!has_block || !is_closure(passed_block)){return ERR_BASE+263;}
                            Some(Method { #[cfg(op_method_visibility_state)] visibility:0, body:V_NIL, hash,irep:ci as IrepId,class:0,#[cfg(op_attr)] attr_ivar:0,#[cfg(op_alias)] origin_hash:hash,#[cfg(op_alias)] origin_class:0})
                        } else {mm}
                    };
                    let arg_offset=0usize;
                    #[cfg(op_method_missing)] let (mm,arg_offset)=if mm.is_none() && hash!=2090704463 {
                        let fallback=receiver_method(recv,2090704463,&methods,method_count,&user_objects,&user_classes);
                        if fallback.is_some() && argc+1>=MAX_REGS{return ERR_BASE+28;}
                        #[cfg(op_public_send)] if fallback.is_some() && is_str(missing_name) {
                            if let Some(name)=symbol_name_by_hash(ireps,ni,hash,len){if !str_eq(name,missing_name){return ERR_BASE+275;}}
                            else {unsafe{
                                if DYNAMIC_SYMBOL_COUNT>=32{return ERR_BASE+274;}
                                core::ptr::addr_of_mut!(DYNAMIC_SYMBOLS).cast::<(u32,Value)>().add(DYNAMIC_SYMBOL_COUNT).write((hash,string_raw(missing_name)));DYNAMIC_SYMBOL_COUNT+=1;
                            }}
                        }
                        (fallback,1usize)
                    }else{(mm,0usize)};
                    let mm=match mm{Some(x) if x.irep!=IREP_UNDEF=>x,_=>{
                        #[cfg(all(op_message,op_object))] {let message=string_result!(method_error_text(recv,hash,false,&user_objects,&user_classes,ireps,ni,len,&mut arena_used_now));
                            #[cfg(op_exception_details)] {next_exception_name=v_symbol(hash);next_exception_args=if packed_args{reg_get(&regs,depth,a+1)}else{string_result!(array_new(&regs,depth,a+1,argc,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used).ok_or(ERR_BASE+141))};}
                            raise_vm!(104,message,26);}
                        return ERR_BASE+26;
                    }};
                    #[cfg(op_method_visibility_state)] if mm.visibility!=0&&!bypass_visibility{
                        let implicit=op==45||op==46||op==201;let caller=reg_get(&regs,depth,0);let mut allowed=implicit;
                        if mm.visibility==2&&is_user_object(caller){let ck=user_objects[user_object_index(caller)].class;let mut chain=[0 as ClassKey;MAX_LOOKUP_CHAIN];let n=build_lookup_chain(&user_classes,if ck==NO_CLASS{0}else{ck+1},&mut chain).unwrap_or(0);allowed=chain[..n].contains(&mm.class);}
                        if !allowed{let prefix=arena_put_lit(if mm.visibility==1{b"private method '"}else{b"protected method '"},&mut arena_used_now).unwrap_or(V_NIL);let name=symbol_name_by_hash(ireps,ni,hash,len).unwrap_or(V_NIL);let mut msg=str_concat(prefix,name,&mut arena_used_now).unwrap_or(prefix);let mid=arena_put_lit(b"' called for ",&mut arena_used_now).unwrap_or(V_NIL);msg=str_concat(msg,mid,&mut arena_used_now).unwrap_or(msg);let c=reflect_class(recv,&user_objects,&user_classes);let cname=if is_user_class(c){class_text(user_class_index(c),&user_classes,ireps,ni,len,&mut arena_used_now,0)}else{arena_put_lit(b"Object",&mut arena_used_now)}.unwrap_or(V_NIL);msg=str_concat(msg,cname,&mut arena_used_now).unwrap_or(msg);raise_vm!(104,msg,26);}
                    }
                    #[cfg(op_host_bridge)] if mm.irep==IREP_HOST {
                        if argc>=MAX_REGS||arg_offset!=0{return ERR_BASE+28;}
                        let callback=unsafe{let hs=&*core::ptr::addr_of!(HOST_METHODS);match (0..HOST_METHOD_COUNT).find(|&i|hs[i].owner==mm.class&&hs[i].hash==hash){Some(i)=>hs[i].callback,None=>return ERR_BASE+26}};
                        let mut args=[V_NIL;MAX_REGS];for i in 0..argc{args[i]=if packed_args{array_index(reg_get(&regs,depth,a+1),i as i64,&array_objs,&array_elems).unwrap_or(V_NIL)}else{reg_get(&regs,depth,a+1+i)};}
                        let mut keys=[0u32;MAX_REGS];let mut vals=[V_NIL;MAX_REGS];let mut count=kwc;
                        if kwstar{let hv=reg_get(&regs,depth,a+1+pos_slots);if !is_hash(hv){return ERR_BASE+268;}let o=hash_get_obj(&hash_objs,as_hash(hv));count=o.len as usize;if count>MAX_REGS{return ERR_BASE+28;}for i in 0..count{let k=hash_elem_get(&hash_elems,o.start as usize+i*2);keys[i]=match symbol_hash_value(k){Some(h)=>h,None=>return ERR_BASE+268};vals[i]=hash_elem_get(&hash_elems,o.start as usize+i*2+1);}}
                        else{for i in 0..kwc{let k=reg_get(&regs,depth,a+1+pos_slots+2*i);keys[i]=match symbol_hash_value(k){Some(h)=>h,None=>return ERR_BASE+268};vals[i]=reg_get(&regs,depth,a+2+pos_slots+2*i);}}
                        unsafe{HOST_REPLY_LEN=0;}
                        #[cfg(op_real_host)] unsafe{HOST_ARRAYS=array_objs.as_ptr();HOST_ARRAY_VALUES=array_elems.as_ptr();HOST_HASHES=hash_objs.as_ptr();HOST_HASH_VALUES=hash_elems.as_ptr();HOST_IREPS=ireps.as_ptr();HOST_IREP_COUNT=ni;HOST_PROGRAM_LEN=len;#[cfg(op_float)] {HOST_FLOATS=floats.as_ptr();}HOST_ACTIVE=true;}
                        let mut value=unsafe{call(callback,argc as u32,args.as_ptr(),count as u32,keys.as_ptr(),vals.as_ptr())};
                        #[cfg(op_real_host)] unsafe{HOST_ACTIVE=false;}
                        #[cfg(all(op_real_host,op_message))] if value==HOST_REPLY_ERROR {
                            let message=unsafe{match arena_put_bytes(host_reply_ptr(),HOST_REPLY_LEN,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272}};
                            raise_vm!(N_RUNTIME_CLASS,message,283);
                        }
                        if value==HOST_REPLY_STRING{value=unsafe{match arena_put_bytes(host_reply_ptr(),HOST_REPLY_LEN,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+272}};}
                        else if value==HOST_REPLY_VALUE{value=match host_decode_reply(&mut arena_used_now,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used,#[cfg(op_float)] &mut floats,#[cfg(op_float)] &mut float_count){Ok(v)=>v,Err(e)=>return e};}
                        reg_set(&mut regs,depth,a,value);frame_pc[depth]=pc as u32;continue;
                    }
                    #[cfg(op_attr)] if mm.irep>=IREP_ATTR_WRITE {
                        let mut arg=reg_get(&regs,depth,a+1);
                        #[cfg(op_splat_call)] if packed_args{arg=array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                        let value=string_result!(attr_call(mm,recv,argc+arg_offset,kw_raw,if arg_offset!=0{v_symbol(hash)}else{arg},&mut ivars,&mut ivar_count));
                        reg_set(&mut regs,depth,a,value);frame_pc[depth]=pc as u32;continue;
                    }
                    // Packed arguments expand into individual callee registers, including self.
                    if argc+arg_offset>=MAX_REGS{return ERR_BASE+28;}
                    let callee=mm.irep as usize;
                    if depth+1 >= MAX_FRAMES { return ERR_BASE+27; }
                    #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                    frame_pc[depth]=pc as u32;
                    let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}
                    #[cfg(op_closure)] { frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;} next_frame_token=advance_frame_token(next_frame_token); frame_proc[nd]=if is_closure(mm.body){closure_set_strict(mm.body,true)}else{V_NIL};#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;} }
                    #[cfg(op_keywords)] {
                        let kwok = if kwstar {
                            #[cfg(all(op_kw_splat,op_hash))] { let hv=reg_get(&regs,depth,a+1+pos_slots); kw_copy_hash(hv,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total,&hash_objs,&hash_elems,hash_obj_count) }
                            #[cfg(not(all(op_kw_splat,op_hash)))] { false }
                        } else { kw_copy_call(&regs,depth,a,pos_slots,kwc,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total) };
                        if !kwok { string_result!(Err::<Value,i64>(ERR_BASE+28)); }
                    }
                    frame_irep[nd]=callee as IrepId; frame_pc[nd]=0; frame_ret[nd]=a as u8; frame_argc[nd]=(argc+arg_offset) as u8; frame_target[nd]=frame_target[depth];
                    #[cfg(op_object)] { frame_new_result[nd]=V_NIL; frame_method_class[nd]=method_origin_class(mm); frame_method_hash[nd]=method_origin_hash(mm); }
                    #[cfg(op_mixin)] { frame_lookup_class[nd]=class_key; }
                    #[cfg(op_closure)] { frame_upenv[nd]=if is_closure(mm.body){closure_env(mm.body) as u16}else{NO_ENV}; frame_own_env[nd]=NO_ENV; }
                    #[cfg(op_blkpush)] { frame_block[nd]=passed_block;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;} }
                    reg_set(&mut regs,nd,0,recv);
                    if arg_offset!=0 {reg_set(&mut regs,nd,1,v_symbol(hash)); #[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,0,v_symbol(hash));}
                    let mut k=0usize; while k<argc { let v=if packed_args { #[cfg(op_splat_call)] { let ar=reg_get(&regs,depth,a+1); match array_index(ar,k as i64,&array_objs,&array_elems){Some(v)=>v,None=>return ERR_BASE+151} } #[cfg(not(op_splat_call))] {V_NIL} } else {reg_get(&regs,depth,a+1+k)}; reg_set(&mut regs,nd,k+1+arg_offset,v); #[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,k+arg_offset,v); k+=1; }
                    depth=nd; continue;
                }
            }
            #[cfg(op_closure)]
            212 => { // RITE0400 BLKCALL BB: direct Proc/block call
                let a=byte(code+pc) as usize; let argc=byte(code+pc+1) as usize; pc+=2;
                if argc>=MAX_REGS{return ERR_BASE+28;}let recv=reg_get(&regs,depth,a); if !is_closure(recv) { return ERR_BASE+248; }
                if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                let mut callee=as_proc(recv); #[cfg(op_enumerable)] if callee==ni-ITER_IREPS.len()+core_index(44) && closure_home(recv)==0 && argc!=1{callee=ni-ITER_IREPS.len()+core_index(43);} if depth+1>=MAX_FRAMES{return ERR_BASE+249;}
                frame_pc[depth]=pc as u32; let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}
                frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;} next_frame_token=advance_frame_token(next_frame_token); frame_proc[nd]=recv;#[cfg(op_regexp_backref)]{backref_blocks[nd]=true;}
                #[cfg(op_keywords)] {
                    frame_kw_count[nd]=0; frame_kw_used[nd]=0; frame_kw_declared_count[nd]=0; frame_kwrest_reg[nd]=255; frame_kw_declared_total[nd]=0;
                }
                frame_irep[nd]=callee as IrepId; frame_pc[nd]=0; frame_ret[nd]=a as u8; frame_argc[nd]=argc as u8; frame_target[nd]=frame_target[depth];
                #[cfg(op_object)] { frame_new_result[nd]=V_NIL; }
                frame_upenv[nd]=closure_env(recv) as u16;#[cfg(op_method_visibility_state)]{frame_visibility[nd]=env_visibility[closure_env(recv)];frame_target[nd]=env_target[closure_env(recv)];} frame_own_env[nd]=NO_ENV;
                #[cfg(op_blkpush)] { frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=env_block_query[closure_env(recv)];} }
                reg_set(&mut regs,nd,0,env_values[closure_env(recv)*MAX_REGS]);
                let mut k=0usize; while k<argc { let av=reg_get(&regs,depth,a+1+k); reg_set(&mut regs,nd,k+1,av); #[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,k,av); k+=1; }
                depth=nd; continue;
            }
            #[cfg(op_argary)]
            51 => { // ARGARY BS: mark zsuper forwarding bundle
                let a=byte(code+pc) as usize; let spec=be16(code+pc+1); pc+=3;
                let lv=(spec & 0x0f) as usize;
                if lv!=0 { return ERR_BASE+125; }
                reg_set(&mut regs,depth,a,v_native(N_ARGARY_SENTINEL));
            }
            #[cfg(op_super)]
            50 => { // SUPER BB: call same method in superclass
                let a=byte(code+pc) as usize; let carg=byte(code+pc+1) as usize; pc+=2;
                let argc_raw=carg & 0x0f; let kw_raw=(carg>>4)&0x0f;
                let kwstar=kw_raw==15; let kwc=if kwstar {0} else {kw_raw};
                #[cfg(op_object)] {
                    let owner=frame_method_class[depth];
                    if owner==0 {#[cfg(op_message)]{let message=exception_default(104,&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,message,120);}return ERR_BASE+120;}
                    let hash=frame_method_hash[depth];
                    #[cfg(op_mixin)] let mm=if owner&OBJECT_SINGLETON_FLAG==OBJECT_SINGLETON_FLAG{method_lookup(&methods,method_count,&user_classes,frame_lookup_class[depth],hash)}else{method_lookup_after(&methods,method_count,&user_classes,frame_lookup_class[depth],owner,hash)};
                    #[cfg(not(op_mixin))] let mm={let base=owner&!SINGLETON_FLAG;let parent=user_classes[(base-1) as usize].parent;let next=if owner&SINGLETON_FLAG!=0{SINGLETON_FLAG|parent}else{parent};if parent==0{None}else{method_lookup(&methods,method_count,&user_classes,next,hash)}};
                    if mm.is_none()&&(hash==H_INITIALIZE||{#[cfg(op_inherited)]{hash==H_INHERITED}#[cfg(not(op_inherited))]{false}}){reg_set(&mut regs,depth,a,V_NIL);frame_pc[depth]=pc as u32;continue;}
                    let selfv=reg_get(&regs,depth,0);let offset=0usize;
                    #[cfg(op_method_missing)] let (mm,offset)=if mm.is_none()&&hash!=2090704463{(receiver_method(selfv,2090704463,&methods,method_count,&user_objects,&user_classes),1usize)}else{(mm,0usize)};
                    let mm=match mm{Some(m) if m.irep!=IREP_UNDEF=>m,_=>{#[cfg(op_message)]{let message=string_result!(method_error_text(selfv,hash,true,&user_objects,&user_classes,ireps,ni,len,&mut arena_used_now));raise_vm!(104,message,123);}return ERR_BASE+123;}};
                    let zsuper = argc_raw==15 && { #[cfg(op_argary)] { let x=reg_get(&regs,depth,a+1); is_native(x) && native_id(x)==N_ARGARY_SENTINEL } #[cfg(not(op_argary))] { false } };
                    let mut argc=argc_raw; let mut packed=false;
                    if zsuper { argc=frame_argc[depth] as usize; }
                    else if argc_raw==15 {
                        #[cfg(op_splat_call)] { let av=reg_get(&regs,depth,a+1); if !is_array(av){return ERR_BASE+153;} let ah=as_array(av); if ah>=array_obj_count{return ERR_BASE+154;} argc=arr_get(&array_objs,ah).len as usize; packed=true; }
                        #[cfg(not(op_splat_call))] { return ERR_BASE+155; }
                    }
                    if argc+offset>=MAX_REGS{string_result!(Err::<Value,i64>(ERR_BASE+28));}
                    #[cfg(op_attr)] if mm.irep>=IREP_ATTR_WRITE {
                        let mut arg=if zsuper{orig_arg_get(&frame_orig_args,depth,0)}else{reg_get(&regs,depth,a+1)};
                        #[cfg(op_splat_call)] if packed{arg=array_index(arg,0,&array_objs,&array_elems).unwrap_or(V_NIL);}
                        let value=match attr_call(mm,reg_get(&regs,depth,0),argc+offset,kw_raw,if offset!=0{v_symbol(hash)}else{arg},&mut ivars,&mut ivar_count){Ok(v)=>v,Err(e)=>return e};
                        reg_set(&mut regs,depth,a,value);frame_pc[depth]=pc as u32;continue;
                    }
                    if depth+1>=MAX_FRAMES { return ERR_BASE+27; }
                    frame_pc[depth]=pc as u32; let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}
                    #[cfg(op_closure)] { frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;} next_frame_token=advance_frame_token(next_frame_token); frame_proc[nd]=if is_closure(mm.body){closure_set_strict(mm.body,true)}else{V_NIL};#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;} }
                    #[cfg(op_keywords)] {
                        let kwok = if zsuper && kwstar {
                            kw_forward_frame(depth,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total)
                        } else if kwstar {
                            #[cfg(all(op_kw_splat,op_hash))] { let pos_slots=if packed {1} else {argc}; let hv=reg_get(&regs,depth,a+1+pos_slots); kw_copy_hash(hv,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total,&hash_objs,&hash_elems,hash_obj_count) }
                            #[cfg(not(all(op_kw_splat,op_hash)))] { false }
                        } else {
                            let pos_slots=if packed {1} else {argc}; kw_copy_call(&regs,depth,a,pos_slots,kwc,nd,&mut frame_kw_count,&mut frame_kw_keys,&mut frame_kw_vals,&mut frame_kw_used,&mut frame_kw_declared_count,&mut frame_kw_declared,&mut frame_kwrest_reg,&mut frame_kw_declared_total)
                        };
                        if !kwok { return ERR_BASE+156; }
                    }
                    frame_irep[nd]=mm.irep; frame_pc[nd]=0; frame_ret[nd]=a as u8; frame_argc[nd]=(argc+offset) as u8; frame_target[nd]=frame_target[depth]; frame_new_result[nd]=V_NIL;
                    frame_method_class[nd]=method_origin_class(mm); frame_method_hash[nd]=method_origin_hash(mm);
                    #[cfg(op_mixin)] { frame_lookup_class[nd]=frame_lookup_class[depth]; }
                    #[cfg(op_closure)] { frame_upenv[nd]=if is_closure(mm.body){closure_env(mm.body) as u16}else{NO_ENV}; frame_own_env[nd]=NO_ENV; }
                    #[cfg(op_blkpush)] {
                        frame_block[nd]=if zsuper { frame_block[depth] } else { let pos_slots=if packed {1} else {argc}; let kw_slots=if kwstar {1} else {kwc*2}; reg_get(&regs,depth,a+1+pos_slots+kw_slots) };#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;}
                    }
                    let selfv=reg_get(&regs,depth,0); reg_set(&mut regs,nd,0,selfv);
                    if offset!=0{reg_set(&mut regs,nd,1,v_symbol(hash));orig_arg_set(&mut frame_orig_args,nd,0,v_symbol(hash));}
                    let mut k=0usize;
                    if zsuper {
                        while k<argc { let av=orig_arg_get(&frame_orig_args,depth,k); reg_set(&mut regs,nd,k+1+offset,av); orig_arg_set(&mut frame_orig_args,nd,k+offset,av); k+=1; }
                    } else if packed {
                        #[cfg(op_splat_call)] { let ar=reg_get(&regs,depth,a+1); while k<argc { let av=match array_index(ar,k as i64,&array_objs,&array_elems){Some(v)=>v,None=>return ERR_BASE+157}; reg_set(&mut regs,nd,k+1+offset,av); #[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,k+offset,av); k+=1; } }
                    } else {
                        while k<argc { let av=reg_get(&regs,depth,a+1+k); reg_set(&mut regs,nd,k+1+offset,av); #[cfg(op_super)] orig_arg_set(&mut frame_orig_args,nd,k+offset,av); k+=1; }
                    }
                    depth=nd; continue;
                }
                #[cfg(not(op_object))] { return ERR_BASE+124; }
            }
            #[cfg(op_enter)]
            52 => { // ENTER W
                let raw=((byte(code+pc) as u32)<<16)|((byte(code+pc+1) as u32)<<8)|byte(code+pc+2) as u32; pc+=3;
                let m1=((raw>>18)&31) as usize; let opt=((raw>>13)&31) as usize;
                let rest=((raw>>12)&1) as usize; let m2=((raw>>7)&31) as usize;
                let kw=((raw>>2)&31) as usize; let kd=((raw>>1)&1) as usize; let blk=(raw&1) as usize;
                #[cfg(op_message)] if raw&0x800000!=0 && frame_block[depth]!=V_NIL {let message=arena_put_lit(b"no block accepted",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(101,message,28);}
                let mut argc_now=frame_argc[depth] as usize;
                let strict_call = {
                    #[cfg(op_closure)] { let pv=frame_proc[depth]; pv==V_NIL || closure_strict(pv) }
                    #[cfg(not(op_closure))] { true }
                };
                #[cfg(op_array)]
                if !strict_call && argc_now==1 && m1+opt+m2>0 && m1+opt+m2+rest>1 {
                    let av=reg_get(&regs,depth,1);
                    if is_array(av) {
                        let n=arr_get(&array_objs,as_array(av)).len as usize;
                        if n>=MAX_REGS{return ERR_BASE+264;}
                        for i in 0..n {let x=array_index(av,i as i64,&array_objs,&array_elems).unwrap_or(V_NIL);reg_set(&mut regs,depth,i+1,x);}
                        argc_now=n;frame_argc[depth]=n as u8;
                    }
                }
                if !strict_call&&rest==0{argc_now=argc_now.min(m1+opt+m2);}
                let mut original_args=[V_NIL;MAX_REGS];for i in 0..argc_now{original_args[i]=reg_get(&regs,depth,i+1);}
                // Reused register windows must not expose locals from a previous call.
                for i in argc_now+1..ir.nregs as usize {reg_set(&mut regs,depth,i,V_NIL);}
                if !strict_call { for i in argc_now..m1+opt+m2+rest {if i+1>=MAX_REGS{return ERR_BASE+264;}reg_set(&mut regs,depth,i+1,V_NIL);} }
                if strict_call && argc_now < m1+m2 { raise_arity!(argc_now,m1+m2,m1+m2+opt); }
                let middle=argc_now.saturating_sub(m1+m2);
                if strict_call && rest==0 && middle>opt { raise_arity!(argc_now,m1+m2,m1+m2+opt); }
                let provided_opt=if middle<opt {middle} else {opt};
                let rest_count=middle-provided_opt;

                // Move post mandatory args to their local-register positions before defaults execute.
                // Non-strict Proc/block calls pad missing positions with nil and ignore extras.
                if m2!=0 {
                    let dst_post=1+m1+opt+rest;
                    if strict_call || argc_now>=m1+m2 {
                        let src_post=1+argc_now-m2; let mut k=m2;
                        while k>0 { k-=1; let v=original_args[src_post+k-1]; reg_set(&mut regs,depth,dst_post+k,v); }
                    } else {
                        let avail=argc_now.saturating_sub(m1); let take=if avail<m2 {avail} else {m2};
                        let src_post=1+argc_now-take; let dst0=dst_post; let mut k=0usize;
                        while k<take { let v=original_args[src_post+k-1]; reg_set(&mut regs,depth,dst0+k,v); k+=1; }
                    }
                }
                for i in m1+provided_opt+1..m1+opt+1 {reg_set(&mut regs,depth,i,V_NIL);}
                if rest!=0 {
                    #[cfg(op_rest)] {
                        let src=1+m1+provided_opt;
                        let av=match array_from_values(&original_args[src-1..src-1+rest_count],&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Ok(v)=>v,Err(e)=>return e};
                        reg_set(&mut regs,depth,1+m1+opt,av);
                    }
                    #[cfg(not(op_rest))] { return ERR_BASE+140; }
                }
                #[cfg(not(op_keywords))] if kw!=0 || kd!=0 { return ERR_BASE+28; }
                #[cfg(op_keywords)] {
                    if kw>MAX_KEYWORDS || (kw==0 && kd==0 && frame_kw_count[depth]!=0) { return ERR_BASE+132; }
                    frame_kw_declared_total[depth]=kw as u8;
                    if kd!=0 {
                        let rr=1+m1+opt+rest+m2; if rr>=MAX_REGS{return ERR_BASE+133;} frame_kwrest_reg[depth]=rr as u8;
                        #[cfg(op_kwrest)] if kw==0 { let hv=match hash_new_kwrest(depth,&frame_kw_count,&frame_kw_keys,&frame_kw_vals,&frame_kw_declared_count,&frame_kw_declared,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+134}; reg_set(&mut regs,depth,rr,hv); }
                    }
                }
                if blk!=0 {
                    #[cfg(op_blkpush)] { let br=1+m1+opt+rest+m2+if kw!=0 || kd!=0 {1} else {0}; if br>=MAX_REGS{return ERR_BASE+158;} reg_set(&mut regs,depth,br,frame_block[depth]); }
                    #[cfg(not(op_blkpush))] { return ERR_BASE+158; }
                }
                if opt!=0 {
                    // mruby emits opt+1 JMP entries immediately after ENTER; choose by supplied optional count.
                    pc += provided_opt*3;
                }
            }
            #[cfg(op_keywords)]
            53 => { // KEY_P BB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+135};
                if !kw_record_decl(depth,h,&mut frame_kw_declared_count,&mut frame_kw_declared){return ERR_BASE+136;}
                let found=kw_find(depth,h,&frame_kw_count,&frame_kw_keys).is_some(); reg_set(&mut regs,depth,a,v_bool(found));
                #[cfg(op_kwrest)] if frame_kwrest_reg[depth]!=255 && frame_kw_declared_count[depth]>=frame_kw_declared_total[depth] {
                    let rr=frame_kwrest_reg[depth] as usize; let hv=match hash_new_kwrest(depth,&frame_kw_count,&frame_kw_keys,&frame_kw_vals,&frame_kw_declared_count,&frame_kw_declared,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+134}; reg_set(&mut regs,depth,rr,hv); frame_kwrest_reg[depth]=255;
                }
            }
            #[cfg(op_keywords)]
            54 => { // KEYEND: reject unknown keywords when no **kw
                let mut i=0usize; while i<frame_kw_count[depth] as usize { let h=frame_kw_keys[depth*MAX_KEYWORDS+i]; let mut known=false; let mut j=0usize; while j<frame_kw_declared_count[depth] as usize { if frame_kw_declared[depth*MAX_KEYWORDS+j]==h {known=true;break;} j+=1;} if !known{string_result!(Err::<Value,i64>(ERR_BASE+28));} i+=1; }
            }
            #[cfg(op_keywords)]
            55 => { // KARG BB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; pc+=2;
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+138};
                if !kw_record_decl(depth,h,&mut frame_kw_declared_count,&mut frame_kw_declared){return ERR_BASE+136;}
                let i=match kw_find(depth,h,&frame_kw_count,&frame_kw_keys){Some(x)=>x,None=>{string_result!(Err::<Value,i64>(ERR_BASE+28));0}}; frame_kw_used[depth]|=1u8<<i; reg_set(&mut regs,depth,a,frame_kw_vals[depth*MAX_KEYWORDS+i]);
                #[cfg(op_kwrest)] if frame_kwrest_reg[depth]!=255 && frame_kw_declared_count[depth]>=frame_kw_declared_total[depth] {
                    let rr=frame_kwrest_reg[depth] as usize; let hv=match hash_new_kwrest(depth,&frame_kw_count,&frame_kw_keys,&frame_kw_vals,&frame_kw_declared_count,&frame_kw_declared,&mut hash_objs,&mut hash_obj_count,&mut hash_elems,&mut hash_elem_used){Some(v)=>v,None=>return ERR_BASE+134}; reg_set(&mut regs,depth,rr,hv); frame_kwrest_reg[depth]=255;
                }
            }
            #[cfg(op_return_blk)]
            57 => { // RETURN_BLK B: non-local return for Proc/block; local return for lambda
                let a=byte(code+pc) as usize; pc+=1;
                let ret=reg_get(&regs,depth,a);
                let pv=frame_proc[depth];
                if !is_closure(pv) { return ERR_BASE+161; }
                if closure_strict(pv) {
                    #[cfg(op_dynamic_class)] let ret=if is_user_class(frame_new_result[depth]){frame_new_result[depth]}else{ret};
                    if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                    if depth==0 { return ERR_BASE+161; }
                    #[cfg(op_kernel_hooks)] let ret=match frame_return_filter[depth]{1=>v_bool(!falsy(ret)),2=>v_bool(falsy(ret)),3=>reg_get(&regs,depth-1,frame_ret[depth] as usize),_=>ret};
                    let rr=frame_ret[depth] as usize;
                    #[cfg(op_exception)] {
                        pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=V_NIL;
                        let fd=(depth-1) as u8;
                        if let Some((d,t))=unwind_ensure_target(ireps,&frame_irep,&frame_pc,depth,fd,op_pc) {
                            pending_unwind=true; pending_unwind_owner=d; pending_unwind_value=ret; pending_unwind_final=fd; pending_unwind_ret=rr as u8; pending_exc=V_UNWIND;
                            depth=d; frame_pc[d]=t as u32; continue;
                        }
                    }
                    depth-=1;
                    if frame_own_env[depth]!=NO_ENV { let pir=irep_get(ireps,frame_irep[depth] as usize); env_sync_to_frame(&mut regs,depth,pir.nregs as usize,frame_own_env[depth] as usize,&env_values); }
                    reg_set(&mut regs,depth,rr,ret); continue;
                }
                let home=closure_return_home(pv); let mut hd=None; let mut d=0usize;
                while d<depth { if frame_token[d]==home { hd=Some(d); } d+=1; }
                let h=match hd {Some(x)=>x,None=>return ERR_BASE+161};
                if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                if h==0 {
                    #[cfg(op_exception)] {
                        pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=V_NIL;
                        if let Some((d,t))=unwind_ensure_target(ireps,&frame_irep,&frame_pc,depth,UNWIND_OUTSIDE,op_pc) {
                            pending_unwind=true; pending_unwind_owner=d; pending_unwind_value=ret; pending_unwind_final=UNWIND_OUTSIDE; pending_unwind_ret=0; pending_exc=V_UNWIND;
                            depth=d; frame_pc[d]=t as u32; continue;
                        }
                    }
                    if is_int(ret) { return as_int(ret); } if ret==V_TRUE { return 1; } if ret==V_FALSE || ret==V_NIL { return 0; } return ERR_BASE+29;
                }
                #[cfg(op_kernel_hooks)] let ret=match frame_return_filter[h]{1=>v_bool(!falsy(ret)),2=>v_bool(falsy(ret)),3=>reg_get(&regs,h-1,frame_ret[h] as usize),_=>ret};
                let rr=frame_ret[h] as usize;
                #[cfg(op_exception)] {
                    pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=V_NIL;
                    let fd=(h-1) as u8;
                    if let Some((d,t))=unwind_ensure_target(ireps,&frame_irep,&frame_pc,depth,fd,op_pc) {
                        pending_unwind=true; pending_unwind_owner=d; pending_unwind_value=ret; pending_unwind_final=fd; pending_unwind_ret=rr as u8; pending_exc=V_UNWIND;
                        depth=d; frame_pc[d]=t as u32; continue;
                    }
                }
                depth=h-1;
                if frame_own_env[depth]!=NO_ENV { let pir=irep_get(ireps,frame_irep[depth] as usize); env_sync_to_frame(&mut regs,depth,pir.nregs as usize,frame_own_env[depth] as usize,&env_values); }
                reg_set(&mut regs,depth,rr,ret); continue;
            }
            #[cfg(op_break)]
            58 => { // BREAK B: local in lambda, otherwise unwind the invocation receiving the block
                let a=byte(code+pc) as usize; pc+=1;
                let ret=reg_get(&regs,depth,a);
                let pv=frame_proc[depth];
                if !is_closure(pv) { return ERR_BASE+162; }
                if closure_strict(pv) {
                    #[cfg(op_dynamic_class)] let ret=if is_user_class(frame_new_result[depth]){frame_new_result[depth]}else{ret};
                    if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                    if depth==0 { return ERR_BASE+162; }
                    let rr=frame_ret[depth] as usize;
                    #[cfg(op_exception)] {
                        pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=V_NIL;
                        let fd=(depth-1) as u8;
                        if let Some((d,t))=unwind_ensure_target(ireps,&frame_irep,&frame_pc,depth,fd,op_pc) {
                            pending_unwind=true; pending_unwind_owner=d; pending_unwind_value=ret; pending_unwind_final=fd; pending_unwind_ret=rr as u8; pending_exc=V_UNWIND;
                            depth=d; frame_pc[d]=t as u32; continue;
                        }
                    }
                    depth-=1;
                    if frame_own_env[depth]!=NO_ENV { let pir=irep_get(ireps,frame_irep[depth] as usize); env_sync_to_frame(&mut regs,depth,pir.nregs as usize,frame_own_env[depth] as usize,&env_values); }
                    reg_set(&mut regs,depth,rr,ret); continue;
                }
                if closure_orphan(pv) {#[cfg(op_message)]{let message=exception_default(113,&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(113,message,162);}return ERR_BASE+162;}
                let home=closure_home(pv); let mut hd=None; let mut d=0usize;
                while d<depth { if frame_token[d]==home { hd=Some(d); } d+=1; }
                let h=match hd {Some(x)=>x,None=>{#[cfg(op_message)]{let message=exception_default(113,&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(113,message,162);}return ERR_BASE+162;}};
                let target=h+1; let direct_class_block={#[cfg(op_dynamic_class)]{is_user_class(frame_new_result[depth])}#[cfg(not(op_dynamic_class))]{false}} || {#[cfg(op_instance_exec)]{frame_native_block[depth]}#[cfg(not(op_instance_exec))]{false}}; if target>depth || (target==depth && !direct_class_block) {#[cfg(op_message)]{let message=exception_default(113,&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(113,message,162);}return ERR_BASE+162;}
                if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                let rr=frame_ret[target] as usize;
                #[cfg(op_exception)] {
                    pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=V_NIL;
                    let fd=h as u8;
                    if let Some((d,t))=unwind_ensure_target(ireps,&frame_irep,&frame_pc,depth,fd,op_pc) {
                        pending_unwind=true; pending_unwind_owner=d; pending_unwind_value=ret; pending_unwind_final=fd; pending_unwind_ret=rr as u8; pending_exc=V_UNWIND;
                        depth=d; frame_pc[d]=t as u32; continue;
                    }
                }
                depth=h;
                if frame_own_env[depth]!=NO_ENV { let hir=irep_get(ireps,frame_irep[depth] as usize); env_sync_to_frame(&mut regs,depth,hir.nregs as usize,frame_own_env[depth] as usize,&env_values); }
                reg_set(&mut regs,depth,rr,ret); continue;
            }
            #[cfg(op_return)]
            56 | 203 | 204 | 205 | 206 => { // RETURN B + RITE0400 RETSELF/RETNIL/RETTRUE/RETFALSE
                let ret=match op {
                    56 => { let a=byte(code+pc) as usize; pc+=1; reg_get(&regs,depth,a) },
                    203 => reg_get(&regs,depth,0),
                    204 => V_NIL,
                    205 => V_TRUE,
                    _ => V_FALSE,
                };
                #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV { env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values); }
                #[cfg(op_object)] let returned = if depth>0 && frame_new_result[depth]!=V_NIL { frame_new_result[depth] } else { ret };
                #[cfg(op_data)] if depth>0&&frame_new_result[depth]!=V_NIL&&data_class(returned,&user_objects,&user_classes).is_some(){user_objects[user_object_index(returned)].frozen=true;}
                #[cfg(not(op_object))] let returned = ret;
                #[cfg(op_kernel_hooks)] let returned=match frame_return_filter[depth]{1=>v_bool(!falsy(returned)),2=>v_bool(falsy(returned)),3=>reg_get(&regs,depth-1,frame_ret[depth] as usize),_=>returned};
                #[cfg(op_exception)] {
                    if !pending_unwind || depth<=pending_unwind_owner {
                        pending_unwind=false; #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=false;} pending_exc=V_NIL;
                    }
                    let fd=if depth==0 {UNWIND_OUTSIDE} else {(depth-1) as u8};
                    let rr=if depth==0 {0} else {frame_ret[depth]};
                    if let Some((d,t))=unwind_ensure_target(ireps,&frame_irep,&frame_pc,depth,fd,op_pc) {
                        pending_unwind=true; pending_unwind_owner=d;
                        #[cfg(all(op_inherited,op_dynamic_class))] {pending_class_completion=is_user_class(frame_new_result[depth])&&is_closure(frame_proc[depth]);}
                        pending_unwind_value=returned; pending_unwind_final=fd; pending_unwind_ret=rr; pending_exc=V_UNWIND;
                        depth=d; frame_pc[d]=t as u32; continue;
                    }
                }
                if depth==0 {
                    #[cfg(op_block)]
                    {
                        if !dispatched && routes_used>0 {
                            let mut found: Option<Route>=None; let mut ri=0usize;
                            while ri<routes_used {
                                let r=route_get(&routes,ri);
                                #[cfg(op_uzumibi)] {
                                    let kind=unsafe { REQUEST_KIND };
                                    let matched = match kind {
                                        RK_ROOT => r.method==0 && str_eq_lit(r.path,b"/"),
                                        RK_RAND => r.method==0 && str_eq_lit(r.path,b"/rand/:seed"),
                                        RK_QUEUE => r.method==0 && str_eq_lit(r.path,b"/queue/send"),
                                        RK_KV_GET => r.method==0 && str_eq_lit(r.path,b"/kv/:key"),
                                        RK_KV_POST => r.method==1 && str_eq_lit(r.path,b"/kv/:key"),
                                        RK_USERS => r.method==0 && str_eq_lit(r.path,b"/users/me"),
                                        RK_YESNO => r.method==0 && str_eq_lit(r.path,b"/yesno"),
                                        RK_ASSETS => r.method==0 && str_eq_lit(r.path,b"/assets/*"),
                                        _ => r.method==0 && str_eq_lit(r.path,b"/healthz"),
                                    };
                                    if matched { found=Some(r); break; }
                                }
                                #[cfg(not(op_uzumibi))] { if r.method==0 && str_eq_lit(r.path,b"/healthz") { found=Some(r); break; } }
                                ri+=1;
                            }
                            if let Some(r)=found {
                                dispatched=true; response_status_now=0; response_headers=V_NIL; response_body=V_NIL;
                                frame_irep[0]=r.irep; frame_pc[0]=0; frame_argc[0]=2;
                                let mut z=0usize; while z<MAX_REGS { reg_set(&mut regs,0,z,V_NIL); z+=1; }
                                reg_set(&mut regs,0,0,v_native(N_APP_CLASS));
                                reg_set(&mut regs,0,1,v_native(N_REQUEST));
                                reg_set(&mut regs,0,2,v_native(N_RESPONSE));
                                continue;
                            }
                        } else if dispatched {
                            unsafe {
                                LAST_ARENA_USED=arena_used_now as u32;
                                LAST_RESPONSE_STATUS=response_status_now;
                                LAST_ROUTE_COUNT=routes_used as u32;
                                LAST_RESPONSE_HEADER_COUNT=if is_hash(response_headers) {
                                    let h=as_hash(response_headers); if h<hash_obj_count { hash_get_obj(&hash_objs,h).len as u32 } else {0}
                                } else {0};
                            }
                            #[cfg(op_string)] unsafe { LAST_RESULT=response_body; }
                            return response_status_now as i64;
                        }
                    }
                    unsafe { LAST_ARENA_USED = arena_used_now as u32; }
                    #[cfg(op_array)]
                    unsafe { LAST_ARRAY_ELEMS = array_elem_used as u32; LAST_ARRAY_OBJECTS = array_obj_count as u32; }
                    #[cfg(op_string)]
                    unsafe { LAST_RESULT = ret; }
                    if is_int(ret) { return as_int(ret); }
                    if ret==V_TRUE { return 1; }
                    if ret==V_FALSE || ret==V_NIL { return 0; }
                    #[cfg(op_string)]
                    if is_str(ret) { return 0; }
                    #[cfg(op_float)]
                    if is_float(ret) { let fi=float_index(ret); if fi>=float_count{return ERR_BASE+254;} unsafe{LAST_FLOAT_BITS=floats[fi].to_bits();} return 0; }
                    return ERR_BASE+29;
                }
                #[cfg(all(op_inherited,op_dynamic_class))] let class_completed=is_user_class(frame_new_result[depth])&&is_closure(frame_proc[depth]);
                let rr=frame_ret[depth] as usize;
                depth-=1;
                #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV { let pir=irep_get(ireps,frame_irep[depth] as usize); env_sync_to_frame(&mut regs,depth,pir.nregs as usize,frame_own_env[depth] as usize,&env_values); }
                reg_set(&mut regs,depth,rr,returned);
                #[cfg(all(op_inherited,op_dynamic_class))] if class_completed{call_inherited!(returned,rr,frame_pc[depth] as usize);}
                continue;
            }
            #[cfg(op_blkpush)]
            59 => { // BLKPUSH BS; support current-frame implicit block (lv=0)
                let a=byte(code+pc) as usize; let raw=be16(code+pc+1); pc+=3; let lv=(raw & 0x0f) as usize;
                let mut block=frame_block[depth];
                #[cfg(op_enumerable)] if lv>0 {let e=match env_at(frame_upenv[depth],lv-1,&env_parent){Some(e)=>e,None=>return ERR_BASE+99};let mut owner=None;for d in (0..=depth).rev(){if frame_own_env[d]==e as u16{owner=Some(d);break;}}block=match owner{Some(d)=>frame_block[d],None=>return ERR_BASE+99};}
                #[cfg(not(op_enumerable))] if lv!=0{return ERR_BASE+99;}
                if block==V_NIL{#[cfg(op_message)]{let message=exception_default(113,&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(113,message,99);}return ERR_BASE+99;}reg_set(&mut regs,depth,a,block);
            }
            #[cfg(op_arith_reg)]
            60 | 62 | 64 | 65 | 66 | 67 | 68 | 69 | 70 => {
                let a=byte(code+pc) as usize; pc+=1;
                let x=reg_get(&regs,depth,a); let y=reg_get(&regs,depth,a+1);
                let mut special: Option<Value> = None;
                #[cfg(op_time)] if is_time(x)&&matches!(op,60|62|66|67|68|69|70){let h=match op{60=>TH_PLUS,62=>TH_MINUS,66=>TH_EQ,67=>TH_LT,68=>TH_LE,69=>TH_GT,_=>TH_GE};special=Some(string_result!(time_call(x,h,&[y],&mut floats,&mut float_count,&mut arena_used_now)));}

                if op==66 && matches!(x,V_TRUE|V_FALSE|V_NIL){special=Some(v_bool(x==y));}
                if op==66 && x!=V_TRUE && symbol_hash_value(x).is_some(){special=Some(v_bool(x==y));}
                #[cfg(op_reflect)] if op==66 && ((is_native(x) && native_id(x)>=N_REFLECT_BASE && native_id(x)<N_REFLECT_BASE+20)||(is_native(x)&&native_id(x)>=100&&native_id(x)<=121)||is_user_class(x)||x==v_native(N_OBJECT_CLASS)){special=Some(v_bool(x==y));}
                #[cfg(op_string)]
                {
                    if matches!(op,67|68|69|70)&&is_str(x)&&is_str(y){
                        let mut cmp=0;let n=str_len(x).min(str_len(y));for i in 0..n{if str_byte(x,i)!=str_byte(y,i){cmp=if str_byte(x,i)<str_byte(y,i){-1}else{1};break;}}
                        if cmp==0{cmp=if str_len(x)<str_len(y){-1}else if str_len(x)>str_len(y){1}else{0};}
                        special=Some(v_bool(match op{67=>cmp<0,68=>cmp<=0,69=>cmp>0,_=>cmp>=0}));
                    }else if op==60 && is_str(x) && is_str(y) {
                        special=Some(match str_concat(x,y,&mut arena_used_now){Some(v)=>v,None=>return ERR_BASE+40});
                    } else if op==66 && is_str(x) && is_str(y) {
                        special=Some(v_bool(str_eq(x,y)));
                    }
                }
                #[cfg(op_array_repeat)] if op==64 && is_array(x) && {#[cfg(op_object)] {receiver_method(x,789356349,&methods,method_count,&user_objects,&user_classes).is_none()} #[cfg(not(op_object))] {true}}{
                    special=Some(if is_str(y){string_result!(collection_text(x,true,y,&array_objs,&array_elems,&hash_objs,&hash_elems,ireps,ni,len,#[cfg(op_float_text)] &floats,&mut arena_used_now))}else{string_result!(array_repeat(x,y,#[cfg(op_float)] &floats,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used))});
                }
                #[cfg(op_string_repeat)] if op==64 && is_str(x){special=Some(string_result!(str_repeat(x,y,#[cfg(op_float)] &floats,&mut arena_used_now)));}
                #[cfg(op_array)] if is_array(x) {
                    if op==66 {special=Some(v_bool(array_value_equal(x,y,&array_objs,&array_elems,#[cfg(op_float)] &floats)));}
                    else if op==60 {special=Some(match array_plus(x,y,&mut array_objs,&mut array_obj_count,&mut array_elems,&mut array_elem_used){Ok(v)=>v,Err(e)=>return e});}
                }
                #[cfg(op_hash)] if op==66 && is_hash(x){
                    let mut same=is_hash(y);if same{let xo=hash_get_obj(&hash_objs,as_hash(x));let yo=hash_get_obj(&hash_objs,as_hash(y));same=xo.len==yo.len;
                    for i in 0..xo.len as usize{let k=hash_elem_get(&hash_elems,xo.start as usize+2*i);let v=hash_elem_get(&hash_elems,xo.start as usize+2*i+1);if !hash_lookup(y,k,&hash_objs,&hash_elems,hash_obj_count).map(|w|value_eq(v,w)).unwrap_or(false){same=false;break;}}}
                    special=Some(v_bool(same));
                }
                #[cfg(op_range_eq)] if op==66&&is_range(x){special=Some(v_bool(range_equal(x,y,false,&ranges,&floats)));}
                // Numeric binary operations allocate a fresh Float; aliases retain their value.
                #[cfg(op_float)] if (is_float(x)||is_float(y)) && (is_int(x)||is_float(x)) && (is_int(y)||is_float(y)) {
                    let xf=if is_int(x){as_int(x) as f64}else{let i=float_index(x);if i>=float_count{return ERR_BASE+254;}floats[i]};
                    let yf=if is_int(y){as_int(y) as f64}else{let i=float_index(y);if i>=float_count{return ERR_BASE+254;}floats[i]};
                    special=Some(match op {
                        // mruby 4.0 64-bit word boxing canonicalizes NaN; OP_EQ checks identity first.
                        66=>v_bool(xf==yf || (xf.is_nan() && yf.is_nan())),67=>v_bool(xf<yf),68=>v_bool(xf<=yf),69=>v_bool(xf>yf),70=>v_bool(xf>=yf),
                        _=>{if float_count>=MAX_FLOATS{return ERR_BASE+254;}let i=float_count;float_count+=1;floats[i]=match op{60=>xf+yf,62=>xf-yf,64=>xf*yf,_=>xf/yf};v_float(i)}
                    });
                }
                if special.is_none() && op==66 && is_int(x) && !is_int(y) {
                    let mut numeric=false;#[cfg(op_float)] {numeric=is_float(y);}
                    if !numeric {special=Some(V_FALSE);}
                }
                if special.is_none() && op==66 && (!is_int(x)||!is_int(y)){special=Some(v_bool(value_eq(x,y)));}
                if special.is_none() && ((matches!(op,60|62|64|65) && {#[cfg(op_object)]{is_user_object(x)}#[cfg(not(op_object))]{false}}) || (cfg!(op_array_repeat) && op==64 && is_array(x))) {
                        #[cfg(op_object)] {
                            let class_key=if is_user_object(x){let oi=user_object_index(x);if oi>=user_object_count{return ERR_BASE+117;}if user_objects[oi].class==NO_CLASS{0}else{user_objects[oi].class+1}}else if is_array(x){collection_class(x)}else{return ERR_BASE+32;};
                            let mh=match op{62=>H_MINUS,64=>789356349,65=>705468254,_=>H_PLUS};
                            let mm=receiver_method(x,mh,&methods,method_count,&user_objects,&user_classes);
                            let mm=match mm{Some(x)=>x,None=>{
                                #[cfg(op_message)] {let message=arena_put_lit(b"Method not found: undefined arithmetic method",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,message,32);}
                                return ERR_BASE+32;
                            }}; if depth+1>=MAX_FRAMES{return ERR_BASE+27;}
                            #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                            frame_pc[depth]=pc as u32;let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}#[cfg(op_closure)]{frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;}next_frame_token=advance_frame_token(next_frame_token);frame_proc[nd]=V_NIL;#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;}}
                            #[cfg(op_keywords)]{frame_kw_count[nd]=0;frame_kw_used[nd]=0;frame_kw_declared_count[nd]=0;frame_kwrest_reg[nd]=255;frame_kw_declared_total[nd]=0;}
                            frame_irep[nd]=mm.irep;frame_pc[nd]=0;frame_ret[nd]=a as u8;frame_argc[nd]=1;frame_target[nd]=frame_target[depth];frame_new_result[nd]=V_NIL;frame_method_class[nd]=method_origin_class(mm);frame_method_hash[nd]=method_origin_hash(mm);
                            #[cfg(op_mixin)]{frame_lookup_class[nd]=class_key;}#[cfg(op_closure)]{frame_upenv[nd]=NO_ENV;frame_own_env[nd]=NO_ENV;}#[cfg(op_blkpush)]{frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;}}
                            reg_set(&mut regs,nd,0,x);reg_set(&mut regs,nd,1,y);#[cfg(op_super)]orig_arg_set(&mut frame_orig_args,nd,0,y);depth=nd;continue;
                        }
                }
                let v = if let Some(v)=special { v } else {
                    if !is_int(x)||!is_int(y){string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    let xi=as_int(x); let yi=as_int(y);
                    match op {
                        60=>v_int(xi.wrapping_add(yi)), 62=>v_int(xi.wrapping_sub(yi)), 64=>v_int(xi.wrapping_mul(yi)),
                        65=>{if yi==0{return ERR_BASE+31;}let mut q=xi/yi;if xi%yi!=0 && (xi<0)!=(yi<0){q-=1;}if q<INT_MIN_VALUE||q>INT_MAX_VALUE{return ERR_BASE+267;}v_int(q)},
                        66=>v_bool(xi==yi), 67=>v_bool(xi<yi), 68=>v_bool(xi<=yi), 69=>v_bool(xi>yi), _=>v_bool(xi>=yi),
                    }
                };
                reg_set(&mut regs,depth,a,v);
            }
            #[cfg(op_arith_imm)]
            61 | 63 | 207 | 208 => {
                if op==207 || op==208 {
                    let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; let c=byte(code+pc+2) as i64; pc+=3;
                    let x=reg_get(&regs,depth,a);
                    #[cfg(op_time)] if is_time(x){let out=string_result!(time_arithmetic(x,if op==207{TH_PLUS}else{TH_MINUS},v_int(c),&mut floats,&mut float_count));reg_set(&mut regs,depth,a,out);frame_pc[depth]=pc as u32;continue;}
                    if is_int(x) { let n=if op==207{as_int(x).wrapping_add(c)}else{as_int(x).wrapping_sub(c)};reg_set(&mut regs,depth,a,v_int(n)); }
                    else {
                        let isf = {
                            #[cfg(op_float)] { is_float(x) }
                            #[cfg(not(op_float))] { false }
                        };
                        if isf {
                            #[cfg(op_float)] {
                                let fi=float_index(x); if fi>=float_count||float_count>=MAX_FLOATS{return ERR_BASE+254;}
                                let n=if op==207{floats[fi] + c as f64}else{floats[fi] - c as f64}; let ni=float_count; float_count+=1; floats[ni]=n; reg_set(&mut regs,depth,a,v_float(ni));
                            }
                        }
                        else {
                        #[cfg(op_object)] {
                            if !is_user_object(x){return ERR_BASE+32;} let oi=user_object_index(x);if oi>=user_object_count{return ERR_BASE+117;}
                            let class_key=if user_objects[oi].class==NO_CLASS{0}else{user_objects[oi].class+1};let mh=if op==207{H_PLUS}else{H_MINUS};
                            #[cfg(op_sclass)] let mm=method_lookup_exact(&methods,method_count,object_singleton_key(oi),mh).or_else(||method_lookup(&methods,method_count,&user_classes,class_key,mh));
                            #[cfg(not(op_sclass))] let mm=method_lookup(&methods,method_count,&user_classes,class_key,mh);
                            let mm=match mm{Some(x)=>x,None=>{
                                #[cfg(op_message)] {let message=arena_put_lit(b"Method not found: undefined arithmetic method",&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(104,message,32);}
                                return ERR_BASE+32;
                            }}; if depth+1>=MAX_FRAMES{return ERR_BASE+27;}
                            reg_set(&mut regs,depth,b,x);reg_set(&mut regs,depth,b+1,v_int(c));
                            #[cfg(op_closure)] if frame_own_env[depth]!=NO_ENV{env_sync_from_frame(&regs,depth,ir.nregs as usize,frame_own_env[depth] as usize,&mut env_values);}
                            frame_pc[depth]=pc as u32;let nd=depth+1;#[cfg(op_method_visibility_state)] {frame_visibility[nd]=0;}#[cfg(op_closure)]{frame_token[nd]=next_frame_token;#[cfg(op_regexp_backref)]{backref_frames[nd]=V_NIL;}#[cfg(op_instance_exec)]{frame_native_block[nd]=false;}#[cfg(op_kernel_hooks)]{frame_return_filter[nd]=0;}next_frame_token=advance_frame_token(next_frame_token);frame_proc[nd]=V_NIL;#[cfg(op_regexp_backref)]{backref_blocks[nd]=false;}}
                            #[cfg(op_keywords)]{frame_kw_count[nd]=0;frame_kw_used[nd]=0;frame_kw_declared_count[nd]=0;frame_kwrest_reg[nd]=255;frame_kw_declared_total[nd]=0;}
                            frame_irep[nd]=mm.irep;frame_pc[nd]=0;frame_ret[nd]=a as u8;frame_argc[nd]=1;frame_target[nd]=frame_target[depth];frame_new_result[nd]=V_NIL;frame_method_class[nd]=method_origin_class(mm);frame_method_hash[nd]=method_origin_hash(mm);
                            #[cfg(op_mixin)]{frame_lookup_class[nd]=class_key;}#[cfg(op_closure)]{frame_upenv[nd]=NO_ENV;frame_own_env[nd]=NO_ENV;}#[cfg(op_blkpush)]{frame_block[nd]=V_NIL;#[cfg(op_kernel_blocks)]{frame_block_query[nd]=frame_block[nd]!=V_NIL;}}
                            reg_set(&mut regs,nd,0,x);reg_set(&mut regs,nd,1,v_int(c));#[cfg(op_super)]orig_arg_set(&mut frame_orig_args,nd,0,v_int(c));depth=nd;continue;
                        }
                        #[cfg(not(op_object))]{return ERR_BASE+32;}
                        }
                    }
                } else {
                    let a=byte(code+pc) as usize;let b=byte(code+pc+1) as i64;pc+=2;let x=reg_get(&regs,depth,a);
                    #[cfg(op_time)] if is_time(x){let out=string_result!(time_arithmetic(x,if op==61{TH_PLUS}else{TH_MINUS},v_int(b),&mut floats,&mut float_count));reg_set(&mut regs,depth,a,out);frame_pc[depth]=pc as u32;continue;}
                    if is_int(x){let n=if op==61{as_int(x).wrapping_add(b)}else{as_int(x).wrapping_sub(b)};reg_set(&mut regs,depth,a,v_int(n));}
                    else {
                        #[cfg(op_float)] {if !is_float(x){return ERR_BASE+32;}let fi=float_index(x);if fi>=float_count || float_count>=MAX_FLOATS{return ERR_BASE+254;}let n=if op==61{floats[fi]+b as f64}else{floats[fi]-b as f64};floats[float_count]=n;reg_set(&mut regs,depth,a,v_float(float_count));float_count+=1;}
                        #[cfg(not(op_float))] {return ERR_BASE+32;}
                    }
                }
            }
            #[cfg(op_method)]
            88 => { // METHOD BB
                let a=byte(code+pc) as usize; let b=byte(code+pc+1) as usize; pc+=2;
                let child=match child_index(ireps,ni,ii,b){Some(x)=>x,None=>return ERR_BASE+33};
                #[cfg(op_object)] {irep_scopes[child]=irep_scopes[ii];}
                reg_set(&mut regs,depth,a,v_proc(child));
            }
            #[cfg(op_def)]
            95 => { // DEF BB
                let a=byte(code+pc) as usize; let s=byte(code+pc+1) as usize; pc+=2;
                let pv=reg_get(&regs,depth,a+1); if pv&TAG_MASK!=TAG_PROC{return ERR_BASE+34;}
                let h=match sym_hash(ir,s,len){Some(x)=>x,None=>return ERR_BASE+35};
                let mut class_key=0 as ClassKey;
                #[cfg(op_object)] {
                    let tv=reg_get(&regs,depth,a);
                    if is_user_class(tv) { class_key=(user_class_index(tv)+1) as ClassKey; }
                    #[cfg(op_native_methods)] if let Some(key)=native_class_key(tv){class_key=key;}
                    #[cfg(op_sclass)] if is_user_sclass(tv) { class_key=singleton_key_from_index(user_sclass_index(tv)); }
                }
                if !method_define(&mut methods,&mut method_count,class_key,h,as_proc(pv)){return ERR_BASE+36;}
                reg_set(&mut regs,depth,a,V_NIL);
            }
            #[cfg(op_def)]
            209 => { // RITE0400 TDEF BBB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; let child_ord=byte(code+pc+2) as usize; pc+=3;
                let child=match child_index(ireps,ni,ii,child_ord){Some(x)=>x,None=>return ERR_BASE+243};
                #[cfg(op_object)] {irep_scopes[child]=irep_scopes[ii];}
                #[cfg(op_lexical_reflect_state)] {lexical_boundaries[child]=true;}
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+244};
                let mut class_key=0 as ClassKey;
                #[cfg(op_object)] {
                    let tv=frame_target[depth];
                    #[cfg(op_instance_exec)] if tv==V_NIL{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                    #[cfg(op_class_vars)] if (is_user_class(tv)&&user_classes[user_class_index(tv)].frozen)||(is_user_sclass(tv)&&user_classes[user_sclass_index(tv)].frozen){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                    if is_user_class(tv) { class_key=(user_class_index(tv)+1) as ClassKey; }
                    #[cfg(op_native_methods)] if let Some(key)=native_class_key(tv){class_key=key;}
                    #[cfg(op_sclass)] if is_user_sclass(tv) { class_key=singleton_key_from_index(user_sclass_index(tv)); }
                }
                #[cfg(op_lexical_reflect_state)] {lexical_owners[child]=if frame_target[depth]==V_CLASS{v_native(N_OBJECT_CLASS)}else{frame_target[depth]};}
                if !method_define(&mut methods,&mut method_count,class_key,h,child){return ERR_BASE+246;}
                #[cfg(op_method_visibility_state)] {let vis=visibility_values[frame_visibility[depth]];for i in 0..method_count{let mut m=meth_get(&methods,i);if m.class==class_key&&m.hash==h{m.visibility=if vis==3{1}else{vis};meth_set(&mut methods,i,m);if vis==3{if method_count>=MAX_METHODS{return ERR_BASE+36;}m.class=SINGLETON_FLAG|class_key;m.visibility=0;meth_set(&mut methods,method_count,m);method_count+=1;}break;}}}
                reg_set(&mut regs,depth,a,v_symbol(h));
                #[cfg(op_def_hooks)] {let (receiver,hook)=definition_hook(frame_target[depth],&user_classes);if let Some(m)=receiver_method(receiver,hook,&methods,method_count,&user_objects,&user_classes).filter(|m|m.irep!=IREP_UNDEF){invoke_ruby!(m,receiver,&[v_symbol(h)],a,pc,3);}}

            }
            #[cfg(all(op_def,op_sclass))]
            210 => { // RITE0400 SDEF BBB
                let a=byte(code+pc) as usize; let si=byte(code+pc+1) as usize; let child_ord=byte(code+pc+2) as usize; pc+=3;
                let child=match child_index(ireps,ni,ii,child_ord){Some(x)=>x,None=>return ERR_BASE+243};
                #[cfg(op_object)] {irep_scopes[child]=irep_scopes[ii];}
                #[cfg(op_lexical_reflect_state)] {lexical_boundaries[child]=true;}
                let h=match sym_hash(ir,si,len){Some(x)=>x,None=>return ERR_BASE+244};
                let tv=reg_get(&regs,depth,a);
                let class_key=if is_user_class(tv) { singleton_key_from_index(user_class_index(tv)) }
                    else if is_user_sclass(tv) { singleton_key_from_index(user_sclass_index(tv)) }
                    else if is_user_object(tv) { object_singleton_key(user_object_index(tv)) }
                    else if is_str(tv)||{#[cfg(op_method_object)]{is_method_object(tv)}#[cfg(not(op_method_object))]{false}} {
                        #[cfg(op_string_mut)] if string_frozen(tv){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                        let ci=if let Some(i)=(0..user_class_count).find(|&i|user_classes[i].attached_valid&&user_classes[i].attached==tv){i}else{if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}let i=user_class_count;user_class_count+=1;let mut c=EMPTY_USER_CLASS;c.attached=tv;c.attached_valid=true;user_classes[i]=c;i};
                        (ci+1) as ClassKey
                    }
                    else if is_hash(tv) {
                        #[cfg(op_hash_singleton)] {
                        #[cfg(any(op_hash_freeze,op_hash_frozen))] if hash_frozen(tv){string_result!(Err::<Value,i64>(ERR_BASE+288));}
                        let mut owner=unsafe{HASH_SINGLETON_OWNER[as_hash(tv)]};
                        if owner==255{if user_object_count>=MAX_OBJECTS{return ERR_BASE+115;}owner=user_object_count as u8;user_object_count+=1;unsafe{HASH_SINGLETON_OWNER[as_hash(tv)]=owner;}}
                        object_singleton_key(owner as usize)}
                        #[cfg(not(op_hash_singleton))] {return ERR_BASE+245;}
                    }

                    else { return ERR_BASE+245; };
                #[cfg(op_lexical_reflect_state)] {lexical_owners[child]=if is_user_class(tv){v_user_sclass(user_class_index(tv))}else if is_user_sclass(tv){tv}else{V_NIL};}
                if !method_define(&mut methods,&mut method_count,class_key,h,child){return ERR_BASE+246;}
                reg_set(&mut regs,depth,a,v_symbol(h));
                #[cfg(op_def_hooks)] if let Some(m)=receiver_method(tv,884374535,&methods,method_count,&user_objects,&user_classes).filter(|m|m.irep!=IREP_UNDEF){invoke_ruby!(m,tv,&[v_symbol(h)],a,pc,3);}

            }
            #[cfg(op_undef)]
            97 => { // UNDEF B
                let si=byte(code+pc) as usize;pc+=1;let hash=match sym_hash(ir,si,len){Some(h)=>h,None=>return ERR_BASE+25};
                let target=frame_target[depth];let owner=if is_user_class(target){(user_class_index(target)+1) as ClassKey}else{0};
                #[cfg(op_sclass)] let owner=if is_user_sclass(target){singleton_key_from_index(user_sclass_index(target))}else{owner};
                let found=method_lookup(&methods,method_count,&user_classes,owner,hash);
                #[cfg(op_reflect)] let found=found.or_else(||object_builtin_method(hash));
                let mut m=match found{Some(m) if m.irep!=IREP_UNDEF=>m,_=>{let message=exception_default(105,&mut arena_used_now).unwrap_or(V_NIL);raise_vm!(105,message,26);}};m.irep=IREP_UNDEF;m.class=owner;
                let slot=(0..method_count).find(|&i|meth_get(&methods,i).class==owner&&meth_get(&methods,i).hash==hash).unwrap_or(method_count);
                if slot==method_count{if method_count>=MAX_METHODS{return ERR_BASE+36;}method_count+=1;}meth_set(&mut methods,slot,m);
            }
            #[cfg(op_alias)]
            96 => { // ALIAS BB: snapshot the resolved body and its super context.
                let new_sym=byte(code+pc) as usize;let old_sym=byte(code+pc+1) as usize;pc+=2;
                let new_hash=match sym_hash(ir,new_sym,len){Some(h)=>h,None=>return ERR_BASE+35};
                let old_hash=match sym_hash(ir,old_sym,len){Some(h)=>h,None=>return ERR_BASE+35};
                let tv=frame_target[depth];let mut owner=if is_user_class(tv){(user_class_index(tv)+1) as ClassKey}else{0};
                #[cfg(op_sclass)] if is_user_sclass(tv){owner=singleton_key_from_index(user_sclass_index(tv));}
                let found=method_lookup(&methods,method_count,&user_classes,owner,old_hash);
                #[cfg(op_reflect)] let found=found.or_else(||object_builtin_method(old_hash));
                let mut method=match found.filter(|m|m.irep!=IREP_UNDEF){Some(m)=>m,None=>{
                    #[cfg(op_exception_details)] {next_exception_name=v_symbol(old_hash);let msg=string_result!(exception_default(105,&mut arena_used_now).ok_or(ERR_BASE+272));raise_vm!(105,msg,26);}
                    return ERR_BASE+26;
                }};
                method.hash=new_hash;method.class=owner;method.origin_class=owner;
                let mut slot=method_count;
                for i in 0..method_count{let m=meth_get(&methods,i);if m.class==owner&&m.hash==new_hash{slot=i;break;}}
                if slot==method_count {if method_count>=MAX_METHODS{return ERR_BASE+36;}method_count+=1;}
                meth_set(&mut methods,slot,method);
            }
            #[cfg(op_sclass)]
            98 => { // SCLASS B: class/module singleton class (application subset)
                let a=byte(code+pc) as usize; pc+=1;
                let v=reg_get(&regs,depth,a);
                #[cfg(op_object)] {
                    if is_user_class(v) { reg_set(&mut regs,depth,a,v_user_sclass(user_class_index(v))); }
                    else if is_user_sclass(v) { reg_set(&mut regs,depth,a,v); }
                    else {
                        if is_int(v)||{#[cfg(op_float)]{is_float(v)}#[cfg(not(op_float))]{false}}{string_result!(Err::<Value,i64>(ERR_BASE+268));}
                        let ci=if let Some(i)=(0..user_class_count).find(|&i|user_classes[i].attached_valid&&user_classes[i].attached==v){i}else{if user_class_count>=MAX_CLASSES{return ERR_BASE+55;}let i=user_class_count;user_class_count+=1;let mut c=EMPTY_USER_CLASS;c.attached=v;c.attached_valid=true;#[cfg(op_class_vars)] if is_user_object(v){c.frozen=user_objects[user_object_index(v)].frozen;}user_classes[i]=c;i};
                        reg_set(&mut regs,depth,a,v_user_class(ci));
                    }

                }
                #[cfg(not(op_object))] { return ERR_BASE+159; }
            }
            #[cfg(op_tclass)]
            99 => { let a=byte(code+pc) as usize; pc+=1; reg_set(&mut regs,depth,a,frame_target[depth]); }
            #[cfg(op_stop)]
            105 => { // STOP
                if depth==0 { return 0; }
                return ERR_BASE+37;
            }
            _ => return ERR_BASE + 1000 + op as i64,
        }
        frame_pc[depth]=pc as u32;
    }
}

#[cfg(op_puts)] static mut STDOUT_BYTES:[u8;4096]=[0;4096];
#[cfg(op_puts)] static mut STDOUT_LEN:usize=0;
#[cfg(op_puts)] #[unsafe(no_mangle)] pub extern "C" fn stdout_ptr()->*const u8 {core::ptr::addr_of!(STDOUT_BYTES) as *const u8}
#[cfg(op_puts)] #[unsafe(no_mangle)] pub extern "C" fn stdout_len()->u32 {unsafe {STDOUT_LEN as u32}}

fn run_inner(len: u32) -> i64 {
    memory_reset();
    #[cfg(op_time)] unsafe{TIME_COUNT=0;TIME_CLASS=V_NIL;}
    #[cfg(op_collection_subclass)] unsafe{COLLECTION_ARRAY_CLASS=[0;MAX_ARRAYS];COLLECTION_HASH_CLASS=[0;MAX_HASHES];}
    #[cfg(op_native_class_copy)] unsafe{COLLECTION_STRING_CLASS=Pool::new(0,MAX_STRINGS);COLLECTION_RANGE_CLASS=[0;MAX_RANGES];}
    #[cfg(op_native_alias)] unsafe{NATIVE_CLASS_ALIASES=[(0,0);16];}
    #[cfg(op_method_object)] unsafe{METHOD_OBJECT_COUNT=0;}
    #[cfg(all(op_hash_singleton,op_sclass))] unsafe{HASH_SINGLETON_OWNER=[255;MAX_HASHES];}
    #[cfg(any(op_hash_code,op_hash_code_set,op_hash_append,op_hash_replace_entries))] unsafe{HASH_KEY_CODES=HashValues::new(V_NIL,HASH_ELEMS);}
    #[cfg(op_hash_default_state)] unsafe{HASH_DEFAULTS=[V_NIL;MAX_HASHES];HASH_DEFAULT_PROCS=[V_NIL;MAX_HASHES];}
    #[cfg(any(op_hash_freeze,op_hash_frozen))] unsafe{HASH_FROZEN=[false;MAX_HASHES];}
    #[cfg(any(op_array_freeze,op_array_frozen))] unsafe {ARRAY_FROZEN=[false;MAX_ARRAYS];}
    #[cfg(op_string_mut)] unsafe {STRING_COUNT=0;STRING_FAILED=false;STRING_FROZEN=Pool::new(false,MAX_STRINGS);}
    let result=run_body(len);
    #[cfg(op_string_mut)] unsafe {if STRING_FAILED{return ERR_BASE+279;}}
    result
}
fn run_body(len: u32) -> i64 {
    #[cfg(op_message)] unsafe{LAST_ERROR_CLASS=0;LAST_ERROR_MESSAGE=V_NIL;}
    #[cfg(op_puts)] unsafe {STDOUT_LEN=0;}

    unsafe { LAST_ARENA_USED = 0; LAST_RESPONSE_STATUS=0; LAST_RESPONSE_HEADER_COUNT=0; LAST_ROUTE_COUNT=0; }
    #[cfg(op_float)] unsafe { LAST_FLOAT_BITS=0; }
    #[cfg(op_array)]
    unsafe { LAST_ARRAY_ELEMS = 0; LAST_ARRAY_OBJECTS = 0; }
    #[cfg(op_string)]
    unsafe { LAST_RESULT = V_NIL; }
    let len=len as usize;
    let mut ireps=[EMPTY_IREP;MAX_IREPS];
    let n=load_ireps(len,&mut ireps);
    if n<=0{return ERR_BASE + 100 + (-n as i64);}
    #[cfg(op_iteration)] {
        let mut n=n as usize;
        #[cfg(op_micro_array)] {
            if n+1+ITER_IREPS.len()>MAX_IREPS||MICRO_IREPS[0].nregs as usize>MAX_REGS{return ERR_BASE+262;}
            let mut ir=MICRO_IREPS[0];ir.subtree_end=(n+1) as IrepId;irep_set(&mut ireps,n,ir);n+=1;
        }
        if n+ITER_IREPS.len()>MAX_IREPS{return ERR_BASE+262;}
        for i in 0..ITER_IREPS.len() {let mut ir=ITER_IREPS[i];ir.subtree_end=(n+ir.subtree_end as usize) as IrepId;irep_set(&mut ireps,n+i,ir);}
        return execute(len,&ireps,n+ITER_IREPS.len());
    }
    #[cfg(not(op_iteration))] execute(len,&ireps,n as usize)
}

#[cfg(op_float)]
#[unsafe(no_mangle)]
pub extern "C" fn result_float() -> f64 { unsafe { f64::from_bits(LAST_FLOAT_BITS) } }

#[unsafe(no_mangle)]
pub extern "C" fn run(len: u32) -> i64 {
    #[cfg(op_uzumibi)] unsafe { REQUEST_KIND=RK_HEALTHZ; REQUEST_A_LEN=0; REQUEST_B_LEN=0; }
    run_inner(len)
}

#[cfg(op_uzumibi)]
#[unsafe(no_mangle)]
pub extern "C" fn run_route(len: u32, kind: u32, a_len: u32, b_len: u32) -> i64 {
    if kind>RK_ASSETS as u32 || (a_len as usize).saturating_add(b_len as usize)>INPUT_SIZE { return ERR_BASE+210; }
    unsafe { REQUEST_KIND=kind as u8; REQUEST_A_LEN=a_len as usize; REQUEST_B_LEN=b_len as usize; }
    run_inner(len)
}

#[cfg(op_debug_print)] include!("debug_print.rs");

#[cfg(any(op_array_pack,op_string_unpack,op_string_unpack1))] include!("pack.rs");

#[cfg(op_jmpuw)] include!("jump_unwind.rs");

#[cfg(op_object)] include!("constants.rs");

#[cfg(op_type_is_a)] const HASH_IS_A:u32=693339638;
#[cfg(op_type_ancestors)] const HASH_ANCESTORS:u32=4215100201;

// Internal Ruby core bodies are selected independently from the Enumerable API.
// op_enumerable controls public Enumerable support; op_iteration supplies the sparse core table.
#[cfg(op_iteration)] include!("../core/iteration-enumerable.rs");
fn core_index(original:usize)->usize{
    #[cfg(op_iteration)] {ITER_INDEX_MAP[original]}
    #[cfg(not(op_iteration))] {original}
}

#[cfg(op_message)] static mut LAST_ERROR_CLASS:u32=0;
#[cfg(op_message)] static mut LAST_ERROR_MESSAGE:Value=V_NIL;
#[cfg(op_message)] #[unsafe(no_mangle)] pub extern "C" fn error_class()->u32{unsafe{LAST_ERROR_CLASS}}
#[cfg(op_message)] #[unsafe(no_mangle)] pub extern "C" fn error_message_ptr()->*const u8{unsafe{{let v=LAST_ERROR_MESSAGE;if !is_str(v){core::ptr::null()}else if str_program(v){core::ptr::addr_of!(PROGRAM).cast::<u8>().add(str_off(v))}else{arena_ptr().add(str_off(v))}}}}
#[cfg(op_message)] #[unsafe(no_mangle)] pub extern "C" fn error_message_len()->u32{unsafe{if is_str(LAST_ERROR_MESSAGE){str_len(LAST_ERROR_MESSAGE) as u32}else{0}}}

#[cfg(op_host_bridge)] include!("host_bridge.rs");

#[cfg(any(op_string_capitalize,op_string_capitalize_bang,op_string_chop,op_string_chop_bang,op_string_chomp,op_string_chomp_bang,op_string_reverse,op_string_reverse_bang))] include!("string_core.rs");
#[cfg(any(op_string_eql,op_string_ne))] include!("string_compare.rs");
#[cfg(any(op_string_initialize,op_string_initialize_copy))] include!("string_init.rs");
#[cfg(op_string_replace)] include!("string_replace.rs");
#[cfg(any(op_string_hash,op_string_scan_index,op_string_scan_rindex,op_string_scan_width,op_string_scan_piece,op_string_scan_find,op_string_scan_line,op_string_scan_mode,op_string_scan_expand,chiburu_core_31,chiburu_core_32,chiburu_core_33))] include!("string_scan.rs");

#[cfg(any(op_string_mut,op_string_set,op_string_byteslice,op_string_bytesplice,op_string_freeze,op_string_frozen,op_string_inspect,op_array_join,op_array_text,op_hash_text,op_array_repeat,op_range_to_s,op_range_inspect))]
include!("string_access.rs");

#[cfg(any(op_array_get,op_array_set,op_array_initialize,op_array_initialize_copy,op_array_eql,op_array_cmp,op_array_hash,op_array_freeze,op_array_frozen,op_array_push,op_array_class_index,op_array_class_include,op_array_at,op_array_clear,op_array_delete_at,op_array_first,op_array_last,op_array_pop,op_array_shift,op_array_unshift,op_array_copy,op_array_query,op_array_flatten_bang,op_array_equal,op_array_concat))] include!("array_common.rs");
#[cfg(any(op_array_freeze,op_array_frozen))] include!("array_freeze.rs");
#[cfg(any(op_array_eql,op_array_cmp))] include!("array_compare.rs");
#[cfg(op_array_hash)] include!("array_hash.rs");
#[cfg(any(op_array_initialize,op_array_initialize_copy))] include!("array_init.rs");
#[cfg(any(op_array_get,op_array_set))] include!("array_index.rs");
#[cfg(op_array_at)] include!("array_at.rs");
#[cfg(op_array_clear)] include!("array_clear.rs");
#[cfg(op_array_delete_at)] include!("array_delete_at.rs");
#[cfg(any(op_array_first,op_array_last))] include!("array_edge.rs");
#[cfg(any(op_array_pop,op_array_shift))] include!("array_pop_shift.rs");
#[cfg(op_array_unshift)] include!("array_unshift.rs");
#[cfg(op_array_copy)] include!("array_copy.rs");
#[cfg(op_array_query)] include!("array_query.rs");
#[cfg(op_array_flatten_bang)] include!("array_flatten_bang.rs");
#[cfg(op_array_equal)] include!("array_equal.rs");
#[cfg(op_array_concat)] include!("array_concat.rs");

#[cfg(op_hash_default_state)] include!("hash_default.rs");
#[cfg(op_hash_replace)] include!("hash_replace.rs");
#[cfg(op_hash_delete)] include!("hash_delete.rs");
#[cfg(op_hash_shift)] include!("hash_shift.rs");
#[cfg(op_hash_to_a)] include!("hash_to_a.rs");
#[cfg(op_hash_key_query)] include!("hash_key_query.rs");
#[cfg(any(op_hash_assoc,op_hash_rassoc))] include!("hash_assoc.rs");
#[cfg(any(op_hash_freeze,op_hash_frozen))] include!("hash_freeze.rs");
#[cfg(any(op_hash_to_h,op_hash_clear,op_hash_copy,op_hash_key,op_hash_values,op_hash_merge_fallback,op_hash_flatten_fallback))] include!("hash_common.rs");
#[cfg(op_hash_to_h)] include!("hash_to_h.rs");
#[cfg(op_hash_clear)] include!("hash_clear.rs");
#[cfg(op_hash_copy)] include!("hash_copy.rs");
#[cfg(op_hash_key)] include!("hash_key.rs");
#[cfg(op_hash_values)] include!("hash_values.rs");
#[cfg(op_hash_merge_fallback)] include!("hash_merge_fallback.rs");
#[cfg(op_hash_flatten_fallback)] include!("hash_flatten_fallback.rs");
#[cfg(op_hash_class)] include!("hash_class.rs");
include!("hash_core.rs");
#[cfg(op_native_alias)] static mut NATIVE_CLASS_ALIASES:[(u32,u32);16]=[(0,0);16];

include!("collection_class.rs");

#[cfg(any(op_array_join,op_array_text,op_hash_text,op_array_repeat))] include!("collection_text.rs");

#[cfg(op_float_text)] include!("float_text.rs");

#[cfg(any(op_numeric_ceil,op_numeric_floor,op_numeric_round,op_numeric_truncate,op_numeric_next,op_numeric_succ,op_numeric_radix,op_numeric_quo,op_numeric_divmod,op_numeric_mod,chiburu_core_64))] include!("numeric.rs");

#[cfg(any(op_range_eq,op_range_eql,op_range_hash,op_range_to_s,op_range_inspect))] include!("range_api.rs");

#[cfg(op_method_object)] include!("method_objects.rs");

#[cfg(op_micro_array)] include!("../core/micro-array-write.rs");
#[cfg(op_micro_array)] include!("micro_array.rs");
// Keep cold/internal region decoding out of every inlined PROGRAM read.
#[cfg(op_iteration)] #[inline(never)]
fn internal_byte(p:usize)->u8{
    #[cfg(op_micro_array)] if p>=MAX_PROGRAM+ITER_BYTES.len(){return MICRO_BYTES[p-MAX_PROGRAM-ITER_BYTES.len()];}
    ITER_BYTES[p-MAX_PROGRAM]
}
