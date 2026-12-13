#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run a bounded Venus render pass in the guest, optionally through XCB WSI."""

import ctypes as c
import json
import os
import re
import select
import signal
import sys
import time
from contextlib import ExitStack

# Little-endian LP64 Linux guest ABI. Keep all handles pointer-sized, including
# those retrieved from arrays. pNext pointers are only live during the query.
U8, U16, U, I, Size = c.c_uint8, c.c_uint16, c.c_uint32, c.c_int32, c.c_uint64
P, Char, Ref, ptr, ref = c.c_void_p, c.c_char, c.POINTER, c.pointer, c.byref


class Handle(P):
    pass


def struct(tag, **fields):
    return type(tag, (c.Structure,), {"_fields_": list(fields.items())})


def info(tag, **fields):
    return struct(tag, sType=U, pNext=P, **fields)


# Structure types correspond to vulkan_core.h. Only the public fields needed
# by this probe are decoded; unused property tails have explicit safe storage.
Application = info("Application", name=c.c_char_p, version=U, engine=P, engineVersion=U, api=U)
Instance = info("Instance", flags=U, app=Ref(Application), layerCount=U, layers=P,
                count=U, extensions=Ref(c.c_char_p))
Properties = struct("Properties", api=U, driver=U, vendor=U, device=U, kind=U,
                    name=Char * 256, tail=Size * 192)
Driver = info("Driver", id=U, name=Char * 256, details=Char * 256, conformance=U)
Properties2 = info("Properties2", data=Properties)
QueueFamily = struct("QueueFamily", flags=U, count=U, timestamp=U, granularity=U * 3)
Queue = info("Queue", flags=U, family=U, count=U, priorities=Ref(c.c_float))
Device = info("Device", flags=U, count=U, queues=Ref(Queue), layerCount=U, layers=P,
              extensionCount=U, extensions=Ref(c.c_char_p), features=P)
MemoryType = struct("MemoryType", flags=U, heap=U)
MemoryProperties = struct("MemoryProperties", count=U, types=MemoryType * 32, tail=Size * 36)
Requirements = struct("Requirements", size=Size, alignment=Size, bits=U)
Allocation = info("Allocation", size=Size, index=U)
Buffer = info("Buffer", flags=U, size=Size, usage=U, mode=U, count=U, indices=P)
Image = info("Image", flags=U, kind=U, format=U, width=U, height=U, depth=U, mips=U,
             layers=U, samples=U, tiling=U, usage=U, mode=U, count=U, indices=P, initial=U)
View = info("View", flags=U, image=Handle, kind=U, format=U, components=U * 4,
            aspect=U, mip=U, levels=U, layer=U, layers=U)
Attachment = struct("Attachment", flags=U, format=U, samples=U, load=U, store=U,
                    stencilLoad=U, stencilStore=U, initial=U, final=U)
AttachmentRef = struct("AttachmentRef", index=U, layout=U)
Subpass = struct("Subpass", flags=U, bind=U, inputs=U, input=P, colors=U,
                 color=Ref(AttachmentRef), resolve=P, depth=P, preserves=U, preserve=P)
RenderPass = info("RenderPass", flags=U, count=U, attachment=Ref(Attachment),
                  passes=U, subpass=Ref(Subpass), dependencies=U, dependency=P)
Framebuffer = info("Framebuffer", flags=U, renderPass=Handle, count=U, views=Ref(Handle),
                   width=U, height=U, layers=U)
Color = c.c_float * 4
BeginPass = info("BeginPass", renderPass=Handle, framebuffer=Handle, x=I, y=I,
                 width=U, height=U, count=U, clear=Ref(Color))
Clear = struct("Clear", aspect=U, index=U, color=Color)
Area = struct("Area", x=I, y=I, width=U, height=U, layer=U, layers=U)
Pool = info("Pool", flags=U, family=U)
Commands = info("Commands", pool=Handle, level=U, count=U)
BeginCommands = info("BeginCommands", flags=U, inheritance=P)
Submit = info("Submit", waits=U, semaphores=P, stages=P, count=U,
              commands=Ref(Handle), signals=U, signal=P)
Fence = info("Fence", flags=U)
ImageBarrier = info("ImageBarrier", src=U, dst=U, old=U, new=U, srcQueue=U, dstQueue=U,
                    image=Handle, aspect=U, mip=U, levels=U, layer=U, layers=U)
