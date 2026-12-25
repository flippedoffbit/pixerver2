# Storage backends

The backend kind is the part of the name before `:`. Each backend reads
its config and credentials from the keys it names. A tenant saves those with
`PUT /v1/keys/:key` and its [tenant token](configuration.md#tenants). Every stored
file's name starts with the upload's id, which the tenant chose.

| Kind | Config | Credentials |
|---|---|---|
| `directory` | `{"path": "sub/dir", "publicBaseUrl"?}` under `$PIXERVER_DATA_DIR/tenants/<tenant>/`; `publicBaseUrl` is the address at which a web server [serves that tenant folder](deploying.md#serving-the-images) | none |
| `http` | `{"url": "https://host/base/" or ".../{key}", "method": "PUT"/"POST", "headers": {}}` | bearer token string, `{"bearer"}`, `{"basic": {"username", "password"}}` or `{"header", "value"}` |
| `s3` | `{"bucket", "region", "endpoint"?, "pathStyle"?, "prefix"?, "acl"?, "cacheControl"?, "storageClass"?, "publicBaseUrl"?}` | `{"accessKeyId", "secretAccessKey", "sessionToken"?}` |
| `gcs` | same as s3; the endpoint defaults to `storage.googleapis.com` | GCS HMAC key, same shape |
| `azure` | `{"account", "container", "endpoint"?, "prefix"?, "cacheControl"?, "accessTier"?, "publicBaseUrl"?}` | `{"accountKey"}` (Shared Key) or `{"sasToken"}` |
| `ftp` | `{"host", "port"?, "tls"?: "explicit" (default) / "implicit" / "none", "path"?, "publicBaseUrl"?, "timeoutSeconds"?}` | `{"username", "password"}` |
| `sftp` | `{"host", "port"?, "hostKeySha256", "path"? (home-relative, or absolute with a leading /), "publicBaseUrl"?, "timeoutSeconds"?}` | `{"username", "password"}` or `{"username", "privateKey", "passphrase"?}` |

Set `endpoint` to use S3-compatible stores such as R2, MinIO or Wasabi.
Backend configs are validated when a job is submitted, so mistakes return
400 instead of failing later.

### Archive and CDN storage

Every output, and the original, can go to the storage that suits it. How cold it is
belongs to the backend's config, in the provider's own words:

| | Setting | Values |
|---|---|---|
| Amazon S3 | `storageClass` | `STANDARD`, `STANDARD_IA`, `ONEZONE_IA`, `INTELLIGENT_TIERING`, `GLACIER_IR`, `GLACIER`, `DEEP_ARCHIVE` |
| Google Cloud Storage | `storageClass` | `STANDARD`, `NEARLINE`, `COLDLINE`, `ARCHIVE` |
| Azure Blob | `accessTier` | `Hot`, `Cool`, `Cold`, `Archive` |

Save one config per place, for example under the keys `masters` and `cdn`:

```json
{"account": "acmemedia", "container": "masters", "accessTier": "Archive"}
{"bucket": "acme-cdn", "region": "eu-west-1", "cacheControl": "public, max-age=31536000, immutable"}
```

A request then only names them. To send sizes of one format to different places,
list the format twice, each with its own `name`:

```json
{"backends": {"azure:masters": {"configKey": "masters", "credentialsKey": "azure-login"},
              "s3:cdn": {"configKey": "cdn", "credentialsKey": "s3-login"}},
 "resolutions": {"thumb": {"width": 200}, "large": {"width": 1600}},
 "keepOriginal": {"destinationBackend": "azure:masters"},
 "conversionJobs": [
   {"type": "webp", "name": "thumbs", "resolutions": ["thumb"], "destinationBackends": ["s3:cdn"]},
   {"type": "webp", "name": "full", "resolutions": ["large"], "destinationBackends": ["azure:masters"]}]}
```

Without the setting, the bucket's or account's own default applies.

FTP and SFTP go through the vendored libcurl (with libssh2):
- FTP uses TLS unless `"tls": "none"` is set explicitly, and passive mode
  only. The address in the server's PASV reply is ignored.
- SFTP requires the server's host key fingerprint (`ssh-keygen -lf`
  prints it as `SHA256:...`).
- On Linux a private key is passed to libssh2 through an in-memory file
  and never written to disk.
- Every upload goes to a temporary name first and is renamed into place. A file
  of that name is replaced, and a failed upload removes its temporary file.

All outbound connections (callbacks and every network backend) go through
libcurl and connect only to the addresses the network policy checked.

An upload to S3, Azure or an HTTP endpoint gets 30 seconds and one more for every
32 KB, so a large file on a slow line is not cut off; one that stops moving for
30 seconds is ended and tried again. Files in a directory are flushed to the disk
before they are reported as stored.
Environment proxy variables are ignored.
