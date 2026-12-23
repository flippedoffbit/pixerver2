import std/[json, options]
import unittest

import pixerver2/tenants

suite "tenant store":
  test "tokens authenticate only their own tenant and can be rotated":
    let store = newTenantStore()
    check store.upsertTenant("acme", "acme-token-0123456789abcdefgh")
    check store.authenticate("acme-token-0123456789abcdefgh").id == "acme"
    check store.authenticate("acme-token-0123456789abcdefgX") == nil
    check not store.upsertTenant("acme", "acme-rotated-0123456789abcdef")
    check store.authenticate("acme-token-0123456789abcdefgh") == nil
    check store.authenticate("acme-rotated-0123456789abcdef").id == "acme"
    expect TenantError:
      discard store.upsertTenant("beta", "acme-rotated-0123456789abcdef")
    expect TenantError:
      discard store.upsertTenant("Bad Id", "some-token-0123456789abcdefgh")
    expect TenantError:
      discard store.upsertTenant("short", "tooshort")

  test "keys are per tenant":
    let store = newTenantStore()
    discard store.upsertTenant("a", "token-a-0123456789abcdefghij")
    discard store.upsertTenant("b", "token-b-0123456789abcdefghij")
    store.getTenant("a").setKey("k", "va")
    check store.getTenant("a").getKey("k") == some("va")
    check store.getTenant("b").getKey("k").isNone
    expect TenantError:
      store.getTenant("a").setKey("bad key", "x")

suite "tenants file":
  test "seeds tenants, keys and allowed hosts":
    let store = newTenantStore()
    let count = store.loadTenants(%*{"tenants": {
      "acme": {"token": "acme-token-0123456789abcdefgh", "allowedHosts": ["*.acme.com"],
               "keys": {"dir-config": {"path": "out"}, "cb-token": "secret"}},
      "beta": {"token": "beta-token-0123456789abcdefgh"}}})
    check count == 2
    let acme = store.authenticate("acme-token-0123456789abcdefgh")
    check acme.id == "acme"
    check acme.allowedHosts == @["*.acme.com"]
    check acme.getKey("cb-token") == some("secret")
    check parseJson(acme.getKey("dir-config").get) == %*{"path": "out"}
    check store.authenticate("beta-token-0123456789abcdefgh").id == "beta"

  test "an invalid document adds nothing":
    let store = newTenantStore()
    expect TenantError:
      discard store.loadTenants(%*{"tenants": {
        "good": {"token": "good-token-0123456789abcdefgh"},
        "bad": {"token": "x"}}})
    check store.getTenant("good") == nil
    expect TenantError:
      discard store.loadTenants(%*{"nope": 1})
