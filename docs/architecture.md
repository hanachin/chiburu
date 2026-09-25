[日本語](architecture.ja.md)

# Architecture

Chiburu does not ship a general-purpose Ruby VM unchanged. It cuts the runtime to the shape needed by the application.

## Build

```mermaid
flowchart TB
    app["app.rb"]
    rite["RITE"]
    features["feature selection"]
    types["type analysis"]
    reachability["internal Ruby reachability"]
    focus["Chiburu.focus"]
    state["initialization state"]
    phase2["phase 2 specialization"]
    mrb["app/app.mrb"]
    wasm["app/app.wasm"]

    app -->|mrbc| rite
    rite --> features
    rite --> types
    rite --> reachability
    app --> focus --> state --> phase2
    phase2 --> mrb
    phase2 --> wasm
```

The first phase selects VM features from the application and internal Ruby code.
When the application has a focus boundary, Chiburu runs initialization and uses that state plus the remaining RITE for a second selection pass.

The build can reduce:

- Ruby methods
- IREPs
- Rust runtime features
- Internal Ruby code
- Some branches whose types are known

## Request execution

```mermaid
flowchart TB
    request["Cloudflare Request"]
    env["rackEnvironment"]
    vm["fresh Wasm instance"]
    read["Host.read(&quot;rack://env&quot;)"]
    app_call["app.call(env)"]
    write["Host.write(&quot;rack://response&quot;, ...)"]
    response["Cloudflare Response"]

    request --> env --> vm --> read --> app_call --> write --> response
```

The compiled `WebAssembly.Module` and RITE bytes can be reused at Worker module scope.
A new `WebAssembly.Instance` is created for every request. Mutable Ruby state is therefore not shared between requests.

## Host boundary

The Wasm-to-JavaScript boundary uses synchronous Host calls.
Ruby uses `Host.read` and `Host.write`.

Composite values use a small typed frame with these value kinds:

- null
- boolean
- integer
- float
- string
- array
- object

The VM does not need a JSON parser for Host communication, which keeps the Wasm-side bridge small.

## Memory

The VM has no GC. Each request gets a fresh VM. String and collection storage grows from small inline buffers into a request-lifetime bump area. Wasm memory grows in 64KiB pages, with a default total limit of 32MiB. Frames, stack, and some object tables retain fixed limits. See [Memory](memory.md) for allocation and failure behavior.

This makes size and execution resources explicit for each application.

## Core design

Chiburu removes implementation that the application does not use while preserving the Ruby behavior that it does use.
Static RITE analysis, type information, and the state at the focus boundary work together to shape Ruby for the application.
