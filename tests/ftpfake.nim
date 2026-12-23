## A small in-memory FTP server for tests: USER/PASS, AUTH TLS + PBSZ/PROT
## (explicit FTPS), PWD/CWD/MKD, EPSV/PASV, TYPE, STOR, RNFR/RNTO, QUIT.

import std/[asyncdispatch, asyncnet, net, strutils, tables]

type
  FakeFtp* = ref object
    files*: Table[string, string] ## "/a/b.webp" -> content
    dirs*: seq[string]
    commands*: seq[string]        ## every command received, PASS masked
    user*, password*: string
    requireTls*: bool             ## refuse USER before AUTH TLS
    tls: SslContext

proc newFakeFtp*(user, password: string; tls: SslContext = nil;
                 requireTls = false): FakeFtp =
  FakeFtp(user: user, password: password, tls: tls, requireTls: requireTls,
          dirs: @["/"], files: initTable[string, string]())

proc join(cwd, name: string): string =
  if name.startsWith("/"): name
  elif cwd == "/": "/" & name
  else: cwd & "/" & name

proc session(f: FakeFtp; client: AsyncSocket) {.async.} =
  var cwd = "/"
  var authed = false
  var secure = false
  var protP = false
  var pendingUser = ""
  var renameFrom = ""
  var listener: AsyncSocket = nil
  var pendingData: Future[AsyncSocket] = nil
  proc reply(s: string) {.async.} =
    await client.send(s & "\r\n")
  await reply("220 fake ftp ready")
  while true:
    let line = await client.recvLine()
    if line.len == 0:
      break
    let sp = line.find(' ')
    let cmd = (if sp < 0: line else: line[0 ..< sp]).toUpperAscii()
    let arg = if sp < 0: "" else: line[sp + 1 .. ^1]
    f.commands.add(if cmd == "PASS": "PASS ***" else: line)
    case cmd
    of "AUTH":
      if f.tls == nil or arg.toUpperAscii() notin ["TLS", "SSL"]:
        await reply("502 no TLS here")
      else:
        await reply("234 proceed")
        wrapConnectedSocket(f.tls, client, handshakeAsServer)
        secure = true
    of "PBSZ": await reply("200 PBSZ=0")
    of "PROT":
      protP = arg.toUpperAscii() == "P"
      await reply("200 ok")
    of "USER":
      if f.requireTls and not secure:
        await reply("530 TLS required")
      else:
        pendingUser = arg
        await reply("331 password please")
    of "PASS":
      if pendingUser == f.user and arg == f.password:
        authed = true
        await reply("230 welcome")
      else:
        await reply("530 login incorrect")
    of "QUIT":
      await reply("221 bye")
      break
    else:
      if not authed:
        await reply("530 log in first")
        continue
      case cmd
      of "PWD": await reply("257 \"" & cwd & "\"")
      of "CWD":
        let target = if arg == "/": "/" else: join(cwd, arg)
        if target in f.dirs:
          cwd = target
          await reply("250 ok")
        else:
          await reply("550 no such directory")
      of "MKD":
        let target = join(cwd, arg)
        if target notin f.dirs: f.dirs.add target
        await reply("257 \"" & target & "\" created")
      of "TYPE": await reply("200 type set")
      of "EPSV", "PASV":
        listener = newAsyncSocket()
        listener.setSockOpt(OptReuseAddr, true)
        listener.bindAddr(Port(0), "127.0.0.1")
        listener.listen()
        let port = listener.getLocalAddr()[1].int
        pendingData = listener.accept()
        if cmd == "EPSV":
          await reply("229 Entering Extended Passive Mode (|||" & $port & "|)")
        else:
          await reply("227 Entering Passive Mode (127,0,0,1," & $(port shr 8) & "," &
                      $(port and 255) & ")")
      of "STOR":
        if pendingData == nil:
          await reply("425 use PASV first")
          continue
        await reply("150 send it")
        let data = await pendingData
        pendingData = nil
        if protP and f.tls != nil:
          wrapConnectedSocket(f.tls, data, handshakeAsServer)
        var content = ""
        while true:
          let chunk = await data.recv(65536)
          if chunk.len == 0: break
          content.add chunk
        data.close()
        listener.close()
        f.files[join(cwd, arg)] = content
        await reply("226 stored")
      of "RNFR":
        renameFrom = join(cwd, arg)
        if renameFrom in f.files: await reply("350 ready")
        else: await reply("550 not found")
      of "RNTO":
        if renameFrom in f.files:
          f.files[join(cwd, arg)] = f.files[renameFrom]
          f.files.del renameFrom
          await reply("250 renamed")
        else:
          await reply("503 RNFR first")
      else:
        await reply("502 not implemented")
  client.close()

proc serve*(f: FakeFtp; port: int) {.async.} =
  let server = newAsyncSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(port), "127.0.0.1")
  server.listen()
  while true:
    let client = await server.accept()
    asyncCheck f.session(client)