BufferBarrier = info("BufferBarrier", src=U, dst=U, srcQueue=U, dstQueue=U,
                     buffer=Handle, offset=Size, size=Size)
Copy = struct("Copy", offset=Size, row=U, rows=U, aspect=U, mip=U, layer=U, layers=U,
              x=I, y=I, z=I, width=U, height=U, depth=U)
XcbSurface = info("XcbSurface", flags=U, connection=P, window=U)
Capabilities = struct("Capabilities", minimum=U, maximum=U, width=U, height=U,
                      minWidth=U, minHeight=U, maxWidth=U, maxHeight=U, maxLayers=U,
                      transforms=U, transform=U, alpha=U, usage=U)
SurfaceFormat = struct("SurfaceFormat", format=U, space=U)
Swapchain = info("Swapchain", flags=U, surface=Handle, count=U, format=U, space=U,
                 width=U, height=U, layers=U, usage=U, sharing=U, families=U, indices=P,
                 transform=U, alpha=U, mode=U, clipped=U, old=Handle)
Present = info("Present", waits=U, semaphores=P, count=U, chains=Ref(Handle),
               indices=Ref(U), results=P)

# XCB structures returned by value or through pointers.
Screen = struct("Screen", root=U, colormap=U, white=U, black=U, masks=U, width=U16,
                height=U16, mmWidth=U16, mmHeight=U16, minMaps=U16, maxMaps=U16,
                visual=U, backing=U8, saves=U8, depth=U8, depths=U8)
Screens = struct("Screens", data=Ref(Screen), rem=I, index=I)
Cookie = struct("Cookie", sequence=U)
Geometry = struct("Geometry", response=U8, depth=U8, sequence=U16, length=U,
                  root=U, x=U16, y=U16, width=U16, height=U16)


class Failure(Exception):
    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


def library(name):
    try:
        return c.CDLL(name)
    except OSError:
        raise Failure("Missing or unloadable " + name, 69) from None


def checked(result, name, allowed=()):
    if result and result not in allowed:
        raise Failure(f"{name}: VkResult {result}", 69 if result in (-7, -8, -9) else 1)


def enumerate_vk(function, item, *args):
    count = U()
    checked(function(*args, ref(count), None), function.__name__)
    if not 0 < count.value <= 256:
        raise Failure("No usable entries: " + function.__name__, 69)
    values = (item * count.value)()
    checked(function(*args, ref(count), values), function.__name__)
    return values[:count.value]


def create(stack, api, name, value, *parents):
    handle = Handle()
    checked(getattr(api, "vkCreate" + name)(*parents, ref(value), None, ref(handle)), name)
    destroy = "SurfaceKHR" if name == "XcbSurfaceKHR" else name
    # vkCreateDevice takes a physical device, vkDestroyDevice only the device.
    if name == "Device":
        parents = ()
    stack.callback(getattr(api, "vkDestroy" + destroy), *parents, handle, None)
    return handle


