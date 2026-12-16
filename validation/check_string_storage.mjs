// Exercise the actual replacement runtime, including packed source frame templates.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {execFileSync} from "node:child_process";
import {fileURLToPath} from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const source = name => fs.readFileSync(path.join(root, "src", name), "utf8");
const scalar = source("scalar_runtime.wat");
const allocator = scalar.split("\n(func $truth ")[0];
const string = scalar.slice(scalar.indexOf("(func $string ("), scalar.indexOf(";; Allocate a distinct String"));
const pool = source("split_views.wat").split("(func $split_view ")[0]
  .replace("@START@", "260").replace("@END@", "308");
const runtime = source("string_replace.wat").replace(";; LAZY_STRING_DATA",
  "(if (i32.lt_s (local.get $bytes)(i32.const 0))(then (return (call $frame_string_data (local.get $p)))))");
const frameCopy = source("frame_string_copy.wat").replace(";; CHECK_STRING_REPLACEMENT",
  "(br_if $materialized (call $string_embedded (local.get $p)))");
const wat = String.raw`(module
  (memory (export "memory") 1)
  (global $heap (export "heap") (mut i32) (i32.const 512))
  ${allocator}
  ${pool}
  (export "slot" (func $string_view_slot))
  ${runtime}
  ${source("string_replace_storage.wat")}
  ${source("frame_string_data.wat")}
  ${source("utf8_length.wat")}
  (export "characters" (func $utf8_length))
  ${frameCopy}
  ${string}
  (data $source_frame_bytes "abXYZnext")
  ;; The second template begins directly after the first one's suffix offset.
  (data (i32.const 132)
    "\03\00\00\00\05\00\00\00\ff\ff\ff\ff\00\00\00\00\02\00\00\00\03\00\00\00"
    "\03\00\00\00\05\00\00\00\ff\ff\ff\ff\00\00\00\00\02\00\00\00\03\00\00\00")
  (func $copy (param $p i32) (result i32)
    (call $new_string_view (call $string_data (local.get $p))
      (i32.load offset=4 (local.get $p))(i32.load16_u (local.get $p))))
  (export "new" (func $string))
  (export "view" (func $new_string_view))
  (export "data" (func $string_data))
  (export "replace" (func $string_replace))
  (export "binaryView" (func $binary_request_body))
  (export "copyBytes" (func $string_copy))
  (export "copyFrames" (func $copy_frame_strings)))`;

const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "chiburu-string-storage-"));
try {
  const watPath = path.join(scratch, "test.wat"), wasmPath = path.join(scratch, "test.wasm");
  fs.writeFileSync(watPath, wat);
  const assembler = process.argv[2] ?? path.join(root, "target/debug/examples/test-wat-assemble");
  execFileSync(assembler, [watPath, wasmPath]);
  const {exports: e} = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(wasmPath)));
  const memory = Buffer.from(e.memory.buffer);
  const make = text => {
    const bytes = Buffer.from(text);
    const raw = e.alloc_input(bytes.length);
    bytes.copy(memory, raw);
    return e.new(raw, bytes.length);
  };
  const read = p => memory.subarray(e.data(p), e.data(p) + memory.readUInt32LE(p + 4)).toString();
  // Vary the tail length and alignment independently of code point
  // boundaries. Every span ends at the last byte of linear memory.
  for (const unit of ["", "é", "猫", "🍓", "a\0é猫🍓e\u0301"]) {
    for (let n = 0; n < 17; n++) {
      const text = "a".repeat(n) + unit.repeat(7);
      const bytes = Buffer.from(text), at = memory.length - bytes.length;
      bytes.copy(memory, at);
      assert.equal(e.characters(e.view(at, bytes.length, 3)), [...text].length);
    }
  }
  const short = make("猫!"), long = make("long text"), empty = make("");
  const alias = short;
  assert.equal(e.data(short), short + 8);
  assert.notEqual(e.data(long), long + 8);
  assert.equal(e.heap.value - empty, 12, "an empty String still has space for an address");
  // A replacement inherits validity and clears stale proofs on byte edits.
  const target = make("other");
  memory[long + 2] = 1;
  e.replace(target, long);
  assert.equal(memory[target + 2], 1);
  e.replace(target, short);
  assert.equal(memory[target + 2], 0);
  const shortView = e.view(e.data(short), 4, 3);
  const longView = e.view(e.data(long), 9, 3);
  const oldHeap = e.heap.value;
  for (let iteration = 0; iteration < 100; iteration++) {
    e.replace(short, long);
    assert.equal(e.data(alias), e.data(long));
    e.replace(short, empty);
    assert.equal(read(alias), "");
    e.replace(short, shortView);
    assert.equal(read(alias), "猫!");
  }
  assert.equal(e.heap.value, oldHeap);
  e.replace(long, short);
  assert.equal(read(longView), "long text");
  e.replace(short, longView);
  assert.equal(read(shortView), "猫!");
  e.replace(short, short);
  assert.equal(read(short), read(longView));

  // A binary view is cached in the prefix, including when the body is embedded.
  const body = e.view(e.data(longView), 9, 3);
  const oldBinary = e.binaryView(body);
  assert.equal(e.binaryView(body), oldBinary);
  e.replace(body, shortView);
  const newBinary = e.binaryView(body);
  assert.equal(e.binaryView(body), newBinary);
  assert.equal(read(body), "猫!");
  assert.equal(read(newBinary), "猫!");
  assert.equal(read(oldBinary), "long text");

  const frameOut = e.alloc_input(8);
  e.copyBytes(frameOut, 156, 5);
  assert.equal(memory.subarray(frameOut, frameOut + 5).toString(), "abYZn");
  assert.equal(read(156), "abYZn");
  const cells = e.alloc_input(8);
  memory.writeUInt32LE(132, cells);
  memory.writeUInt32LE(156, cells + 4);
  e.copyFrames(frameOut, cells, 2);
  const second = memory.readUInt32LE(frameOut + 4);
  e.replace(second, shortView);
  assert.equal(read(second), "猫!");
  assert.equal(read(156), "abYZn");
  assert.equal(read(132), "abYZn");
  const beforePool = e.heap.value;
  assert.deepEqual([e.slot(), e.slot(), e.slot()], [260, 276, 292]);
  assert.equal(e.heap.value, beforePool);
  for (let i = 0; i < 32; i++) assert.equal(e.slot(), beforePool + 4 + i * 16);
  assert.equal(e.heap.value, beforePool + 512);
  e.heap.value = 67108864 - 16;
  assert.equal(e.slot(), 0, "no room for a block, caller can allocate one header");
  console.log("String storage transitions, views and packed frames passed");
} finally {
  fs.rmSync(scratch, {recursive: true, force: true});
}
