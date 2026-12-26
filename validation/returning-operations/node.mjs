import {readFile} from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {stringOptions} from "../compile_options.mjs";
import {verify} from "./check.mjs";

const [directory, casesFile] = process.argv.slice(2);
const asset = name => path.resolve(directory, name);
const json = async file => JSON.parse(await readFile(file));
const wasm = async (file, options) => WebAssembly.compile(await readFile(asset(file)), options);
const [release, cases, {instantiate}, primary, provider] = await Promise.all([
  json(asset("release.json")), json(casesFile), import(pathToFileURL(asset("app.mjs"))),
  wasm("app.wasm", stringOptions), wasm("string-vm/app.wasm"),
]);
console.log(JSON.stringify(await verify({instantiate, primary, provider, cases, release})));
