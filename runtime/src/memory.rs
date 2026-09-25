// Request-lifetime bump storage. Old blocks remain readable after relocation.
// VM values store offsets; no Rust borrow may outlive a call that reserves space.
const MEMORY_MAX:usize=match option_env!("CHIBURU_MEMORY_MAX_BYTES"){
    Some(v) if v.len()==1&&v.as_bytes()[0]==b'0'=>0xffff0000,
    v=>capacity_setting(v,33554432,0xffff0000)
};
const MEMORY_GROW:bool=match option_env!("CHIBURU_MEMORY_GROW"){Some(v)=>v.as_bytes()[0]!=b'0',None=>true};
const STRING_MAX:usize=0x0fff_ffff;
static mut MEMORY_NEXT:usize=0;
static mut MEMORY_GROWS:u32=0;
static mut MEMORY_FAILED:bool=false;
fn memory_oom()->!{
    unsafe{MEMORY_FAILED=true;}
    #[cfg(target_arch="wasm32")] {core::arch::wasm32::unreachable()}
    #[cfg(not(target_arch="wasm32"))] {eprintln!("Chiburu: VM memory limit exceeded");std::process::exit(1)}
}
#[unsafe(no_mangle)] pub extern "C" fn memory_failed()->u32{unsafe{MEMORY_FAILED as u32}}

#[cfg(target_arch="wasm32")]
fn memory_end(required:usize)->bool {
    if required>MEMORY_MAX{return false;}
    let pages=core::arch::wasm32::memory_size::<0>();
    let needed=(required+65535)/65536;
    if needed<=pages{return true;}
    if !MEMORY_GROW{return false;}
    if core::arch::wasm32::memory_grow::<0>(needed-pages)==usize::MAX{return false;}
    unsafe{MEMORY_GROWS+=1;}true
}

// All dynamic VM storage must use this allocator so that tail extension is safe.
#[cfg(target_arch="wasm32")]
unsafe fn memory_reserve(ptr:*mut u8,capacity:usize,required:usize)->Option<(*mut u8,usize)> {unsafe{
    if required<=capacity{return Some((ptr,capacity));}
    if !MEMORY_GROW||required>MEMORY_MAX{return None;}
    unsafe extern "C" {static __heap_base:u8;}
    let heap_base=core::ptr::addr_of!(__heap_base) as usize;
    if MEMORY_NEXT==0{MEMORY_NEXT=heap_base;}
    let tail=ptr as usize>=heap_base&&(ptr as usize).checked_add(capacity)==Some(MEMORY_NEXT);
    let start=if tail{ptr as usize}else{MEMORY_NEXT.checked_add(7)?&!7};
    let available=MEMORY_MAX.checked_sub(start)?;
    if required>available{return None;}
    let next=required.max(capacity.saturating_mul(2)).min(available);
    let end=start.checked_add(next)?;
    if !memory_end(end){return None;}
    let out=start as *mut u8;
    if !tail&&!ptr.is_null(){core::ptr::copy_nonoverlapping(ptr,out,capacity);}
    MEMORY_NEXT=end;Some((out,next))
}}

static mut ARENA_INITIAL:[u8;ARENA_SIZE]=[0;ARENA_SIZE];
#[cfg(not(target_arch="wasm32"))] include!("memory_native.rs");
static mut ARENA_PTR:*mut u8=core::ptr::null_mut();
static mut ARENA_CAPACITY:usize=ARENA_SIZE;
fn memory_reset(){unsafe{
    #[cfg(not(target_arch="wasm32"))] native_memory_reset();
    MEMORY_NEXT=0;MEMORY_GROWS=0;MEMORY_FAILED=false;
    ARENA_PTR=core::ptr::null_mut();ARENA_CAPACITY=ARENA_SIZE;
    #[cfg(op_string_mut)] {STRING_OBJECTS=Pool::new(0,MAX_STRINGS);}
    #[cfg(op_host_bridge)] {HOST_REPLY_PTR=core::ptr::null_mut();HOST_REPLY_CAPACITY=ARENA_SIZE;HOST_REPLY_LEN=0;}
    #[cfg(op_real_host)] {HOST_ACTIVE=false;}
}}
fn arena_ptr()->*mut u8{unsafe{if ARENA_PTR.is_null(){core::ptr::addr_of_mut!(ARENA_INITIAL).cast()}else{ARENA_PTR}}}
fn arena_reserve(used:usize,additional:usize)->bool{
    let Some(end)=used.checked_add(additional)else{return false;};
    if end>STRING_MAX{return false;}
    unsafe{if end<=ARENA_CAPACITY{return true;}
        let Some((ptr,capacity))=memory_reserve(arena_ptr(),ARENA_CAPACITY,end)else{return false;};
        ARENA_PTR=ptr;ARENA_CAPACITY=capacity;true
    }
}
#[unsafe(no_mangle)] pub extern "C" fn arena_capacity()->u32{unsafe{ARENA_CAPACITY as u32}}
#[unsafe(no_mangle)] pub extern "C" fn memory_grow_count()->u32{unsafe{MEMORY_GROWS}}

