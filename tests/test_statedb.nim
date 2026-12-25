import std/[json, options, os, strutils, tables, times]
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
      db.saveTenant("acme", @["*.acme.com"], """{"maxTokenSeconds":600}""")
      db.saveTenantToken("acme", "t1", tokenHash("acme-token-0123456789abcdefgh"))
      db.saveSecret("acme", "2026", "a-signing-secret-0123456789abcdef")
      db.saveSecret("acme", "old", "another-secret-0123456789abcdefgh")
      db.saveKey("acme", "dir", """{"path":"out"}""")
      db.saveKey("acme", "logo", "binary\0with\0nuls")
      db.saveTenant("beta", @[])
      db.saveTenantToken("beta", "t1", tokenHash("beta-token-0123456789abcdefgh"))
      db.saveKey("beta", "dir", "x")
    db.saveKey("acme", "dir", """{"path":"elsewhere"}""") # upsert
    db.deleteSecret("acme", "old")
    db.saveTenant("acme", @["*.acme.com"], """{"maxTokenSeconds":900}""") # keeps the rest
    db.close()

    db = openStateDb(path)
    let store = newTenantStore()
    check store.loadTenants(db.loadTenantDocument()) == 2
    let acme = store.authenticate("acme-token-0123456789abcdefgh")
    check acme.allowedHosts == @["*.acme.com"]
    check acme.getKey("dir") == some("""{"path":"elsewhere"}""")
    check acme.getKey("logo") == some("binary\0with\0nuls")
    check acme.secretIds() == @["2026"]
    check acme.limits.maxTokenSeconds == 900
    check store.authenticate("beta-token-0123456789abcdefgh").id == "beta"
    check "acme-token" notin readFile(path) # only the hash is on the disk
    db.deleteTenantToken("beta", "t1")
    check db.loadTenantDocument()["tenants"]["beta"]["tokenHashes"].len == 0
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
        db.saveTenantToken("beta", "t9", tokenHash("acme-token-0123456789abcdefgh")) # in use
    check not db.loadTenantDocument()["tenants"]["acme"]["keys"].hasKey("half")
    db.close()

  test "a used upload token stays used until it expires":
    let db = openStateDb(path)
    db.enqueue("01dddddddddddddddddddddddd", "acme", "{}", "{}", "", 0, "avatar-42", 2000)
    expect StateDbError: # and leaves nothing of the second job
      db.enqueue("01eeeeeeeeeeeeeeeeeeeeeeee", "acme", "{}", "{}", "", 0, "avatar-42", 2000)
    check "01eeeeeeeeeeeeeeeeeeeeeeee" notin db.queuedJobs()
    db.enqueue("01ffffffffffffffffffffffff", "beta", "{}", "{}", "", 0, "avatar-42", 2000) # another tenant's
    check db.usedUploadTokens(1999).len == 2
    check db.usedUploadTokens(2001).len == 0
    for (id, tenant) in [("01dddddddddddddddddddddddd", "acme"), ("01ffffffffffffffffffffffff", "beta")]:
      db.dequeue(id)
      db.saveJob(id, tenant, 1, "{}")
    db.pruneJobs(2)
    db.close()

  test "an upload id is free again once its token expired and its job is gone":
    let db = openStateDb(path)
    let later = getTime().toUnix() + 3600
    db.enqueue("01gggggggggggggggggggggggg", "gamma", "{}", "{}", "", 0, "avatar-43", 2000)
    expect StateDbError: # expired, but its job is still known
      db.enqueue("01hhhhhhhhhhhhhhhhhhhhhhhh", "gamma", "{}", "{}", "", 0, "avatar-43", later)
    db.dequeue("01gggggggggggggggggggggggg")
    db.deleteJob("01gggggggggggggggggggggggg")
    db.enqueue("01hhhhhhhhhhhhhhhhhhhhhhhh", "gamma", "{}", "{}", "", 0, "avatar-43", later)
    db.dequeue("01hhhhhhhhhhhhhhhhhhhhhhhh")
    db.deleteJob("01hhhhhhhhhhhhhhhhhhhhhhhh")
    expect StateDbError: # its job is gone, but the token could still be used
      db.enqueue("01jjjjjjjjjjjjjjjjjjjjjjjj", "gamma", "{}", "{}", "", 0, "avatar-43", later)
    db.close()

  test "deleting a tenant removes its jobs and upload ids":
    let db = openStateDb(path)
    let later = getTime().toUnix() + 3600
    db.enqueue("01kkkkkkkkkkkkkkkkkkkkkkkk", "gamma", "{}", "{}", "", 0, "avatar-44", later)
    db.enqueue("01mmmmmmmmmmmmmmmmmmmmmmmm", "delta", "{}", "{}", "", 0, "avatar-44", later)
    db.deleteTenant("gamma")
    check "01kkkkkkkkkkkkkkkkkkkkkkkk" notin db.queuedJobs()
    check "01mmmmmmmmmmmmmmmmmmmmmmmm" in db.queuedJobs()
    for j in db.jobs(): check j.tenantId != "gamma"
    for used in db.usedUploadTokens(0): check used.tenantId != "gamma"
    db.enqueue("01nnnnnnnnnnnnnnnnnnnnnnnn", "gamma", "{}", "{}", "", 0, "avatar-43", later) # free again
    db.deleteTenant("gamma")
    db.deleteTenant("delta")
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
