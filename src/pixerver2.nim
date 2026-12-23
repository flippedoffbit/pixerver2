## pixerver2: image processing service and the web toolkit it is built on.
##
## Running the binary starts the service (see `pixerver2/service` for its
## environment variables). `examples/demo.nim` shows the router and
## middleware API on its own.

import pixerver2/server
import pixerver2/router
import pixerver2/context
import pixerver2/types
import pixerver2/rawimage
import pixerver2/imagecodecs
import pixerver2/imageops
import pixerver2/tenants
import pixerver2/spec
import pixerver2/storage
import pixerver2/pipeline
import pixerver2/jobs
import pixerver2/api
import pixerver2/service
export server, router, context, types, rawimage, imagecodecs, imageops, tenants,
  spec, storage, pipeline, jobs, api, service

when isMainModule:
  runService()
