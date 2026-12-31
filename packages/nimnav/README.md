# nimnav

A reusable, zero-dependency Nim & Nimony (Nim 3) IDE navigation engine extracted from [`foxoman/ned`](https://github.com/foxoman/ned) with the author's permission.

`nimnav` answers editor navigation queries directly in-process without requiring `nimsuggest` or an external LSP server:

- **Go to Definition** (`gotoDefinition`) — overloads, UFCS, generics, imports, stdlib, locals, and Nimony projects
- **Find References** (`findReferences`) — semantic project-wide and local-scope reference resolution
- **Hover** (`hoverInfo`) — declaration signatures, inferred types, doc comments, and memory layout
- **Code Completion** (`completeAt`) — locals, module symbols, imports, UFCS methods, fields, enum values, module paths
- **Signature Help** (`signatureHelpAt`) — overload list with active parameter tracking and UFCS receiver handling
- **Nimony (Nim 3) Support** (`nimnav/nimony`) — automatic project detection (`nimony.args`, `nimony.paths`, `pnak.nif`), case-sensitive symbol matching (`nxExact`), Nimony stdlib indexing, and optional `nimony --def` / `--usages` fallback

## Editor Integration

`nimnav` has no UI or editor dependencies. Wire your editor's open buffers with two callbacks:

```nim
import nimnav

setBufferHooks(
  stamp = proc(path: string): string =
    # Return a changing token (e.g. buffer version) if `path` is open, or "" if not open.
    "",
  lines = proc(path: string): seq[string] =
    # Return the open buffer's lines.
    @[]
)

# Configure Nim 2 or Nimony toolchain for a project directory
discard configureForProject("/path/to/project")

# Query at 0-based (line, col)
let defs = gotoDefinition("/path/to/project/src/app.nim", lines, line = 10, col = 4)
let hover = hoverInfo("/path/to/project/src/app.nim", lines, line = 10, col = 4)
```

## License

MIT License — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
