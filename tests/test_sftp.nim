## SFTP backend against a throwaway OpenSSH server on 127.0.0.1, run as the
## current user with key-only authentication. Skipped when sshd or
## ssh-keygen is not installed.

import std/[json, net, os, osproc, streams, strutils]
import unittest

import pixerver2/spec
import pixerver2/storage

const SshPort = 18750

let sshd = findExe("sshd", followSymlinks = false)
let sshdPath = if sshd.len > 0: sshd elif fileExists("/usr/sbin/sshd"): "/usr/sbin/sshd" else: ""
let keygen = findExe("ssh-keygen")

proc keyFingerprint(pubFile: string): string =
  execProcess(keygen, args = ["-lf", pubFile], options = {poUsePath}).splitWhitespace()[1]

if sshdPath.len == 0 or keygen.len == 0:
  echo "  [SKIPPED] sshd/ssh-keygen not found"
  quit(0)

let dir = getTempDir() / ("pixerver-sftp-" & $getCurrentProcessId())
createDir(dir)
for name in ["host", "client", "other"]:
  discard execProcess(keygen, args = ["-q", "-t", "ed25519", "-N", "", "-C", "test",
                                      "-f", dir / name], options = {poUsePath})
copyFile(dir / "client.pub", dir / "authorized_keys")
writeFile(dir / "sshd_config", """
Port $1
ListenAddress 127.0.0.1
HostKey $2/host
AuthorizedKeysFile $2/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
Subsystem sftp internal-sftp
PidFile $2/sshd.pid
""" % [$SshPort, dir])
let server = startProcess(sshdPath, args = ["-D", "-e", "-f", dir / "sshd_config"],
                          options = {poStdErrToStdOut})
var up = false
for _ in 0 ..< 100:
  try:
    let s = newSocket()
    s.connect("127.0.0.1", Port(SshPort))
    s.close()
    up = true
    break
  except OSError:
    sleep(50)
if not up:
  echo "  [SKIPPED] sshd did not start: ", server.outputStream.readAll()
  server.terminate()
  removeDir(dir)
  quit(0)

let user = getEnv("USER", getEnv("LOGNAME"))
let hostFp = keyFingerprint(dir / "host.pub")
let outDir = dir / "out"

proc planFor(config, credentials: JsonNode): JobPlan =
  JobPlan(jobId: "job", tenantId: "acme", dataDir: dir, allowPrivateNetworks: true,
          backends: @[BackendTarget(name: "sftp", kind: backendSftp,
                                    config: $config, credentials: $credentials)])

let goodConfig = %*{"host": "127.0.0.1", "port": SshPort, "path": outDir & "/media",
                    "hostKeySha256": hostFp}
let goodCreds = %*{"username": user, "privateKey": readFile(dir / "client")}

suite "sftp backend":
  test "uploads with key authentication into created directories":
    let plan = planFor(goodConfig, goodCreds)
    validateBackends(plan)
    let data = "\x89PNG fake image bytes"
    let stored = store(plan, "sftp", "01abc/png/small.png", data.toOpenArrayByte(0, data.high),
                       "image/png")
    check readFile(outDir / "media" / "01abc" / "png" / "small.png") == data
    check stored.location == "sftp://127.0.0.1:" & $SshPort & outDir & "/media/01abc/png/small.png"
    for f in walkDirRec(outDir):
      check ".part-" notin f

  test "a file that is already there is replaced, and a failed rename leaves nothing":
    let plan = planFor(goodConfig, goodCreds)
    for data in ["first", "the second one"]:
      discard store(plan, "sftp", "01again/png/small.png", data.toOpenArrayByte(0, data.high), "image/png")
      check readFile(outDir / "media" / "01again" / "png" / "small.png") == data
    # A directory in the way: the upload arrives, the rename cannot work.
    createDir(outDir / "media" / "01blocked" / "small.png")
    let data = "x"
    expect StorageError:
      discard store(plan, "sftp", "01blocked/small.png", data.toOpenArrayByte(0, 0), "image/png")
    for f in walkDirRec(outDir):
      check ".part-" notin f

  test "a wrong host key is refused before authenticating":
    var cfg = goodConfig.copy()
    cfg["hostKeySha256"] = %keyFingerprint(dir / "other.pub")
    let data = "x"
    expect StorageError:
      discard store(planFor(cfg, goodCreds), "sftp", "02/x.png",
                    data.toOpenArrayByte(0, 0), "image/png")
    check not dirExists(outDir / "media" / "02")

  test "an unauthorized key fails":
    let creds = %*{"username": user, "privateKey": readFile(dir / "other")}
    let data = "x"
    try:
      discard store(planFor(goodConfig, creds), "sftp", "03/x.png",
                    data.toOpenArrayByte(0, 0), "image/png")
      check false
    except StorageError as e:
      check "upload failed" in e.msg
    check not dirExists(outDir / "media" / "03")

server.terminate()
discard server.waitForExit()
server.close()
removeDir(dir)
