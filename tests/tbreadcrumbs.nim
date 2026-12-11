import std/unittest
import ide/[breadcrumbs, fastsyms]

suite "breadcrumbs":
  test "top-level and empty fileName":
    let src = "import std/os\n\nproc hello*() =\n  echo \"hi\"\n"
    let top = breadcrumbsAt("unit1.nim", src, 0)
    check top == @[BreadcrumbItem(kind: bkFile, label: "unit1.nim", line: 0, col: 0)]
    check formatBreadcrumbs(top) == "unit1.nim"

    # Empty fileName omits bkFile item
    let noFileTop = breadcrumbsAt("", src, 0)
    check noFileTop.len == 0
    check formatBreadcrumbs(noFileTop) == ""

    let noFileInside = breadcrumbsAt("", src, 3)
    check noFileInside == @[BreadcrumbItem(kind: bkRoutine, label: "hello", line: 2, col: 5)]
    check formatBreadcrumbs(noFileInside) == "hello"

  test "routines: proc, func, method, template, multi-line header":
    let src = """proc alpha*(x: int): int =
  let y = x + 1
  result = y

func beta(
  a: string,
  b: int
): bool =
  a.len > b

template gamma() =
  discard
"""
    # Inside alpha (header line 0, body line 1, body line 2)
    for ln in [0, 1, 2]:
      let bc = breadcrumbsAt("unit1.nim", src, ln)
      check bc.len == 2
      check bc[0] == BreadcrumbItem(kind: bkFile, label: "unit1.nim", line: 0, col: 0)
      check bc[1] == BreadcrumbItem(kind: bkRoutine, label: "alpha", line: 0, col: 5)
      check formatBreadcrumbs(bc) == "unit1.nim  ›  alpha"

    # Blank line between alpha and beta -> file only
    check breadcrumbsAt("unit1.nim", src, 3) == @[
      BreadcrumbItem(kind: bkFile, label: "unit1.nim", line: 0, col: 0)
    ]

    # Multi-line func beta (lines 4..8)
    for ln in [4, 5, 6, 7, 8]:
      let bc = breadcrumbsAt("unit1.nim", src, ln)
      check bc == @[
        BreadcrumbItem(kind: bkFile, label: "unit1.nim", line: 0, col: 0),
        BreadcrumbItem(kind: bkRoutine, label: "beta", line: 4, col: 5)
      ]

    # Template gamma (lines 10..11)
    let g = breadcrumbsAt("unit1.nim", src, 11)
    check g == @[
      BreadcrumbItem(kind: bkFile, label: "unit1.nim", line: 0, col: 0),
      BreadcrumbItem(kind: bkRoutine, label: "gamma", line: 10, col: 9)
    ]

    # Out-of-bounds line
    check breadcrumbsAt("unit1.nim", src, -1).len == 1
    check breadcrumbsAt("unit1.nim", src, 999).len == 1

  test "nested routine picks innermost enclosing scope":
    let src = """proc outer*() =
  let a = 1
  proc inner(z: int): int =
    let b = z * 2
    result = b
  echo a
"""
    # Line 1 (let a = 1) -> outer
    let l1 = breadcrumbsAt("nested.nim", src, 1)
    check l1 == @[
      BreadcrumbItem(kind: bkFile, label: "nested.nim", line: 0, col: 0),
      BreadcrumbItem(kind: bkRoutine, label: "outer", line: 0, col: 5)
    ]

    # Line 2 (proc inner) and line 3 (let b) -> inner
    for ln in [2, 3, 4]:
      let bc = breadcrumbsAt("nested.nim", src, ln)
      check bc == @[
        BreadcrumbItem(kind: bkFile, label: "nested.nim", line: 0, col: 0),
        BreadcrumbItem(kind: bkRoutine, label: "inner", line: 2, col: 7)
      ]
      check formatBreadcrumbs(bc) == "nested.nim  ›  inner"

    # Line 5 (echo a after inner) -> outer
    let l5 = breadcrumbsAt("nested.nim", src, 5)
    check l5 == @[
      BreadcrumbItem(kind: bkFile, label: "nested.nim", line: 0, col: 0),
      BreadcrumbItem(kind: bkRoutine, label: "outer", line: 0, col: 5)
    ]

  test "type, object, enum, const, var declarations":
    let src = """type
  TButton* = object
    caption*: string
    tag*: int

  TColor* = enum
    clRed,
    clBlue

  MyAlias = distinct int

const
  DefaultCap = 16
  MultiConst = [
    1,
    2
  ]

var
  globalCount = 0
"""
    # Inside TButton fields (line 2 and 3)
    for ln in [1, 2, 3]:
      let bc = breadcrumbsAt("types.nim", src, ln)
      check bc == @[
        BreadcrumbItem(kind: bkFile, label: "types.nim", line: 0, col: 0),
        BreadcrumbItem(kind: bkType, label: "TButton", line: 1, col: 2)
      ]

    # Inside TColor enum (lines 5..7)
    for ln in [5, 6, 7]:
      let bc = breadcrumbsAt("types.nim", src, ln)
      check bc == @[
        BreadcrumbItem(kind: bkFile, label: "types.nim", line: 0, col: 0),
        BreadcrumbItem(kind: bkType, label: "TColor", line: 5, col: 2)
      ]

    # Alias type on line 9
    let aliasBc = breadcrumbsAt("types.nim", src, 9)
    check aliasBc == @[
      BreadcrumbItem(kind: bkFile, label: "types.nim", line: 0, col: 0),
      BreadcrumbItem(kind: bkType, label: "MyAlias", line: 9, col: 2)
    ]

    # Top-level const (single and multi-line)
    check breadcrumbsAt("types.nim", src, 12) == @[
      BreadcrumbItem(kind: bkFile, label: "types.nim", line: 0, col: 0),
      BreadcrumbItem(kind: bkConst, label: "DefaultCap", line: 12, col: 2)
    ]
    check breadcrumbsAt("types.nim", src, 15) == @[
      BreadcrumbItem(kind: bkFile, label: "types.nim", line: 0, col: 0),
      BreadcrumbItem(kind: bkConst, label: "MultiConst", line: 13, col: 2)
    ]

    # Top-level var
    check breadcrumbsAt("types.nim", src, 19) == @[
      BreadcrumbItem(kind: bkFile, label: "types.nim", line: 0, col: 0),
      BreadcrumbItem(kind: bkVar, label: "globalCount", line: 19, col: 2)
    ]

  test "pre-extracted FileSyms overload and tie-breaking":
    let syms = FileSyms(syms: @[
      FastSym(name: "outer", kind: fskProc, line: 2, col: 5, endLine: 10, scopeTo: high(int)),
      FastSym(name: "inner", kind: fskProc, line: 5, col: 7, endLine: 8, scopeTo: 10, container: "outer"),
      FastSym(name: "localVar", kind: fskLet, line: 6, col: 8, endLine: 6, scopeTo: 8, container: "inner")
    ])
    let bc = breadcrumbsAt("app.nim", syms, 6)
    check bc == @[
      BreadcrumbItem(kind: bkFile, label: "app.nim", line: 0, col: 0),
      BreadcrumbItem(kind: bkRoutine, label: "inner", line: 5, col: 7)
    ]
    check formatBreadcrumbs(bc) == "app.nim  ›  inner"
