[日本語](notices.ja.md)

# License and third-party software

Chiburu is a small Ruby VM that selects the features an application needs. The same VM design supports a Web Host and standalone CLIs.

| Component | Treatment |
|---|---|
| Chiburu | MIT License. See [`LICENSE`](../LICENSE). |
| mruby 4.0.0 | External build tool and compatibility reference. |
| mruby-regexp 4.1.0-rc2 tests | Reference tests retained with the mruby license. |
| libm 0.2.16 | Fetched by the flake. Some generated WASM files link it. |
| oniguruma-to-es 4.3.6 and its dependencies | MIT-licensed npm package used to convert Regexp at build time. `pnpm-lock.yaml` pins it. It is not part of the Worker runtime. |

The complete retained notices are in [`THIRD_PARTY_LICENSES`](../THIRD_PARTY_LICENSES).
Preserve that file when redistributing outputs containing third-party code.

## Acknowledgements

Chiburu uses mruby as its Ruby behavior and compatibility reference. The work of udzura on mruby/edge inspired the vision of running Ruby on Cloudflare Workers.
