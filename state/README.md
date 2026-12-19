# bosun-state

The `/state` wire contract of [Bosun](../README.md): the JSON documents a
Bosun resident answers on `GET /state`, each described once, with
[Hawser](https://github.com/afcondon/purescript-hawser).

- `Bosun.Protocol.State`: the **group document**, written by `bosun supervise`
  (and, in a reader's form, by `bosun docker`).
- `Bosun.Protocol.ServeState`: the **router document**, written by `bosun serve`.

The printer, the reader and the field tables in [`STATE.md`](STATE.md) all
come from the one description, so they cannot disagree.

## Growth policy

Every record is open: a reader keeps the fields it knows and ignores the
rest, so a writer may add a field but may not remove one or change what one
holds. The full rules for both ends, and the tables of every field, are in
[`STATE.md`](STATE.md).

## Reading a document

```purescript
import Bosun.Protocol.State (readState, readGroup)
import Bosun.Protocol.ServeState (readServeState)

readState text        -- Maybe StateDoc: a supervise document, from its text
readGroup json        -- Either String Group: any group resident's document
readServeState json   -- Either String ServeState: the router's document
```

## Vectors

`vectors/state/` and `vectors/serve-state/` hold documents that running
residents answered, plus constructed ones. A `refused-*` document must not
read; an `.expected` file beside a document says what printing it again
gives. `spago test` checks every one.

## Licence

MIT; see [`LICENSE`](LICENSE).
