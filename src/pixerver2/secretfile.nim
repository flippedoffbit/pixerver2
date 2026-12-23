## Hands a secret to a C library that only accepts a file path (libcurl's
## SSH private key option) while keeping it off disk where possible.
##
## Linux: an anonymous memfd, named as /proc/self/fd/N; nothing is written
## to any filesystem. Elsewhere: a 0600 file created exclusively in the
## temporary directory and removed as soon as the callback returns.

import std/[os, posix]

when defined(linux):
  proc memfd_create(name: cstring; flags: cuint): cint {.importc, header: "<sys/mman.h>".}
  const MFD_CLOEXEC = 1.cuint

type SecretFileError* = object of CatchableError

proc writeAll(fd: cint; data: string) =
  var off = 0
  while off < data.len:
    let n = posix.write(fd, unsafeAddr data[off], data.len - off)
    if n < 0:
      if errno == EINTR: continue
      raise newException(SecretFileError, "could not write secret: " & $strerror(errno))
    off += n

template withSecretFile*(secret: string; path, body: untyped) =
  ## Runs `body` with `path` naming a readable file holding `secret`.
  block:
    when defined(linux):
      let fd = memfd_create("pixerver-secret", MFD_CLOEXEC)
      if fd < 0:
        raise newException(SecretFileError, "memfd_create failed: " & $strerror(errno))
      try:
        writeAll(fd, secret)
        let path {.inject.} = "/proc/self/fd/" & $fd
        body
      finally:
        discard posix.close(fd)
    else:
      var name = ""
      var fd: cint = -1
      for attempt in 0 .. 9:
        name = getTempDir() / (".pixerver-secret-" & $getCurrentProcessId() & "-" &
                               $epochTimeNs() & "-" & $attempt)
        fd = posix.open(name.cstring, O_WRONLY or O_CREAT or O_EXCL, 0o600)
        if fd >= 0: break
      if fd < 0:
        raise newException(SecretFileError, "could not create a private temp file: " &
                           $strerror(errno))
      try:
        try:
          writeAll(fd, secret)
        finally:
          discard posix.close(fd)
        let path {.inject.} = name
        body
      finally:
        discard posix.unlink(name.cstring)

proc epochTimeNs*(): int64 =
  var ts: Timespec
  discard clock_gettime(CLOCK_REALTIME, ts)
  ts.tv_sec.int64 * 1_000_000_000 + ts.tv_nsec.int64
