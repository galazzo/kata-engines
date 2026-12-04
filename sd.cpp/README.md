# sd.cpp patches

Applied in file name order to the tag in `../UPSTREAM`.

- `0001-dpmpp-3m-sde-sampler.patch`: the `dpm++3m_sde` sampler, with Brownian
  tree noise. Capability `dpmpp_3m_sde`.
- `0002-dgl-job-preview.patch`: `/sdcpp/v1/dgl/jobs` reads `preview` and
  `preview_interval`. Capability `dgl_preview`.

## Test

With the built `sd-server` and an SDXL checkpoint:

1. `POST /sdcpp/v1/img_gen` with `sample_method: "dpm++3m_sde"` and
   `scheduler: "exponential"`: the job completes, the picture is clean, and the
   same seed gives the same file twice.
2. `POST /sdcpp/v1/dgl/jobs` with a script that samples with
   `observer = preview()`, plus `"preview": "proj"` and `"preview_interval": 1`
   in the body: while it samples, a poll of the job carries `preview.b64_json`.