class Window:
    """Connect through the project's local XCB transport, including abstract sockets."""

    def __init__(self, stack):
        display = os.getenv("DISPLAY", "")
        if not re.fullmatch(r":[0-9]{1,5}(?:\.0)?", display):
            raise Failure("Open the project screen first", 69)
        x = self.x = library("libxcb.so.1")
        x.xcb_connect.restype = P
        x.xcb_get_setup.restype = P
        x.xcb_setup_roots_iterator.restype = Screens
        x.xcb_generate_id.restype = U
        x.xcb_get_image.restype = Cookie
        x.xcb_get_image_reply.restype = P
        x.xcb_get_image_data.restype = P
        x.xcb_get_geometry.restype = Cookie
        x.xcb_get_geometry_reply.restype = Ref(Geometry)
        conn = self.conn = P(x.xcb_connect(display.encode(), None))
        if conn:
            stack.callback(x.xcb_disconnect, conn)
        if not conn or x.xcb_connection_has_error(conn):
            raise Failure("Cannot connect to the project screen", 69)
        screen = x.xcb_setup_roots_iterator(P(x.xcb_get_setup(conn))).data.contents
        if screen.depth not in (24, 32):
            raise Failure("Expected a 24/32-bit X11 screen", 69)
        window = self.window = x.xcb_generate_id(conn)
        self.free = c.CDLL(None).free
        self.free.restype = None
        x.xcb_create_window(conn, screen.depth, window, screen.root, 10, 10, 256, 192, 0,
                            1, screen.visual, 0, None)
        stack.callback(x.xcb_destroy_window, conn, window)
        x.xcb_map_window(conn, window)
        self.resize(256, 192)

    def resize(self, width, height):
        self.x.xcb_configure_window(self.conn, self.window, 12, (U * 2)(width, height))
        cookie = self.x.xcb_get_geometry(self.conn, self.window)
        geom = self.x.xcb_get_geometry_reply(self.conn, cookie, None)
        if not geom:
            raise Failure("Cannot query X11 window geometry")
        try:
            if (geom.contents.width, geom.contents.height) != (width, height):
                raise Failure("X11 resize not applied")
        finally:
            self.free(geom)

    def pixel(self, x, y):
        cookie = self.x.xcb_get_image(self.conn, 2, self.window, x, y, 1, 1, U(0xffffffff))
        reply = P(self.x.xcb_get_image_reply(self.conn, cookie, None))
        if not reply:
            raise Failure("No X11 image reply")
        try:
            if self.x.xcb_get_image_data_length(reply) < 3:
                raise Failure("Truncated X11 pixel")
            return c.string_at(self.x.xcb_get_image_data(reply), 3)
        finally:
            self.free(reply)

    def wait_pixels(self, width, height, expected):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            if (self.pixel(8, 8) == expected and
                    self.pixel(width // 2, height // 2) == b"\0\xff\0"):
                return
            time.sleep(0.035)
        raise Failure("Presented X11 pixels did not match")


def hardware(driver_id, kind, name):
    # Same admissible Venus driver and device types as floe_blas_vk.c.
    return bool(name.strip()) and driver_id == 22 and kind in (1, 2, 3) and not any(
        tag in name.lower() for tag in ("llvmpipe", "lavapipe", "swiftshader", "software"))


def choose(api, instance, surface, result):
    for gpu in enumerate_vk(api.vkEnumeratePhysicalDevices, Handle, instance):
        driver = Driver(1000196000)
        props = Properties2(1000059001, c.addressof(driver))
        api.vkGetPhysicalDeviceProperties2(gpu, ref(props))
        name = props.data.name.decode(errors="replace")[:120]
        if not hardware(driver.id, props.data.kind, name):
            continue
        result.update(device=name, driver=driver.name.decode(errors="replace")[:80])
        count = U()
        api.vkGetPhysicalDeviceQueueFamilyProperties(gpu, ref(count), None)
        if not 0 < count.value <= 256:
            continue
        queues = (QueueFamily * count.value)()
        api.vkGetPhysicalDeviceQueueFamilyProperties(gpu, ref(count), queues)
        for index, family in enumerate(queues):
            if not family.count or not family.flags & 1:
                continue
            if surface:
                support = U()
                checked(api.vkGetPhysicalDeviceSurfaceSupportKHR(gpu, index, surface, ref(support)),
                        "vkGetPhysicalDeviceSurfaceSupportKHR")
                if not support.value:
                    continue
            result.update(available=True)
            return gpu, index
    raise Failure("No Venus presentation queue" if result["device"] else
                  "No eligible Venus hardware device", 69)


COLOR_ATTACHMENT, PRESENT, TRANSFER_SRC = 2, 1000001002, 6
COLOR_OUTPUT, TRANSFER, HOST = 0x400, 0x1000, 0x4000
COLOR_WRITE, TRANSFER_READ, TRANSFER_WRITE, HOST_READ = 0x100, 0x800, 0x1000, 0x2000
IGNORED = 0xffffffff
FENCE_TIMEOUT = Size(4_000_000_000)


class Renderer:
    def __init__(self, stack, window, result):
        self.result = result
        self.win = window
        self.api = vk = library("libvulkan.so.1")
        app = Application(0, None, b"Floe", 1, None, 0, (1 << 22) | (1 << 12))
        extensions = (c.c_char_p * 2)(b"VK_KHR_surface", b"VK_KHR_xcb_surface")
        instance = create(stack, vk, "Instance",
                          Instance(1, app=ptr(app), count=2 if window else 0,
                                   extensions=extensions if window else None))
        self.surface = None
        if window:
            result["stage"] = "surface"
            self.surface = create(stack, vk, "XcbSurfaceKHR",
                                  XcbSurface(1000005000, connection=window.conn,
                                             window=window.window), instance)
        result["stage"] = "device"
        self.gpu, family = choose(vk, instance, self.surface, result)
        q = Queue(2, family=family, count=1, priorities=ptr(c.c_float(1)))
        ext = (c.c_char_p * 1)(b"VK_KHR_swapchain")
        self.device = create(stack, vk, "Device",
                             Device(3, count=1, queues=ptr(q), extensionCount=int(bool(window)),
                                    extensions=ext if window else None), self.gpu)
        self.queue = Handle()
        vk.vkGetDeviceQueue(self.device, family, 0, ref(self.queue))
        self.family = family

    def create(self, stack, name, obj):
        return create(stack, self.api, name, obj, self.device)

    def allocated(self, stack, kind, spec, flags):
        vk, dev = self.api, self.device
        # Register the resource before allocating so that binding failures
        # clean it up, and destroy it before freeing the backing memory.
        memory = Handle()
        stack.callback(vk.vkFreeMemory, dev, memory, None)
        resource = self.create(stack, kind, spec)
        req, props = Requirements(), MemoryProperties()
        getattr(vk, "vkGet" + kind + "MemoryRequirements")(dev, resource, ref(req))
        vk.vkGetPhysicalDeviceMemoryProperties(self.gpu, ref(props))
        if req.size > 16 * 1024 * 1024:
            raise Failure("Unexpected allocation size")
        for index in range(min(32, props.count)):
            if (req.bits >> index) & 1 and props.types[index].flags & flags == flags:
                allocation = Allocation(5, size=req.size, index=index)
                checked(vk.vkAllocateMemory(dev, ref(allocation), None, ref(memory)), "allocate")
                checked(getattr(vk, "vkBind" + kind + "Memory")(dev, resource, memory, Size(0)),
                        "bind memory")
                return resource, memory
        raise Failure("No compatible Vulkan memory type", 69)

    def swapchain(self, stack, width, height):
        vk = self.api
        self.result["stage"] = "swapchain"
        caps = Capabilities()
        checked(vk.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(self.gpu, self.surface, ref(caps)),
                "surface capabilities")
        if ((caps.width, caps.height) not in ((width, height), (IGNORED, IGNORED))
                or not caps.minWidth <= width <= caps.maxWidth
                or not caps.minHeight <= height <= caps.maxHeight
                or not caps.usage & 0x10 or not caps.alpha or not 0 < caps.minimum <= 8):
            raise Failure("Unsupported XCB surface capabilities", 69)
        formats = enumerate_vk(vk.vkGetPhysicalDeviceSurfaceFormatsKHR, SurfaceFormat,
                               self.gpu, self.surface)
        fmt = next((f for f in formats if f.format in (44, 50, 37, 43)), None)
        if not fmt:
            raise Failure("No RGBA8/BGRA8 surface format", 69)
        # FIFO presentation and COLOR_ATTACHMENT usage do not need direct
        # display or a swapchain capable of image-to-buffer transfers.
        count = min(caps.minimum + 1, caps.maximum or 8)
        spec = Swapchain(1000001000, surface=self.surface, count=count, format=fmt.format,
                         space=fmt.space, width=width, height=height, layers=1, usage=0x10,
                         transform=caps.transform, alpha=caps.alpha & -caps.alpha, mode=2, clipped=1)
        chain = self.create(stack, "SwapchainKHR", spec)
        images = enumerate_vk(vk.vkGetSwapchainImagesKHR, Handle, self.device, chain)
        return chain, images, fmt.format

    def draw(self, stack, image, fmt, width, height, red, buffer):
        vk, dev = self.api, self.device
        self.result["stage"] = "render"
        view = self.create(stack, "ImageView", View(15, image=image, kind=1, format=fmt,
                                                  aspect=1, levels=1, layers=1))
        attachment = Attachment(0, fmt, 1, 1, 0, 2, 1, 0, PRESENT if self.win else COLOR_ATTACHMENT)
        subpass = Subpass(colors=1, color=ptr(AttachmentRef(0, COLOR_ATTACHMENT)))
        rp = self.create(stack, "RenderPass", RenderPass(38, count=1, attachment=ptr(attachment),
                                                        passes=1, subpass=ptr(subpass)))
        fb = self.create(stack, "Framebuffer", Framebuffer(37, renderPass=rp, count=1, views=ptr(view),
                                                         width=width, height=height, layers=1))
        pool = self.create(stack, "CommandPool", Pool(39, family=self.family))
        command = Handle()
        checked(vk.vkAllocateCommandBuffers(dev, ref(Commands(40, pool=pool, count=1)), ref(command)),
                "command buffers")
        checked(vk.vkBeginCommandBuffer(command, ref(BeginCommands(42, flags=1))), "begin command")
        # Alternate red and blue backgrounds. A second command paints a
        # green rectangle, so a blank/solid or stale frame cannot pass.
        color = Color(1, 0, 0, 1) if red else Color(0, 0, 1, 1)
        begin = BeginPass(43, renderPass=rp, framebuffer=fb, width=width, height=height,
                          count=1, clear=ptr(color))
        vk.vkCmdBeginRenderPass(command, ref(begin), 0)
        rect = Area(width // 4, height // 4, width // 2, height // 2, 0, 1)
        vk.vkCmdClearAttachments(command, 1, ref(Clear(1, 0, Color(0, 1, 0, 1))), 1, ref(rect))
        vk.vkCmdEndRenderPass(command)
        if not self.win:
            barrier = ImageBarrier(45, None, COLOR_WRITE, TRANSFER_READ, COLOR_ATTACHMENT,
                                   TRANSFER_SRC, IGNORED, IGNORED, image, 1, 0, 1, 0, 1)
            vk.vkCmdPipelineBarrier(command, COLOR_OUTPUT, TRANSFER, 0, 0, None, 0, None, 1, ref(barrier))
            region = Copy(aspect=1, layers=1, width=width, height=height, depth=1)
            vk.vkCmdCopyImageToBuffer(command, image, TRANSFER_SRC, buffer, 1, ref(region))
            visible = BufferBarrier(44, None, TRANSFER_WRITE, HOST_READ, IGNORED, IGNORED,
                                    buffer, 0, width * height * 4)
            vk.vkCmdPipelineBarrier(command, TRANSFER, HOST, 0, 0, None, 1, ref(visible), 0, None)
        checked(vk.vkEndCommandBuffer(command), "end command")
        submit = Submit(4, count=1, commands=ptr(command))
        fence = self.create(stack, "Fence", Fence(8))
        checked(vk.vkQueueSubmit(self.queue, 1, ref(submit), fence), "submit")
        stack.callback(vk.vkQueueWaitIdle, self.queue)
        checked(vk.vkWaitForFences(dev, 1, ref(fence), 1, FENCE_TIMEOUT), "render fence")

    def offscreen(self):
        width = height = 32
        size = width * height * 4
        for red in (True, False):
            self.result["stage"] = "allocate"
            with ExitStack() as stack:
                # Optimal-tiled RGBA8 color target plus host-visible coherent transfer buffer.
                spec = Image(14, kind=1, format=37, width=width, height=height, depth=1,
                             mips=1, layers=1, samples=1, usage=0x11)
                image, _ = self.allocated(stack, "Image", spec, 0)
                buf, mem = self.allocated(stack, "Buffer", Buffer(12, size=size, usage=2), 6)
                self.draw(stack, image, 37, width, height, red, buf)
                self.result["stage"] = "readback"
                data = P()
                checked(self.api.vkMapMemory(self.device, mem, Size(0), Size(size), 0, ref(data)), "map")
                stack.callback(self.api.vkUnmapMemory, self.device, mem)
                pixels = c.string_at(data, size)
                bg = b"\xff\0\0\xff" if red else b"\0\0\xff\xff"
                green = b"\0\xff\0\xff"
                row = bg * 8 + green * 16 + bg * 8
                edge = bg * (32 * 8)
                if pixels != edge + row * 16 + edge:
                    raise Failure("Vulkan RGBA readback mismatch")
                self.result["frames"] += 1

    def window(self):
        vk, dev = self.api, self.device
        for width, height in ((256, 192), (320, 224)):
            if width == 320:
                self.result["stage"] = "resize"
                self.win.resize(width, height)
            with ExitStack() as chain_stack:
                chain, images, fmt = self.swapchain(chain_stack, width, height)
                for _ in range(3):
                    red = self.result["frames"] % 2 == 0
                    with ExitStack() as stack:
                        self.result["stage"] = "acquire"
                        fence = self.create(stack, "Fence", Fence(8))
                        index = U()
                        checked(vk.vkAcquireNextImageKHR(dev, chain, FENCE_TIMEOUT, None, fence,
                                                         ref(index)), "acquire", (1000001003,))
                        checked(vk.vkWaitForFences(dev, 1, ref(fence), 1, FENCE_TIMEOUT), "acquire fence")
                        self.draw(stack, images[index.value], fmt, width, height, red, None)
                        self.result["stage"] = "present"
                        present = Present(1000001001, count=1, chains=ptr(chain), indices=ptr(index))
                        checked(vk.vkQueuePresentKHR(self.queue, ref(present)), "present", (1000001003,))
                        self.result["stage"] = "screen-readback"
                        self.win.wait_pixels(width, height, b"\0\0\xff" if red else b"\xff\0\0")
                        self.result["frames"] += 1
                        time.sleep(0.07)
            self.result["presented"] = True
        self.result["resized"] = True


def run(result):
    window = result["probe"] == "window"
    if not window:
        os.environ.pop("DISPLAY", None)
        os.environ.pop("WAYLAND_DISPLAY", None)
    with ExitStack() as stack:
        result["stage"] = "display"
        screen = Window(stack) if window else None
        result["stage"] = "loader"
        renderer = Renderer(stack, screen, result)
        if window:
            renderer.window()
        else:
            renderer.offscreen()
    result.update(rendered=True, hardware=True, stage="complete")


def report(probe):
    return dict(schemaVersion=1, probe=probe, available=False, rendered=False, hardware=False,
                presented=False, resized=False, frames=0, device="", driver="", stage="start", error="")


def bounded(result, timeout=45):
    # Native ICD calls (including teardown) can block beyond Vulkan fence
    # timeouts or terminate the process. Keep JSON reporting in the parent.
    read_fd, write_fd = os.pipe()
    parent = os.getpid()
    child = os.fork()
    if child == 0:
        os.close(read_fd)
        # Reserve stdout for the single report, even with verbose driver layers.
        os.dup2(2, 1)
        # Exit with the command owner if the terminal cancels the probe.
        if c.CDLL(None).prctl(1, signal.SIGKILL, 0, 0, 0) != 0 or os.getppid() != parent:
            os._exit(1)
        signal.alarm(timeout + 1)
        code = 0
        try:
            run(result)
        except Failure as error:
            result["error"], code = str(error), error.code
        except Exception as error:
            result["error"], code = type(error).__name__, 1
        os.write(write_fd, json.dumps(result, ensure_ascii=False).encode())
        os._exit(code)
    os.close(write_fd)
    try:
        if not select.select([read_fd], [], [], timeout)[0]:
            os.kill(child, signal.SIGKILL)
            os.waitpid(child, 0)
            result.update(stage="timeout", error="Vulkan probe timed out")
            return 124
        payload = os.read(read_fd, 4096)
        _, status = os.waitpid(child, 0)
        if not payload or not os.WIFEXITED(status):
            result.update(stage="driver", error="Vulkan probe process failed")
            return 1
        result.update(json.loads(payload))
        return os.WEXITSTATUS(status)
    finally:
        os.close(read_fd)


def main():
    mode = sys.argv[1] if len(sys.argv) == 2 else ""
    result = report(mode if mode in ("offscreen", "window") else "")
    if not result["probe"]:
        result["error"], code = "Usage: floe-vk-probe offscreen|window", 2
    elif sys.platform != "linux" or sys.byteorder != "little" or c.sizeof(P) != 8:
        result["error"], code = "Requires 64-bit little-endian Linux", 69
    else:
        try:
            code = bounded(result)
        except OSError:
            result["error"], code = "Cannot start Vulkan probe", 1
    print(json.dumps(result, separators=(",", ":")))
    return code


if __name__ == "__main__":
    sys.exit(main())
