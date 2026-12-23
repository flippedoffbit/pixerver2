## Finds the formats in `extensions/` at compile time.
##
## Every folder `extensions/<name>/` with a `codec.nim` is compiled in; names
## that start with `_` or `.` are skipped. The module must export
## `const codec* = CodecDef(name: "<name>", ...)`. See docs/adding-a-format.md.

import std/[algorithm, macros, os, strutils]

import pixerver2/imagecodecs/common

const ExtensionsDir* {.strdefine: "pixerverExtensionsDir".} =
  currentSourcePath().parentDir().parentDir().parentDir().parentDir() / "extensions"
  ## Folder to scan; a missing one means no extensions.

func checkedExtension(folder: string; def: CodecDef): CodecDef =
  doAssert def.name == folder,
    "extensions/" & folder & "/codec.nim: name must be \"" & folder & "\", not \"" & def.name & "\""
  def

macro importExtensions(dir: static string): untyped =
  result = newStmtList()
  var names: seq[string]
  if dirExists(dir):
    for kind, path in walkDir(dir, relative = true):
      if kind in {pcDir, pcLinkToDir} and path[0] notin {'_', '.'} and
          fileExists(dir / path / "codec.nim"):
        names.add path
  names.sort()
  var defs = newNimNode(nnkBracket)
  for name in names:
    if name[0] notin {'a'..'z'} or not name.allCharsInSet({'a'..'z', '0'..'9'}):
      error("extension folder '" & name & "': use lowercase letters and digits only")
    let module = ident("ext" & name)
    result.add newTree(nnkImportStmt,
      infix(newLit(dir / name / "codec"), "as", module))
    defs.add newCall(bindSym"checkedExtension", newLit(name), newDotExpr(module, ident"codec"))
  let list = prefix(defs, "@")
  let target = ident"ExtensionCodecs"
  result.add quote do:
    const `target`*: seq[CodecDef] = `list`
      ## Definitions from `extensions/`, in name order.

importExtensions(ExtensionsDir)
