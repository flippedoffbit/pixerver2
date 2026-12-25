## What the service prints. One line per event: plain text, or with
## PIXERVER_LOG_FORMAT=json one JSON object, for collectors that parse logs.

import std/[json, os, strutils, times]

var jsonLines = false ## set once, before any thread starts

proc setLogFormat*(format: string) =
  ## Raises `ValueError` for anything but "text" and "json".
  case format.strip().toLowerAscii()
  of "", "text": jsonLines = false
  of "json": jsonLines = true
  else: raise newException(ValueError, "PIXERVER_LOG_FORMAT must be text or json, not '" & format & "'")

proc logLine*(level: string; parts: varargs[string, `$`]) =
  let message = parts.join("")
  var line: string
  {.cast(gcsafe).}:
    if jsonLines:
      line = $(%*{"time": now().utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'"), "level": level,
                  "message": message})
    else:
      line = (if level == "warning": "warning: " else: "pixerver2: ") & message
  try:
    stdout.writeLine line
    stdout.flushFile()
  except IOError:
    discard # nobody reads it; that must not stop the service

template logInfo*(parts: varargs[string, `$`]) = logLine("info", parts)
template logWarning*(parts: varargs[string, `$`]) = logLine("warning", parts)
template logError*(parts: varargs[string, `$`]) = logLine("error", parts)
