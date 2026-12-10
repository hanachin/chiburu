(module
  (type (func (result i32 i32)))
  (type (func (result i32 i32 i32)))
  (memory (export "memory") 1)
  (global (mut i32) (i32.const 0))
  (func (param i32) (result i32)
    global.get 0 i32.const 13 i32.mul local.get 0 i32.add global.set 0 local.get 0)
  (func (param i32 i32 i32) (result i32) (local i32)
    local.get 2 local.get 1 i32.sub local.set 3 local.get 0 local.get 3 i32.xor)
  (func (param i32 i32) (result i32)
    local.get 1 local.get 0 local.get 0 call 1)
  (func (export "run") (param i32) (param i32) (param i32) (result i32 i32)
    i32.const 0 global.set 0
    local.get 0 i32.const 1 i32.and
    if (result i32)
      local.get 1 call 0 local.get 2 local.get 0 select
    else
      local.get 2 call 0 local.get 1 local.get 0 select
    end
    local.get 0 i32.const 2 i32.and
    if
      local.get 0 i32.const 4 i32.and br_if 0
      i32.const 0 local.get 1 local.get 1 call 2 i32.store
    else
      i32.const 0 local.get 2 local.get 2 call 2 i32.store
    end
    local.get 0 i32.const 8 i32.and
    if (result i32)
      local.get 1 local.get 2 i32.div_s
    else
      local.get 2 local.get 1 i32.div_s
    end i32.xor global.get 0)
  (func (export "unwind") (param i32 i32) (result i32)
    i32.const 0 local.get 0 i32.store
    (block (result i32)
      i32.const 25 local.get 0 br_if 0
      drop
      local.get 1 i32.load drop
      i32.const 18 br 0))
)
