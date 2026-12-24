import std/[json, options, strutils]
import unittest

import pixerver2/tenants

suite "tenant store":
  test "tenant tokens are issued, only their hash is kept, and two overlap":
    let store = newTenantStore()
    check store.addTenant("acme")
    check not store.addTenant("acme")
    let acme = store.getTenant("acme")
    let first = store.issueToken(acme)
    check first.token.startsWith(TokenPrefix) and first.token.len > 60
    check store.authenticate(first.token).id == "acme"
    check store.authenticate(first.token & "x") == nil
    check store.authenticate("") == nil
    check acme.tokenHashOf(first.id) == tokenHash(first.token)
    check first.token notin acme.tokenHashOf(first.id)

    let second = store.issueToken(acme)
    check second.token != first.token
    check store.authenticate(first.token).id == "acme" # until it is revoked
    check store.authenticate(second.token).id == "acme"
    expect TenantError: discard store.issueToken(acme) # two at most
    check store.revokeToken(acme, first.id)
    check not store.revokeToken(acme, first.id)
    check store.authenticate(first.token) == nil
    check store.authenticate(second.token).id == "acme"
    check acme.tokenIds() == @[second.id]

    check store.removeTenant("acme")
    check store.authenticate(second.token) == nil
    expect TenantError: discard store.addTenant("Bad Id")

  test "a token of the caller's choosing, for a tenants file":
    let store = newTenantStore()
    check store.upsertTenant("acme", "acme-token-0123456789abcdefgh")
    check store.authenticate("acme-token-0123456789abcdefgh").id == "acme"
    check not store.upsertTenant("acme", "acme-rotated-0123456789abcdef")
    check store.authenticate("acme-token-0123456789abcdefgh") == nil
    check store.authenticate("acme-rotated-0123456789abcdef").id == "acme"
    expect TenantError: discard store.upsertTenant("beta", "acme-rotated-0123456789abcdef")
    expect TenantError: discard store.upsertTenant("short", "tooshort")

  test "signing secrets":
    let store = newTenantStore()
    discard store.addTenant("acme")
    let acme = store.getTenant("acme")
    check acme.secretsFor("").len == 0
    let made = newSecret()
    check made.startsWith(SecretPrefix) and made != newSecret()
    acme.setSecret("2026", made)
    acme.setSecret("2027", "a-secret-of-my-own-0123456789abcdef")
    check acme.secretIds() == @["2026", "2027"]
    check acme.secretsFor("") == @[made, "a-secret-of-my-own-0123456789abcdef"]
    check acme.secretsFor("2027") == @["a-secret-of-my-own-0123456789abcdef"]
    check acme.secretsFor("nope").len == 0
    expect TenantError: acme.setSecret("weak", "short")
    expect TenantError: acme.setSecret("bad id", made)
    expect TenantError: acme.setSecret("spaces", "a secret with spaces 0123456789abcdef")
    acme.setSecret("3", made)
    acme.setSecret("4", made)
    expect TenantError: acme.setSecret("5", made) # four at most
    acme.setSecret("4", newSecret())              # replacing is fine
    check acme.deleteSecret("3")
    check not acme.deleteSecret("3")

  test "limits":
    let start = TenantLimits(maxTokenSeconds: DefaultTokenSeconds)
    check parseLimits(%*{}, start) == start
    check parseLimits(%*{"maxUploadBytes": 5000}, start).maxTokenSeconds == DefaultTokenSeconds
    check parseLimits(%*{"maxTokenSeconds": 60, "maxUploadBytes": 1}, start) ==
      TenantLimits(maxUploadBytes: 1, maxTokenSeconds: 60)
    for bad in [%*{"maxTokenSeconds": 0}, %*{"maxTokenSeconds": MaxTokenSeconds + 1},
                %*{"maxUploadBytes": -1}, %*{"maxUploadBytes": 1.5}, %*{"other": 1}, %*[], %"x"]:
      checkpoint($bad)
      expect TenantError: discard parseLimits(bad, start)

  test "keys are per tenant":
    let store = newTenantStore()
    discard store.addTenant("a")
    discard store.addTenant("b")
    store.getTenant("a").setKey("k", "va")
    check store.getTenant("a").getKey("k") == some("va")
    check store.getTenant("b").getKey("k").isNone
    expect TenantError:
      store.getTenant("a").setKey("bad key", "x")

suite "tenants file":
  test "seeds tenants, tokens, secrets, limits, keys and allowed hosts":
    let store = newTenantStore()
    let count = store.loadTenants(%*{"tenants": {
      "acme": {"token": "acme-token-0123456789abcdefgh", "allowedHosts": ["*.acme.com"],
               "secrets": {"2026": "a-signing-secret-0123456789abcdef"},
               "limits": {"maxTokenSeconds": 600},
               "keys": {"dir-config": {"path": "out"}, "cb-token": "secret"}},
      "beta": {"tokenHashes": {"abcd": tokenHash("beta-token-0123456789abcdefgh")}},
      "bare": {}}})
    check count == 3
    let acme = store.authenticate("acme-token-0123456789abcdefgh")
    check acme.id == "acme"
    check acme.allowedHosts == @["*.acme.com"]
    check acme.secretsFor("2026") == @["a-signing-secret-0123456789abcdef"]
    check acme.limits == TenantLimits(maxUploadBytes: 0, maxTokenSeconds: 600)
    check acme.getKey("cb-token") == some("secret")
    check parseJson(acme.getKey("dir-config").get) == %*{"path": "out"}
    check store.authenticate("beta-token-0123456789abcdefgh").id == "beta"
    check store.getTenant("bare").tokenIds().len == 0
    check store.tenantIds() == @["acme", "bare", "beta"]

  test "an invalid document adds nothing":
    for bad in [%*{"token": "x"}, %*{"secrets": {"a": "short"}}, %*{"limits": {"nope": 1}},
                %*{"tokenHashes": {"a": "not a hash"}}, %*{"token": 5}, %*{"secrets": []},
                %*{"token": "good-token-0123456789abcdefgh"}]: # the same token twice
      checkpoint($bad)
      let store = newTenantStore()
      expect TenantError:
        discard store.loadTenants(%*{"tenants": {
          "good": {"token": "good-token-0123456789abcdefgh"}, "bad": bad}})
      check store.getTenant("good") == nil
    expect TenantError:
      discard newTenantStore().loadTenants(%*{"nope": 1})
