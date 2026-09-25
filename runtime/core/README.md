[日本語](README.ja.md)

# Internal Ruby methods

These sources implement VM-internal iteration and Enumerable operations. Build them from the project root with `rake core:build`, or as part of `rake build`.

`iteration*.rb` contains 16 combinations of iteration, count, find, reduce, and loop, plus the Enumerable variant. Feature selection chooses the required table. Keep shared method bodies synchronized when editing the self-contained variants. The variants are active build inputs, not backups.

`iteration-enumerable.rb` is generated from the iteration and extension sources listed in `lib/chiburu/tasks.rb`. Do not edit it directly. `lib/chiburu/core_selection.rb` maps public names to stable internal IREP numbers, including child blocks. Update that map when adding internal bodies.

Rake compiles each variant to RITE with mrbc 4.0.0. `Chiburu::Core` converts it into an `iteration*.rs` byte array/IREP table and an opcode JSON list. These outputs are generated locally and excluded from source archives.

Private `__vm_*` helpers bridge these bodies to VM primitives. Internal calls use ordinary method frames; user method lookup remains separate. When changing a body, verify block control flow, nested IREP metadata, and feature selection with `rake build test`. These internal names are not application APIs.
