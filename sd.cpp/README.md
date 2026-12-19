# sd.cpp patches

Applied in file name order to the tag in `../UPSTREAM`.

- `0001-dpmpp-3m-sde-sampler.patch`: the `dpm++3m_sde` sampler, with Brownian
  tree noise. Capability `dpmpp_3m_sde`.

`0002-dgl-job-preview.patch` (the `preview` and `preview_interval` fields of `/sdcpp/v1/dgl/jobs`) was dropped at
`master-1263-a4c03b6`: upstream merged it as #2624 on 2026-12-16.

## Test

With the built `sd-server` and an SDXL checkpoint:

1. `POST /sdcpp/v1/img_gen` with `sample_method: "dpm++3m_sde"` and
   `scheduler: "exponential"`: the job completes, the picture is clean, and the
   same seed gives the same file twice.
2. Upstream behaviour worth a check on a new tag: `POST /sdcpp/v1/dgl/jobs` with a script that samples with
   `observer = preview()`, plus `"preview": "proj"` and `"preview_interval": 1`
   in the body: while it samples, a poll of the job carries `preview.b64_json`.
