# D1 Articles

This example implements a small Article CRUD application. Ruby uses only
`Host.read`, `Host.write`, and `Host.delete` with `d1://sql`.

## Local run

From the repository root:

```sh
cp examples/d1-articles/app.rb app.rb
bundle exec rake build
pnpm wrangler d1 execute chiburu-articles --local --file examples/d1-articles/schema.sql --config examples/d1-articles/wrangler.toml
pnpm wrangler dev --config examples/d1-articles/wrangler.toml
```

Open the URL printed by Wrangler.

## Deploy

Create the database and copy its ID into `wrangler.toml`:

```sh
pnpm wrangler d1 create chiburu-articles
pnpm wrangler d1 execute chiburu-articles --remote --file examples/d1-articles/schema.sql --config examples/d1-articles/wrangler.toml
pnpm wrangler deploy --config examples/d1-articles/wrangler.toml
```

The binding name is a Host configuration detail. The Ruby application does
not receive it.
