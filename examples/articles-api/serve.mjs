import {resolve} from "node:path";
import {startArticlesAPI} from "./local.mjs";

const port = Number(process.env.PORT ?? "8787");
const server = await startArticlesAPI({port, persistencePath: resolve(".data")});
console.log(`Articles API: ${new URL("/api/articles", server.url)}`);
for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, server.close);