// Small inline storage, with a request-lifetime overflow block. Moving this
// struct is safe: pointers into the inline part are computed on each access.
struct Pool<T:Copy,const N:usize>{inline:[T;N],ptr:*mut T,capacity:usize,fill:T,limit:usize}
impl<T:Copy,const N:usize> Pool<T,N>{
    const fn new(fill:T,limit:usize)->Self{Self{inline:[fill;N],ptr:core::ptr::null_mut(),capacity:N,fill,limit}}
    fn as_ptr(&self)->*const T{if self.ptr.is_null(){self.inline.as_ptr()}else{self.ptr}}
    fn as_mut_ptr(&mut self)->*mut T{if self.ptr.is_null(){self.inline.as_mut_ptr()}else{self.ptr}}
    fn reserve(&mut self,n:usize)->bool{
        if n>self.limit{return false;}if n<=self.capacity{return true;}
        let size=core::mem::size_of::<T>();let Some(bytes)=n.checked_mul(size)else{return false;};
        let old=self.capacity;
        let Some((ptr,bytes))=(unsafe{memory_reserve(self.as_mut_ptr().cast(),old*size,bytes)})else{return false;};
        self.ptr=ptr.cast();self.capacity=(bytes/size).min(self.limit);
        for i in old..self.capacity{unsafe{self.ptr.add(i).write(self.fill);}}true
    }
}
impl<T:Copy,const N:usize> core::ops::Deref for Pool<T,N>{type Target=[T];fn deref(&self)->&[T]{unsafe{core::slice::from_raw_parts(self.as_ptr(),self.capacity)}}}
impl<T:Copy,const N:usize> core::ops::DerefMut for Pool<T,N>{fn deref_mut(&mut self)->&mut[T]{unsafe{core::slice::from_raw_parts_mut(self.as_mut_ptr(),self.capacity)}}}
trait PoolIndex{fn end(&self,capacity:usize)->usize;}
impl PoolIndex for usize{fn end(&self,_:usize)->usize{self.saturating_add(1)}}
impl PoolIndex for core::ops::Range<usize>{fn end(&self,_:usize)->usize{self.end}}
impl PoolIndex for core::ops::RangeTo<usize>{fn end(&self,_:usize)->usize{self.end}}
impl PoolIndex for core::ops::RangeFrom<usize>{fn end(&self,n:usize)->usize{n}}
impl PoolIndex for core::ops::RangeFull{fn end(&self,n:usize)->usize{n}}
impl PoolIndex for core::ops::RangeInclusive<usize>{fn end(&self,_:usize)->usize{self.end().saturating_add(1)}}
impl PoolIndex for core::ops::RangeToInclusive<usize>{fn end(&self,_:usize)->usize{self.end.saturating_add(1)}}
impl<T:Copy,const N:usize,I:core::slice::SliceIndex<[T]>> core::ops::Index<I> for Pool<T,N>{type Output=I::Output;fn index(&self,i:I)->&Self::Output{&self.deref()[i]}}
impl<T:Copy,const N:usize,I:core::slice::SliceIndex<[T]>+PoolIndex> core::ops::IndexMut<I> for Pool<T,N>{fn index_mut(&mut self,i:I)->&mut Self::Output{if !self.reserve(i.end(self.capacity)){memory_oom();}&mut self.deref_mut()[i]}}
use core::ops::{Deref,DerefMut};
type ArrayValues=Pool<Value,ARRAY_INITIAL>;
type HashValues=Pool<Value,HASH_INITIAL>;
type ByteBuffer=Pool<u8,ARENA_SIZE>;

type ArrayObjects=Pool<ArrayObj,32>;
type HashObjects=Pool<HashObj,32>;
type ArrayPairs=Pool<ArrayBits,1>;
// Comparison never creates Arrays: the current object-table capacity bounds
// every ID it can visit. Do not reserve the configured maximum on each call.
fn array_pairs(capacity:usize)->ArrayPairs{let mut out=ArrayPairs::new(ArrayBits::EMPTY,MAX_ARRAYS);if !out.reserve(capacity.min(MAX_ARRAYS)){memory_oom();}out}
