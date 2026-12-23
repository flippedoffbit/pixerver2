import std/[json, options, os, strutils, times]
import unittest

import pixerver2/jobs
import pixerver2/statedb
import pixerver2/tenants

let dir = getTempDir() / ("pixerver-statedb-" & $getCurrentProcessId())
removeDir(dir)
createDir(dir)
let path = dir / "state.db"

suite "state database":
  test "tenants and keys survive reopening":
    var db = openStateDb(path)
    db.transaction:
      db.saveTenant("acme", "acme-token-0123456789abcdefgh", @["*.acme.com"])
      db.saveKey("acme", "dir", """{"path":"out"}""")
      db.saveKey("acme", "logo", "binary\0with\0nuls")
      db.saveTenant("beta", "beta-token-0123456789abcdefgh", @[])
      db.saveKey("beta", "dir", "x")
    db.saveKey("acme", "dir", """{"path":"elsewhere"}""") # upsert
    db.close()

    db = openStateDb(path)
    let store = newTenantStore()
    check store.loadTenants(db.loadTenantDocument()) == 2
    let acme = store.authenticate("acme-token-0123456789abcdefgh")
    check acme.allowedHosts == @["*.acme.com"]
    check acme.getKey("dir") == some("""{"path":"elsewhere"}""")
    check acme.getKey("logo") == some("binary\0with\0nuls")
    db.close()

  test "deleting a tenant removes its keys":
    let db = openStateDb(path)
    db.deleteTenant("beta")
    db.deleteKey("acme", "logo")
    let doc = db.loadTenantDocument()
    check not doc["tenants"].hasKey("beta")
    check not doc["tenants"]["acme"]["keys"].hasKey("logo")
    check db.tenantCount() == 1
    db.close()

  test "a failed transaction leaves nothing behind":
    let db = openStateDb(path)
    expect StateDbError:
      db.transaction:
        db.saveKey("acme", "half", "x")
        db.saveTenant("dupe", "acme-token-0123456789abcdefgh", @[]) # token is UNIQUE
    check not db.loadTenantDocument()["tenants"]["acme"]["keys"].hasKey("half")
    db.close()

  test "the database file is private":
    when defined(posix):
      check getFilePermissions(path) == {fpUserRead, fpUserWrite}

  test "job records are restored, unfinished ones marked failed":
    let db = openStateDb(path)
    let now = getTime().toUnix() * 1000
    db.saveJob("01aaaaaaaaaaaaaaaaaaaaaaaa", "acme", now - 1000,
               $(%*{"jobId": "01aaaaaaaaaaaaaaaaaaaaaaaa", "status": "succeeded",
                    "callback": {"status": "pending", "attempts": 1}}))
    db.saveJob("01bbbbbbbbbbbbbbbbbbbbbbbb", "acme", 0,
               $(%*{"jobId": "01bbbbbbbbbbbbbbbbbbbbbbbb", "status": "running"}))
    db.saveJob("01cccccccccccccccccccccccc", "acme", now - 3 * 24 * 3600 * 1000,
               $(%*{"jobId": "01cccccccccccccccccccccccc", "status": "succeeded"}))
    let m = newJobManager(1)
    m.db = db
    check m.restoreJobs() == 2
    let done = m.find("acme", "01aaaaaaaaaaaaaaaaaaaaaaaa")
    check done.toJson()["status"].getStr() == "succeeded"
    check done.toJson()["callback"]["status"].getStr() == "failed"
    check not done.toJson(includeCallback = false).hasKey("callback")
    let interrupted = m.find("acme", "01bbbbbbbbbbbbbbbbbbbbbbbb").toJson()
    check interrupted["status"].getStr() == "failed"
    check "restarted" in interrupted["error"].getStr()
    check m.find("acme", "01cccccccccccccccccccccccc") == nil # past retention
    check m.find("beta", "01aaaaaaaaaaaaaaaaaaaaaaaa") == nil
    m.shutdown()
    var stored = 0
    for j in db.jobs():
      inc stored
      if j.id == "01bbbbbbbbbbbbbbbbbbbbbbbb":
        check j.finishedAtMs > 0 # the failure was written back
    check stored == 2
    db.close()

removeDir(dir)
