import {readFile, readdir} from "node:fs/promises";

const directory = new URL("../examples/sinatra-blog/migrations/", import.meta.url);
const files = (await readdir(directory)).filter(name => name.endsWith(".sql")).sort();
export const schema = (await Promise.all(files.map(name => readFile(new URL(name, directory), "utf8")))).join("\n");
