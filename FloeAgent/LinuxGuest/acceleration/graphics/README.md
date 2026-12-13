# Floe Linux graphics probes

## Vulkan

Install `floe_vk_probe.py` as `/usr/local/bin/floe-vk-probe` (0755). It loads
`libvulkan.so.1` on little-endian 64-bit Linux. The window path also requires
`libxcb.so.1` and an already connected project screen. No build is required.

- `floe-vk-probe offscreen` clears two 32×32 RGBA8 targets to different
  colors, paints a central rectangle in a Vulkan render pass and compares
  every pixel after a fenced copy to coherent host memory.
- `floe-vk-probe window` uses the local project `DISPLAY`, an XCB surface
  and a FIFO swapchain. Each of six frames has a changing background and a
  central green rectangle. The probe reads the presented pixels through XCB,
  recreating the swapchain after resizing from 256×192 to 320×224. It does
  not require direct display, start a desktop or assume a filesystem socket.

The one JSON report includes `schemaVersion`, `probe`, `stage`, `error`,
`device`, `driver`, `available`, `frames`, `rendered`, `hardware`, `presented`
and `resized`. Exit 0 requires verified output with the Mesa Venus driver
and a supported GPU device type. Exit 69 indicates missing capabilities,
1 indicates a failed test, 2 indicates invalid usage and 124 indicates
the 45-second watchdog expired. A guest window test does not verify the
final VNC viewer on iPad. These checks exercise framebuffer clear commands,
not geometry shaders, general GPU speed or BLAS.

Run `python3 -B tests/test_vulkan_probe.py` for the contract checks. For a
Linux software integration fixture, start Xvfb on a disposable 24-bit
screen and run the same command with `DISPLAY` set to that screen,
`FLOE_TEST_LAVAPIPE=1`, `VK_DRIVER_FILES` pointing to the Mesa lavapipe ICD
and `VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation`. Only the test fixture
can opt into the software path, which receives no hardware credit.

## OpenGL/GLX and headless EGL

`floe_gl_probe.py` is the guest-side probe used by
`floe-accel graphics info` and `floe-accel graphics egl`. Install it as
`/usr/local/bin/floe-gl-probe` (0755, `#!/usr/bin/env python3`). It has no
build step and uses only the EGL/GLX/GL libraries already present in the image.

### What it proves

- `glx` opens the project's actual X display, creates a GLX context and a
  framebuffer/pbuffer, clears a 16x16 RGBA region, reads the pixels back and
  requires an exact match. The report carries the renderer, version, vendor,
  GLX version and the readback bytes.
- `egl` requests a surfaceless/platform EGL display, creates a context and a
  pbuffer or FBO, performs the same clear/readback and reports the EGL
  vendor/version when available.
- `hardware` is `true` only for known hardware renderer markers, `false` for
  known software markers (llvmpipe/softpipe/swrast/lavapipe) and `null` when
  the renderer string alone cannot establish it. A renderer string is never
  presented as proof of GPU acceleration.

Exit codes: `0` context/render/readback verified, `2` usage, `69` required
display/library/platform unavailable, `70` context/render/readback failed.
The JSON object is printed in every case, including failure.

### Limits

- A software renderer can pass the pixel check; it is reported as software,
  not as GPU acceleration.
- The probe does not start Xvnc, a desktop or a Wayland compositor. `glx`
  requires the project screen/`DISPLAY`; `egl` is headless only when the
  installed EGL platform actually supports surfaceless/pbuffer operation.
- No conformance, performance or App/iPad acceptance claim. Real v8 evidence
  with Xvnc/llvmpipe is recorded separately as private qualification evidence;
  it is not a GPU claim.
