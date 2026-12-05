# Chapter 13: Graphics and Render Pipeline

Android's graphics stack is one of the most intricate subsystems in AOSP. It starts
with the Java `View.draw()` call in an application's UI thread. From there it goes down
through native C++ rendering libraries, GPU shader compilation, and hardware-accelerated
composition. It ends with photons that leave the physical display panel. This chapter
traces that entire journey through the actual AOSP source code. It shows the architecture,
data structures, synchronization mechanisms, and design decisions that make 60+ FPS
rendering possible on billions of devices.

---

## 13.1 Graphics Stack Overview

### 13.1.1 The Full Pipeline at a Glance

Every frame that appears on an Android screen follows a deterministic path through
multiple subsystems. Understanding this path is essential for performance analysis,
driver debugging, and framework development.

```mermaid
graph TD
    A["Application<br/>View.draw()"] --> B["HWUI<br/>RecordingCanvas"]
    B --> C["DisplayList<br/>(SkiaDisplayList)"]
    C --> D["RenderThread<br/>DrawFrameTask"]
    D --> E["SkiaPipeline<br/>(GL or Vulkan)"]
    E --> F["Skia<br/>(Ganesh GPU Backend)"]
    F --> G{"GPU API"}
    G -->|OpenGL ES| H["EGL / GLES<br/>Driver"]
    G -->|Vulkan| I["Vulkan<br/>Driver"]
    H --> J["GPU Hardware"]
    I --> J
    J --> K["BufferQueue"]
    K --> L["SurfaceFlinger"]
    L --> M["RenderEngine<br/>(Skia-based)"]
    M --> N["Hardware Composer<br/>(HWC)"]
    N --> O["Display Panel"]

    style A fill:#4CAF50,color:#fff
    style D fill:#2196F3,color:#fff
    style F fill:#FF9800,color:#fff
    style L fill:#9C27B0,color:#fff
    style N fill:#F44336,color:#fff
```

### 13.1.2 Thread Architecture

Android's rendering architecture is fundamentally multi-threaded. Each application window
has at least two threads involved in rendering:

```mermaid
sequenceDiagram
    participant UI as UI Thread
    participant RT as RenderThread
    participant SF as SurfaceFlinger
    participant HWC as HWC HAL

    UI->>UI: View.invalidate()
    UI->>UI: Choreographer VSYNC
    UI->>UI: ViewRootImpl.performTraversals()
    UI->>UI: View.draw() → RecordingCanvas
    UI->>RT: DrawFrameTask.drawFrame()
    Note over UI,RT: UI thread blocks on sync

    RT->>RT: syncFrameState()
    RT-->>UI: Unblock UI thread
    RT->>RT: CanvasContext.draw()
    RT->>RT: SkiaPipeline.renderFrame()
    RT->>RT: Skia → GPU commands
    RT->>SF: eglSwapBuffers / queueBuffer

    SF->>SF: Acquire buffer
    SF->>SF: RenderEngine composition
    SF->>HWC: setLayerBuffer()
    HWC->>HWC: Hardware compose
    SF->>HWC: presentDisplay()
    HWC-->>SF: present fence
```

### 13.1.3 Key Source Directories

The graphics stack spans multiple top-level directories in AOSP:

| Directory | Purpose | Key Files |
|-----------|---------|-----------|
| `frameworks/native/opengl/` | EGL/GLES loader and wrappers | `libs/EGL/eglApi.cpp`, `libs/EGL/egl.cpp` |
| `frameworks/native/vulkan/` | Vulkan loader and layer manager | `libvulkan/driver.cpp`, `libvulkan/api.cpp` |
| `packages/modules/Graphics/` | Graphics mainline APEX (`com.android.graphics`) | `apex/Android.bp`, `apex/manifest.json` |
| `frameworks/base/libs/hwui/` | Hardware UI renderer | `RenderNode.h`, `renderthread/` |
| `external/skia/` | 2D rendering engine | `src/gpu/ganesh/`, `include/core/` |
| `frameworks/native/services/surfaceflinger/` | System compositor | `SurfaceFlinger.cpp` |
| `hardware/interfaces/graphics/` | HAL interfaces | `composer/`, `allocator/` |
| `external/angle/` | GL-on-Vulkan translation | `src/libGLESv2/`, `src/libEGL/` |

### 13.1.4 Pipeline Selection

HWUI selects its rendering backend at boot time. The `RenderPipelineType` enum in
`Properties.h` enumerates the possibilities:

```cpp
// frameworks/base/libs/hwui/Properties.h, line 267
enum class RenderPipelineType { SkiaGL, SkiaVulkan, SkiaCpu, NotInitialized = 128 };
```

`SkiaGL` and `SkiaVulkan` are the two GPU-backed pipelines. Historically they were chosen via `ro.hwui.use_vulkan` and `debug.hwui.renderer` (`"skiagl"` or `"skiavk"`). When `com.android.graphics.hwui.flags.vulkan_default_and_fallback` is enabled (`Properties.cpp:218-245`), HWUI defaults to `SkiaVulkan` and falls back to `SkiaGL` if Vulkan initialization fails, unless `SkiaVulkan` was explicitly requested. `SkiaCpu` is a software pipeline used for headless and test contexts where no GPU surface is available. Its `SkiaCpuPipeline` (`frameworks/base/libs/hwui/pipeline/skia/SkiaCpuPipeline.h`) disables image pinning and renders entirely on the CPU.

The `pipelineToString()` helper in `RenderThread.cpp` reports the active pipeline in
`dumpsys gfxinfo`:

```cpp
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 309
static const char* pipelineToString() {
    switch (auto renderType = Properties::getRenderPipelineType()) {
        case RenderPipelineType::SkiaGL:
            return "Skia (OpenGL)";
        case RenderPipelineType::SkiaVulkan:
            return "Skia (Vulkan)";
        default:
            LOG_ALWAYS_FATAL("canvas context type %d not supported",
                             (int32_t)renderType);
    }
}
```

Note there is deliberately no `SkiaCpu` case here. On a device build the CPU
pipeline is never the reported renderer. An unexpected type hits the fatal
default.

The `CanvasContext::create()` factory in `CanvasContext.cpp` (line 90) instantiates the
correct pipeline:

```cpp
// frameworks/base/libs/hwui/renderthread/CanvasContext.cpp, line 90
CanvasContext* CanvasContext::create(RenderThread& thread, bool translucent,
                                     RenderNode* rootRenderNode,
                                     IContextFactory* contextFactory,
                                     pid_t uiThreadId, pid_t renderThreadId,
                                     bool useIpcCanvas) {
    auto renderType = Properties::getRenderPipelineType();

#ifdef __ANDROID__
    if (useIpcCanvas) {
        // ... SkiaIpcPipeline-backed context
    }
#endif

    switch (renderType) {
        case RenderPipelineType::SkiaGL:
            return new CanvasContext(thread, translucent, rootRenderNode,
                contextFactory,
                std::make_unique<skiapipeline::SkiaOpenGLPipeline>(thread),
                uiThreadId, renderThreadId);
        case RenderPipelineType::SkiaVulkan:
            return new CanvasContext(thread, translucent, rootRenderNode,
                contextFactory,
                std::make_unique<skiapipeline::SkiaVulkanPipeline>(thread),
                uiThreadId, renderThreadId);
#ifndef __ANDROID__
        case RenderPipelineType::SkiaCpu:
            return new CanvasContext(thread, translucent, rootRenderNode,
                contextFactory,
                std::make_unique<skiapipeline::SkiaCpuPipeline>(thread),
                uiThreadId, renderThreadId);
#endif
        default:
            LOG_ALWAYS_FATAL("canvas context type %d not supported",
                             (int32_t)renderType);
            break;
    }
    return nullptr;
}
```

The `SkiaCpu` case is compiled out on device builds (`#ifndef __ANDROID__`) --
it exists for host-side and test builds only.

---

## 13.2 OpenGL ES

### 13.2.1 Architecture of the EGL/GLES Loader

Android's OpenGL ES implementation is a loader-layer architecture. Applications never
link directly against GPU vendor drivers. Instead, they link against `libEGL.so` and
`libGLESv2.so`, which are thin dispatch libraries maintained in
`frameworks/native/opengl/`.

```mermaid
graph LR
    A["Application"] --> B["libEGL.so<br/>(EGL Wrapper)"]
    A --> C["libGLESv2.so<br/>(GLES Wrapper)"]
    B --> D["EGL Layers<br/>(Optional)"]
    D --> E["Vendor EGL<br/>Driver"]
    C --> F["GL Hooks<br/>(TLS dispatch)"]
    F --> G["Vendor GLES<br/>Driver"]
    B -.->|ANGLE| H["libEGL_angle.so"]
    C -.->|ANGLE| I["libGLESv2_angle.so"]

    style B fill:#2196F3,color:#fff
    style C fill:#2196F3,color:#fff
    style E fill:#FF9800,color:#fff
    style G fill:#FF9800,color:#fff
```

### 13.2.2 The EGL Connection: `egl_connection_t`

The central data structure is `egl_connection_t`, declared in `egldefs.h`. It holds
function pointers for both EGL and GLES calls:

```cpp
// frameworks/native/opengl/libs/EGL/egldefs.h
struct egl_connection_t {
    enum { GLESv1_INDEX = 0, GLESv2_INDEX = 1 };
    // handle to the loaded driver shared object
    void* dso;
    // function tables for GL calls - one per GLES version
    gl_hooks_t* hooks[2];
    // ...
    // the driver's EGL entry points
    egl_t egl;
    // function table for EGL calls implemented or redirected by platform libraries
    platform_impl_t platform;
    // ...
};
```

The global singleton `gEGLImpl` is declared in `egl.cpp` (line 33):

```cpp
// frameworks/native/opengl/libs/EGL/egl.cpp, line 33
egl_connection_t gEGLImpl;
gl_hooks_t gHooks[2];
gl_hooks_t gHooksNoContext;
```

### 13.2.3 Driver Initialization

Driver loading is triggered lazily on the first EGL call. The function
`egl_init_drivers()` in `egl.cpp` (line 155) is the entry point:

```cpp
// frameworks/native/opengl/libs/EGL/egl.cpp, line 125
static EGLBoolean egl_init_drivers_locked() {
    // ...
    Loader& loader(Loader::getInstance());
    egl_connection_t* cnx = &gEGLImpl;
    cnx->hooks[egl_connection_t::GLESv1_INDEX] =
        &gHooks[egl_connection_t::GLESv1_INDEX];
    cnx->hooks[egl_connection_t::GLESv2_INDEX] =
        &gHooks[egl_connection_t::GLESv2_INDEX];
    cnx->dso = loader.open(cnx);

    // Check for layers after driver load
    if (cnx->dso) {
        LayerLoader& layer_loader(LayerLoader::getInstance());
        layer_loader.InitLayers(cnx);
    }
    return cnx->dso ? EGL_TRUE : EGL_FALSE;
}
```

The `Loader::open()` method (in `Loader.cpp`) performs the actual `dlopen()` of the
vendor driver. It tries driver sources in this order:

1. ANGLE first, if `GraphicsEnv::shouldUseAngle()`: `libEGL_angle.so`, `libGLESv2_angle.so`
2. Updated driver from the `GraphicsEnv` namespace (Game driver / updatable driver APK)
3. Native driver named by `ro.hardware.egl`, if `GraphicsEnv::shouldUseNativeDriver()`
4. Finally the built-in default driver: combined `libGLES_<name>.so`, or split
   `libEGL_<name>.so` / `libGLESv1_CM_<name>.so` / `libGLESv2_<name>.so`

### 13.2.4 EGL API Dispatch

Every public EGL function in `eglApi.cpp` follows an identical pattern: clear the
thread-local error, obtain the global connection, and dispatch through the `platform`
function table:

```cpp
// frameworks/native/opengl/libs/EGL/eglApi.cpp, line 40
EGLDisplay eglGetDisplay(EGLNativeDisplayType display) {
    ATRACE_CALL();
    if (egl_init_drivers() == EGL_FALSE) {
        return setError(EGL_BAD_PARAMETER, EGL_NO_DISPLAY);
    }
    clearError();
    egl_connection_t* const cnx = &gEGLImpl;
    return cnx->platform.eglGetDisplay(display);
}
```

This pattern repeats throughout `eglApi.cpp`. The `platform` table can point
either directly to the vendor driver or through optional EGL layers (used for debugging,
validation, or ANGLE interposition).

### 13.2.5 GLES Function Dispatch via TLS

OpenGL ES functions use a different dispatch mechanism -- Thread-Local Storage (TLS).
When `eglMakeCurrent()` binds a context, it sets the TLS hooks to point at the
correct driver:

```cpp
// frameworks/native/opengl/libs/EGL/egl.cpp, line 186
void setGlThreadSpecific(gl_hooks_t const* value) {
    gl_hooks_t const* volatile* tls_hooks = get_tls_hooks();
    tls_hooks[TLS_SLOT_OPENGL_API] = value;
}
```

Each GLES function (e.g., `glDrawArrays`) is a tiny trampoline that reads the current
hooks from TLS and jumps to the driver implementation. The trampolines are emitted by
macro expansion over the checked-in `gl2_api.in` / `gl2ext_api.in` entry lists
(included from `GLES2/gl2.cpp`; GLESv1 uses `gl_api.in` / `glext_api.in`). The
separate `entries.in` / `entries_gles1.in` files instead declare the `gl_hooks_t`
function-pointer table (`hooks.h`) and the GL name tables in `egl.cpp`.

When no context is current, the hooks point at `gl_no_context()` (line 42), which
logs an error:

```cpp
// frameworks/native/opengl/libs/EGL/egl.cpp, line 42
static int gl_no_context() {
    if (egl_tls_t::logNoContextCall()) {
        const char* const error = "call to OpenGL ES API with "
                                  "no current context (logged once per thread)";
        // ...
    }
    return 0;
}
```

### 13.2.6 EGL Layers

AOSP supports intercepting EGL/GLES calls through a layer mechanism, similar to Vulkan
layers. The `LayerLoader` class scans for layers based on:

- `debug.gles.layers` system property
- Application metadata in `GraphicsEnv`
- Settings from the GPU debug app

Layers are loaded as shared libraries that implement the `eglGetProcAddress`-based
interception pattern.

### 13.2.7 Built-in Extensions

The EGL wrapper exposes a set of built-in extensions that are implemented in the
wrapper itself, independent of the vendor driver. From `egl_platform_entries.cpp`
(line 86):

```cpp
// frameworks/native/opengl/libs/EGL/egl_platform_entries.cpp, line 86
const char* const gBuiltinExtensionString =
    "EGL_ANDROID_front_buffer_auto_refresh "
    "EGL_ANDROID_get_native_client_buffer "
    "EGL_ANDROID_presentation_time "
    "EGL_EXT_surface_CTA861_3_metadata "
    "EGL_EXT_surface_SMPTE2086_metadata "
    "EGL_KHR_get_all_proc_addresses "
    "EGL_KHR_swap_buffers_with_damage "
    ;
```

Android-specific extensions like `EGL_ANDROID_native_fence_sync` and
`EGL_ANDROID_presentation_time` are critical for frame timing and synchronization
with SurfaceFlinger.

### 13.2.8 The MultifileBlobCache

Shader compilation is expensive. AOSP implements a persistent shader cache via
`MultifileBlobCache` (in `frameworks/native/opengl/libs/EGL/MultifileBlobCache.cpp`).
This cache:

- Stores compiled shader binaries on disk across app launches
- Uses a multi-file layout (one file per cache entry) for robustness
- Implements LRU eviction when the cache exceeds size limits
- Employs a background worker thread for deferred disk writes
- Validates entries using CRC checksums

The key data structures from `MultifileBlobCache.h`:

```cpp
// frameworks/native/opengl/libs/EGL/MultifileBlobCache.h, line 44
struct MultifileHeader {
    uint32_t magic;
    uint32_t crc;
    EGLsizeiANDROID keySize;
    EGLsizeiANDROID valueSize;
};
```

The cache also maintains a "hot cache" -- a memory-mapped subset of recently-used
entries for fast access without disk I/O:

```cpp
// frameworks/native/opengl/libs/EGL/MultifileBlobCache.h, line 64
struct MultifileHotCache {
    int entryFd;
    uint8_t* entryBuffer;
    size_t entrySize;
};
```

### 13.2.9 Java Bindings

The Java-side OpenGL ES APIs (`android.opengl.GLES20`, `GLES30`, etc.) are generated
by `frameworks/native/opengl/tools/glgen/`. This code generator reads the `.spec`
entry-point descriptions under `tools/glgen/specs/` (e.g. `GLES30.spec`) and
produces both the Java classes and JNI stub C++ files. The
generated stubs call through to the native GLES functions, which in turn dispatch
via the TLS hooks.

```mermaid
graph TD
    A["Java: GLES30.glDrawArrays()"] --> B["JNI: android_opengl_GLES30.cpp"]
    B --> C["Native: glDrawArrays()"]
    C --> D["TLS Hook Dispatch"]
    D --> E["Vendor GLES Driver"]

    style A fill:#4CAF50,color:#fff
    style E fill:#FF9800,color:#fff
```

### 13.2.10 EGL Object Lifecycle

The EGL wrapper maintains reference-counted wrappers around driver EGL objects.
This prevents use-after-free bugs when applications misbehave:

```mermaid
graph TD
    A["App calls<br/>eglCreateContext()"] --> B["egl_context_t created<br/>(ref count = 1)"]
    B --> C["eglMakeCurrent()<br/>(ref count = 2)"]
    C --> D["App calls<br/>eglDestroyContext()"]
    D --> E["Marks for deletion<br/>(ref count = 1)"]
    E --> F["eglMakeCurrent(NONE)<br/>(ref count = 0)"]
    F --> G["Actually destroyed"]

    style B fill:#4CAF50,color:#fff
    style G fill:#F44336,color:#fff
```

The `egl_object_t` base class in `egl_object.h` provides this reference counting
for:

- `egl_context_t` -- wraps `EGLContext`, tracks GL extensions
- `egl_surface_t` -- wraps `EGLSurface`

`egl_display_t` is different. It lives in `egl_display.h` and does not derive from
`egl_object_t` (each `egl_object_t` instead holds a pointer to its display). It
follows its own NOT_INITIALIZED / INITIALIZED / TERMINATED lifecycle rather than
reference counting.

### 13.2.11 Thread-Local Error Handling

Each thread maintains its own EGL error state via `egl_tls_t`:

```cpp
// frameworks/native/opengl/libs/EGL/egl_tls.cpp
// Thread-local storage for:
// - Current EGL error code
// - Current EGL context
// - "no context call" logging flag
```

The `clearError()` call at the start of each EGL function resets the per-thread
error to `EGL_SUCCESS`, and any subsequent error overwrites it. This follows the
EGL specification requirement that `eglGetError()` returns the most recent error.

### 13.2.12 EGL Initialization Sequence

The complete EGL initialization flow on Android:

```mermaid
sequenceDiagram
    participant App as Application
    participant EGL as libEGL.so
    participant Loader as Loader
    participant Driver as Vendor Driver

    Note over EGL: At library load (static init):<br/>pthread_once early_egl_init fills<br/>gHooksNoContext with gl_no_context stubs
    App->>EGL: eglGetDisplay()
    EGL->>EGL: egl_init_drivers()
    EGL->>Loader: Loader::getInstance()
    EGL->>Loader: loader.open(cnx)
    Loader->>Loader: Determine driver path
    Loader->>Driver: dlopen("libEGL_<name>.so")
    Loader->>Driver: dlopen("libGLESv2_<name>.so")
    Loader->>Driver: Resolve all function pointers
    Loader-->>EGL: Driver loaded
    EGL->>EGL: LayerLoader.InitLayers(cnx)
    EGL-->>App: EGLDisplay handle

    App->>EGL: eglInitialize()
    EGL->>Driver: driver.eglInitialize()
    Driver-->>EGL: EGL version
    EGL-->>App: Major, Minor version

    App->>EGL: eglChooseConfig()
    EGL->>Driver: driver.eglChooseConfig()
    Driver-->>EGL: Matching configs
    EGL-->>App: Config list

    App->>EGL: eglCreateContext()
    EGL->>Driver: driver.eglCreateContext()
    Driver-->>EGL: GL context handle
    EGL->>EGL: Create egl_context_t wrapper
    EGL-->>App: EGLContext handle

    App->>EGL: eglMakeCurrent()
    EGL->>Driver: driver.eglMakeCurrent()
    EGL->>EGL: setGlThreadSpecific(driver hooks)
    Note over EGL: GL calls now dispatch<br/>to vendor driver
```

### 13.2.13 Extension String Management

The EGL wrapper manages two sets of extensions:

- **Built-in extensions**: Implemented in the wrapper itself (always available)
- **Driver extensions**: Passed through from the vendor driver (availability varies)

The combined extension string is returned to applications via `eglQueryString()`.
Android adds several proprietary extensions:

| Extension | Purpose |
|-----------|---------|
| `EGL_ANDROID_native_fence_sync` | GPU↔CPU fence synchronization |
| `EGL_ANDROID_presentation_time` | Frame presentation timestamps |
| `EGL_ANDROID_front_buffer_auto_refresh` | Direct front-buffer rendering |
| `EGL_ANDROID_get_frame_timestamps` | Per-frame timing data |
| `EGL_ANDROID_get_native_client_buffer` | AHardwareBuffer↔EGLClientBuffer |
| `EGL_KHR_swap_buffers_with_damage` | Partial screen update |

### 13.2.14 BlobCache: The Single-File Cache

Alongside the `MultifileBlobCache`, Android carries the monolithic `BlobCache` (and
`FileBlobCache`) implementation. The two are runtime-selected alternatives, not
old-and-new. `egl_cache.cpp` picks multifile only when the
`ro.egl.blobcache.multifile` property is set (default false, with
`debug.egl.blobcache.multifile` as an override). Most devices therefore use the
monolithic path.

- `BlobCache.cpp` -- In-memory key-value cache; when full, it evicts randomly
  chosen entries until it is half empty (no recency tracking)
- `FileBlobCache.cpp` -- Extends BlobCache with file-backed persistence
- `egl_cache.cpp` -- Integrates the blob cache with the EGL driver's cache callbacks

The `egl_cache` registers callbacks with the driver via
`EGL_ANDROID_blob_cache` extension, allowing the driver to store and retrieve
compiled shaders through the AOSP cache infrastructure.

```mermaid
graph TD
    A["GPU Driver"] -->|"set(key, value)"| B["egl_cache"]
    B -->|"ro.egl.blobcache.multifile=true"| C["MultifileBlobCache"]
    B -->|"default"| M["BlobCache /<br/>FileBlobCache"]
    C --> D["Disk Storage"]
    M --> D

    E["GPU Driver"] -->|"get(key)"| B

    style A fill:#FF9800,color:#fff
    style C fill:#2196F3,color:#fff
```

---

## 13.3 Vulkan

### 13.3.1 The Vulkan Loader Architecture

Android's Vulkan loader lives in `frameworks/native/vulkan/libvulkan/`. Unlike EGL,
Vulkan was designed from the ground up with a loader-layer-ICD architecture. The
Android loader is relatively thin because Vulkan's explicit API design reduces the
loader's responsibilities.

```mermaid
graph TD
    A["Application"] --> B["libvulkan.so<br/>(AOSP Loader)"]
    B --> C["API Layer<br/>(api.cpp)"]
    C --> D["Validation Layers<br/>(Optional)"]
    D --> E["Driver Layer<br/>(driver.cpp)"]
    E --> F["Vendor Vulkan HAL<br/>(vulkan.{name}.so)"]
    F --> G["GPU Hardware"]

    subgraph "Android Additions"
        H["Swapchain<br/>(swapchain.cpp)"]
        I["VkSurfaceKHR<br/>↔ ANativeWindow"]
    end

    C --> H
    H --> I
    I --> E

    style B fill:#2196F3,color:#fff
    style F fill:#FF9800,color:#fff
```

### 13.3.2 Driver Loading (`driver.cpp`)

The Vulkan HAL is loaded by the `Hal` class in `driver.cpp`. The loading sequence
tries multiple sources in priority order:

```cpp
// frameworks/native/vulkan/libvulkan/driver.cpp, line 241
bool Hal::Open() {
    ATRACE_CALL();
    const nsecs_t openTime = systemTime();

    if (hal_.ShouldUnloadBuiltinDriver()) {
        hal_.UnloadBuiltinDriver();
    }
    if (hal_.dev_) return true;

    // Use a stub device unless we successfully open a real HAL device.
    hal_.dev_ = &stubhal::kDevice;

    int result;
    const hwvulkan_module_t* module = nullptr;

    result = LoadUpdatedDriver(&module);      // 1. Game/updated driver
    if (result == -ENOENT) {
        result = LoadBuiltinDriver(&module);  // 2. Built-in vendor or APEX driver
    }
    // ...
}
```

Android 17 collapses the loader to two sources. `LoadUpdatedDriver()` (line 224) tries
the Game/updatable driver namespace from `GraphicsEnv`. If that is absent
(`-ENOENT`), `LoadBuiltinDriver()` (line 202) loads the vendor driver. That
function now also handles the APEX case directly. When the `ro.vulkan.apex` property is
set, it resolves the named APEX namespace and loads `vulkan.<name>.so` from there.
Earlier releases routed APEX loading through a separate `LoadDriverFromApex()` step in
`Hal::Open`; that step has been folded into `LoadBuiltinDriver`.

The `LoadDriver()` function searches for the vendor HAL using system properties:

```cpp
// frameworks/native/vulkan/libvulkan/driver.cpp, line 141
const std::array<const char*, 2> HAL_SUBNAME_KEY_PROPERTIES = {{
    "ro.hardware.vulkan",
    "ro.board.platform",
}};
```

This resolves to loading a shared library named `vulkan.<property_value>.so` from
the vendor partition.

### 13.3.3 Driver Loading from APEX

Android supports loading Vulkan drivers from APEX modules, enabling driver updates
outside of full OTA updates. In Android 17 this is handled inside
`LoadBuiltinDriver()` (line 202). When the `ro.vulkan.apex` property names an APEX, the
builtin path resolves the linker namespace of that APEX. It then loads `vulkan.<name>.so`
from it instead of from the vendor partition:

```cpp
// frameworks/native/vulkan/libvulkan/driver.cpp, line 202
int LoadBuiltinDriver(const hwvulkan_module_t** module) {
    ATRACE_CALL();
    android_namespace_t* library_namespace = nullptr;
    const char* ns_name = nullptr;

    // Builtin driver is loaded from APEX when ro.vulkan.apex is set
    auto apex_name = android::base::GetProperty(RO_VULKAN_APEX_PROPERTY, "");
    if (apex_name != "") {
        ALOGD("Loading builtin Vulkan driver from APEX: ro.vulkan.apex=%s",
              apex_name.c_str());
        std::replace(apex_name.begin(), apex_name.end(), '.', '_');
        library_namespace = android_get_exported_namespace(apex_name.c_str());
        // ...
    }
    // ... otherwise fall back to the vendor partition driver
}
```

Earlier releases used a separate `LoadDriverFromApex()` step in `Hal::Open`; that step
has been folded into `LoadBuiltinDriver` so APEX and vendor-partition loading share one
code path.

### 13.3.4 Instance and Device Creation (`api.cpp`)

The API layer in `api.cpp` handles instance/device creation, layer discovery, and
function dispatch. The `OverrideLayerNames` class (line 63) manages implicit Vulkan
layer injection:

```cpp
// frameworks/native/vulkan/libvulkan/api.cpp, line 63
class OverrideLayerNames {
public:
    OverrideLayerNames(bool is_instance,
                       const VkAllocationCallbacks& allocator)
        : is_instance_(is_instance), allocator_(allocator),
          scope_(VK_SYSTEM_ALLOCATION_SCOPE_COMMAND),
          names_(nullptr), name_count_(0), implicit_layers_() {
        implicit_layers_.result = VK_SUCCESS;
    }
    // ...
};
```

Layers can be injected via:

1. `GraphicsEnv::getDebugLayers()` -- from Android Settings UI or developer options
2. `debug.vulkan.layers` system property -- colon-separated layer list
3. `debug.vulkan.layer.<N>` properties -- individual layer selection by priority

Android 17 QPR2 also introduces a refactored loader path under `frameworks/native/vulkan/libvulkan/layers/` behind `next_gen_vulkan_layers` and adds scanning for the `com.android.graphics` APEX (Section 13.46.1).

### 13.3.5 The `CreateInfoWrapper` Class

The `CreateInfoWrapper` in `driver.cpp` (line 78) is a critical piece of infrastructure
that sanitizes `VkInstanceCreateInfo` and `VkDeviceCreateInfo` structures. It performs:

- API version validation between the app request and the ICD capability
- Extension filtering (removing extensions the ICD doesn't support)
- pNext chain sanitization (removing unrecognized structures)
- Layer name resolution

```cpp
// frameworks/native/vulkan/libvulkan/driver.cpp, line 78
class CreateInfoWrapper {
public:
    CreateInfoWrapper(const VkInstanceCreateInfo& create_info,
                      uint32_t icd_api_version,
                      const VkAllocationCallbacks& allocator);
    CreateInfoWrapper(VkPhysicalDevice physical_dev,
                      const VkDeviceCreateInfo& create_info,
                      uint32_t icd_api_version,
                      const VkAllocationCallbacks& allocator);

    VkResult Validate();
    const std::bitset<ProcHook::EXTENSION_COUNT>&
        GetHookExtensions() const;
    const std::bitset<ProcHook::EXTENSION_COUNT>&
        GetHalExtensions() const;
    // ...
};
```

### 13.3.6 The Swapchain: Vulkan Meets Android Surfaces

`swapchain.cpp` is one of the most important files in the Vulkan loader. It implements
`VK_KHR_swapchain` by bridging Vulkan's presentation model with Android's
`ANativeWindow` / `BufferQueue` system.

Key operations:

**Surface transform translation** -- Android's native window transforms and Vulkan's
surface transforms are isomorphic but encoded differently:

```cpp
// frameworks/native/vulkan/libvulkan/swapchain.cpp, line 141
VkSurfaceTransformFlagBitsKHR TranslateNativeToVulkanTransform(
    int native) {
    switch (native) {
        case 0:
            return VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
        case NATIVE_WINDOW_TRANSFORM_FLIP_H:
            return VK_SURFACE_TRANSFORM_HORIZONTAL_MIRROR_BIT_KHR;
        case NATIVE_WINDOW_TRANSFORM_ROT_90:
            return VK_SURFACE_TRANSFORM_ROTATE_90_BIT_KHR;
        // ...
    }
}
```

**Color space support** -- The swapchain maps Vulkan color spaces to Android data
spaces:

```cpp
// frameworks/native/vulkan/libvulkan/swapchain.cpp, line 221
const static VkColorSpaceKHR
    colorSpaceSupportedByVkEXTSwapchainColorspace[] = {
    VK_COLOR_SPACE_DISPLAY_P3_NONLINEAR_EXT,
    VK_COLOR_SPACE_DISPLAY_P3_LINEAR_EXT,
    VK_COLOR_SPACE_DCI_P3_NONLINEAR_EXT,
    VK_COLOR_SPACE_BT709_LINEAR_EXT,
    VK_COLOR_SPACE_BT709_NONLINEAR_EXT,
    VK_COLOR_SPACE_BT2020_LINEAR_EXT,
    VK_COLOR_SPACE_HDR10_ST2084_EXT,
    // ...
};
```

**Presentation timing** -- The `TimingInfo` class (line 240) tracks per-frame timing
data for `VK_GOOGLE_display_timing` and the newer `VK_EXT_present_timing`:

```cpp
// frameworks/native/vulkan/libvulkan/swapchain.cpp, line 240
class TimingInfo {
public:
    TimingInfo(uint64_t presentId, uint64_t nativeFrameId,
               uint64_t desiredPresentTime,
               VkPresentStageFlagsEXT presentStageQueries)
        : vals_{(uint32_t)presentId, desiredPresentTime, 0, 0, 0},
          native_frame_id_(nativeFrameId),
          present_id_(presentId),
          present_stage_queries_(presentStageQueries) {}
    bool ready() const { /* check all timestamps resolved */ }
    void calculate(int64_t rdur) { /* compute actual timings */ }
};
```

```mermaid
graph LR
    A["VkSwapchainKHR"] --> B["ANativeWindow"]
    B --> C["BufferQueue"]
    C --> D["dequeueBuffer()"]
    D --> E["VkImage<br/>(backed by<br/>AHardwareBuffer)"]
    E --> F["App renders"]
    F --> G["queueBuffer()"]
    G --> H["SurfaceFlinger<br/>acquires buffer"]

    style A fill:#2196F3,color:#fff
    style C fill:#FF9800,color:#fff
    style H fill:#9C27B0,color:#fff
```

### 13.3.7 Vulkan Profiles

`frameworks/native/vulkan/vkprofiles/` defines Android Baseline Profiles (ABP) that
specify minimum Vulkan feature sets for Android API levels. These profiles are used by
CTS and by applications to query guaranteed capabilities.

### 13.3.8 The Null Driver

For testing and development, `frameworks/native/vulkan/nulldrv/` provides a null
Vulkan driver implementation. `null_driver.cpp` and `null_driver_gen.cpp` implement
the full Vulkan API surface but perform no actual GPU operations. This is invaluable
for:

- Running CTS tests on emulators without GPU support
- Testing the loader/layer infrastructure in isolation
- Verifying application Vulkan usage patterns

### 13.3.9 Code Generation

Much of the Vulkan loader is generated from the Vulkan specification XML. The files
`api_gen.cpp`, `driver_gen.cpp`, and `null_driver_gen.cpp` are auto-generated, providing:

- Dispatch tables for all Vulkan entry points
- ProcHook tables for extension-dependent functions
- Stub implementations for the null driver

### 13.3.10 The Dispatch Table Architecture

Vulkan uses a two-level dispatch table system:

```mermaid
graph TD
    A["vkCreateBuffer()"] --> B["Device Dispatch<br/>(api_gen.cpp)"]
    B --> C{"Layer<br/>present?"}
    C -->|Yes| D["Layer intercept"]
    D --> E["Driver Dispatch<br/>(driver_gen.cpp)"]
    C -->|No| E
    E --> F["Vendor ICD"]

    style B fill:#2196F3,color:#fff
    style D fill:#FF9800,color:#fff
    style F fill:#4CAF50,color:#fff
```

The instance dispatch table is indexed by `VkInstance` and contains function pointers
for instance-level commands. The device dispatch table is indexed by `VkDevice` and
contains device-level function pointers.

### 13.3.11 Extension Hook Points

The loader intercepts certain Vulkan functions that require Android-specific behavior.
These "proc hooks" are defined for extensions like:

| Extension | Hooked Functions | Android Behavior |
|-----------|-----------------|------------------|
| `VK_KHR_android_surface` | `vkCreateAndroidSurfaceKHR` | Wraps ANativeWindow |
| `VK_KHR_swapchain` | `vkCreateSwapchainKHR` | Maps to BufferQueue |
| `VK_GOOGLE_display_timing` | `vkGetPastPresentationTimingGOOGLE` | Queries frame stats |
| `VK_EXT_debug_report` | All debug callbacks | Routes to logcat |

### 13.3.12 Vulkan Instance Creation Flow

```mermaid
sequenceDiagram
    participant App as Application
    participant API as api.cpp
    participant Driver as driver.cpp
    participant HAL as Vendor HAL

    App->>API: vkCreateInstance()
    API->>API: OverrideLayerNames::Parse()
    Note over API: Inject implicit layers<br/>from debug.vulkan.layers

    API->>API: OverrideExtensionNames::Parse()
    Note over API: Add VK_EXT_debug_report if the process<br/>is debuggable and debug.vulkan.enable_callback<br/>is set

    API->>Driver: CreateInfoWrapper::Validate()
    Note over Driver: Sanitize API version<br/>Filter extensions<br/>Clean pNext chain

    Driver->>HAL: Hal::Get().Device()<br/>.EnumerateInstanceExtensionProperties()
    HAL-->>Driver: Available extensions

    Driver->>HAL: vkCreateInstance()
    HAL-->>Driver: VkInstance

    Driver->>Driver: Store instance dispatch table
    Driver-->>API: VkInstance
    API-->>App: VkInstance
```

### 13.3.13 Physical Device Enumeration

On the client side, HWUI's `VulkanManager` selects the physical device (the loader
merely forwards `vkEnumeratePhysicalDevices` to the HAL):

```cpp
// frameworks/base/libs/hwui/renderthread/VulkanManager.cpp, line 244
// (in VulkanManager::setupDevice)
uint32_t gpuCount;
if (mEnumeratePhysicalDevices(mInstance, &gpuCount, nullptr) || !gpuCount) {
    return vk_init_failed("Failed to enumerate physical devices (count)");
}
// Just returning the first physical device instead of getting the whole array.
// Since there should only be one device on android.
gpuCount = 1;
err = mEnumeratePhysicalDevices(mInstance, &gpuCount, &mPhysicalDevice);
```

Android typically has a single physical device (the mobile GPU). Multi-GPU
configurations are not common on mobile devices, so VulkanManager simply selects
the first available device. When `vulkan_default_and_fallback` is enabled and the
device exposes fewer than two graphics queues, `VulkanManager` creates a separate
upload `VkDevice` instead of failing initialization (`VulkanManager.cpp:300-306, 479-487`).

### 13.3.14 Queue Family Selection

VulkanManager selects queue families that support graphics operations. The queue
selection also considers the `VK_EXT_global_priority` extension for requesting
elevated GPU scheduling priority:

```cpp
// VulkanManager.cpp (sEnableExtensions)
VK_EXT_GLOBAL_PRIORITY_EXTENSION_NAME,
VK_EXT_GLOBAL_PRIORITY_QUERY_EXTENSION_NAME,
VK_KHR_GLOBAL_PRIORITY_EXTENSION_NAME,
```

This allows HWUI's rendering queue to have higher priority than background
compute workloads.

---

## 13.4 ANGLE

### 13.4.1 GL-on-Vulkan Translation

ANGLE (Almost Native Graphics Layer Engine) is Google's implementation of OpenGL ES
on top of Vulkan. In AOSP, it lives at `external/angle/` and serves as an alternative
GLES driver that translates OpenGL ES calls into Vulkan commands.

```mermaid
graph TD
    A["App GLES Calls"] --> B["libEGL_angle.so"]
    B --> C["ANGLE EGL<br/>Implementation"]
    C --> D["ANGLE GLES<br/>→ Vulkan Translator"]
    D --> E["Vulkan Commands"]
    E --> F["Vendor Vulkan<br/>Driver"]
    F --> G["GPU"]

    style B fill:#4CAF50,color:#fff
    style D fill:#FF9800,color:#fff
    style F fill:#2196F3,color:#fff
```

### 13.4.2 When ANGLE Is Used

ANGLE is selected through the EGL loader integration. The `egl_platform_entries.cpp`
file includes `EGL/eglext_angle.h` (line 44), indicating ANGLE-specific extension
support. The selection happens based on:

1. Per-app opt-in via the ANGLE preference UI in developer settings
2. System-wide ANGLE enablement via the `persist.graphics.egl` property (takes
   precedence) or `ro.hardware.egl` set to `angle`
3. Game driver selection through `GraphicsEnv`

### 13.4.3 Benefits of ANGLE

- **Driver consistency**: Same GLES behavior across different GPU vendors
- **Bug isolation**: GLES bugs can be fixed in ANGLE without vendor driver updates
- **Feature emulation**: ANGLE can emulate GLES extensions using Vulkan features
- **Updatability**: ANGLE can be updated via Google Play system updates

### 13.4.4 ANGLE Architecture

ANGLE translates both API commands and shaders:

- GLES state tracking in the "front-end"
- Vulkan command buffer recording in the "back-end"
- ANGLE's own SPIR-V code generator (`src/compiler/translator/spirv/`) compiles
  ESSL shaders to SPIR-V for the Vulkan backend
- Efficient resource management (texture, buffer, render pass)

---

## 13.5 Skia

### 13.5.1 Skia's Role in Android

Skia (`external/skia/`) is the 2D graphics library that powers nearly all rendering
in Android. It provides:

- Path rendering (curves, fills, strokes)
- Text layout and rasterization
- Image decoding and sampling
- GPU-accelerated rendering via its "Ganesh" backend
- Color management (wide gamut, HDR)

```mermaid
graph TD
    subgraph "Skia Architecture"
        A["SkCanvas<br/>(API Surface)"]
        B["SkPaint / SkPath<br/>(Primitives)"]
        C["SkSL<br/>(Shader Language)"]

        subgraph "GPU Backends"
            D["Ganesh<br/>(Production)"]
            E["Graphite<br/>(Next-gen)"]
        end

        subgraph "Ganesh Sub-backends"
            F["GL Backend"]
            G["Vulkan Backend"]
            H["Metal Backend"]
        end

        A --> D
        A --> E
        D --> F
        D --> G
        D --> H
        B --> A
        C --> D
    end

    style D fill:#FF9800,color:#fff
    style E fill:#9C27B0,color:#fff
```

### 13.5.2 Core API (`include/core/`)

Skia's public API is defined in `external/skia/include/core/`. Key classes:

- **`SkCanvas`**: The drawing surface. All draw commands go through this.
- **`SkPaint`**: Describes how to draw (color, style, blend mode, shader, etc.)
- **`SkPath`**: Geometric path data (moves, lines, curves, arcs)
- **`SkImage`**: Immutable image data (can be GPU-backed)
- **`SkSurface`**: A writable drawing target (wraps a canvas)
- **`SkShader`**: Per-pixel color generation (gradients, images, custom)
- **`SkColorSpace`**: ICC profile-based color management
- **`SkMatrix` / `SkM44`**: 2D and 3D transformation matrices

### 13.5.3 Ganesh GPU Backend (`src/gpu/ganesh/`)

Ganesh is Skia's current production GPU backend. It translates `SkCanvas` draw calls
into GPU commands using either OpenGL or Vulkan. Key concepts:

**GrDirectContext**: The GPU context that owns all GPU resources.

```cpp
// Used by RenderThread to create the Skia GPU context
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 252
sk_sp<GrDirectContext> grContext(
    GrDirectContexts::MakeGL(std::move(glInterface), options));
```

**GrContextOptions**: Configuration for the GPU context, set by HWUI in
`RenderThread.cpp` (line 278):

```cpp
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 278
void RenderThread::initGrContextOptions(GrContextOptions& options) {
    options.fPreferExternalImagesOverES3 = true;
    options.fDisableDistanceFieldPaths = true;
    if (android::base::GetBoolProperty(
            PROPERTY_REDUCE_OPS_TASK_SPLITTING, true)) {
        options.fReduceOpsTaskSplitting = GrContextOptions::Enable::kYes;
    } else {
        options.fReduceOpsTaskSplitting = GrContextOptions::Enable::kNo;
    }
}
```

**Render passes (OpsTask)**: Ganesh batches draw calls into render passes and
reorders them to minimize state changes and render target switches. The
`fReduceOpsTaskSplitting` option controls how aggressively Ganesh merges render
passes.

### 13.5.4 Graphite: The Next-Generation Backend

Graphite (`src/gpu/graphite/`) is Skia's next-generation GPU backend, designed to
take better advantage of modern explicit APIs (Vulkan, Metal, D3D12). Key differences
from Ganesh:

| Aspect | Ganesh | Graphite |
|--------|--------|----------|
| Recording | Immediate | Deferred |
| Thread model | Single-threaded GPU work | Multi-threaded recording |
| Command buffers | Implicit | Explicit |
| Pipeline state | Lazy | Pre-compiled |
| Resource management | GC-based | Explicit ownership |

Graphite is not yet the default for Android HWUI but is under active development.

### 13.5.5 SkSL: Skia's Shading Language

SkSL is Skia's custom shading language that compiles to GLSL, SPIR-V, or MSL
depending on the backend. It powers:

- Runtime shader effects (`SkRuntimeEffect`)
- Custom blend modes
- Color filters and image filters
- The `SkSL::Compiler` translates SkSL into the target GPU shading language

### 13.5.6 Codecs and Image Decoding

Skia includes codecs for PNG, JPEG, WebP, GIF, BMP, ICO, and WBMP. These are used
by `BitmapFactory` (via HWUI's JNI layer) to decode images. The codec system is
in `src/codec/` and integrates with Android's `ImageDecoder` API. Skia also provides
Rust-backed PNG decoding and encoding (`SkPngRustDecoder` and `SkPngRustEncoder`),
which HWUI wires behind `enable_rust_png` (Section 13.46.3).

### 13.5.7 Text Rendering

Skia handles glyph rasterization using:

- **FreeType**: Outline and bitmap glyph rendering
- **GPU glyph atlas**: Ganesh maintains a texture atlas for cached glyphs, with
  the atlas size configured by HWUI's `CacheManager` (see Section 13.7.7)

Complex text shaping is a separate step from rasterization. On Android, minikin
does the shaping and uses HarfBuzz. Skia only rasterizes the glyphs that shaping
selects.

### 13.5.8 SIMD Optimizations

Skia uses SIMD instructions extensively for CPU-side operations:

- **NEON** (ARM): Used for blending, color conversion, image sampling
- **SSE/AVX** (x86): Used for the same operations on x86 devices
- Code paths are selected at compile time based on target architecture
- Located primarily in `src/opts/`

### 13.5.9 Skia's Recording and Playback Model

Skia supports both immediate-mode rendering (draw directly to GPU) and recording
mode (record to `SkPicture` for later playback). HWUI uses the recording model:

```mermaid
graph TD
    A["SkPictureRecorder"] --> B["beginRecording()"]
    B --> C["SkCanvas*<br/>(recording canvas)"]
    C --> D["draw commands<br/>(drawRect, drawPath, ...)"]
    D --> E["finishRecordingAsPicture()"]
    E --> F["sk_sp&lt;SkPicture&gt;"]

    G["Playback"] --> H["canvas->drawPicture(picture)"]
    H --> I["Replays all recorded<br/>commands on target canvas"]

    style A fill:#4CAF50,color:#fff
    style F fill:#2196F3,color:#fff
```

The recording approach enables:

- Deferred rendering (record on UI thread, render on RenderThread)
- Display list caching (re-render without re-recording)
- Serialization (save/load for debugging with SKP files)

### 13.5.10 GPU Resource Management in Ganesh

Ganesh manages GPU resources through a resource cache:

```mermaid
graph TD
    A["SkImage (CPU data)"] -->|"makeTextureImage()"| B["GrTexture<br/>(GPU texture)"]
    B --> C["GrResourceCache"]
    C --> D{"Referenced?"}
    D -->|Yes| E["Keep alive"]
    D -->|No| F{"Budget<br/>exceeded?"}
    F -->|Yes| G["Purge (LRU)"]
    F -->|No| H["Keep cached"]

    style C fill:#FF9800,color:#fff
```

The resource cache budget is set by HWUI's CacheManager:

```cpp
// CacheManager.cpp, line 87
mGrContext->setResourceCacheLimit(mMaxResourceBytes);
```

Resources are classified as:

- **Scratch resources**: Can be reused for any purpose (render targets, vertex buffers)
- **Unique resources**: Tied to specific content (textures, shader programs)

### 13.5.11 Skia's Path Rendering

Path rendering is one of Skia's most complex subsystems. For GPU rendering, paths
are tessellated into triangles:

```mermaid
graph LR
    A["SkPath<br/>(moveTo, lineTo,<br/>cubicTo, close)"] --> B["Tessellator"]
    B --> C["Triangle mesh"]
    C --> D["Vertex buffer"]
    D --> E["GPU draw call"]

    style A fill:#4CAF50,color:#fff
    style E fill:#2196F3,color:#fff
```

Ganesh uses several strategies depending on path complexity:

- **Simple convex paths**: Direct tessellation
- **Complex paths**: Stencil-then-cover algorithm
- **Small paths**: Rasterized to a mask texture
- **Distance field paths**: SDF-based rendering for resolution-independent paths

HWUI disables distance field paths:
```cpp
// RenderThread.cpp, line 280 (inside initGrContextOptions)
options.fDisableDistanceFieldPaths = true;
```

### 13.5.12 SkSurface and Rendering Targets

`SkSurface` represents a drawing destination. In HWUI, surfaces wrap GPU rendering
targets:

**For SkiaGL**: The surface wraps the EGL default framebuffer (FBO 0):
```cpp
// SkiaOpenGLPipeline.cpp
surface = SkSurfaces::WrapBackendRenderTarget(
    mRenderThread.getGrContext(), backendRT,
    getSurfaceOrigin(), colorType,
    mSurfaceColorSpace, &props);
```

**For SkiaVulkan**: The surface wraps a Vulkan swapchain image:
```cpp
// SkiaVulkanPipeline.cpp
backBuffer = mVkSurface->getCurrentSkSurface();
```

**For offscreen layers**: Surfaces are created as GPU render targets:
```cpp
// SkiaGpuPipeline.cpp
node->setLayerSurface(SkSurfaces::RenderTarget(
    mRenderThread.getGrContext(),
    skgpu::Budgeted::kYes, info, 0,
    this->getSurfaceOrigin(), &props));
```

### 13.5.13 Text Atlas Management

Skia maintains GPU texture atlases for cached glyph images. The atlas configuration
in HWUI:

```cpp
// CacheManager.cpp
contextOptions->fGlyphCacheTextureMaximumBytes =
    mMaxGpuFontAtlasBytes;
```

The atlas size is derived from the maximum surface area:
```
mMaxGpuFontAtlasBytes = nextPowerOfTwo(mMaxSurfaceArea)
```

`mMaxSurfaceArea` starts as the screen area scaled by the memory policy's
`initialMaxSurfaceAreaScale` (1.0 by default). It grows at runtime if a larger
frame is rendered. For a 1080x2400 display under the default policy:
`nextPowerOfTwo(2592000) = 4194304` (4 MB per atlas)

Multiple atlases may be allocated:

- A8 atlas for grayscale glyphs
- ARGB atlas for color emoji
- Distance field atlas for small text (if enabled)

---

## 13.6 HWUI

### 13.6.1 HWUI's Purpose

HWUI (Hardware UI) is the native rendering library that bridges Android's Java View
system with the GPU. It lives in `frameworks/base/libs/hwui/` and contains over 500
files spanning canvas recording, display list management, render node properties,
animation, and GPU pipeline integration.

```mermaid
graph TD
    subgraph "HWUI Architecture"
        A["Java View System"]
        B["Canvas.h<br/>(Recording API)"]
        C["SkiaRecordingCanvas<br/>(wraps RecordingCanvas)"]
        D["SkiaDisplayList"]
        E["RenderNode"]
        F["RenderProperties"]
        G["RenderThread"]
        H["SkiaPipeline<br/>(GL or Vulkan)"]
        I["Skia (Ganesh)"]
    end

    A --> B
    B --> C
    C --> D
    D --> E
    E --> F
    E --> G
    G --> H
    H --> I

    style A fill:#4CAF50,color:#fff
    style G fill:#2196F3,color:#fff
    style I fill:#FF9800,color:#fff
```

### 13.6.2 The `Canvas` Interface

The abstract `Canvas` class in `hwui/Canvas.h` defines the full drawing API that
Java `android.graphics.Canvas` maps to. It includes:

**Recording API** (used by the View system):

```cpp
// frameworks/base/libs/hwui/hwui/Canvas.h, line 96
static WARN_UNUSED_RESULT Canvas* create_recording_canvas(
    int width, int height,
    uirenderer::RenderNode* renderNode = nullptr);
```

```cpp
// frameworks/base/libs/hwui/hwui/Canvas.h, line 129
virtual void resetRecording(int width, int height,
    uirenderer::RenderNode* renderNode = nullptr) = 0;
virtual void finishRecording(
    uirenderer::RenderNode* destination) = 0;
```

**Drawing primitives** -- over 30 virtual drawing methods covering:

```cpp
// frameworks/base/libs/hwui/hwui/Canvas.h (selection)
virtual void drawColor(int color, SkBlendMode mode) = 0;
virtual void drawRect(float l, float t, float r, float b,
                      const Paint& paint) = 0;
virtual void drawRoundRect(float l, float t, float r, float b,
                           float rx, float ry, const Paint& paint) = 0;
virtual void drawCircle(float x, float y, float radius,
                        const Paint& paint) = 0;
virtual void drawPath(const SkPath& path, const Paint& paint) = 0;
virtual void drawBitmap(Bitmap& bitmap, float left, float top,
                        const Paint* paint) = 0;
virtual void drawRenderNode(
    uirenderer::RenderNode* renderNode) = 0;
```

**View system operations** (not exposed in public API):

```cpp
virtual void enableZ(bool enableZ) = 0;
virtual void drawLayer(
    uirenderer::DeferredLayerUpdater* layerHandle) = 0;
virtual void drawWebViewFunctor(int /*functor*/) {
    LOG_ALWAYS_FATAL("Not supported");
}
virtual void punchHole(const SkRRect& rect, float alpha) = 0;
```

### 13.6.3 Canvas Op Types

HWUI also carries an experimental typed op-buffer display-list format. This is the
`CanvasOpBuffer` path described in 13.6.8, not the active recording pipeline.
`CanvasOpTypes.h` enumerates its operation set:

```cpp
// frameworks/base/libs/hwui/canvas/CanvasOpTypes.h, line 23
enum class CanvasOpType : int8_t {
    // State ops
    Save, SaveLayer, SaveBehind, Restore, BeginZ, EndZ,

    // Clip ops
    ClipRect, ClipPath,

    // Drawing ops
    DrawColor, DrawRect, DrawRegion, DrawRoundRect,
    DrawRoundRectProperty, DrawDoubleRoundRect,
    DrawCircleProperty, DrawRippleDrawable, DrawCircle,
    DrawOval, DrawArc, DrawPaint, DrawPoint, DrawPoints,
    DrawPath, DrawLine, DrawLines, DrawVertices,
    DrawImage, DrawImageRect, DrawImageLattice,
    DrawPicture, DrawLayer, DrawRenderNode,

    COUNT
};
```

### 13.6.4 RenderNode: The View Tree Mirror

`RenderNode` (`RenderNode.h`) is the native counterpart of a Java `View`.
Each `View` in the UI hierarchy has a corresponding `RenderNode` that stores:

1. **RenderProperties** -- visual properties (position, transform, alpha, clip, etc.)
2. **DisplayList** -- recorded drawing commands
3. **AnimatorManager** -- active property animations

```cpp
// frameworks/base/libs/hwui/RenderNode.h, line 79
class RenderNode : public VirtualLightRefBase {
public:
    enum DirtyPropertyMask {
        GENERIC       = 1 << 1,
        TRANSLATION_X = 1 << 2,
        TRANSLATION_Y = 1 << 3,
        TRANSLATION_Z = 1 << 4,
        SCALE_X       = 1 << 5,
        SCALE_Y       = 1 << 6,
        ROTATION      = 1 << 7,
        ROTATION_X    = 1 << 8,
        ROTATION_Y    = 1 << 9,
        X             = 1 << 10,
        Y             = 1 << 11,
        Z             = 1 << 12,
        ALPHA         = 1 << 13,
        DISPLAY_LIST  = 1 << 14,
    };
    // ...
};
```

The `DirtyPropertyMask` enum enables fine-grained dirty tracking. When a View property
changes (e.g., `setTranslationX()`), only the corresponding bit is set. This avoids
unnecessary work during the sync phase.

### 13.6.5 Double-Buffered Properties

RenderNode uses a double-buffering scheme for thread safety. Properties are set by
the UI thread on the "staging" copy, then synced to the "render" copy on the
RenderThread:

```cpp
// frameworks/base/libs/hwui/RenderNode.h, line 144
const RenderProperties& properties() const { return mProperties; }
RenderProperties& animatorProperties() { return mProperties; }
const RenderProperties& stagingProperties() { return mStagingProperties; }
RenderProperties& mutateStagingProperties() { return mStagingProperties; }
```

This pattern allows the UI thread and RenderThread to work concurrently without locks
on the property data.

### 13.6.6 RenderProperties: The Full Property Set

`RenderProperties.h` contains the complete set of visual properties for
a RenderNode:

```cpp
// frameworks/base/libs/hwui/RenderProperties.h, line 574
struct PrimitiveFields {
    int mLeft = 0, mTop = 0, mRight = 0, mBottom = 0;
    int mWidth = 0, mHeight = 0;
    int mClippingFlags = CLIP_TO_BOUNDS;
    SkColor mSpotShadowColor = SK_ColorBLACK;
    SkColor mAmbientShadowColor = SK_ColorBLACK;
    float mAlpha = 1;
    float mTranslationX = 0, mTranslationY = 0, mTranslationZ = 0;
    float mElevation = 0;
    float mRotation = 0, mRotationX = 0, mRotationY = 0;
    float mScaleX = 1, mScaleY = 1;
    float mPivotX = 0, mPivotY = 0;
    bool mHasOverlappingRendering = false;
    bool mPivotExplicitlySet = false;
    bool mMatrixOrPivotDirty = false;
    bool mProjectBackwards = false;
    bool mProjectionReceiver = false;
    bool mAllowForceDark = true;
    bool mClipMayBeComplex = false;
    Rect mClipBounds;
    Outline mOutline;
    RevealClip mRevealClip;
} mPrimitiveFields;
```

### 13.6.7 LayerProperties and Layer Promotion

A RenderNode can be "promoted" to an offscreen layer for composition. This happens
when:

- The node has a non-opaque alpha with overlapping rendering
- An `SkImageFilter` is applied (blur, color matrix, etc.)
- A stretch effect is active
- WebView functors require a layer for clipping

```cpp
// frameworks/base/libs/hwui/RenderProperties.h, line 552
bool promotedToLayer() const {
    return mLayerProperties.mType == LayerType::None &&
           fitsOnLayer() &&
           (mComputedFields.mNeedLayerForFunctors ||
            mLayerProperties.mImageFilter != nullptr ||
            mLayerProperties.getStretchEffect().requiresLayer() ||
            (!MathUtils::isZero(mPrimitiveFields.mAlpha) &&
             mPrimitiveFields.mAlpha < 1 &&
             mPrimitiveFields.mHasOverlappingRendering));
}
```

### 13.6.8 DisplayList: The Recorded Command Stream

`DisplayList.h` defines the container for recorded canvas operations. AOSP currently
uses `SkiaDisplayListWrapper` as the active implementation:

```cpp
// frameworks/base/libs/hwui/DisplayList.h, line 337
using DisplayList = SkiaDisplayListWrapper;
```

The `SkiaDisplayListWrapper` wraps a `skiapipeline::SkiaDisplayList`, which stores:

- An `SkPicture`-like recording of Skia draw calls
- References to child `RenderNode`s
- References to `AnimatedImageDrawable`s
- WebView functor handles
- Vector drawable references

There is also a `MultiDisplayList` variant (line 173) that supports both the Skia
recording and a new `CanvasOpBuffer` format. This shows that the display list
system is being modernized.

### 13.6.9 The Skia Display List Pipeline

```mermaid
graph TD
    A["View.draw(Canvas)"] --> B["SkiaRecordingCanvas"]
    B --> C["RecordingCanvas<br/>(DisplayListData)"]
    C --> D["SkiaDisplayList"]
    D --> E["Child RenderNodes"]
    D --> F["SkDrawable references"]
    D --> G["WebView Functors"]

    H["RenderThread sync"] --> D
    H --> I["SkiaGpuPipeline.renderFrame()"]
    I --> J["RenderNodeDrawable.draw()"]
    J --> K["Replay DisplayListData"]
    J --> L["Recurse into children"]

    style B fill:#4CAF50,color:#fff
    style I fill:#2196F3,color:#fff
```

---

## 13.7 RenderThread

### 13.7.1 The Dedicated Render Thread

The RenderThread is a singleton thread that handles all GPU rendering for an
application. It is created once per process and manages the GPU context (GL or Vulkan),
frame timing, and all rendering operations.

```cpp
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 177
RenderThread& RenderThread::getInstance() {
    [[clang::no_destroy]] static sp<RenderThread> sInstance = []() {
        sp<RenderThread> thread = sp<RenderThread>::make();
        thread->start("RenderThread");
        return thread;
    }();
    gHasRenderThreadInstance = true;
    return *sInstance;
}
```

### 13.7.2 Initialization

When the RenderThread starts, it initializes several subsystems in
`initThreadLocals()` (line 224):

```cpp
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 224
void RenderThread::initThreadLocals() {
    setupFrameInterval();
    initializeChoreographer();
    mEglManager = new EglManager();
    mRenderState = new RenderState(*this);
    mVkManager = VulkanManager::getInstance();
    mCacheManager = new CacheManager(*this);
}
```

The thread runs at `PRIORITY_DISPLAY` priority and integrates directly
with the Choreographer for VSYNC timing.

### 13.7.3 The Thread Loop

The main loop in `threadLoop()` (line 420) follows a classic work-queue pattern:

```cpp
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 420
bool RenderThread::threadLoop() {
    setpriority(PRIO_PROCESS, 0, PRIORITY_DISPLAY);
    Looper::setForThread(mLooper);
    if (gOnStartHook) {
        gOnStartHook("RenderThread");
    }
    initThreadLocals();

    while (true) {
        waitForWork();
        processQueue();
        // Handle VSYNC frame callbacks
        if (mPendingRegistrationFrameCallbacks.size() &&
            !mFrameCallbackTaskPending) {
            mVsyncSource->drainPendingEvents();
            mFrameCallbacks.insert(
                mPendingRegistrationFrameCallbacks.begin(),
                mPendingRegistrationFrameCallbacks.end());
            mPendingRegistrationFrameCallbacks.clear();
            requestVsync();
        }
        mCacheManager->onThreadIdle();
    }
    return false;
}
```

### 13.7.4 VSYNC Integration

The RenderThread listens for VSYNC signals via `AChoreographer`:

```cpp
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 123
class ChoreographerSource : public VsyncSource {
public:
    virtual void requestNextVsync() override {
        AChoreographer_postVsyncCallback(
            mRenderThread->mChoreographer,
            RenderThread::extendedFrameCallback,
            mRenderThread);
    }
};
```

The VSYNC callback delivers timing data including the vsync ID, frame deadline,
and frame interval:

```cpp
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 61
void RenderThread::extendedFrameCallback(
    const AChoreographerFrameCallbackData* cbData, void* data) {
    // ...
    AVsyncId vsyncId = AChoreographerFrameCallbackData_getFrameTimelineVsyncId(
        cbData, preferredFrameTimelineIndex);
    int64_t frameDeadline =
        AChoreographerFrameCallbackData_getFrameTimelineDeadlineNanos(
            cbData, preferredFrameTimelineIndex);
    int64_t frameTimeNanos =
        AChoreographerFrameCallbackData_getFrameTimeNanos(cbData);
    int64_t frameInterval =
        AChoreographer_getFrameInterval(rt->mChoreographer);
    rt->frameCallback(vsyncId, frameDeadline, frameTimeNanos,
                      frameInterval);
}
```

### 13.7.5 EglManager

`EglManager.cpp` manages the EGL context for the SkiaGL pipeline. Key
operations:

**Initialization** (line 109):

```cpp
// frameworks/base/libs/hwui/renderthread/EglManager.cpp, line 109
void EglManager::initialize() {
    if (hasEglContext()) return;
    ATRACE_NAME("Creating EGLContext");
    mEglDisplay = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint major, minor;
    eglInitialize(mEglDisplay, &major, &minor);
    initExtensions();
    loadConfigs();
    createContext();
    createPBufferSurface();
    makeCurrent(mPBufferSurface, nullptr, true);
    // ...
}
```

**Config selection** -- The EglManager holds four configurations for different pixel
formats. Three are loaded up front in `loadConfigs()`. The A8 config is created
lazily on the first `ColorMode::A8` surface inside `createSurface()`:

| Config | Pixel Format | Use Case |
|--------|-------------|----------|
| `mEglConfig` | RGBA8888 | Default rendering |
| `mEglConfigF16` | RGBA_F16 | Wide color gamut / HDR |
| `mEglConfig1010102` | RGB10_A2 | 10-bit color |
| `mEglConfigA8` | R8 | Alpha-only (masks) |

**Color space handling** -- `createSurface()` (line 396) maps Android `ColorMode` to
EGL color space attributes:

```cpp
// frameworks/base/libs/hwui/renderthread/EglManager.cpp, line 466
switch (colorMode) {
    case ColorMode::Default:
        attribs[1] = EGL_GL_COLORSPACE_LINEAR_KHR;
        break;
    case ColorMode::Hdr:
        attribs[1] = EGL_GL_COLORSPACE_SCRGB_EXT;
        break;
    case ColorMode::WideColorGamut:
        attribs[1] = EGL_GL_COLORSPACE_DISPLAY_P3_PASSTHROUGH_EXT;
        break;
}
```

**Fence synchronization** -- `fenceWait()` (line 689) implements GPU-side fence waits
using `EGL_KHR_wait_sync`:

```cpp
// frameworks/base/libs/hwui/renderthread/EglManager.cpp, line 689
status_t EglManager::fenceWait(int fence) {
    if (EglExtensions.waitSync && EglExtensions.nativeFenceSync) {
        int fenceFd = ::dup(fence);
        EGLint attribs[] = {
            EGL_SYNC_NATIVE_FENCE_FD_ANDROID, fenceFd, EGL_NONE
        };
        EGLSyncKHR sync = eglCreateSyncKHR(mEglDisplay,
            EGL_SYNC_NATIVE_FENCE_ANDROID, attribs);
        eglWaitSyncKHR(mEglDisplay, sync, 0);
        eglDestroySyncKHR(mEglDisplay, sync);
    } else {
        // Block CPU on the fence.
        status_t err = waitForeverOnFence(fence, "EglManager::fenceWait");
        // ...
    }
    return OK;
}
```

The CPU fallback goes through the static helper `waitForeverOnFence()`, which
first tries `sync_wait()` with a 3-second warning timeout and only then blocks
indefinitely with `sync_wait(fence, -1)`.

### 13.7.6 VulkanManager

`VulkanManager.cpp` is the Vulkan counterpart to EglManager. It is a singleton
shared across threads (the RenderThread and the HardwareBitmapUploader thread):

```cpp
// frameworks/base/libs/hwui/renderthread/VulkanManager.cpp, line 87
sp<VulkanManager> VulkanManager::getInstance() {
    std::lock_guard _lock{sLock};
    sp<VulkanManager> vulkanManager = sWeakInstance.promote();
    if (!vulkanManager.get()) {
        vulkanManager = new VulkanManager();
        sWeakInstance = vulkanManager;
    }
    return vulkanManager;
}
```

The VulkanManager opts in to 16 Vulkan extensions (line 51). The array is declared
with spare capacity of 26. Skia itself adds the extensions that it needs implicitly:

```cpp
// frameworks/base/libs/hwui/renderthread/VulkanManager.cpp, line 51
static std::array<std::string_view, 26> sEnableExtensions{
    VK_KHR_EXTERNAL_MEMORY_CAPABILITIES_EXTENSION_NAME,
    VK_KHR_EXTERNAL_MEMORY_EXTENSION_NAME,
    VK_KHR_SURFACE_EXTENSION_NAME,
    VK_KHR_SWAPCHAIN_EXTENSION_NAME,
    VK_KHR_IMAGE_FORMAT_LIST_EXTENSION_NAME,
    VK_EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME,
    VK_ANDROID_EXTERNAL_MEMORY_ANDROID_HARDWARE_BUFFER_EXTENSION_NAME,
    VK_EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME,
    VK_KHR_EXTERNAL_SEMAPHORE_FD_EXTENSION_NAME,
    VK_KHR_ANDROID_SURFACE_EXTENSION_NAME,
    VK_EXT_GLOBAL_PRIORITY_EXTENSION_NAME,
    VK_EXT_GLOBAL_PRIORITY_QUERY_EXTENSION_NAME,
    VK_KHR_GLOBAL_PRIORITY_EXTENSION_NAME,
    VK_EXT_DEVICE_FAULT_EXTENSION_NAME,
    VK_EXT_FRAME_BOUNDARY_EXTENSION_NAME,
    VK_ANDROID_FRAME_BOUNDARY_EXTENSION_NAME,
};
```

**Device setup** (line 127) follows the standard Vulkan initialization pattern: enumerate
physical devices, select extensions, create a logical device:

```cpp
// frameworks/base/libs/hwui/renderthread/VulkanManager.cpp, line 127
void VulkanManager::setupDevice() {
    constexpr VkApplicationInfo app_info = {
        VK_STRUCTURE_TYPE_APPLICATION_INFO,
        nullptr,
        "android framework",  // pApplicationName
        0,
        "android framework",  // pEngineName
        0,
        mAPIVersion,
    };
    // Enumerate instance extensions, create instance,
    // enumerate physical devices, create logical device...
}
```

### 13.7.7 CacheManager

`CacheManager.cpp` manages GPU memory budgets for the Skia GrDirectContext.
It implements memory pressure responses at multiple levels:

```cpp
// frameworks/base/libs/hwui/renderthread/CacheManager.cpp, line 122
void CacheManager::trimMemory(TrimLevel mode) {
    if (!mGrContext) return;
    mGrContext->flushAndSubmit(GrSyncCpu::kYes);

    if (mode >= TrimLevel::BACKGROUND) {
        mGrContext->freeGpuResources();
        SkGraphics::PurgeAllCaches();
        mRenderThread.destroyRenderingContext();
    } else if (mode == TrimLevel::UI_HIDDEN) {
        mGrContext->setResourceCacheLimit(mBackgroundResourceBytes);
        SkGraphics::SetFontCacheLimit(mBackgroundCpuFontCacheBytes);
        mGrContext->purgeUnlockedResources(
            toSkiaEnum(mMemoryPolicy.purgeScratchOnly));
        mGrContext->setResourceCacheLimit(mMaxResourceBytes);
        SkGraphics::SetFontCacheLimit(mMaxCpuFontCacheBytes);
    }
}
```

**Cache sizing**: The cache limits are derived from the screen resolution:

```cpp
// frameworks/base/libs/hwui/renderthread/CacheManager.cpp, line 45
CacheManager::CacheManager(RenderThread& thread)
    : mRenderThread(thread), mMemoryPolicy(loadMemoryPolicy()) {
    mMaxSurfaceArea = static_cast<size_t>(
        (DeviceInfo::getWidth() * DeviceInfo::getHeight()) *
        mMemoryPolicy.initialMaxSurfaceAreaScale);
    setupCacheLimits();
}
```

```cpp
// line 62
void CacheManager::setupCacheLimits() {
    mMaxResourceBytes = mMaxSurfaceArea *
        mMemoryPolicy.surfaceSizeMultiplier;
    mBackgroundResourceBytes = mMaxResourceBytes *
        mMemoryPolicy.backgroundRetentionPercent;
    mMaxGpuFontAtlasBytes = nextPowerOfTwo(mMaxSurfaceArea);
    mMaxCpuFontCacheBytes = std::max(
        mMaxGpuFontAtlasBytes * 4,
        SkGraphics::GetFontCacheLimit());
}
```

**Deferred cleanup**: On every idle tick, the CacheManager performs incremental resource
cleanup:

```cpp
// CacheManager.cpp, line 299
void CacheManager::onThreadIdle() {
    if (!mGrContext || mFrameCompletions.size() == 0) return;
    const nsecs_t now = systemTime(CLOCK_MONOTONIC);
    if ((now - mLastDeferredCleanup) > 25_ms) {
        mLastDeferredCleanup = now;
        // ...
        mGrContext->performDeferredCleanup(
            std::chrono::milliseconds(cleanupMillis),
            toSkiaEnum(mMemoryPolicy.purgeScratchOnly));
    }
}
```

### 13.7.8 GPU Context Lifecycle

```mermaid
stateDiagram-v2
    [*] --> NoContext
    NoContext --> GLContext : requireGlContext
    NoContext --> VkContext : requireVkContext
    GLContext --> NoContext : destroyRenderingContext
    VkContext --> NoContext : destroyRenderingContext
    GLContext --> GLContext : frame rendering
    VkContext --> VkContext : frame rendering

    note right of GLContext
        EglManager.initialize()
        GrDirectContexts::MakeGL
    end note

    note right of VkContext
        VulkanManager.initialize()
        VulkanManager.createContext()
    end note
```

The RenderThread lazily creates the GPU context on first use:

```cpp
// frameworks/base/libs/hwui/renderthread/RenderThread.cpp, line 235
void RenderThread::requireGlContext() {
    if (mEglManager->hasEglContext()) return;
    mEglManager->initialize();
    sk_sp<const GrGLInterface> glInterface = GrGLMakeNativeInterface();
    GrContextOptions options;
    initGrContextOptions(options);
    cacheManager().configureContext(&options, glesVersion, size);
    sk_sp<GrDirectContext> grContext(
        GrDirectContexts::MakeGL(std::move(glInterface), options));
    setGrContext(grContext);
}

void RenderThread::requireVkContext() {
    if (vulkanManager().hasVkContext() && mGrContext) return;
    mVkManager->initialize();
    GrContextOptions options;
    initGrContextOptions(options);
    cacheManager().configureContext(&options, &vkDriverVersion,
                                   sizeof(vkDriverVersion));
    sk_sp<GrDirectContext> grContext =
        mVkManager->createContext(options);
    setGrContext(grContext);
}
```

---

## 13.8 End-to-End Frame Pipeline

### 13.8.1 The Complete Frame Journey

This section traces a single frame from `View.invalidate()` to photons leaving the
display, referencing exact source files and line numbers.

```mermaid
sequenceDiagram
    participant App as App (UI Thread)
    participant VRI as ViewRootImpl
    participant RC as RecordingCanvas
    participant RN as RenderNode
    participant RP as RenderProxy
    participant DFT as DrawFrameTask
    participant RT as RenderThread
    participant CC as CanvasContext
    participant SP as SkiaPipeline
    participant Skia as Skia (Ganesh)
    participant GPU as GPU
    participant BQ as BufferQueue
    participant SF as SurfaceFlinger
    participant HWC as HWC

    App->>VRI: View.invalidate()
    Note over VRI: Schedules traversal<br/>for next VSYNC

    VRI->>VRI: Choreographer callback
    VRI->>VRI: performTraversals()
    VRI->>VRI: performDraw()

    VRI->>RC: Canvas canvas = node.beginRecording()
    App->>RC: canvas.drawRect(), drawText(), ...
    RC->>RC: Record into SkiaDisplayList
    VRI->>RN: node.endRecording()
    Note over RN: Staging DisplayList set

    VRI->>RP: RenderProxy.syncAndDrawFrame()
    RP->>DFT: drawFrame()
    DFT->>RT: postAndWait() [queue task]
    Note over App: UI thread BLOCKS

    RT->>DFT: run()
    DFT->>CC: syncFrameState(info)
    CC->>RN: prepareTree(info)
    Note over RN: Sync staging → render<br/>properties & display lists

    DFT-->>App: unblockUiThread()
    Note over App: UI thread UNBLOCKED

    CC->>SP: draw(solelyTextureViewUpdates)
    SP->>SP: getFrame() [dequeue buffer]
    SP->>SP: renderFrame()
    SP->>Skia: SkCanvas operations
    Skia->>GPU: GL/VK draw commands
    SP->>SP: FlushAndSubmit()
    SP->>SP: swapBuffers()
    SP->>BQ: eglSwapBuffers / queueBuffer

    BQ->>SF: Buffer available signal
    SF->>SF: Composite all layers
    SF->>HWC: setLayerBuffer()
    HWC->>HWC: Hardware composition
    SF->>HWC: presentDisplay()
    HWC-->>SF: present fence
```

### 13.8.2 Phase 1: Recording (UI Thread)

**Step 1: Invalidation.** When `View.invalidate()` is called, the framework marks the
View and its ancestors dirty. `ViewRootImpl` schedules a traversal callback with
`Choreographer`.

**Step 2: Traversal.** On the next VSYNC, `ViewRootImpl.performTraversals()` is called.
This triggers measure, layout, and draw passes.

**Step 3: Recording.** During the draw pass:

```java
// View.java (simplified)
void updateDisplayListIfDirty() {
    RecordingCanvas canvas = renderNode.beginRecording(width, height);
    try {
        draw(canvas);  // View.draw(Canvas) - app code runs here
    } finally {
        renderNode.endRecording();
    }
}
```

The `Canvas::create_recording_canvas()` factory (in `Canvas.h`, line 94) creates a
`SkiaRecordingCanvas`, which records into HWUI's own `RecordingCanvas` (an
`SkNoDrawCanvas` subclass) backed by a `SkiaDisplayList`. Every `canvas.drawRect()`,
`canvas.drawText()`, etc. call is appended to that display list, not executed
immediately.

### 13.8.3 Phase 2: Sync (RenderThread)

**Step 4: Post and Wait.** `RenderProxy` posts a `DrawFrameTask` to the RenderThread
and blocks:

```cpp
// frameworks/base/libs/hwui/renderthread/DrawFrameTask.cpp, line 82
void DrawFrameTask::postAndWait() {
    ATRACE_CALL();
    AutoMutex _lock(mLock);
    mRenderThread->queue().post([this]() { run(); });
    mSignal.wait(mLock);
}
```

**Step 5: Frame State Sync.** The RenderThread calls `syncFrameState()` (line 169):

```cpp
// frameworks/base/libs/hwui/renderthread/DrawFrameTask.cpp, line 169
bool DrawFrameTask::syncFrameState(TreeInfo& info) {
    int64_t vsync = mFrameInfo[static_cast<int>(
        FrameInfoIndex::Vsync)];
    mRenderThread->timeLord().vsyncReceived(vsync, ...);
    bool canDraw = mContext->makeCurrent();
    mContext->unpinImages();

    // Apply deferred layer updates (TextureView, etc.)
    for (size_t i = 0; i < mLayers.size(); i++) {
        if (mLayers[i]) mLayers[i]->apply();
    }
    mLayers.clear();

    mContext->setContentDrawBounds(mContentDrawBounds);
    mContext->prepareTree(info, mFrameInfo, mSyncQueued, mTargetNode);
    // ...
}
```

`prepareTree()` walks the entire RenderNode tree, syncing staging properties and
display lists to their render counterparts. After sync completes, the UI thread
is unblocked:

```cpp
// DrawFrameTask.cpp, line 125
if (canUnblockUiThread) {
    unblockUiThread();
}
```

### 13.8.4 Phase 3: Rendering (RenderThread)

**Step 6: Draw.** `CanvasContext::draw()` orchestrates the actual rendering:

```cpp
// CanvasContext.cpp (simplified)
void CanvasContext::draw(bool solelyTextureViewUpdates) {
    // `dirty` comes from mDamageAccumulator.finish(&dirty)
    Frame frame = getFrame();
    SkRect windowDirty = computeDirtyRect(frame, &dirty);
    auto drawResult = mRenderPipeline->draw(
        frame, windowDirty, dirty, mLightGeometry,
        &mLayerUpdateQueue, mContentDrawBounds,
        mOpaque, mLightInfo, mRenderNodes, ...);
    bool requireSwap = false;
    mRenderPipeline->swapBuffers(frame, drawResult,
        windowDirty, mCurrentFrameInfo, &requireSwap);
}
```

**For the SkiaGL pipeline** (`SkiaOpenGLPipeline.cpp`, line 116):

```cpp
// frameworks/base/libs/hwui/pipeline/skia/SkiaOpenGLPipeline.cpp, line 116
IRenderPipeline::DrawResult SkiaOpenGLPipeline::draw(...) {
    mEglManager.damageFrame(frame, dirty);

    // Create an SkSurface wrapping the EGL default framebuffer
    GrGLFramebufferInfo fboInfo;
    fboInfo.fFBOID = 0;
    fboInfo.fFormat = GL_RGBA8;  // or GL_RGBA16F for HDR

    auto backendRT = GrBackendRenderTargets::MakeGL(
        frame.width(), frame.height(), 0, STENCIL_BUFFER_SIZE, fboInfo);
    sk_sp<SkSurface> surface = SkSurfaces::WrapBackendRenderTarget(
        mRenderThread.getGrContext(), backendRT,
        getSurfaceOrigin(), colorType, mSurfaceColorSpace, &props);

    LightingInfo::updateLighting(localGeometry, lightInfo);
    renderFrame(*layerUpdateQueue, dirty, renderNodes,
        opaque, contentDrawBounds, surface, preTransform);

    skgpu::ganesh::FlushAndSubmit(surface);
    return {true, ...};
}
```

**For the SkiaVulkan pipeline** (`SkiaVulkanPipeline.cpp`, line 74):

```cpp
// frameworks/base/libs/hwui/pipeline/skia/SkiaVulkanPipeline.cpp, line 74
IRenderPipeline::DrawResult SkiaVulkanPipeline::draw(...) {
    sk_sp<SkSurface> backBuffer =
        mVkSurface->getCurrentSkSurface();
    SkMatrix preTransform =
        mVkSurface->getCurrentPreTransform();

    renderFrame(*layerUpdateQueue, dirty, renderNodes,
        opaque, contentDrawBounds, backBuffer, preTransform);

    auto drawResult = vulkanManager().finishFrame(
        backBuffer.get());
    return {true, drawResult.submissionTime,
            std::move(drawResult.presentFence)};
}
```

### 13.8.5 Phase 4: Presentation

**Step 7: Swap Buffers.** The completed frame is submitted to the BufferQueue:

For GL:
```cpp
// EglManager.cpp, line 621
bool EglManager::swapBuffers(const Frame& frame,
                              const SkRect& screenDirty) {
    EGLint rects[4];
    frame.map(screenDirty, rects);
    eglSwapBuffersWithDamageKHR(mEglDisplay, frame.mSurface,
        rects, screenDirty.isEmpty() ? 0 : 1);
    // ...
}
```

For Vulkan:
```cpp
// SkiaVulkanPipeline.cpp, line 130
bool SkiaVulkanPipeline::swapBuffers(...) {
    currentFrameInfo->markSwapBuffers();
    if (*requireSwap) {
        vulkanManager().swapBuffers(mVkSurface, screenDirty,
            std::move(drawResult.presentFence));
    }
    return *requireSwap;
}
```

**Step 8: SurfaceFlinger Composition.** SurfaceFlinger acquires the buffer from the
BufferQueue. It composites all visible layers, with RenderEngine for GPU composition
or HWC for hardware overlay composition. Then it presents the result to the display.

---

## 13.9 SurfaceFlinger RenderEngine

### 13.9.1 What RenderEngine Does

SurfaceFlinger's RenderEngine performs GPU-based layer composition when the Hardware
Composer (HWC) cannot handle all layers through hardware overlays. Common scenarios:

- Layers with complex blend modes
- Layers requiring color space conversion
- More layers than HWC overlay planes support
- Rounded corners or other visual effects

### 13.9.2 Skia-Based RenderEngine

Modern AOSP uses a Skia-based RenderEngine, replacing the legacy OpenGL-based
implementation. This lives in `frameworks/native/libs/renderengine/skia/`. In Android 17
the engine spans two axes: the *graphics API* (GL or Vulkan) and the *Skia backend*
(Ganesh or Graphite). These are captured by two enums in
`frameworks/native/libs/renderengine/include/renderengine/RenderEngine.h` (lines 152
and 159):

```cpp
// frameworks/native/libs/renderengine/include/renderengine/RenderEngine.h, line 152
enum class GraphicsApi { GL, Vk, ftl_last = Vk };
enum class SkiaBackend { Ganesh, Graphite, ftl_last = Graphite };
```

`RenderEngine::create()` in `RenderEngine.cpp` (line 36) maps these to a concrete
implementation: `GraphiteVkRenderEngine` when the backend is Graphite, otherwise
`GaneshVkRenderEngine` (Vulkan) or `SkiaGLRenderEngine` (GL). The Graphite path
(`frameworks/native/libs/renderengine/skia/GraphiteVkRenderEngine.cpp`) is new in
Android 17 and Vulkan-only. Section 13.43 covers its rollout in detail.

```mermaid
graph TD
    A["SurfaceFlinger"] --> B["RenderEngine::create()"]
    B --> RT["RenderEngineThreaded<br/>(always, in A17)"]
    RT --> C["SkiaRenderEngine"]
    C --> D{"Skia backend"}
    D -->|Ganesh GL| F["SkiaGLRenderEngine"]
    D -->|Ganesh Vk| G["GaneshVkRenderEngine"]
    D -->|Graphite Vk| GR["GraphiteVkRenderEngine<br/>(A17)"]
    F --> H["GPU"]
    G --> H
    GR --> H

    style B fill:#9C27B0,color:#fff
    style C fill:#FF9800,color:#fff
    style GR fill:#4CAF50,color:#fff
```

### 13.9.3 RenderEngine Operations

RenderEngine handles:

- **Layer composition**: Drawing each layer's buffer onto the output buffer
- **Color management**: Converting between different layer color spaces
- **HDR tone-mapping**: Mapping HDR content for SDR displays
- **Shadow rendering**: Drawing window shadows below elevation
- **Blur effects**: Background blur for notification shade, dialogs
- **Dim layers**: System-level dimming overlays
- **Screenshot capture**: Compositing visible layers for screenshots

### 13.9.4 Composition Flow

```mermaid
sequenceDiagram
    participant SF as SurfaceFlinger
    participant HWC as HWC HAL
    participant RE as RenderEngine

    SF->>HWC: validate(layers)
    HWC-->>SF: composition types<br/>(DEVICE, CLIENT, CURSOR)
    Note over SF: Some layers marked CLIENT

    SF->>RE: drawLayers(clientLayers)
    RE->>RE: For each CLIENT layer:
    RE->>RE: 1. Bind layer buffer as texture
    RE->>RE: 2. Apply color transform
    RE->>RE: 3. Draw to output buffer
    RE-->>SF: Composited output buffer

    SF->>HWC: setClientTarget(outputBuffer)
    SF->>HWC: presentDisplay()
```

### 13.9.5 HWC Layer Composition Types

The Hardware Composer classifies each layer into a composition type:

```mermaid
graph TD
    A["All Visible Layers"] --> B["HWC validate()"]
    B --> C{"HWC Decision"}
    C -->|DEVICE| D["Hardware Overlay<br/>(Direct scanout)"]
    C -->|CLIENT| E["GPU Composition<br/>(RenderEngine)"]
    C -->|CURSOR| F["Hardware Cursor<br/>(Dedicated plane)"]
    C -->|SIDEBAND| G["Sideband Stream<br/>(Video tunnel)"]

    D --> H["Display Controller"]
    E --> I["Client Target Buffer"]
    I --> H
    F --> H
    G --> H

    style D fill:#4CAF50,color:#fff
    style E fill:#FF9800,color:#fff
    style F fill:#2196F3,color:#fff
```

**DEVICE composition** is preferred because it avoids GPU work entirely. The display
controller directly reads from the layer's buffer. This is used for:

- Simple rectangular layers without complex blend modes
- Video playback surfaces
- Status bar and navigation bar

**CLIENT composition** falls back to GPU rendering when hardware capabilities are
exceeded. Common triggers:

- More layers than available hardware planes
- Complex blend modes or color transforms
- Non-rectangular clip regions
- Layers requiring rotation that hardware cannot handle

### 13.9.6 RenderEngine Shader Pipeline

The Skia-based RenderEngine uses a custom shader pipeline for composition:

```mermaid
graph LR
    A["Layer Buffer<br/>(Texture)"] --> B["Vertex Shader<br/>(Position + UV)"]
    B --> C["Fragment Shader"]
    C --> D["Color Space<br/>Conversion"]
    D --> E["Tone Mapping<br/>(HDR→SDR)"]
    E --> F["Alpha Blend"]
    F --> G["Output Buffer"]

    style C fill:#FF9800,color:#fff
    style D fill:#2196F3,color:#fff
```

### 13.9.7 Triple Buffering and Buffer Management

The BufferQueue between the application and SurfaceFlinger typically maintains
three buffers:

```mermaid
graph TD
    subgraph "Buffer States"
        A["Buffer A<br/>Being Displayed"]
        B["Buffer B<br/>Queued for Display"]
        C["Buffer C<br/>App Rendering"]
    end

    subgraph "Flow"
        D["App dequeues C"] --> E["App renders into C"]
        E --> F["App queues C"]
        F --> G["SF acquires B"]
        G --> H["SF displays B"]
        H --> I["SF releases A"]
        I --> D
    end

    style A fill:#4CAF50,color:#fff
    style B fill:#FF9800,color:#fff
    style C fill:#2196F3,color:#fff
```

This triple-buffering scheme ensures that:

- The app always has a buffer to render to (no stalling)
- SurfaceFlinger always has a buffer ready for display
- Frames can be dropped without visible glitches

### 13.9.8 CompositionEngine: The Planner and Flattener (Layer Caching)

Deciding *whether* to use HWC or the GPU for each layer (13.9.5) is only half the story. The
costlier question is how to avoid re-compositing a stack of layers that has not changed for
many frames. That is the job of the **CompositionEngine Planner** and its **Flattener**, under
`frameworks/native/services/surfaceflinger/CompositionEngine/include/compositionengine/impl/planner/`.
The whole feature is "layer caching," gated on at runtime by `debug.sf.enable_layer_caching 1`
(or `adb shell service call SurfaceFlinger 1040 i32 1`).

**The Planner.** `Planner` (`Planner.h:38-41`) is the top-level orchestrator. Each frame it is handed
the current layer stack. It "heuristically determin[es] the composition strategy of the current
layer stack." It also flattens inactive layers into an override buffer as a more efficient
representation of parts of the layer stack.

It calls `plan()`
before the composition strategy is chosen. This call asks the Flattener either to replace cached
sets with a newly available flattened one or to create a new cached set. The Planner updates again
afterward.

The Planner owns two collaborators. The first is a `Predictor`. It records observed composition
results keyed by a layer-stack hash and predicts a DEVICE/CLIENT plan from history. It is gated off by
default behind `debug.sf.enable_planner_prediction`, so only the Flattener runs in a stock
build. The second collaborator is the `Flattener`.

**The Flattener and CachedSets.** A `CachedSet` (`CachedSet.h`) is a group of layers composited
together into one buffer. A single layer is a `CachedSet` of size one, and the interesting case
is a multi-layer set. The `Flattener` (`Flattener.h`) watches for layers that have gone *quiet*
and folds them together:

- A layer whose properties and buffer have not changed for at least `mActiveLayerTimeout`
  (default **150 ms**) is "inactive," and therefore a flattening candidate.
- The Flattener groups a stable **Run** of cached sets. A Run "must contain more than 1
  CachedSet or be used for a hole punch," because flattening a single set buys nothing.
- `flattenLayers()` hashes the stack and calls `mergeWithCachedSets()` to reconcile the
  incoming layers with the existing cached sets. Then `buildCachedSets()` finds candidate
  runs (`findCandidateRuns()` / `findBestRun()`) and folds the best stable run into one
  `CachedSet`. `renderCachedSets()` then GPU-composites that group into a
  single buffer drawn from a reused `TexturePool`. From the next frame on, the whole group is
  one buffer. The hardware composer can scan out this buffer as a single **DEVICE** layer. So the
  per-frame composite cost of that region collapses to one layer instead of many.

**Rendering the cached set without stealing frame time.** Compositing a cached set itself costs
GPU time, so the Flattener schedules it carefully. Its `RenderScheduling` tunables give a
`cachedSetRenderDuration` budget (default ~1.5 ms). If a frame has too little slack,
the render of the cached set is *deferred* to a later frame, up to `maxDeferRenderAttempts`
(default **240**) times. After that, it is rendered anyway so future frames can benefit. This
keeps the one-time flattening cost from causing the very jank it exists to prevent.

**Hole punching.** Flattening a region would normally swallow a video or `SurfaceView` layer
sitting within it. With `mEnableHolePunch` (default on), the Flattener instead punches a
transparent hole in the flattened buffer where that layer is. The underlying buffer-backed
layer can then still be scanned out directly by HWC (DEVICE). Everything around it is served
from the single cached buffer.

```mermaid
graph TD
    LS["Layer stack (per frame)"] --> PL["Planner.plan()"]
    PL --> PRED["Predictor: predict DEVICE/CLIENT<br/>plan from history"]
    PL --> FL["Flattener.flattenLayers()"]
    FL --> ACT{"Layer unchanged ><br/>mActiveLayerTimeout (150 ms)?"}
    ACT -->|"no (active)"| KEEP["Composite normally each frame"]
    ACT -->|"yes (inactive)"| RUN["Group a stable Run<br/>(more than 1 CachedSet)"]
    RUN --> REN["renderCachedSets(): GPU-composite the<br/>group into one pooled buffer<br/>(deferred if over the time budget)"]
    REN --> CS["CachedSet: one buffer for the group"]
    CS --> HWC["HWC scans out one DEVICE layer;<br/>hole-punch keeps video/SurfaceView underneath"]
    style CS fill:#9C27B0,color:#fff
    style HWC fill:#4CAF50,color:#fff
```

This is the SurfaceFlinger-side answer to "which part does the rendering combination and
reduction". The Planner/Flattener *combines* quiet layers into a cached buffer and *reduces* the
per-frame composite to fewer (often HWC-only) layers.

It is also where OOPR layers (13.41.11)
land once replayed. A static OOPR layer is just another candidate that the Flattener can fold into
a CachedSet. This is on top of the occlusion and HWC-offload reductions of 13.9.5.

---

## 13.10 GPU Driver Interface

### 13.10.1 HAL Interfaces

The GPU driver interface is defined in `hardware/interfaces/graphics/`. The key HAL
modules are:

```mermaid
graph TD
    subgraph "Graphics HAL Stack"
        A["IComposer<br/>(HWC HAL)"]
        B["IAllocator<br/>(Gralloc HAL)"]
        C["IMapper<br/>(Buffer Mapping)"]
        D["Vulkan HAL<br/>(hwvulkan)"]
        E["EGL/GLES<br/>(Vendor Driver)"]
    end

    F["SurfaceFlinger"] --> A
    F --> B
    F --> C

    G["HWUI / Apps"] --> D
    G --> E

    A --> H["Display Hardware"]
    B --> I["Memory Allocator"]
    D --> J["GPU Hardware"]
    E --> J

    style A fill:#F44336,color:#fff
    style B fill:#FF9800,color:#fff
    style D fill:#2196F3,color:#fff
```

### 13.10.2 The Gralloc Allocator

Buffer allocation is handled by the Gralloc HAL, defined via AIDL in
`hardware/interfaces/graphics/allocator/aidl/`:

```
// hardware/interfaces/graphics/allocator/aidl/android/hardware/graphics/allocator/IAllocator.aidl
interface IAllocator {
    // Deprecated since IMapper 5.0; descriptor is an opaque byte[] built by
    // the client from a BufferDescriptorInfo.
    AllocationResult allocate(in byte[] descriptor, in int count);
    // The current entry point: takes a structured BufferDescriptorInfo.
    AllocationResult allocate2(in BufferDescriptorInfo descriptor, in int count);
    boolean isSupported(in BufferDescriptorInfo descriptor);
    String getIMapperLibrarySuffix();
    // ... (plus isMultiViewSupported / allocateMultiView)
}
```

Android 17 uses `allocate2()` as the live allocation entry point. The original
`allocate()` takes an opaque `byte[]` descriptor. It remains only for back-compat with
pre-IMapper-5.0 clients.

### 13.10.3 EGL Driver Loading

The EGL driver is loaded by `Loader::open()` in `frameworks/native/opengl/libs/EGL/Loader.cpp`.
The loader searches for:

1. `libEGL_<name>.so` -- EGL implementation
2. `libGLESv1_CM_<name>.so` -- OpenGL ES 1.x implementation
3. `libGLESv2_<name>.so` -- OpenGL ES 2.0+ implementation

Where `<name>` comes from properties like `ro.hardware.egl` or the system board
platform name.

### 13.10.4 Vulkan Driver Loading

As detailed in Section 13.3.2, the Vulkan driver is loaded via the `hwvulkan` HAL
module. The driver library is named `vulkan.<name>.so` where `<name>` comes from:

```cpp
// frameworks/native/vulkan/libvulkan/driver.cpp, line 141
const std::array<const char*, 2> HAL_SUBNAME_KEY_PROPERTIES = {{
    "ro.hardware.vulkan",
    "ro.board.platform",
}};
```

### 13.10.5 Updated/Game Driver Mechanism

Android supports updatable GPU drivers through the `GraphicsEnv` system:

```mermaid
graph TD
    A["App Launch"] --> B["GraphicsEnv"]
    B --> C{"Updated Driver<br/>Available?"}
    C -->|Yes| D["Load from<br/>updatable namespace"]
    C -->|No| E{"APEX Driver?"}
    E -->|Yes| F["Load from<br/>APEX namespace"]
    E -->|No| G["Load built-in<br/>vendor driver"]

    style D fill:#4CAF50,color:#fff
    style F fill:#FF9800,color:#fff
    style G fill:#2196F3,color:#fff
```

For Vulkan (`driver.cpp`, line 224):
```cpp
int LoadUpdatedDriver(const hwvulkan_module_t** module) {
    auto ns = android::GraphicsEnv::getInstance().getDriverNamespace();
    if (!ns) return -ENOENT;
    android::GraphicsEnv::getInstance().setDriverToLoad(
        android::GpuStatsInfo::Driver::VULKAN_UPDATED);
    int result = LoadDriver(ns, "updatable gfx driver", module);
    if (result != 0) {
        LOG_ALWAYS_FATAL("couldn't find an updated Vulkan implementation");
    }
    return result;
}
```

### 13.10.6 The Hardware Composer HAL

The HWC HAL is the interface between SurfaceFlinger and the display hardware. It
has evolved through several versions:

```mermaid
graph TD
    A["HWC 1.x<br/>(Legacy C API)"] --> B["HWC 2.x<br/>(HIDL)"]
    B --> C["HWC 3.x<br/>(AIDL)"]

    style A fill:#F44336,color:#fff
    style B fill:#FF9800,color:#fff
    style C fill:#4CAF50,color:#fff
```

The current AIDL-based HWC 3 interface is defined in
`hardware/interfaces/graphics/composer/aidl/`. Unlike HWC 2's per-operation
calls, HWC 3 batches per-display and per-layer state into a command stream
executed via `IComposerClient.executeCommands(DisplayCommand[])`. Key
command-stream operations:

| Operation | Description |
|-----------|-------------|
| `createLayer` / `createVirtualDisplay` | Interface methods to create layers / virtual displays (physical displays arrive via `IComposerCallback.onHotplug`) |
| `LayerCommand.buffer` | Assign a buffer to a layer |
| `LayerCommand.blendMode` | Set alpha blending mode |
| `LayerCommand.dataspace` | Set layer color space |
| `LayerCommand.transform` | Set rotation/flip transform |
| `DisplayCommand.validateDisplay` | Classify layers for composition |
| `DisplayCommand.presentDisplay` | Submit the final frame to display |
| `DisplayCommand.vsyncId` | SurfaceFlinger FrameTimeline vsync ID (Composer3 V6, `DisplayCommand.aidl:222`) |
| `ReleaseFences` (in `CommandResultPayload`) | Fences for released buffers, returned by `executeCommands()` |

In Android 17 QPR2, `android.hardware.graphics.composer3` updates to version `4-6` in
`hardware/interfaces/compatibility_matrices/compatibility_matrix.202704.xml:265-266`.
`AidlComposer::validateDisplay()` and `presentOrValidateDisplay()`
(`frameworks/native/services/surfaceflinger/DisplayHardware/AidlComposerHal.cpp:880-925`)
forward `vsyncId` into the command stream so the HAL can join FrameTimeline traces end to end.

### 13.10.7 Gralloc Buffer Allocation

All graphics buffers in Android are allocated through the Gralloc HAL. The
allocation flow:

```mermaid
sequenceDiagram
    participant App as Application
    participant BQ as BufferQueue
    participant GA as GraphicBufferAllocator
    participant HAL as Gralloc HAL
    participant DMA as DMA-BUF / ION

    App->>BQ: dequeueBuffer()
    Note over BQ: No free buffers
    BQ->>GA: allocate(w, h, format, usage)
    GA->>HAL: IAllocator.allocate()
    HAL->>DMA: Allocate DMA buffer
    DMA-->>HAL: Buffer handle + fd
    HAL-->>GA: AllocationResult
    GA-->>BQ: GraphicBuffer
    BQ-->>App: Buffer ready
```

The `BufferUsage` flags determine where the buffer can be used:

| Flag | Meaning |
|------|---------|
| `GPU_TEXTURE` | Can be sampled as a texture |
| `GPU_RENDER_TARGET` | Can be rendered to |
| `COMPOSER_OVERLAY` | Can be used as HWC overlay |
| `CPU_READ_OFTEN` | Efficient CPU read access |
| `VIDEO_ENCODER` | Can be consumed by video encoder |
| `CAMERA_OUTPUT` / `CAMERA_INPUT` | Can be written by (or read into) the camera HAL |

### 13.10.8 Common AIDL Types

The common graphics types are defined in
`hardware/interfaces/graphics/common/aidl/`. Key types include:

| Type | Purpose |
|------|---------|
| `PixelFormat` | Buffer pixel format (RGBA8888, RGBA_FP16, etc.) |
| `Dataspace` | Color space + transfer function + range |
| `BufferUsage` | Usage flags (GPU_TEXTURE, GPU_RENDER_TARGET, etc.) |
| `BlendMode` | Hardware composition blend modes |
| `Transform` | Display transforms (rotation, flip) |
| `Hdr` | HDR capability types (HLG, HDR10, Dolby Vision) |
| `ColorTransform` | Color correction matrix types |

---

## 13.11 Deep Dive: Layer Rendering

### 13.11.1 Offscreen Layer Architecture

HWUI uses offscreen rendering layers for Views that need to be composited separately.
This includes Views with non-1.0 alpha, image filters (blur, color matrix), or stretch
effects. The `SkiaGpuPipeline` manages these layers in `SkiaGpuPipeline.cpp`.

```mermaid
graph TD
    A["RenderNode<br/>(LayerType::RenderLayer)"] --> B["SkSurface<br/>(GPU texture)"]
    B --> C["Render layer content<br/>into offscreen texture"]
    C --> D["Composite into parent<br/>with alpha/blend/filter"]

    E["RenderNode<br/>(promotedToLayer)"] --> F["Automatic Layer<br/>Promotion"]
    F --> B

    style A fill:#FF9800,color:#fff
    style E fill:#2196F3,color:#fff
```

### 13.11.2 Layer Creation and Sizing

Layers are created with dimensions rounded up to the nearest `LAYER_SIZE` boundary:

```cpp
// frameworks/base/libs/hwui/pipeline/skia/SkiaGpuPipeline.cpp, line 72
bool SkiaGpuPipeline::createOrUpdateLayer(RenderNode* node,
        const DamageAccumulator& damageAccumulator,
        ErrorHandler* errorHandler) {
    const int surfaceWidth =
        ceilf(node->getWidth() / float(LAYER_SIZE)) * LAYER_SIZE;
    const int surfaceHeight =
        ceilf(node->getHeight() / float(LAYER_SIZE)) * LAYER_SIZE;

    SkSurface* layer = node->getLayerSurface();
    if (!layer || layer->width() != surfaceWidth ||
        layer->height() != surfaceHeight) {
        SkImageInfo info = SkImageInfo::Make(
            surfaceWidth, surfaceHeight,
            getSurfaceColorType(), kPremul_SkAlphaType,
            getSurfaceColorSpace());
        SkSurfaceProps props(0, kUnknown_SkPixelGeometry);
        node->setLayerSurface(SkSurfaces::RenderTarget(
            mRenderThread.getGrContext(),
            skgpu::Budgeted::kYes, info, 0,
            this->getSurfaceOrigin(), &props));
        // ...
    }
}
```

### 13.11.3 Layer Rendering Sequence

The layer rendering pipeline processes all dirty layers before drawing the main frame:

```cpp
// frameworks/base/libs/hwui/pipeline/skia/SkiaGpuPipeline.cpp, line 36
void SkiaGpuPipeline::renderLayersImpl(
        const LayerUpdateQueue& layers, bool opaque) {
    sk_sp<GrDirectContext> cachedContext;
    for (size_t i = 0; i < layers.entries().size(); i++) {
        RenderNode* layerNode = layers.entries()[i].renderNode.get();
        if (CC_UNLIKELY(layerNode->getLayerSurface() == nullptr)) {
            continue;
        }
        bool rendered = renderLayerImpl(
            layerNode, layers.entries()[i].damage);
        if (!rendered) {
            return;
        }
        // Batch GPU context flushes
        GrDirectContext* currentContext = GrAsDirectContext(
            layerNode->getLayerSurface()
                ->getCanvas()->recordingContext());
        if (cachedContext.get() != currentContext) {
            if (cachedContext.get()) {
                ATRACE_NAME("flush layers (context changed)");
                cachedContext->flushAndSubmit();
            }
            cachedContext.reset(SkSafeRef(currentContext));
        }
    }
    if (cachedContext.get()) {
        ATRACE_NAME("flush layers");
        cachedContext->flushAndSubmit();
    }
}
```

### 13.11.4 Image Pinning

For **mutable** bitmaps, `SkiaGpuPipeline` pins a snapshot of the pixels as a GPU
texture during the sync phase. As a result, a later change to the bitmap on the UI
thread cannot change what this frame draws. Hardware bitmaps are already
GPU-backed and do not go through this path. `unpinImages()` runs at the start of
the *next* frame's `syncFrameState()`, so pinned images stay resident for the
whole frame.

```cpp
// frameworks/base/libs/hwui/pipeline/skia/SkiaGpuPipeline.cpp, line 115
bool SkiaGpuPipeline::pinImages(
        std::vector<SkImage*>& mutableImages) {
    for (SkImage* image : mutableImages) {
        if (skgpu::ganesh::PinAsTexture(
                mRenderThread.getGrContext(), image)) {
            mPinnedImages.emplace_back(sk_ref_sp(image));
        } else {
            return false;
        }
    }
    return true;
}
```

### 13.11.5 Hardware Buffer Rendering

Both pipelines support rendering to `AHardwareBuffer` for off-screen rendering
targets -- this is the path behind the public `android.graphics.HardwareBufferRenderer`
API, typically paired with an `ImageReader`-allocated buffer:

```cpp
// frameworks/base/libs/hwui/pipeline/skia/SkiaGpuPipeline.cpp, line 153
sk_sp<SkSurface> SkiaGpuPipeline::getBufferSkSurface(
        const HardwareBufferRenderParams& bufferParams) {
    auto bufferColorSpace = bufferParams.getColorSpace();
    if (mBufferSurface == nullptr || mBufferColorSpace == nullptr ||
        !SkColorSpace::Equals(mBufferColorSpace.get(),
                              bufferColorSpace.get())) {
        mBufferSurface = SkSurfaces::WrapAndroidHardwareBuffer(
            mRenderThread.getGrContext(), mHardwareBuffer,
            kTopLeft_GrSurfaceOrigin, bufferColorSpace,
            nullptr, true);
        mBufferColorSpace = bufferColorSpace;
    }
    return mBufferSurface;
}
```

---

## 13.12 Deep Dive: RenderNode Drawing

### 13.12.1 RenderNodeDrawable

The `RenderNodeDrawable` class (`pipeline/skia/RenderNodeDrawable.cpp`) is the bridge
between the display list tree and Skia's drawing system. It implements `SkDrawable`
and handles:

- Z-order reordering for elevation and shadows
- Projection of child nodes onto ancestor surfaces
- Outline clipping (for rounded corners)
- Layer composition with blend modes and filters

```cpp
// frameworks/base/libs/hwui/pipeline/skia/RenderNodeDrawable.cpp, line 41
RenderNodeDrawable::RenderNodeDrawable(
        RenderNode* node, SkCanvas* canvas,
        bool composeLayer, bool inReorderingSection)
    : mRenderNode(node)
    , mRecordedTransform(canvas->getTotalMatrix())
    , mComposeLayer(composeLayer)
    , mInReorderingSection(inReorderingSection) {}
```

### 13.12.2 Backwards Projection

Android's View system supports "projection" -- a child View can project its rendering
onto an ancestor's surface. This is used for ripple effects that extend beyond the
View's bounds:

```cpp
// RenderNodeDrawable.cpp, line 54
void RenderNodeDrawable::drawBackwardsProjectedNodes(
        SkCanvas* canvas, const SkiaDisplayList& displayList,
        int nestLevel) const {
    for (auto& child : displayList.mChildNodes) {
        if (!child.getRenderNode()->isRenderable()) continue;
        const RenderProperties& childProperties =
            child.getNodeProperties();
        if (childProperties.getProjectBackwards() &&
            nestLevel > 0) {
            SkAutoCanvasRestore acr2(canvas, true);
            canvas->concat(child.getRecordedMatrix());
            child.drawContent(canvas);
        }
        // Recurse into sub-nodes...
    }
}
```

### 13.12.3 Outline Clipping

RenderNode outline clipping supports rectangles, rounded rectangles, and arbitrary
paths:

```cpp
// RenderNodeDrawable.cpp, line 89
static void clipOutline(const Outline& outline,
        SkCanvas* canvas, const SkRect* pendingClip) {
    Rect possibleRect;
    float radius;
    if (!outline.getAsRoundRect(&possibleRect, &radius)) {
        if (pendingClip) canvas->clipRect(*pendingClip);
        const SkPath* path = outline.getPath();
        if (path) {
            canvas->clipPath(*path, SkClipOp::kIntersect, true);
        }
        return;
    }
    SkRect rect = possibleRect.toSkRect();
    if (radius != 0.0f) {
        if (pendingClip && !pendingClip->contains(rect)) {
            canvas->clipRect(*pendingClip);
        }
        canvas->clipRRect(
            SkRRect::MakeRectXY(rect, radius, radius),
            SkClipOp::kIntersect, true);
    } else {
        if (pendingClip) (void)rect.intersect(*pendingClip);
        canvas->clipRect(rect);
    }
}
```

### 13.12.4 Z-Order and Reordering

Nodes with non-zero Z values (elevation) are drawn in a special reordering section.
The `onDraw` method draws in place only when the node is outside a reordering
section, or when it is inside one but has zero Z. A node inside a reordering
section with non-zero Z is skipped here. The reorder barriers draw it later,
out of recording order:

```cpp
// RenderNodeDrawable.cpp, line 125
void RenderNodeDrawable::onDraw(SkCanvas* canvas) {
    if ((!mInReorderingSection) ||
        MathUtils::isZero(mRenderNode->properties().getZ())) {
        this->forceDraw(canvas);
    }
}
```

Nodes with negative Z are drawn first within the reordering section, ahead of
their zero-Z siblings. Nodes with positive Z are drawn after, each preceded by
its shadow. This creates Android's Material Design elevation system.

---

## 13.13 Deep Dive: VulkanSurface

### 13.13.1 Surface Creation

`VulkanSurface.cpp` manages the integration between Vulkan and Android's native
window system. When creating a surface, it connects to the native window and
configures buffer management:

```cpp
// frameworks/base/libs/hwui/renderthread/VulkanSurface.cpp, line 80
static bool ConnectAndSetWindowDefaults(ANativeWindow* window) {
    int err = native_window_api_connect(window,
        NATIVE_WINDOW_API_EGL);
    err = window->setSwapInterval(window, 1);
    err = native_window_set_shared_buffer_mode(window, false);
    err = native_window_set_auto_refresh(window, false);
    err = native_window_set_scaling_mode(window,
        NATIVE_WINDOW_SCALING_MODE_FREEZE);
    err = native_window_set_buffers_dimensions(window, 0, 0);
    // Enable auto prerotation for 90/270 degree rotation
    err = native_window_set_auto_prerotation(window, true);
    return true;
}
```

### 13.13.2 Pre-Transform Handling

Display rotation requires special handling in Vulkan. The VulkanSurface computes a
pre-transform matrix that accounts for the display's current orientation:

```cpp
// VulkanSurface.cpp, line 49
static SkMatrix GetPreTransformMatrix(
        SkISize windowSize, int transform) {
    const int width = windowSize.width();
    const int height = windowSize.height();
    switch (transform) {
        case 0:
            return SkMatrix::I();
        case ANATIVEWINDOW_TRANSFORM_ROTATE_90:
            return SkMatrix::MakeAll(
                0, -1, height, 1, 0, 0, 0, 0, 1);
        case ANATIVEWINDOW_TRANSFORM_ROTATE_180:
            return SkMatrix::MakeAll(
                -1, 0, width, 0, -1, height, 0, 0, 1);
        case ANATIVEWINDOW_TRANSFORM_ROTATE_270:
            return SkMatrix::MakeAll(
                0, 1, 0, -1, 0, width, 0, 0, 1);
    }
}
```

### 13.13.3 Pixel Snap Matrix

VulkanSurface also includes a "pixel snap" matrix that adds a small offset to prevent
pixel-aligned geometry from falling on sub-pixel boundaries:

```cpp
// VulkanSurface.cpp, line 68
SkM44 VulkanSurface::GetPixelSnapMatrix(
        SkISize windowSize, int transform) {
    static const SkScalar kOffset = 0.063f;  // ~1/16th pixel
    SkMatrix preRotation =
        GetPreTransformMatrix(windowSize, transform);
    SkMatrix invert;
    preRotation.invert(&invert);
    return SkM44::Translate(kOffset, kOffset)
        .postConcat(SkM44(preRotation))
        .preConcat(SkM44(invert));
}
```

This is a subtle but important optimization -- without the pixel snap, non-anti-aliased
axis-aligned rectangles can produce hairline gaps due to floating-point precision issues.

---

## 13.14 Deep Dive: SkiaCanvas Implementation

### 13.14.1 The SkiaCanvas Class

`SkiaCanvas` (`SkiaCanvas.h`) is the concrete implementation of the `Canvas` abstract
class. It wraps an `SkCanvas` and adds Android-specific features:

```cpp
// frameworks/base/libs/hwui/SkiaCanvas.h, line 41
class SkiaCanvas : public Canvas {
public:
    explicit SkiaCanvas(const SkBitmap& bitmap);
    explicit SkiaCanvas(SkCanvas* canvas);

    // State operations
    virtual int getSaveCount() const override;
    virtual int save(SaveFlags::Flags flags) override;
    virtual void restore() override;

    // Drawing operations
    virtual void drawRect(float left, float top, float right,
        float bottom, const Paint& paint) override;
    virtual void drawRenderNode(
        uirenderer::RenderNode* renderNode) override;
    // ... 40+ more draw methods
};
```

### 13.14.2 The Paint Looper Pattern

SkiaCanvas implements a "looper" pattern for applying shadow/blur effects:

```cpp
// SkiaCanvas.h, line 189
template <typename Proc>
void applyLooper(const Paint* paint, Proc proc,
                 void (*preFilter)(Paint&) = nullptr) {
    BlurDrawLooper* looper = paint ? paint->getLooper() : nullptr;
    Paint pnt = paint ? *paint : Paint();
    if (preFilter) {
        preFilter(pnt);
    }
    this->onFilterPaint(pnt);
    if (looper) {
        looper->apply(pnt,
            [&](SkPoint offset, const Paint& modifiedPaint) {
                mCanvas->save();
                mCanvas->translate(offset.fX, offset.fY);
                proc(modifiedPaint);
                mCanvas->restore();
            });
    } else {
        proc(pnt);
    }
}
```

This pattern draws the shadow layer first (with an offset and blur), then the
foreground layer. It is used for text shadows and drop shadow effects.

### 13.14.3 Save Stack Management

SkiaCanvas maintains a save stack that tracks partial saves (saves that only preserve
matrix or clip, not both):

```cpp
// SkiaCanvas.h, line 210
struct SaveRec {
    int saveCount;
    SaveFlags::Flags saveFlags;
    size_t clipIndex;
};
std::unique_ptr<std::deque<SaveRec>> mSaveStack;
std::vector<Clip> mClipStack;
```

---

## 13.15 Deep Dive: RenderProxy and Thread Communication

### 13.15.1 The RenderProxy Pattern

`RenderProxy` (`renderthread/RenderProxy.cpp`) is the UI thread's handle to the
RenderThread. It provides a type-safe interface for posting work:

```cpp
// frameworks/base/libs/hwui/renderthread/RenderProxy.cpp, line 49
RenderProxy::RenderProxy(bool translucent,
        RenderNode* rootRenderNode,
        IContextFactory* contextFactory,
        bool useIpcCanvas)
    : mRenderThread(RenderThread::getInstance()),
      mContext(nullptr) {
    pid_t uiThreadId = pthread_gettid_np(pthread_self());
    pid_t renderThreadId = getRenderThreadTid();
    mContext = mRenderThread.queue().runSync(
        [=, this]() -> CanvasContext* {
            CanvasContext* context = CanvasContext::create(
                mRenderThread, translucent, rootRenderNode,
                contextFactory, uiThreadId, renderThreadId,
                useIpcCanvas);
            if (context != nullptr) {
                mRenderThread.queue().post(
                    [=] { context->startHintSession(); });
            }
            return context;
        });
    mDrawFrameTask.setContext(
        &mRenderThread, mContext, rootRenderNode);
}
```

### 13.15.2 Synchronous vs Asynchronous Operations

RenderProxy uses two communication patterns:

**Synchronous** (`runSync`): Used when the UI thread needs a result.
```cpp
bool RenderProxy::loadSystemProperties() {
    return mRenderThread.queue().runSync([this]() -> bool {
        bool needsRedraw = Properties::load();
        if (mContext->profiler().consumeProperties()) {
            needsRedraw = true;
        }
        return needsRedraw;
    });
}
```

**Asynchronous** (`post`): Used for fire-and-forget operations.
```cpp
void RenderProxy::setSwapBehavior(SwapBehavior swapBehavior) {
    mRenderThread.queue().post(
        [this, swapBehavior]() {
            mContext->setSwapBehavior(swapBehavior);
        });
}
```

### 13.15.3 The DrawFrameTask Handoff

The most critical communication is `DrawFrameTask.drawFrame()`, which uses a
mutex+condition variable for precise handoff:

```mermaid
sequenceDiagram
    participant UI as UI Thread
    participant Q as RenderThread Queue
    participant RT as RenderThread

    UI->>UI: DrawFrameTask.drawFrame()
    UI->>UI: mSyncResult = OK
    UI->>UI: mSyncQueued = now()
    UI->>Q: post(run)
    UI->>UI: mSignal.wait(mLock) [BLOCKED]

    RT->>RT: DrawFrameTask.run()
    RT->>RT: syncFrameState(info)
    Note over RT: Copy staging → render

    alt canUnblockUiThread
        RT-->>UI: mSignal.signal() [UNBLOCK]
        Note over UI: UI thread resumes
    end

    RT->>RT: context->draw()
    RT->>RT: GPU commands
    RT->>RT: swapBuffers()

    alt !canUnblockUiThread
        RT-->>UI: mSignal.signal() [UNBLOCK]
    end
```

The UI thread is typically unblocked as soon as the sync phase completes (before GPU
work begins). The next frame's measure/layout/record can then overlap with the
current frame's GPU rendering.

---

## 13.16 Deep Dive: Color Management

### 13.16.1 The Color Pipeline

Android's graphics stack supports wide color gamut and HDR rendering throughout the
pipeline:

```mermaid
graph LR
    A["App Content<br/>(sRGB / P3 / BT2020)"] --> B["HWUI<br/>Color Mode"]
    B --> C["Skia<br/>SkColorSpace"]
    C --> D["EGL/Vulkan Surface<br/>Color Space Attrib"]
    D --> E["BufferQueue<br/>Dataspace"]
    E --> F["SurfaceFlinger<br/>Color Management"]
    F --> G["HWC<br/>Layer Dataspace"]
    G --> H["Display<br/>Panel Gamut"]

    style B fill:#4CAF50,color:#fff
    style F fill:#9C27B0,color:#fff
```

### 13.16.2 Color Modes in HWUI

HWUI supports multiple color modes, managed through `EglManager.createSurface()`:

| ColorMode | EGL Attribute | Surface Format | Use Case |
|-----------|-------------|----------------|----------|
| `Default` | `EGL_GL_COLORSPACE_LINEAR_KHR` | RGBA8888 | sRGB, low dynamic range (the default) |
| `WideColorGamut` | Chosen per gamut: P3 passthrough, scRGB, or BT2020 PQ | Device wide color type (commonly RGBA8888) | Apps declaring `colorMode="wideColorGamut"` |
| `Hdr` | `EGL_GL_COLORSPACE_SCRGB_EXT` (fp16 path) | EGL config RGBA_F16 on the fp16 path; Skia surface RGBA_10x6 or RGBA8888 (extended-range P3) | Apps declaring `colorMode="hdr"` (UI toolkit HDR) |
| `Hdr10` | P3 passthrough + dataspace override | RGBA_1010102 | Internal comparison point for `Hdr` (`@hide`, test-only) |
| `A8` | None | R8 | Alpha-8 windows (`@hide`) |

In the `Default` row, `EGL_GL_COLORSPACE_LINEAR_KHR` does not mean linear-light
content. It tells the GPU to store HWUI's already sRGB-encoded values untouched
(no framebuffer encode/decode around blending). libEGL maps it to an unknown
dataspace that SurfaceFlinger interprets as sRGB by default
(`dataSpaceFromEGLColorSpace()` in
`frameworks/native/opengl/libs/EGL/egl_platform_entries.cpp`).

Two of these rows are conditional. For `WideColorGamut`, `createSurface()` picks
the EGL colorspace from the requested gamut (Display P3, sRGB/scRGB, or Rec.2020).
The Skia surface color type comes from `DeviceInfo::getWideColorType()` in
`SkiaPipeline::setSurfaceColorProperties()`.

For `Hdr`, the scRGB + F16 EGL config
is used only when the device supports fp16 *and* does not support RGBA_10101010
for HDR. Otherwise the code falls through to the `Hdr10` handling. The Skia
surface color type is then RGBA_10x6 or 8888 with an extended-range P3 color space
(the F16 Skia branch is currently disabled in `SkiaPipeline.cpp`). Despite
its name, `Hdr10` is not the HDR10 (BT.2020 + PQ) standard.
`ColorMode.h` defines it as extended-range Display P3 at
10 bits per channel. It is marked test-only because two alpha bits are insufficient for
shipping UI.

### 13.16.3 Wide Color Gamut in Vulkan

The VulkanSurface also supports wide color gamut. Unlike a typical Vulkan
application, HWUI does not create a `VkSwapchainKHR`. `VulkanSurface` manages
the `ANativeWindow` buffers directly. As a result, the color space travels as an Android
dataspace on the window rather than as a swapchain `imageColorSpace`:

```cpp
// frameworks/base/libs/hwui/renderthread/VulkanSurface.cpp (InitializeWindowInfoStruct)
if (colorMode == ColorMode::Hdr || colorMode == ColorMode::Hdr10) {
    outWindowInfo->dataspace = P3_XRB;
} else {
    outWindowInfo->dataspace = ColorSpaceToADataSpace(colorSpace.get(), colorType);
}
// ...later applied to the window (UpdateWindow):
err = native_window_set_buffers_data_space(window, windowInfo.dataspace);
```

### 13.16.4 HDR Override Workaround

The EglManager contains a notable workaround for HDR. There is no standard EGL
color space for extended-range P3, so it overrides the dataspace after surface creation:

```cpp
// EglManager.cpp, line 517
if (overrideWindowDataSpaceForHdr) {
    int32_t err = ANativeWindow_setBuffersDataSpace(
        window, P3_XRB);
    LOG_ALWAYS_FATAL_IF(err,
        "Failed to ANativeWindow_setBuffersDataSpace %d", err);
}
```

---

## 13.17 Deep Dive: Damage Tracking and Partial Updates

### 13.17.1 The Damage Region Concept

HWUI tracks which portions of the screen have changed (the "damage region") to
minimize GPU work. Only the damaged region needs to be re-rendered.

### 13.17.2 Buffer Age

The EglManager implements buffer age tracking for partial updates:

```cpp
// frameworks/base/libs/hwui/renderthread/EglManager.cpp, line 578
EGLint EglManager::queryBufferAge(EGLSurface surface) {
    switch (mSwapBehavior) {
        case SwapBehavior::Discard:
            return 0;  // Must redraw everything
        case SwapBehavior::Preserved:
            return 1;  // Previous frame preserved
        case SwapBehavior::BufferAge:
            EGLint bufferAge;
            eglQuerySurface(mEglDisplay, surface,
                EGL_BUFFER_AGE_EXT, &bufferAge);
            return bufferAge;  // Age of buffer contents
    }
    return 0;
}
```

Buffer age tells the renderer how old the buffer's contents are:

- Age 0: Unknown/new buffer, must redraw everything
- Age 1: Previous frame's content, only need to update damaged area
- Age 2: Frame from 2 frames ago, need larger damage union
- Age N: Frame from N frames ago

### 13.17.3 Damage and Swap

The damage region is communicated to the driver via `EGL_KHR_partial_update`:

```cpp
// EglManager.cpp, line 604
void EglManager::damageFrame(const Frame& frame,
                              const SkRect& dirty) {
    if (EglExtensions.setDamage &&
        mSwapBehavior == SwapBehavior::BufferAge) {
        EGLint rects[4];
        frame.map(dirty, rects);
        eglSetDamageRegionKHR(mEglDisplay, frame.mSurface,
            rects, 1);
    }
}
```

And the swap is also performed with damage information:

```cpp
// EglManager.cpp, line 621
bool EglManager::swapBuffers(const Frame& frame,
                              const SkRect& screenDirty) {
    EGLint rects[4];
    frame.map(screenDirty, rects);
    eglSwapBuffersWithDamageKHR(mEglDisplay, frame.mSurface,
        rects, screenDirty.isEmpty() ? 0 : 1);
}
```

---

## 13.18 Deep Dive: Animation and Frame Callbacks

### 13.18.1 The Animation Framework Integration

HWUI integrates with Android's animation framework through the `AnimatorManager`
class. Each `RenderNode` has an `AnimatorManager` that handles property animations
that run on the RenderThread:

```cpp
// RenderNode.h, line 157
void addAnimator(const sp<BaseRenderNodeAnimator>& animator);
void removeAnimator(const sp<BaseRenderNodeAnimator>& animator);
AnimatorManager& animators() { return mAnimatorManager; }
```

### 13.18.2 Frame Callbacks

The RenderThread supports frame callbacks. A `CanvasContext` (the only
`IFrameCallback` implementer) can use them to schedule its own frames. This is how
RenderThread-driven animations keep running without the UI thread:

```cpp
// RenderThread.cpp, line 385
void RenderThread::dispatchFrameCallbacks() {
    ATRACE_CALL();
    mFrameCallbackTaskPending = false;
    std::set<IFrameCallback*> callbacks;
    mFrameCallbacks.swap(callbacks);
    if (callbacks.size()) {
        requestVsync();  // Pre-emptively request next VSYNC
        for (auto it = callbacks.begin();
             it != callbacks.end(); it++) {
            (*it)->doFrame();
        }
    }
}
```

### 13.18.3 VSYNC-Deadline Scheduling

The RenderThread uses a sophisticated scheduling algorithm that accounts for the
frame deadline:

```cpp
// RenderThread.cpp, line 76
void RenderThread::frameCallback(
        int64_t vsyncId, int64_t frameDeadline,
        int64_t frameTimeNanos, int64_t frameInterval) {
    mVsyncRequested = false;
    if (timeLord().vsyncReceived(
            frameTimeNanos, frameTimeNanos,
            vsyncId, frameDeadline, frameInterval) &&
        !mFrameCallbackTaskPending) {
        mFrameCallbackTaskPending = true;
        // Schedule work at 25% of the way to the deadline
        const auto timeUntilDeadline =
            deadlineTimePoint - frameTimeTimePoint;
        const auto runAt =
            (frameTimeTimePoint + (timeUntilDeadline / 4));
        queue().postAt(
            toNsecs_t(runAt.time_since_epoch()).count(),
            [this]() { dispatchFrameCallbacks(); });
    }
}
```

This scheduling at 25% of the deadline makes sure that the RenderThread's frame work
starts early enough to complete before the deadline. It also leaves time for
the UI thread to process input events after the VSYNC. (The 25% value is the
default path. When the `use_prev_frame_duration_for_render_thread` aconfig flag
is enabled, the run time is instead derived from the previous frame's measured
callback duration.)

---

## 13.19 Deep Dive: Shader Cache and Persistent Graphics Cache

### 13.19.1 ShaderCache

HWUI maintains a persistent shader cache via `pipeline/skia/ShaderCache.h`. This
cache stores compiled GPU shader binaries so they do not need to be recompiled on
subsequent app launches:

```mermaid
graph TD
    A["Skia requests<br/>shader compilation"] --> P1["PersistentGraphicsCache::store()"]
    P1 --> B["ShaderCache::store()"]
    B --> C["Write to disk<br/>(persistent)"]

    D["Skia needs<br/>cached shader"] --> P2["PersistentGraphicsCache::load()"]
    P2 --> E["ShaderCache::load()"]
    E --> F["Read from disk"]
    F --> G["Return compiled<br/>binary"]

    style B fill:#4CAF50,color:#fff
    style E fill:#2196F3,color:#fff
```

Skia talks to the `PersistentGraphicsCache` (registered as
`GrContextOptions::fPersistentCache`). This cache delegates to the `ShaderCache`
singleton (or to a separate pipeline cache when the `separate_pipeline_cache`
flag is enabled).

### 13.19.2 PersistentGraphicsCache

The `PersistentGraphicsCache` is an additional caching layer that Skia uses through
its `GrContextOptions::fPersistentCache` interface:

```cpp
// CacheManager.cpp, line 104
void CacheManager::configureContext(
        GrContextOptions* contextOptions,
        const void* identity, ssize_t size) {
    contextOptions->fAllowPathMaskCaching = true;
    contextOptions->fGlyphCacheTextureMaximumBytes =
        mMaxGpuFontAtlasBytes;
    contextOptions->fExecutor = &sDefaultExecutor;

    auto& shaderCache = skiapipeline::ShaderCache::get();
    shaderCache.initShaderDiskCache(identity, size);

    auto& graphicsCache =
        skiapipeline::PersistentGraphicsCache::get();
    contextOptions->fPersistentCache = &graphicsCache;
}
```

The `identity` parameter is the GLES version string (for GL) or the Vulkan driver
version (for Vulkan). This makes sure that cached shaders are invalidated when the driver
changes.

### 13.19.3 Cache Executor

HWUI uses a `CommonPoolExecutor` for offloading Skia's background work (shader
compilation, texture uploads) to a thread pool:

```cpp
// CacheManager.cpp, line 97
class CommonPoolExecutor : public SkExecutor {
public:
    virtual void add(std::function<void(void)> func) override {
        CommonPool::post(std::move(func));
    }
};
```

---

## 13.20 Deep Dive: The Hint Session (ADPF)

### 13.20.1 Performance Hints

HWUI integrates with Android's Dynamic Performance Framework (ADPF) through the
`HintSessionWrapper`. This allows the framework to communicate rendering workload
predictions to the CPU/GPU governors:

```cpp
// CanvasContext.cpp (constructor member initializer)
, mHintSessionWrapper(std::make_shared<HintSessionWrapper>(
      uiThreadId, renderThreadId))
```

The hint session reports:

- Expected frame completion time
- Actual frame completion time
- Thread IDs involved in rendering

This enables the platform to:

- Boost CPU/GPU frequency for heavy frames
- Reduce frequency for light frames
- Migrate threads to appropriate CPU cores

Android 17 QPR2 adds ADPF Timeline API telemetry in HWUI behind
`com.android.graphics.hwui.flags.adpf_hwui_timeline` (`hwui_flags.aconfig:328-332`).
`CanvasContext` (`CanvasContext.cpp:256, 296`) passes its `ANativeWindow` and
`ASurfaceControl` handles to `HintSessionWrapper::setSurfaces()`
(`HintSessionWrapper.cpp:302-315`). That method calls `APerformanceHint_setNativeSurfaces`
(`HintSessionWrapper.cpp:62, 298`) so `HintManagerService` and SurfaceFlinger's
`ISessionManager` can correlate app frames with compositor timing.

When the device reports support for `APERF_HINT_GRAPHICS_PIPELINE`,
`APERF_HINT_AUTO_CPU`, and `APERF_HINT_AUTO_GPU`, `HintSessionWrapper::init()` creates an
auto-timing session via `ASessionCreationConfig` (`HintSessionWrapper.cpp:165-186`).
Because `mUsesAutoTiming` handles CPU and GPU timing automatically,
`reportActualWorkDuration()` returns early without manual duration reports
(`HintSessionWrapper.cpp:211-213`).

---

## 13.21 Performance Characteristics and Design Principles

### 13.21.1 Key Design Decisions

1. **Double-buffered properties**: Staging properties on the UI thread, render
   properties on the RenderThread. No locks during the hot path.

2. **Recording + replay**: Canvas operations are recorded into display lists, then
   replayed by the RenderThread. This decouples app code from GPU submission.

3. **Lazy GPU context creation**: The GPU context is not created until the first
   frame needs to be rendered, saving memory for backgrounded apps.

4. **Aggressive cache management**: The CacheManager continuously prunes GPU resources
   based on screen size, memory pressure, and app lifecycle state.

5. **Pre-rotation**: VulkanSurface handles display rotation in the rendering transform
   rather than relying on the display controller, reducing composition overhead.

6. **Fence-based synchronization**: Native fences (`EGL_ANDROID_native_fence_sync`)
   enable GPU-to-GPU synchronization without CPU involvement.

### 13.21.2 Common Performance Pitfalls

| Pitfall | Cause | Diagnosis |
|---------|-------|-----------|
| Jank on first frame | Shader compilation | Check for shader-compile slices in Perfetto |
| High draw time | Too many draw calls | Reduce View hierarchy depth |
| Excessive layer creation | Alpha animations on complex Views | Call `forceHasOverlappingRendering(false)` |
| GPU memory pressure | Too many large bitmaps | Profile with `dumpsys gfxinfo <package>` |
| Texture upload stalls | Large images decoded on RenderThread | Use `prepareToDraw()` API |
| VSync misses | Long UI thread work | Move work off the UI thread |

### 13.21.3 Pipeline Comparison

```mermaid
graph LR
    subgraph "SkiaGL Pipeline"
        A1["EglManager"] --> B1["EGL Context"]
        B1 --> C1["GrDirectContext<br/>(GL)"]
        C1 --> D1["SkSurface wrapping<br/>FBO 0"]
        D1 --> E1["eglSwapBuffers"]
    end

    subgraph "SkiaVulkan Pipeline"
        A2["VulkanManager"] --> B2["VkDevice"]
        B2 --> C2["GrDirectContext<br/>(Vulkan)"]
        C2 --> D2["SkSurface wrapping<br/>VkImage"]
        D2 --> E2["ANativeWindow<br/>queueBuffer"]
    end

    style A1 fill:#4CAF50,color:#fff
    style A2 fill:#2196F3,color:#fff
```

| Aspect | SkiaGL | SkiaVulkan |
|--------|--------|------------|
| Context creation | Faster | Slower (more setup) |
| Per-frame overhead | Higher (implicit state) | Lower (explicit state) |
| Shader compilation | Driver-dependent | SPIR-V (more predictable) |
| Multi-threaded recording | Limited | Better support |
| Memory management | Driver-managed | Explicit (via Skia) |
| Pre-rotation | Not supported | Supported (auto-prerotation + preTransform matrix) |
| Buffer age | Via EGL extension | Tracked by VulkanSurface over its buffer slots |

---

## 13.22 Deep Dive: The CanvasContext Draw Flow

### 13.22.1 CanvasContext Lifecycle

The `CanvasContext` is the central coordinator for a window's rendering. Its lifecycle
is tied to the window surface:

```mermaid
stateDiagram-v2
    [*] --> Created : CanvasContext create
    Created --> SurfaceSet : setSurface
    SurfaceSet --> Drawing : draw
    Drawing --> Drawing : frames
    Paused --> Drawing
    Drawing --> Paused : pause
    Drawing --> Stopped : setStopped true
    Stopped --> Drawing : setStopped false
    Drawing --> SurfaceLost : surface destroyed
    SurfaceLost --> SurfaceSet : setSurface newWindow
    Stopped --> Destroyed : destroy
    SurfaceLost --> Destroyed : destroy
    Destroyed --> [*]
```

There is no explicit resume call for a paused context. `pauseSurface()` only
removes the frame callback and bumps the generation id. Drawing restarts
with the next `DrawFrameTask` (hence the unlabeled return edge).

### 13.22.2 Surface Setup

When a new surface is provided, the CanvasContext configures the pipeline and
the native window:

```cpp
// frameworks/base/libs/hwui/renderthread/CanvasContext.cpp, line 216
void CanvasContext::setSurface(ANativeWindow* window,
                                bool enableTimeout) {
    startHintSession();
    if (window) {
        mNativeSurface =
            std::make_unique<ReliableSurface>(window);
        mNativeSurface->init();
        if (enableTimeout) {
            ANativeWindow_setDequeueTimeout(window, 4000_ms);
        }
    } else {
        mNativeSurface = nullptr;
    }
    setupPipelineSurface();
}
```

The `ReliableSurface` wrapper adds robustness to the native window by handling
transient errors in `dequeueBuffer` and `queueBuffer`.

### 13.22.3 Pipeline Surface Configuration

```cpp
// CanvasContext.cpp, line 332
void CanvasContext::setupPipelineSurface() {
    bool hasSurface = mRenderPipeline->setSurface(
        mNativeSurface ? mNativeSurface->getNativeWindow()
                       : nullptr,
        mSwapBehavior);

    if (mNativeSurface && !mNativeSurface->didSetExtraBuffers()) {
        setBufferCount(mNativeSurface->getNativeWindow());
    }

    mFrameNumber = 0;
    if (hasSurface) {
        mHaveNewSurface = true;
        mSwapHistory.clear();
        if (mNativeSurface != nullptr) {
            native_window_enable_frame_timestamps(
                mNativeSurface->getNativeWindow(), true);
            native_window_set_scaling_mode(
                mNativeSurface->getNativeWindow(),
                NATIVE_WINDOW_SCALING_MODE_FREEZE);
            // (also disables producer throttling)
        }
    } else if (mNativeSurface == nullptr) {
        mRenderThread.removeFrameCallback(this);
        mGenerationID++;
    }
}
```

### 13.22.4 Buffer Count Management

The buffer count is calculated based on the window's minimum undequeued buffers:

```cpp
// CanvasContext.cpp, line 186
static void setBufferCount(ANativeWindow* window) {
    int query_value;
    int err = window->query(window,
        NATIVE_WINDOW_MIN_UNDEQUEUED_BUFFERS, &query_value);
    auto min_undequeued_buffers =
        static_cast<uint32_t>(query_value);
    // min_undequeued + 2 because renderahead was already
    // factored into the query
    int bufferCount = min_undequeued_buffers + 2;
    native_window_set_buffer_count(window, bufferCount);
}
```

Typically this results in 3 buffers (triple buffering): one being displayed, one
being composited by SurfaceFlinger, and one being rendered to by the app.

### 13.22.5 The prepareTree Phase

`prepareTree` is the critical tree-walk that syncs all RenderNode properties and
display lists:

The `TreeInfo` (`MODE_FULL`) is constructed by `DrawFrameTask::run()` before
`CanvasContext::prepareTree()` is entered. For each node, `prepareTreeImpl()`
then performs, in order:

```mermaid
graph TD
    A["DrawFrameTask::run()<br/>TreeInfo setup, MODE_FULL"] --> B["CanvasContext::prepareTree()"]
    B --> C["Root RenderNode<br/>prepareTreeImpl()"]
    C --> E["pushStagingPropertiesChanges()"]
    E --> H["Animate properties"]
    H --> G["prepareLayer() if needed"]
    G --> F["pushStagingDisplayListChanges()"]
    F --> I["Recurse into children"]
    I --> M["pushLayerUpdate()"]

    E --> J["Copy staging props<br/>to render props"]
    F --> K["Swap staging DL<br/>to render DL"]
    G --> L["Create/resize<br/>offscreen layer"]

    style B fill:#2196F3,color:#fff
    style C fill:#4CAF50,color:#fff
```

### 13.22.6 Frame Skipping Logic

The CanvasContext can decide to skip rendering a frame under several conditions:

```cpp
// DrawFrameTask.cpp, line 107
canDrawThisFrame = !info.out.skippedFrameReason.has_value();
```

`SkippedFrameReason` (`SkippedFrameInfo.h`) enumerates six reasons a frame is
skipped:

- `DrawingOff` -- drawing is disabled
- `ContextIsStopped` -- context is stopped (app backgrounded)
- `NothingToDraw` -- the content root has no renderable content
- `NoOutputTarget` -- no surface to draw into
- `NoBuffer` -- reserving the next output buffer failed
- `AlreadyDrawn` -- the last swap already covered the latest vsync (no forced redraw)

When a frame is skipped, any pending texture uploads are still flushed:

```cpp
// DrawFrameTask.cpp, line 143
if (CC_LIKELY(canDrawThisFrame)) {
    context->draw(solelyTextureViewUpdates);
} else {
    // Flush pending texture uploads
    if (GrDirectContext* grContext =
            mRenderThread->getGrContext()) {
        grContext->flushAndSubmit();
    }
    context->waitOnFences();
}
```

---

## 13.23 Deep Dive: WebView Integration

### 13.23.1 WebView Functors

WebView uses a special rendering path because it has its own GL/Vulkan context.
HWUI supports this through "functors" -- callbacks that WebView registers to draw
its content:

```cpp
// Canvas.h, line 150
virtual void drawWebViewFunctor(int /*functor*/) {
    LOG_ALWAYS_FATAL("Not supported");
}
```

### 13.23.2 VkInteropFunctorDrawable

When running on the Vulkan pipeline, WebView's GL content must be interoperated with
Vulkan. The `VkInteropFunctorDrawable` class handles this translation:

```mermaid
graph TD
    A["HWUI Vulkan Pipeline"] --> B["VkInteropFunctorDrawable"]
    B --> C["Allocate shared<br/>AHardwareBuffer"]
    C --> D["WebView renders<br/>GL content<br/>into AHardwareBuffer"]
    D --> E["Import AHardwareBuffer<br/>as VkImage"]
    E --> F["Composite into<br/>Vulkan frame"]

    style A fill:#2196F3,color:#fff
    style D fill:#4CAF50,color:#fff
```

### 13.23.3 Functor Layer Requirements

When a WebView functor is present in the tree, HWUI may need to force layer creation
for correct clipping behavior:

```cpp
// RenderProperties.h, line 167
bool prepareForFunctorPresence(
        bool willHaveFunctor,
        bool ancestorDictatesFunctorsNeedLayer) {
    bool functorsNeedLayer =
        ancestorDictatesFunctorsNeedLayer ||
        CC_UNLIKELY(isClipMayBeComplex()) ||
        CC_UNLIKELY(getOutline().willComplexClip()) ||
        CC_UNLIKELY(getRevealClip().willClip()) ||
        CC_UNLIKELY(getTransformMatrix() &&
            !getTransformMatrix()->isScaleTranslate());
        // ... (same tests on getAnimationMatrix()
        //      and getStaticMatrix())
    mComputedFields.mNeedLayerForFunctors =
        (willHaveFunctor && functorsNeedLayer);
    return CC_LIKELY(
        effectiveLayerType() == LayerType::None) &&
        functorsNeedLayer;
}
```

---

## 13.24 Deep Dive: Shadows and Elevation

### 13.24.1 The Elevation Model

Android's Material Design elevation system creates ambient and spot shadows for
Views with positive Z values:

```cpp
// RenderProperties.h, line 528
bool hasShadow() const {
    return getZ() > 0.0f &&
           getOutline().getPath() != nullptr &&
           getOutline().getAlpha() != 0.0f;
}
```

### 13.24.2 Shadow Colors

Each RenderNode has independent shadow colors:

```cpp
// RenderProperties.h, line 533
SkColor getSpotShadowColor() const {
    return mPrimitiveFields.mSpotShadowColor;
}
SkColor getAmbientShadowColor() const {
    return mPrimitiveFields.mAmbientShadowColor;
}
```

### 13.24.3 Light Source

The `LightingInfo` module maintains a global light source position used for
spot shadow calculations. The light geometry is updated before each frame:

```cpp
// SkiaOpenGLPipeline.cpp, line 163
SkPoint lightCenter = preTransform.mapPoint(
    {lightGeometry.center.x, lightGeometry.center.y});
LightGeometry localGeometry = lightGeometry;
localGeometry.center.x = lightCenter.fX;
localGeometry.center.y = lightCenter.fY;
LightingInfo::updateLighting(localGeometry, lightInfo);
```

### 13.24.4 Shadow Rendering in Skia

Skia renders shadows using `SkShadowUtils`. The shadow computation considers:

- View elevation (Z translation + static elevation)
- Light source position and radius
- Ambient light intensity
- Outline shape (rectangle, rounded rectangle, or path)

```mermaid
graph TD
    A["RenderNode with Z > 0"] --> B["Compute shadow params"]
    B --> C["SkShadowUtils::DrawShadow()"]
    C --> D["Ambient shadow<br/>(soft, all around)"]
    C --> E["Spot shadow<br/>(directional, below)"]
    D --> F["Composited<br/>on canvas"]
    E --> F

    style C fill:#FF9800,color:#fff
```

---

## 13.25 Deep Dive: The DamageAccumulator

### 13.25.1 Purpose

The `DamageAccumulator` tracks which regions of the screen need to be redrawn during
a tree traversal. As `prepareTree` walks the RenderNode tree, each modified node
reports its damage to the accumulator.

### 13.25.2 Transform Tracking

The DamageAccumulator also tracks the current transform from each node to the root,
which is needed for:

- Mapping node-local damage to screen coordinates
- Computing the light source position relative to each layer
- Determining shadow parameters

### 13.25.3 Damage Propagation

When a RenderNode property changes, the damage is propagated up through the tree:

```cpp
// RenderNode.h, line 248
void damageSelf(TreeInfo& info);
```

If a node changes alpha, transform, or clip, its entire bounds are damaged. A
display-list swap also damages the node's full bounds. It does this twice, once before and
once after `syncDisplayList()`. As a result, a change in `isRenderable` is caught on both
sides (HWUI does not track finer content bounds here). When
`getClipDamageToBounds()` is false, the damage is an effectively unbounded rect
rather than the node bounds.

---

## 13.26 Deep Dive: Memory Policies

### 13.26.1 Memory Policy Configuration

The `CacheManager` uses a `MemoryPolicy` structure that defines memory behavior
based on the device characteristics:

```mermaid
graph TD
    A["Process start"] --> B["loadMemoryPolicy()"]
    B --> C{"System or<br/>persistent process?"}
    C -->|Yes| D["sPersistentOrSystemPolicy<br/>(same size limits,<br/>shorter retention)"]
    C -->|No| E{"debug.hwui.memory_policy<br/>set?"}
    E -->|Yes| F["Named policy:<br/>default / lowram /<br/>extremelowram"]
    E -->|No| G{"Low-RAM<br/>device?"}
    G -->|Yes| H["sLowRamPolicy"]
    G -->|No| I["sDefaultMemoryPolicy"]

    style D fill:#4CAF50,color:#fff
    style F fill:#2196F3,color:#fff
    style I fill:#FF9800,color:#fff
```

Only `sExtremeLowRam` actually lowers the size budget (surface-size multiplier 20
instead of the default 48, background retention 0.2). The system/persistent policy
keeps the default size limits but retains idle resources for a much shorter time.

### 13.26.2 Resource Budget Calculation

The GPU memory budget is derived from the screen area:

```
maxResourceBytes = screenWidth * screenHeight *
                   surfaceSizeMultiplier
```

For a 1080x2400 display with the default multiplier of 48 (`12.0f * 4.0f` in
`MemoryPolicy.h`):
```
maxResourceBytes = 1080 * 2400 * 48 = 124,416,000 bytes (~124 MB)
```

(The `extremelowram` policy lowers the multiplier to 20.)

### 13.26.3 Background Retention

When the app goes to the background, GPU resources are reduced to a fraction of the
foreground budget:

```
backgroundResourceBytes = maxResourceBytes *
                          backgroundRetentionPercent
```

Typically 50%, so the ~124 MB foreground budget becomes ~62 MB in the background.

### 13.26.4 Context Destruction Timeout

When all CanvasContexts are stopped (all windows hidden), the CacheManager schedules
the GPU context for destruction after a timeout:

```cpp
// CacheManager.cpp, line 316
void CacheManager::scheduleDestroyContext() {
    if (mMemoryPolicy.contextTimeout > 0) {
        mRenderThread.queue().postDelayed(
            mMemoryPolicy.contextTimeout,
            [this, genId = mGenerationId] {
                if (mGenerationId != genId) return;
                if (!areAllContextsStopped()) return;
                mRenderThread.destroyRenderingContext();
            });
    }
}
```

This releases all GPU memory for fully backgrounded apps.

---

## 13.27 Deep Dive: Fence Synchronization

### 13.27.1 The Role of Fences

Fences are the primary synchronization mechanism in Android's graphics stack. They
allow GPU work to be tracked without CPU blocking.

```mermaid
graph TD
    subgraph "Fence Types"
        A["EGL Fence Sync<br/>(eglCreateSyncKHR)"]
        B["Native Fence<br/>(Android sync fd)"]
        C["Vulkan Semaphore<br/>(VkSemaphore)"]
        D["Vulkan Fence<br/>(VkFence)"]
    end

    subgraph "Usage Points"
        E["Buffer release"] --> A
        E --> B
        F["Frame presentation"] --> B
        F --> C
        G["CPU wait on GPU"] --> D
        G --> A
    end

    style A fill:#4CAF50,color:#fff
    style B fill:#2196F3,color:#fff
    style C fill:#FF9800,color:#fff
    style D fill:#F44336,color:#fff
```

### 13.27.2 Native Fence Sync in EGL

The EglManager creates native fence file descriptors for cross-process synchronization:

```cpp
// EglManager.cpp, line 732
status_t EglManager::createReleaseFence(
        bool useFenceSync, EGLSyncKHR* eglFence,
        int* nativeFence) {
    *nativeFence = -1;
    if (EglExtensions.nativeFenceSync) {
        EGLSyncKHR sync = eglCreateSyncKHR(
            mEglDisplay,
            EGL_SYNC_NATIVE_FENCE_ANDROID,
            nullptr);
        glFlush();
        int fenceFd = eglDupNativeFenceFDANDROID(
            mEglDisplay, sync);
        eglDestroySyncKHR(mEglDisplay, sync);
        *nativeFence = fenceFd;
        *eglFence = EGL_NO_SYNC_KHR;
    } else if (useFenceSync && EglExtensions.fenceSync) {
        // Fall back to EGL fence sync
        *eglFence = eglCreateSyncKHR(
            mEglDisplay, EGL_SYNC_FENCE_KHR, nullptr);
        glFlush();
    }
    return OK;
}
```

### 13.27.3 GPU-Side Fence Wait

The critical `fenceWait` method allows the GPU to wait on a fence without blocking
the CPU:

```cpp
// EglManager.cpp, line 689
status_t EglManager::fenceWait(int fence) {
    if (EglExtensions.waitSync && EglExtensions.nativeFenceSync) {
        // GPU-side wait: no CPU blocking
        int fenceFd = ::dup(fence);
        EGLint attribs[] = {
            EGL_SYNC_NATIVE_FENCE_FD_ANDROID, fenceFd,
            EGL_NONE
        };
        EGLSyncKHR sync = eglCreateSyncKHR(mEglDisplay,
            EGL_SYNC_NATIVE_FENCE_ANDROID, attribs);
        eglWaitSyncKHR(mEglDisplay, sync, 0);
        eglDestroySyncKHR(mEglDisplay, sync);
    } else {
        // CPU-side wait: blocks the calling thread
        // (3s warning timeout, then waits forever)
        waitForeverOnFence(fence, "EglManager::fenceWait");
    }
    return OK;
}
```

The GPU-side wait is strongly preferred. This is because it lets the CPU continue to prepare
the next frame while the GPU waits for the fence to signal.

---

## 13.28 Deep Dive: Stretch and Overscroll Effects

### 13.28.1 Stretch Effect

Android 12 introduced a stretch/overscroll effect that deforms the content when the
user scrolls past the edge. This is implemented through the `StretchEffect` class,
accessed via members of `LayerProperties` (reached as
`mLayerProperties.getStretchEffect()`):

```cpp
// RenderProperties.h, line 103 (in class LayerProperties)
const StretchEffect& getStretchEffect() const {
    return mStretchEffect;
}
StretchEffect& mutableStretchEffect() {
    return mStretchEffect;
}
```

### 13.28.2 Layer Requirement for Stretch

The stretch effect requires a layer to apply the deformation as a post-processing
step:

```cpp
// RenderProperties.h, line 555
bool promotedToLayer() const {
    return mLayerProperties.mType == LayerType::None &&
           fitsOnLayer() &&
           (// ...
            mLayerProperties.getStretchEffect().requiresLayer() ||
            // ...);
}
```

### 13.28.3 StretchMask

The `StretchMask` on each RenderNode defines the region to which the stretch
effect applies:

```cpp
// RenderNode.h, line 130
StretchMask& getStretchMask() { return mStretchMask; }
```

---

## 13.29 Deep Dive: Force Dark (Dark Theme)

### 13.29.1 Automatic Dark Theme

HWUI includes a "force dark" mode that automatically inverts colors for apps that
do not natively support dark theme:

```cpp
// RenderNode.h (private methods)
void handleForceDark(TreeInfo* info);
bool shouldEnableForceDark(TreeInfo* info);
bool isForceInvertDark(TreeInfo& info);
```

### 13.29.2 Per-Node Opt-Out

Individual Views can opt out of force dark transformation:

```cpp
// RenderProperties.h, line 564
bool setAllowForceDark(bool allow) {
    return RP_SET(mPrimitiveFields.mAllowForceDark, allow);
}
bool getAllowForceDark() const {
    return mPrimitiveFields.mAllowForceDark;
}
```

### 13.29.3 Color Transform

When force dark is active, the display list undergoes a color transform that
inverts luminance while preserving hue:

```cpp
// DisplayList.h, line 151
void applyColorTransform(ColorTransform transform) {
    if (mImpl) {
        mImpl->applyColorTransform(transform);
    }
}
```

---

## 13.30 Deep Dive: Hole Punching

### 13.30.1 What is Hole Punching

Hole punching is a technique where HWUI creates a transparent "hole" in its rendered
content. A hardware overlay (e.g., a video surface or camera preview) can then
show through:

```cpp
// Canvas.h, line 154
virtual void punchHole(const SkRRect& rect, float alpha) = 0;
```

### 13.30.2 Usage in the Pipeline

```mermaid
graph TD
    A["App Window<br/>(HWUI rendered)"] --> B["Hole Punch<br/>(transparent region)"]
    B --> C["Hardware Overlay<br/>(video decoder output)"]
    C --> D["Display"]

    E["SurfaceFlinger"] --> F["App layer with hole"]
    E --> G["Video layer underneath"]
    F --> D
    G --> D

    style B fill:#FF9800,color:#fff
    style C fill:#4CAF50,color:#fff
```

Hole punching is tracked per-RenderNode:

```cpp
// RenderNode.h, line 295
bool mHasHolePunches;
```

---

## 13.31 Build System Integration

### 13.31.1 HWUI Build Configuration

HWUI is built as part of `frameworks/base` and links against both Skia and the
native graphics libraries. Key build targets:

- `libhwui` -- The main HWUI shared library
- `hwui_unit_tests` -- Native unit tests
- `hwui_static_deps` -- A `cc_defaults` module carrying the (mostly shared)
  library dependencies

### 13.31.2 Skia Build Integration

Skia is built from `external/skia/` with Android-specific build configuration that:

- Enables the Ganesh GPU backend (GL and Vulkan) and builds the Graphite tree
  (used by SurfaceFlinger's `GraphiteVkRenderEngine`)
- Enables Android-specific SkSurface extensions
- Configures SIMD optimizations for the target architecture
- Excludes unused backends (Metal, Dawn, D3D)

### 13.31.3 Vulkan Loader Build

The Vulkan loader (`libvulkan.so`) is built from `frameworks/native/vulkan/libvulkan/`
with auto-generated dispatch tables from the Vulkan specification XML.

---

## 13.32 Testing Infrastructure

### 13.32.1 HWUI Tests

HWUI includes several test suites:

- **Unit tests** (`tests/unit/`): Test individual classes like `RenderNode`,
  `RenderProperties`, `DamageAccumulator`
- **Micro benchmarks** (`tests/microbench/`, module `hwuimicro`): Per-operation
  benchmarks such as `CanvasOpBench`
- **Macro benchmarks** (`tests/macrobench/`, module `hwuimacro`): Performance
  benchmarks for the full rendering pipeline

### 13.32.2 CTS Graphics Tests

The Compatibility Test Suite includes extensive graphics tests:

- **CtsGraphicsTestCases**: Tests for `Canvas`, `Paint`, `Path`, `Bitmap`
- **CtsUiRenderingTestCases**: Tests for hardware-accelerated rendering
- **CtsDeqpTestCases** (`external/deqp/android/cts/`): The dEQP-derived GLES,
  EGL, and Vulkan conformance suite

### 13.32.3 Perfetto Integration for Testing

HWUI's ATRACE integration enables automated performance testing:

```cpp
// DrawFrameTask.cpp, line 91
ATRACE_FORMAT("DrawFrames %" PRId64, vsyncId);
```

```cpp
// RenderThread.cpp, line 109
ATRACE_FORMAT_INSTANT("queue mFrameCallbackTask to run after %.2fms",
    toFloatMillis(runAt - SteadyClock::now()).count());
```

These trace events can be captured and analyzed in CI pipelines to detect
performance regressions.

---

## 13.33 Evolution and Future Directions

### 13.33.1 Historical Pipeline Evolution

```mermaid
timeline
    title Android Graphics Pipeline Evolution
    section Early Android (1.0-2.x)
        Software rendering only : Skia CPU backend
    section Honeycomb (3.0)
        Hardware acceleration : HWUI v1 with OpenGL ES 2.0
    section Ice Cream Sandwich (4.0)
        GPU rendering default : DisplayList renderer
    section Lollipop (5.0)
        RenderThread : Async GPU rendering
    section Nougat (7.0)
        Vulkan 1.0 : New GPU API support
    section Pie (9.0)
        Skia pipeline : Replaced legacy GLES renderer
    section Android 10
        ANGLE : GL-on-Vulkan translation layer
    section Android 12
        Vulkan productionized : SkiaVulkan opt-in per device
        Stretch overscroll : New visual effect
    section Android 13+
        Graphite development : Next-gen Skia backend
        ADPF integration : Performance hints
    section Android 17
        Graphite in RenderEngine : GraphiteVkRenderEngine rollout
        Display LUTs : HWC/SurfaceFlinger HDR tone-map LUTs
        Multi-display modeset : State-machine driven mode switching
        GPU composition offload : Threaded RenderEngine for virtual displays
```

### 13.33.2 Graphite Adoption Path

Skia's Graphite backend is the successor to Ganesh. In Android 17 it has reached
production code in SurfaceFlinger's RenderEngine (`GraphiteVkRenderEngine`, gated behind
the rollout flags described in Section 13.43). HWUI still renders with Ganesh
(its `RenderPipelineType` enum has no Graphite variant). Its adoption path for Android
is:

1. Feature parity with Ganesh for Android use cases (composition first)
2. Performance validation on representative workloads
3. Gradual rollout behind feature flags -- in A17, RenderEngine on phones, then desktop
4. Eventual extension to HWUI's per-app rendering

### 13.33.3 Vulkan-First Strategy

AOSP is moving toward a Vulkan-first strategy where:

- Vulkan is the preferred HWUI pipeline when `ro.hwui.use_vulkan` is set.
  When `vulkan_default_and_fallback` is enabled, HWUI defaults to Vulkan with
  SkiaGL fallback (Sections 13.34.3 and 13.46.3).
- ANGLE provides GLES compatibility on top of Vulkan
- The Vulkan driver is updatable via APEX modules
- RenderEngine in SurfaceFlinger can run on Vulkan via Ganesh
  (`debug.renderengine.backend` set to `skiavk` or `skiavkthreaded`)
  or Graphite (`ro.surface_flinger.renderengine_graphite_vulkan`, Section 13.43.2).
  Otherwise the default remains GL.

This simplifies the stack by having a single GPU API path while maintaining backward
compatibility through ANGLE.

### 13.33.4 GPU Driver Updatability

The APEX-based driver loading mechanism (folded into `LoadBuiltinDriver` in
`driver.cpp`, line 202, as described in 13.3.3) enables:

- Monthly GPU driver updates without OTA
- Faster bug fixes for GPU-related issues
- Per-device driver optimization
- A/B driver testing

---

## 13.34 Deep Dive: The IRenderPipeline Interface

### 13.34.1 Pipeline Abstraction

The `IRenderPipeline` interface defines the contract that both `SkiaOpenGLPipeline`
and `SkiaVulkanPipeline` implement. This interface is the abstraction boundary
between the rendering logic and the GPU API:

```mermaid
classDiagram
    class IRenderPipeline {
        <<interface>>
        +makeCurrent() MakeCurrentResult
        +getFrame() Frame
        +draw() DrawResult
        +swapBuffers() bool
        +setSurface() bool
        +createTextureLayer() DeferredLayerUpdater*
        +onStop()
        +onDestroyHardwareResources()
        +isSurfaceReady() bool
        +isContextReady() bool
        +flush() unique_fd
    }

    class IGpuContextCallback {
        <<interface>>
        +onContextDestroyed()
    }

    class SkiaPipeline {
        #mRenderThread : RenderThread&
        #mColorMode : ColorMode
        +renderFrame()
        +renderLayers()
    }

    class SkiaGpuPipeline {
        -mPinnedImages : vector
        +createOrUpdateLayer()
        +pinImages()
        +unpinImages()
        +getBufferSkSurface()
    }

    class SkiaOpenGLPipeline {
        -mEglManager : EglManager&
        -mEglSurface : EGLSurface
        +makeCurrent()
        +draw()
        +swapBuffers()
    }

    class SkiaVulkanPipeline {
        -mVkSurface : VulkanSurface*
        +makeCurrent()
        +draw()
        +swapBuffers()
    }

    IRenderPipeline <|-- SkiaPipeline
    SkiaPipeline <|-- SkiaGpuPipeline
    SkiaGpuPipeline <|-- SkiaOpenGLPipeline
    SkiaGpuPipeline <|-- SkiaVulkanPipeline
    IGpuContextCallback <|-- SkiaOpenGLPipeline
    IGpuContextCallback <|-- SkiaVulkanPipeline
```

### 13.34.2 The DrawResult Structure

The draw result communicates timing information back to the caller:

```cpp
// nested inside IRenderPipeline (IRenderPipeline.h)
struct DrawResult {
    bool success = false;    // Whether the draw succeeded
    static constexpr nsecs_t kUnknownTime = -1;
    // When GPU command submission occurred (kUnknownTime if unknown)
    nsecs_t commandSubmissionTime = kUnknownTime;
    android::base::unique_fd presentFence; // Fence for presentation
};
```

### 13.34.3 Pipeline Selection Decision Tree

```mermaid
graph TD
    A["Properties::peekRenderPipelineType()"] --> F{"vulkan_default_and_fallback<br/>enabled?"}
    F -->|"false (default in cp4a / trunk_staging)"| L1{"debug.hwui.renderer set?"}
    L1 -->|"skiavk"| V["SkiaVulkan"]
    L1 -->|"skiagl or other"| G["SkiaGL"]
    L1 -->|"unset"| L2{"ro.hwui.use_vulkan?"}
    L2 -->|"true"| V
    L2 -->|"false / unset"| G

    F -->|"true"| N1["useVulkan = ro.hwui.use_vulkan or true<br/>debug.hwui.renderer overrides if set"]
    N1 -->|"useVulkan = false"| G
    N1 -->|"useVulkan = true"| N2{"VulkanManager::initialize()"}
    N2 -->|"true"| V
    N2 -->|"false, explicitly requested"| FATAL["LOG_ALWAYS_FATAL"]
    N2 -->|"false, default only"| G

    style V fill:#2196F3,color:#fff
    style G fill:#4CAF50,color:#fff
    style FATAL fill:#E53935,color:#fff
```

`Properties::peekRenderPipelineType()` (`frameworks/base/libs/hwui/Properties.cpp:218-254`)
branches on `com.android.graphics.hwui.flags.vulkan_default_and_fallback`
(`hwui_flags.aconfig:288-293`). That flag has no `ENABLED` release override in
`build/release/aconfig/cp4a/` or `trunk_staging/`, so it remains off by default in
`android17-qpr2-release`. When the flag is off, HWUI performs no runtime Vulkan probe.
`ro.hwui.use_vulkan` defaults to `false`, and `debug.hwui.renderer` overrides it,
defaulting to `SkiaGL`.

When `vulkan_default_and_fallback` is enabled, HWUI defaults `useVulkan` to `true` when
`ro.hwui.use_vulkan` is unset (with `debug.hwui.renderer` overriding if non-empty), and
probes `VulkanManager::getInstance()->initialize()`. On init failure, it aborts with
`LOG_ALWAYS_FATAL` if Vulkan was explicitly requested. Otherwise it falls back to
`SkiaGL` (Sections 13.1.4 and 13.46.3).

---

## 13.35 Deep Dive: The RenderState

### 13.35.1 Purpose

The `RenderState` tracks global rendering state on the RenderThread, including:

- Active layers (for memory tracking)
- Context destruction callbacks
- GPU resource cleanup

### 13.35.2 Context Callbacks

Both `SkiaOpenGLPipeline` and `SkiaVulkanPipeline` register as context callbacks:

```cpp
// SkiaOpenGLPipeline.cpp, line 49
SkiaOpenGLPipeline::SkiaOpenGLPipeline(RenderThread& thread)
    : SkiaGpuPipeline(thread), mEglManager(thread.eglManager()) {
    thread.renderState().registerContextCallback(this);
}
```

When the GPU context is destroyed (e.g., during memory trimming), all registered
callbacks are notified so they can release their GPU resources.

### 13.35.3 Layer Tracking

The RenderState maintains a set of active layers for memory reporting:

```cpp
// CacheManager.cpp, line 244
for (std::set<Layer*>::iterator it =
        renderState->mActiveLayers.begin();
     it != renderState->mActiveLayers.end(); it++) {
    const Layer* layer = *it;
    log.appendFormat("    %s size %dx%d\n",
        layerType, layer->getWidth(), layer->getHeight());
    layerMemoryTotal +=
        layer->getWidth() * layer->getHeight() * 4;
}
```

---

## 13.36 Deep Dive: Frame Timing and Jank Detection

### 13.36.1 The JankTracker

HWUI includes a built-in jank detector (`JankTracker.h`) that monitors frame timing
and classifies frame drops:

```mermaid
graph TD
    A["Frame Completed"] --> B["JankTracker::finishFrame()"]
    B --> C{"Frame Duration<br/>> Deadline?"}
    C -->|Yes| D["Classify Jank"]
    C -->|No| E["Normal Frame"]

    D --> F{"Cause?"}
    F -->|"Missed the vsync"| G["kMissedVsync"]
    F -->|"Input waited too long"| H["kHighInputLatency"]
    F -->|"UI thread slow"| I["kSlowUI"]
    F -->|"Sync phase slow"| J["kSlowSync"]
    F -->|"RenderThread slow"| K["kSlowRT"]
    F -->|"Past frame deadline"| L["kMissedDeadline"]

    style D fill:#F44336,color:#fff
    style E fill:#4CAF50,color:#fff
```

These are the `JankType` buckets from `ProfileData.h` (plus a legacy
`kMissedDeadlineLegacy` variant).

### 13.36.2 Frame Info Tracking

Each frame's timing is recorded in a `FrameInfo` array indexed by the 25-entry
`FrameInfoIndex` enum (`FrameInfo.h`). Indices 0-13 are filled by the UI thread
(`UI_THREAD_FRAME_INFO_SIZE = 14`); the rest by the RenderThread/GPU:

| Index | Name | Thread | Description |
|-------|------|--------|-------------|
| 0 | Flags | UI | Frame flags (e.g. window layout changed) |
| 1 | FrameTimelineVsyncId | UI | VSYNC identifier for the frame timeline |
| 2 | IntendedVsync | UI | Target VSYNC time |
| 3 | Vsync | UI | Actual VSYNC time |
| 4 | InputEventId | UI | Id of the driving input event |
| 5 | HandleInputStart | UI | Start of input processing |
| 6 | AnimationStart | UI | Start of animations |
| 7 | PerformTraversalsStart | UI | Start of measure/layout |
| 8 | DrawStart | UI | Start of draw recording |
| 9 | FrameDeadline | UI | Deadline for this frame |
| 10 | FrameStartTime | UI | Frame start timestamp |
| 11 | FrameInterval | UI | Expected frame interval |
| 12 | WorkloadTarget | UI | Workload target hint |
| 13 | AnimationTime | UI | Animation timestamp |
| 14 | SyncQueued | RT | Time sync was queued |
| 15 | SyncStart | RT | Start of sync on RenderThread |
| 16 | IssueDrawCommandsStart | RT | Start of GPU command issue |
| 17 | SwapBuffers | RT | Time of buffer swap |
| 18 | FrameCompleted | RT | Frame fully complete |
| 19 | DequeueBufferDuration | RT | Time spent dequeuing buffer (duration) |
| 20 | QueueBufferDuration | RT | Time spent queuing buffer (duration) |
| 21 | GpuCompleted | GPU | GPU work completion time |
| 22 | SwapBuffersCompleted | RT | Swap completion time |
| 23 | DisplayPresentTime | - | Display present time |
| 24 | CommandSubmissionCompleted | RT | GPU command submission completed |

### 13.36.3 GPU Profiling Visualization

The `FrameInfoVisualizer` draws colored bars on-screen showing per-frame timing:

```cpp
// SkiaOpenGLPipeline.cpp, line 172
if (CC_UNLIKELY(Properties::showDirtyRegions ||
    ProfileType::None != Properties::getProfileType())) {
    std::scoped_lock lock(profilerLock);
    SkCanvas* profileCanvas = surface->getCanvas();
    SkiaProfileRenderer profileRenderer(
        profileCanvas, frame.width(), frame.height());
    profiler->draw(profileRenderer);
}
```

The bars are drawn directly onto the surface canvas after the main frame content,
providing real-time performance visualization.

---

## 13.37 Deep Dive: The CommonPool Thread Pool

### 13.37.1 Background Work Distribution

HWUI uses a `CommonPool` thread pool for non-time-critical work:

```cpp
// CacheManager.cpp, line 97
class CommonPoolExecutor : public SkExecutor {
public:
    virtual void add(std::function<void(void)> func) override {
        CommonPool::post(std::move(func));
    }
};
```

The actual CommonPool users in HWUI are:

- Skia's background executor (via the `SkExecutor` adapter above)
- Frame fence waits (`CanvasContext`'s `mFrameFences`)
- ADPF hint-session creation and thread updates (`HintSessionWrapper`)
- SKP capture file writing (`SkiaPipeline`)

(Hardware bitmap texture uploads do *not* go through CommonPool -- the
`HardwareBitmapUploader` runs its own dedicated upload thread.)

### 13.37.2 Integration with Skia

Skia uses the executor for parallelizing internal work:

```cpp
// CacheManager.cpp, line 108
contextOptions->fExecutor = &sDefaultExecutor;
```

Ganesh uses this executor for software path rendering and clip-mask
rasterization, and (on Vulkan) for background pipeline compilation -- not for
GPU command recording itself.

---

## 13.38 Deep Dive: Bitmap Handling

### 13.38.1 Hardware Bitmaps

Android supports "hardware bitmaps" that are stored directly in GPU memory:

```mermaid
graph TD
    A["Bitmap.createBitmap()"] --> B{"Hardware<br/>Bitmap?"}
    B -->|Yes| C["AHardwareBuffer<br/>allocation"]
    C --> D["GPU texture<br/>(via Gralloc)"]
    B -->|No| E["Java heap<br/>allocation"]
    E --> F["CPU memory"]

    G["Draw bitmap"] --> H{"Source?"}
    H -->|Hardware| I["Direct texture<br/>binding (fast)"]
    H -->|CPU| J["Upload to GPU<br/>(slow first time)"]

    style C fill:#4CAF50,color:#fff
    style E fill:#FF9800,color:#fff
```

### 13.38.2 Bitmap Upload Optimization

`SkiaGpuPipeline::prepareToDraw()` pre-uploads a bitmap to GPU memory before
the frame rendering phase:

```cpp
// SkiaGpuPipeline.cpp, line 137
void SkiaGpuPipeline::prepareToDraw(
        const RenderThread& thread, Bitmap* bitmap) {
    GrDirectContext* context = thread.getGrContext();
    if (context && !bitmap->isHardware()) {
        ATRACE_FORMAT("Bitmap#prepareToDraw %dx%d",
            bitmap->width(), bitmap->height());
        auto image = bitmap->makeImage();
        if (image.get()) {
            skgpu::ganesh::PinAsTexture(context, image.get());
            skgpu::ganesh::UnpinTexture(context, image.get());
            context->flushAndSubmit();
        }
    }
}
```

The pin/unpin sequence forces the upload to happen immediately and frees the
reference. The texture remains in the GPU resource cache for later use.

### 13.38.3 HardwareBitmapUploader

The `HardwareBitmapUploader` class handles converting software bitmaps to
hardware bitmaps. It can use either the GL or Vulkan context:

```mermaid
graph TD
    A["Software Bitmap"] --> B["HardwareBitmapUploader"]
    B --> C["Allocate AHardwareBuffer"]
    C --> D{"Pipeline?"}
    D -->|SkiaGL| E1["EGLUploader:<br/>EGLImage + GL texture upload"]
    D -->|SkiaVulkan| E2["VkUploader:<br/>VkImage texture upload"]
    E1 --> F["Hardware Bitmap Ready"]
    E2 --> F

    style B fill:#2196F3,color:#fff
    style F fill:#4CAF50,color:#fff
```

---

## 13.39 Appendix: Key File Reference

### 13.39.1 OpenGL ES Stack

| File | Path | Purpose |
|------|------|---------|
| `eglApi.cpp` | `frameworks/native/opengl/libs/EGL/` | EGL API entry points |
| `egl.cpp` | `frameworks/native/opengl/libs/EGL/` | Driver initialization |
| `egl_platform_entries.cpp` | `frameworks/native/opengl/libs/EGL/` | Platform EGL implementation |
| `Loader.cpp` | `frameworks/native/opengl/libs/EGL/` | Driver loading |
| `MultifileBlobCache.cpp` | `frameworks/native/opengl/libs/EGL/` | Shader cache |
| `egl_display.cpp` | `frameworks/native/opengl/libs/EGL/` | Display management |
| `egl_object.cpp` | `frameworks/native/opengl/libs/EGL/` | Object reference counting |
| `gl2.cpp` | `frameworks/native/opengl/libs/GLES2/` | GLES2 trampolines |

### 13.39.2 Vulkan Stack

| File | Path | Purpose |
|------|------|---------|
| `api.cpp` | `frameworks/native/vulkan/libvulkan/` | API layer / layer management |
| `driver.cpp` | `frameworks/native/vulkan/libvulkan/` | Driver loading / HAL interface |
| `swapchain.cpp` | `frameworks/native/vulkan/libvulkan/` | Swapchain ↔ ANativeWindow |
| `layers_extensions.cpp` | `frameworks/native/vulkan/libvulkan/` | Layer/extension discovery |
| `api_gen.cpp` | `frameworks/native/vulkan/libvulkan/` | Generated dispatch |
| `driver_gen.cpp` | `frameworks/native/vulkan/libvulkan/` | Generated driver dispatch |
| `null_driver.cpp` | `frameworks/native/vulkan/nulldrv/` | Null driver for testing |
| `vkprofiles.cpp` | `frameworks/native/vulkan/vkprofiles/` | Android baseline profiles |

### 13.39.3 HWUI Stack

| File | Path | Purpose |
|------|------|---------|
| `RenderNode.h` | `frameworks/base/libs/hwui/` | View mirror in native |
| `RenderProperties.h` | `frameworks/base/libs/hwui/` | Visual property storage |
| `Canvas.h` | `frameworks/base/libs/hwui/hwui/` | Abstract drawing API |
| `SkiaCanvas.h` | `frameworks/base/libs/hwui/` | Skia Canvas implementation |
| `DisplayList.h` | `frameworks/base/libs/hwui/` | Command stream container |
| `CanvasOpTypes.h` | `frameworks/base/libs/hwui/canvas/` | Operation type enum |
| `RenderThread.cpp` | `frameworks/base/libs/hwui/renderthread/` | Singleton render thread |
| `DrawFrameTask.cpp` | `frameworks/base/libs/hwui/renderthread/` | Frame sync + draw task |
| `CanvasContext.cpp` | `frameworks/base/libs/hwui/renderthread/` | Window rendering coordinator |
| `EglManager.cpp` | `frameworks/base/libs/hwui/renderthread/` | EGL context management |
| `VulkanManager.cpp` | `frameworks/base/libs/hwui/renderthread/` | Vulkan context management |
| `VulkanSurface.cpp` | `frameworks/base/libs/hwui/renderthread/` | Vulkan window surface |
| `CacheManager.cpp` | `frameworks/base/libs/hwui/renderthread/` | GPU memory management |
| `SkiaOpenGLPipeline.cpp` | `frameworks/base/libs/hwui/pipeline/skia/` | GL rendering pipeline |
| `SkiaVulkanPipeline.cpp` | `frameworks/base/libs/hwui/pipeline/skia/` | Vulkan rendering pipeline |
| `SkiaGpuPipeline.cpp` | `frameworks/base/libs/hwui/pipeline/skia/` | Common GPU pipeline |
| `RenderNodeDrawable.cpp` | `frameworks/base/libs/hwui/pipeline/skia/` | Node drawing logic |
| `RenderProxy.cpp` | `frameworks/base/libs/hwui/renderthread/` | UI thread proxy |

### 13.39.4 System Properties Reference

| Property | Default | Description |
|----------|---------|-------------|
| `debug.hwui.renderer` | (varies) | Force pipeline: `skiagl` or `skiavk` |
| `debug.hwui.profile` | `false` | Enable frame timing profiling |
| `debug.hwui.overdraw` | `false` | Show overdraw visualization |
| `debug.hwui.capture_skp_enabled` | `false` | Enable SKP capture |
| `debug.egl.callstack` | `false` | Log call stacks on EGL errors |
| `debug.vulkan.layers` | (empty) | Colon-separated Vulkan layers |
| `debug.gles.layers` | (empty) | Colon-separated GLES layers |
| `ro.hardware.vulkan` | (vendor) | Vulkan driver name |
| `ro.hardware.egl` | (vendor) | EGL driver name |
| `ro.vulkan.apex` | (empty) | Vulkan APEX module name |
| `debug.hwui.use_buffer_age` | `true` | Enable buffer age optimization |
| `debug.hwui.trace_gpu_resources` | `false` | Trace GPU memory |
| `debug.hwui.show_dirty_regions` | `false` | Flash dirty regions |
| `ro.hwui.use_vulkan` | `false` | Select SkiaVulkan as the default pipeline |

### 13.39.5 Mermaid: Complete Data Flow

This diagram summarizes the complete data flow from a View property change to a pixel
on the display:

```mermaid
graph TD
    subgraph "Java Layer"
        A1["View.setAlpha(0.5f)"]
        A2["View.invalidate()"]
        A3["ViewRootImpl.scheduleTraversals()"]
        A4["Choreographer VSYNC callback"]
        A5["ViewRootImpl.performDraw()"]
        A6["View.updateDisplayListIfDirty()"]
        A7["RecordingCanvas.drawRect()"]
    end

    subgraph "HWUI Native (UI Thread)"
        B1["RenderNode.mutateStagingProperties()"]
        B2["Canvas.create_recording_canvas()"]
        B3["RecordingCanvas reset<br/>(DisplayListData)"]
        B4["SkCanvas draw operations"]
        B5["RenderNode.setStagingDisplayList()"]
    end

    subgraph "HWUI Native (RenderThread)"
        C1["DrawFrameTask.run()"]
        C2["syncFrameState()"]
        C3["RenderNode.prepareTree()"]
        C4["pushStagingPropertiesChanges()"]
        C5["pushStagingDisplayListChanges()"]
        C6["CanvasContext.draw()"]
        C7["SkiaPipeline.renderFrame()"]
        C8["RenderNodeDrawable.draw()"]
        C9["DisplayListData replay"]
    end

    subgraph "GPU Layer"
        D1["Skia Ganesh"]
        D2["GrOpsTask batching"]
        D3["GPU command buffer"]
        D4["Shader compilation"]
        D5["GPU execution"]
    end

    subgraph "Composition Layer"
        E1["BufferQueue.queueBuffer()"]
        E2["SurfaceFlinger::commitTransactions()"]
        E3["HWC.validate()"]
        E4["RenderEngine (if CLIENT)"]
        E5["HWC.present()"]
        E6["Display Controller"]
        E7["Physical Display"]
    end

    A1 --> B1
    A2 --> A3
    A3 --> A4
    A4 --> A5
    A5 --> A6
    A6 --> B2
    B2 --> B3
    B3 --> B4
    A7 --> B4
    B4 --> B5

    B5 --> C1
    C1 --> C2
    C2 --> C3
    C3 --> C4
    C3 --> C5
    C2 --> C6
    C6 --> C7
    C7 --> C8
    C8 --> C9

    C9 --> D1
    D1 --> D2
    D2 --> D3
    D3 --> D4
    D4 --> D5

    D5 --> E1
    E1 --> E2
    E2 --> E3
    E3 --> E4
    E4 --> E5
    E3 --> E5
    E5 --> E6
    E6 --> E7

    style A1 fill:#4CAF50,color:#fff
    style C1 fill:#2196F3,color:#fff
    style D1 fill:#FF9800,color:#fff
    style E2 fill:#9C27B0,color:#fff
    style E7 fill:#F44336,color:#fff
```

---

## 13.40 Glossary

| Term | Definition |
|------|-----------|
| **AHardwareBuffer** | Cross-process GPU buffer handle |
| **ANGLE** | Almost Native Graphics Layer Engine (GL-on-Vulkan) |
| **BufferQueue** | Producer-consumer buffer management between app and SurfaceFlinger |
| **CTS** | Compatibility Test Suite |
| **DamageRegion** | Screen area that needs redrawing |
| **DisplayList** | Recorded canvas operation stream |
| **EGL** | Native platform interface for GPU contexts |
| **FBO** | Framebuffer Object (GL offscreen render target) |
| **Ganesh** | Skia's current production GPU backend |
| **GLES** | OpenGL for Embedded Systems |
| **Graphite** | Skia's next-generation GPU backend |
| **Gralloc** | Graphics memory allocator HAL |
| **GrDirectContext** | Skia's GPU context object (formerly named GrContext) |
| **HAL** | Hardware Abstraction Layer |
| **HWC** | Hardware Composer |
| **HWUI** | Hardware UI (Android's native rendering library) |
| **ICD** | Installable Client Driver (Vulkan driver) |
| **Jank** | Visible frame drop or stutter |
| **Layer** | Offscreen render target for compositing |
| **ProcHook** | Vulkan loader function interception point |
| **RenderEngine** | SurfaceFlinger's GPU composition engine |
| **RenderNode** | Native counterpart of a Java View |
| **RenderThread** | Dedicated thread for GPU rendering in each app |
| **SKP** | Skia Picture (serialized draw command recording) |
| **SkSL** | Skia's Shading Language |
| **SPIR-V** | Standard Portable Intermediate Representation for Vulkan |
| **SurfaceFlinger** | System compositor |
| **TLS** | Thread-Local Storage |
| **VSYNC** | Vertical Synchronization signal from display |
| **VulkanSurface** | HWUI's Vulkan window surface wrapper |

---

## 13.41 Android 17: Threaded RenderEngine and GPU Composition Offload

### 13.41.1 The Threaded RenderEngine

SurfaceFlinger has long supported running its RenderEngine on a dedicated worker thread
inside the SurfaceFlinger process. The wrapper that implements this is
`RenderEngineThreaded`, declared in
`frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.h` (line 38). It owns a
single worker thread and a queue of work items. Every call into the `RenderEngine` API is
turned into a lambda and enqueued for that thread:

```cpp
// frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.h, line 100
const char* const mThreadName = "RenderEngine";
std::thread mThread GUARDED_BY(mThreadMutex);
// ...
using Work = std::function<void(renderengine::RenderEngine&)>;
mutable std::queue<Work> mFunctionCalls GUARDED_BY(mThreadMutex);
```

The constructor spins up the thread, which runs `threadMain()` and drains the work queue:

```cpp
// frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.cpp, line 50
mThread = std::thread(&RenderEngineThreaded::threadMain, this, factory);
```

This wrapper runs RenderEngine on another *thread*, still inside SurfaceFlinger's
own address space. The win is that GPU command recording and submission move off
the SurfaceFlinger main thread. The main thread can then keep latching buffers and
handle transactions.

In Android 17 the non-threaded path is gone. `RenderEngine::create()`
in `frameworks/native/libs/renderengine/RenderEngine.cpp` (lines 66-71) *always*
returns `RenderEngineThreaded::create(...)`. If a caller requested
`Threaded::No`, it logs an error ("Non-threaded RenderEngine not supported") and
proceeds with the threaded engine anyway. The `Threaded::Yes/No` builder option,
`chooseRenderEngineType()` in
`frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp` (line 979), and the
`mRenderEngine->isThreaded()` query all still exist. They feed feature gates such as
the offload-composition flag below. But the underlying engine object is the
threaded wrapper either way.

Note that this off-main-thread threading is a *different* feature from out-of-process
rendering (OOPR). RenderEngineThreaded keeps composition inside SurfaceFlinger and
only moves GPU submission to a worker thread. The separate, genuinely cross-process
OOPR render-command channel that Android 17 also ships is covered in 13.41.3.

### 13.41.2 Offloading Virtual-Display Composition (Android 17)

Android 17 uses the threaded RenderEngine to offload *virtual display* client
composition entirely off the main thread. This is gated by the `offload_gpu_composition`
flag:

```
# frameworks/native/services/surfaceflinger/surfaceflinger_flags_new.aconfig
flag {
  name: "offload_gpu_composition"
  namespace: "window_surfaces"
  description: "Offload virtual display client composition from main thread"
  is_fixed_read_only: true
}
```

The decision is made in `SurfaceFlinger.cpp`, which combines the flag with the threaded
capability of the engine:

```cpp
// frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp, line 3556
const bool canOffloadGpuComposition =
        FlagManager::getInstance().offload_gpu_composition() &&
        mRenderEngine->isThreaded();
```

When `canOffloadGpuComposition` holds and no main-thread client composition is required,
SurfaceFlinger hands the virtual display's whole composition pass to a
`BackgroundExecutor` worker thread. That thread runs a second `CompositionEngine` instance
(which shares the one threaded RenderEngine -- that is why `isThreaded()` gates the
feature). SurfaceFlinger gets a `std::future<void>` that signals when the offloaded
composition completes. It does not block the main thread.

```mermaid
graph TD
    A["SurfaceFlinger main thread"] --> B{"offload_gpu_composition<br/>and isThreaded()?"}
    B -->|"No"| C["Composite on main thread<br/>(blocking)"]
    B -->|"Yes (virtual display)"| D["Post to BackgroundExecutor"]
    D --> E["BackgroundExecutor thread:<br/>mOffloadedCompositionEngine->present()"]
    E --> F["Shared threaded RenderEngine:<br/>GPU command record + submit"]
    F --> G["std::future&lt;void&gt; completion<br/>returned to main thread"]

    style A fill:#9C27B0,color:#fff
    style E fill:#2196F3,color:#fff
    style G fill:#4CAF50,color:#fff
```

The related `force_slower_follower_gpu_composition_platform` flag (same aconfig file)
forces "follower" connected displays onto GPU composition. This is so that a slower secondary
display does not throttle the primary. Together these flags give SurfaceFlinger finer
control over where and on which thread composition runs in multi-display setups.

### 13.41.3 The Real OOPR: a Client-Recorded Render-Command Channel

Separate from the threaded RenderEngine, Android 17 ships actual out-of-process
rendering infrastructure. It is a cross-process channel where a *client* process records
Skia draw commands and SurfaceFlinger replays them. The client does not render
into a GraphicBuffer and hand the finished pixels over. It is flag-gated by
`out_of_process_rendering` (namespace `window_surfaces`) in
`frameworks/native/libs/gui/libgui_flags.aconfig` and is not the default path yet,
but the machinery is fully present in the tree.

The channel is built from a shared-memory region and a pair of producer/consumer
endpoints:

- `RenderCommandBufferProducer` (`frameworks/native/libs/gui/OoprQueue.cpp`)
  lives in the client. Its constructor (line 75) allocates an `IpcRenderRegion` in a
  sealed `memfd` region (`memfd_create("oopr_queue", ...)`, line 47). It exposes `startRecording()`
  (line 94) and `endRecording()` (line 112), so the client records a frame's
  worth of draw ops.
  The producer is serialized into a transaction. This passes the fd to SurfaceFlinger
  (`writeToParcel` dups the memfd) via
  `SurfaceComposerClient::Transaction::setRenderCommandBuffer()`
  (`SurfaceComposerClient.cpp`, line 2733) and a paired
  `setRenderCommandBufferFrameId()` (line 2747).
- `RenderCommandBufferConsumer` (`frameworks/native/libs/gui/OoprQueue.cpp`, line 168)
  is the SurfaceFlinger end. It adopts the fd, maps the same `IpcRenderRegion`, and
  works with `drainRenderCommandBuffer()` and `renderCommandBufferToCanvas()`
  (`frameworks/native/libs/ipcrenderbuffer/src/RenderBufferOps.cpp`) to drain side
  effects and replay draw ops.
- `IpcRenderRegion` (`frameworks/native/libs/gui/include/gui/OoprQueue.h`, line 289) holds a
  `RenderCommandBuffer` (`OoprQueue<OoprFrame>`, four frame slots with 256 MiB virtual
  reservation per slot). It uses cache-line-aligned atomic counters (`mHi`, `mLo`, and
  `mLastDrainedFrameId`) so producer and consumer synchronize without cross-process locks.
- `OoprServer` (`frameworks/native/libs/ipcrenderbuffer/src/OoprServer.cpp`, held as
  `mOoprServer` in `SurfaceFlinger.h`, line 1753) tracks the shared `GraphicBuffer`s,
  `OoprNode`s, and `OoprBitmap`s that each client registers. SurfaceFlinger constructs
  `mOoprServer` when `out_of_process_rendering` is enabled (`SurfaceFlinger.cpp:649-651`),
  keys per-client `OoprServerCache` instances by `renderResourceToken`, and reaps them
  via `binderDied()` when a client process exits.

On the compositor side, a layer carries a `renderCommandBufferFrameId` through its
`LayerFECompositionState`. `SurfaceFlinger::setTransactionState()` (`SurfaceFlinger.cpp:6101-6108`)
maps `android.permission.ACCESS_OUT_OF_PROCESS_RENDERING`
(`frameworks/native/libs/gui/LayerStatePermissions.cpp:38-39`) and calls
`transactionState.sanitize(permissions)` (`frameworks/native/libs/gui/TransactionState.cpp:317-319`).
That enforcement strips unauthorized OOPR payloads before `mOoprServer->handleOoprTransaction()`
runs. `SurfaceFlinger::transactionReadyBufferCheck()`
(`SurfaceFlinger.cpp:5858-5873`) also enforces frame-number backpressure on non-buffer OOPR
updates, while `FrontEnd/RequestedLayerState.cpp` (lines 196-201) latches the consumer
and frame id.

There is also a `--render-command-buffer` dumpsys hook
(`dumpRenderCommandBuffers`, `SurfaceFlinger.cpp:7681`) for `/data/renderbuffers/`. Its
`dumpToFile` call (`SurfaceFlinger.cpp:7692-7693`) is temporarily commented out under
`TODO(b/498329511)` while cache dumping is reimplemented. So unlike RenderEngineThreaded,
this is genuinely out-of-process. The draw commands originate in another process. They
cross into SurfaceFlinger through shared memory, not as a finished framebuffer.

### 13.41.4 The HWUI Client Side: Recording Instead of Rendering

Section 13.41.3 described the *channel*. The other half is what feeds it. In an OOPR app,
the normal HWUI pipeline is replaced by one that records draw commands. It does not
execute them. Whether a process uses OOPR is decided at process bind time rather than
per window.

In Android 17 QPR2, `ActivityManagerService` (`ActivityManagerService.java:5837-5856`)
checks `Flags.outOfProcessRendering() && SurfaceControl.isGraphiteEnabled()` before
enabling OOPR for SystemUI and the default Home or Home process. `SurfaceControl.isGraphiteEnabled()`
calls `ISurfaceComposer::isGraphiteEnabled()` (`ISurfaceComposer.aidl:373`,
`SurfaceFlinger.cpp:2380`) so non-Graphite devices skip OOPR. `ActivityThread`
(`ActivityThread.java:8335-8354`) honors `data.enableOopr` or the
`viewroot.ipc_rendering_packages` property fallback and calls `HardwareRenderer.enableOopr()`
(`HardwareRenderer.java:181-183`).

```java
// frameworks/base/core/java/android/app/ActivityThread.java, line 8335
if (com.android.graphics.libgui.flags.Flags.outOfProcessRendering()) {
    boolean enableOopr = data.enableOopr;
    if (!enableOopr) {
        String ooprPackages = SystemProperties.get("viewroot.ipc_rendering_packages", "");
        // ... match data.appInfo.packageName against comma-separated packages
    }
    if (enableOopr) {
        android.graphics.HardwareRenderer.enableOopr();
    }
}
```

That flag threads down to pipeline selection via `ThreadedRenderer.create()`
(`ThreadedRenderer.java:231`) -> `HardwareRenderer(boolean useIpcCanvas)` -> JNI
`nCreateProxy(..., useIpcCanvas)` -> `RenderProxy` -> `CanvasContext::create(...)`.
The final branch chooses the pipeline object:

```cpp
// frameworks/base/libs/hwui/renderthread/CanvasContext.cpp, line 90
CanvasContext* CanvasContext::create(RenderThread& thread, bool translucent,
                                     RenderNode* rootRenderNode, IContextFactory* contextFactory,
                                     pid_t uiThreadId, pid_t renderThreadId, bool useIpcCanvas) {
    auto renderType = Properties::getRenderPipelineType();
#ifdef __ANDROID__
    if (useIpcCanvas) {
        return new CanvasContext(thread, translucent, rootRenderNode, contextFactory,
                                 std::make_unique<skiapipeline::SkiaIpcPipeline>(thread),
                                 uiThreadId, renderThreadId);
    }
#endif
    // ...otherwise SkiaGL / SkiaVulkan as usual
```

#### Pipeline selection: SkiaIpcPipeline vs the GPU pipelines

```mermaid
graph TD
    VP["ActivityManagerService / ActivityThread<br/>outOfProcessRendering + isGraphiteEnabled<br/>or viewroot.ipc_rendering_packages?"]
    VP -->|"yes"| Y["useIpcCanvas = true"]
    VP -->|"no"| N["useIpcCanvas = false"]
    Y --> CHAIN["ThreadedRenderer -> HardwareRenderer<br/>-> nCreateProxy -> RenderProxy<br/>-> CanvasContext::create"]
    N --> CHAIN
    CHAIN --> CC{"useIpcCanvas?"}
    CC -->|"true"| IPC["SkiaIpcPipeline<br/>records ops, touches no GPU"]
    CC -->|"false"| GPU["SkiaOpenGLPipeline /<br/>SkiaVulkanPipeline<br/>renders into a GraphicBuffer"]
    style IPC fill:#2196F3,color:#fff
    style GPU fill:#4CAF50,color:#fff
```

`SkiaIpcPipeline` (`frameworks/base/libs/hwui/pipeline/skia/SkiaIpcPipeline.{h,cpp}`)
is a degenerate `IRenderPipeline`: it never touches the GPU.
`makeCurrent()`, `getFrame()`, `flush()`, `pinImages()`, `getSurface()`, and
`createTextureLayer()` are all stubs that return empty/false/null. `isContextReady()` is
hard-coded `true`, because there is no local GPU context to wait on. Instead, the
constructor grabs the `OoprClient` singleton and wires up a recorder:

```cpp
// frameworks/base/libs/hwui/pipeline/skia/SkiaIpcPipeline.cpp, line 44
SkiaIpcPipeline::SkiaIpcPipeline(renderthread::RenderThread& thread)
        : SkiaPipeline(thread), mOoprClient(OoprClient::getInstance()) {
    mIPCRecordingCanvas = std::make_shared<IPCRecordingCanvas>(*mOoprClient);
    mApplyToken = SurfaceComposerClient::Transaction::getDefaultApplyToken();
    // ...
```

`IPCRecordingCanvas` (`frameworks/native/libs/ipcrenderbuffer/`) is the heart of
the recording. It subclasses `SkCanvasVirtualEnforcer<SkNoDrawCanvas>` -- a Skia canvas
that draws nothing. It overrides every `onDraw*`, `onClip*`, `willSave`, `willRestore`,
and matrix hook to serialize the call into the command buffer instead of rasterizing it.
The full op vocabulary is the `OoprOpType` enum (`OOPR_OP_TYPES` in
`RenderBufferOps.h:98-148`), spanning 44 ops from `SaveOp` through `DestroyBitmapOp`.
Each `OoprFrame` separates resource updates (`mSceneOps`), offscreen RenderNode passes
(`mOffscreenPasses` of `OoprOffscreenPass`), main-target draws (`mDrawingOps`), and
cleanup (`mCleanupOps`). A frame becomes a serialized op list, not a pile of pixels.

#### Threading: OOPR reuses the existing RenderThread

OOPR does not add a thread to the app process, and it does not move recording off the
RenderThread. `SkiaIpcPipeline` is an ordinary `IRenderPipeline`, exactly like the GPU
pipelines: `class SkiaIpcPipeline : public SkiaPipeline` (`SkiaIpcPipeline.h:45`) and
`class SkiaPipeline : public renderthread::IRenderPipeline` (`SkiaPipeline.h:42`). The
selection branch in `CanvasContext::create` (shown above, `CanvasContext.cpp:90`) hands it
the *same* `RenderThread&` that it would hand to a `SkiaOpenGLPipeline` or
`SkiaVulkanPipeline`. The base constructor stashes it (`SkiaPipeline.cpp:61` --
`SkiaPipeline(RenderThread& thread) : mRenderThread(thread)`). Frame production therefore
stays on the one RenderThread that the process already owns. OOPR swaps the *pipeline*,
not the *threading model*.

What changes is what that thread does on each frame. With a GPU pipeline, the RenderThread
calls `makeCurrent()` on an EGL/Vulkan context. It replays the RenderNode display lists
into that context and submits GPU work. With OOPR, the same `CanvasContext::draw()` ->
`SkiaIpcPipeline::draw()` call (`SkiaIpcPipeline.cpp:157`) instead records the frame into
the `IPCRecordingCanvas`. Then it serializes the frame into the RenderCommandBuffer.

The GPU half is simply absent on the client. `makeCurrent()` returns
`MakeCurrentResult::AlreadyCurrent` (`SkiaIpcPipeline.cpp:148`). `isContextReady()` is
hard-coded `true` (`SkiaIpcPipeline.h:86`), because there is no EGL surface or Vulkan
device to make current. The only context-ish call that survives is
`mRenderThread.getGrContext()`, when a layer's backing is allocated
(`SkiaIpcPipeline.cpp:138`). This call borrows the RenderThread's shared context for
bookkeeping, not to draw the window.

| | SkiaGL / SkiaVulkan pipeline | SkiaIpcPipeline (OOPR) |
|---|---|---|
| Runs on | RenderThread | RenderThread (same) |
| `draw()` does | replay display list into a GPU context | record ops into the RenderCommandBuffer |
| Client GPU context | EGL/Vulkan surface created and made current | none -- `makeCurrent()` returns `AlreadyCurrent` |
| Rasterization | the RenderThread's own GPU context | SurfaceFlinger's RenderEngine (a different process) |
| Threads added by OOPR | -- | 0 |

So the RenderThread is reused unchanged as the per-process frame orchestrator. OOPR
narrows its job from *rasterize-and-submit* to *record-and-IPC-submit*. SurfaceFlinger's
RenderEngine produces the pixels later (Section 13.41.6). This reuse has two effects. An
OOPR client never blocks on a GPU fence of its own. A frame's GPU cost leaves the app's
RenderThread entirely (Section 13.41.9).

### 13.41.5 Sharing Resources: OoprClient, OoprServer, and OoprTransaction

A recorded op list is self-contained only for primitives. Bitmaps, hardware images, and
layer render targets cannot be inlined directly as draw ops. Instead, OOPR tracks them via
`OoprClient` (`frameworks/native/libs/ipcrenderbuffer/include/android/ipcrenderbuffer/OoprClient.h:29`,
subclassing `OoprClientCache`) and `OoprServer` (`OoprServer.h:28`):

- **Hardware `GraphicBuffer` bitmaps**: `OoprClient::registerHardwareBitmap()` (`OoprClient.cpp:72-77`)
  binds an `OoprBitmapHandle` to a `GraphicBuffer` in `OoprClientCache`. During
  `SkiaIpcPipeline::draw()`, `mOoprClient->flushToCanvasAndBuildTransaction(canvas, mOoprTransaction)`
  (`SkiaIpcPipeline.cpp:178, 183, 187`) packs pending bindings into a `gui::OoprTransaction`
  (`OoprTransaction.h:27`) tagged with the client's `renderResourceToken` (`BBinder`).
  `SkiaIpcPipeline::swapBuffers()` (`SkiaIpcPipeline.cpp:262-265`) attaches that `OoprTransaction`
  to the SurfaceFlinger `Transaction`.
- **Heap bitmaps**: `OoprClient::registerHeapBitmap()` (`OoprClient.cpp:79-85`) queues heap
  pixels through `OoprClientCache`, which emits `SetBitmapHeapBitmapOp` inline into the
  command stream and `DestroyBitmapOp` when dropped.
- **Offscreen RenderNode layers**: `SkiaIpcPipeline::createOrUpdateLayer()` (`SkiaIpcPipeline.cpp:134-153`)
  requests an `SkSurface` for `node->getOoprNodeHandle()` quantized to `LAYER_SIZE`
  multiples. During `renderLayersImpl()` (`SkiaIpcPipeline.cpp:113-126`), `layerCanvas->beginRenderTarget()`
  redirects layer draw commands into an `OoprOffscreenPass` (`RenderBufferOps.cpp:2212`).

#### End-to-end OOPR data flow

```mermaid
graph LR
    subgraph APP["App process (RenderThread)"]
        V["View.draw() -> RecordingCanvas"] --> RN["RenderNode display list"]
        RN --> SIP["SkiaIpcPipeline.draw()"]
        SIP --> IRC["IPCRecordingCanvas<br/>(SkNoDrawCanvas recorder)"]
        IRC --> RCB["RenderCommandBuffer<br/>(OoprQueue in sealed memfd)"]
        SIP --> OC["OoprClient / OoprClientCache<br/>OoprNode + OoprBitmap bindings"]
    end
    subgraph SF["SurfaceFlinger process"]
        CONS["RenderCommandBufferConsumer"]
        RRC["OoprServer / OoprServerCache<br/>(keyed by render token)"]
        RE["SkiaRenderEngine<br/>drainOoprLayers + renderCommandBufferToCanvas()"]
        CONS --> RE
        RRC --> RE
        RE --> OUT["Composited layer pixels"]
    end
    RCB -->|"Transaction.setRenderCommandBuffer<br/>+ setRenderCommandBufferFrameId"| CONS
    OC -->|"TransactionState.mOoprTransactions<br/>(OoprTransaction)"| RRC
    style SIP fill:#2196F3,color:#fff
    style RE fill:#9C27B0,color:#fff
    style OUT fill:#4CAF50,color:#fff
```

`SkiaIpcPipeline::setSurfaceControl()` is where the two halves attach to the layer. It
calls `Transaction.setRenderResourceToken()`, `setRenderCommandBuffer()`, and enables
backpressure with `layer_state_t::eEnableBackpressure` (`SkiaIpcPipeline.cpp:82-93`). Each
frame commits `setRenderCommandBufferFrameId(mSurfaceControl, mCurrentFrameId)` (line 296 or
303). On the server, `OoprServer` (`mOoprServer` in `SurfaceFlinger.h:1753`) holds the
matching `OoprServerCache` keyed by that token (`OoprServer.cpp:52-74`). It reaps a
client's resources via `DeathRecipient::binderDied()` when the client dies.

### 13.41.6 Replaying the Command Buffer in RenderEngine

The recorded ops are finally turned into pixels inside SurfaceFlinger's RenderEngine.
First, `SkiaRenderEngine::drainOOPRBuffers()` (`SkiaRenderEngine.cpp:2472-2478`) calls
`drainOoprLayers(layers, mOoprFuncs)` (`OoprServer.cpp:81-90`). That step runs
`drainRenderCommandBuffer()` (`RenderBufferOps.cpp:1865-1918`) to execute `mSceneOps`,
replay any `OoprOffscreenPass` lists (`executeOffscreenPass`), run `mCleanupOps`, and
pop older frames up to `targetFrameId`. On the RenderEngine thread (`RenderEngineThreaded`),
`SkiaRenderEngine::drawLayersInternal()` then replays the target frame onto the composition canvas:

```cpp
// frameworks/native/libs/renderengine/skia/SkiaRenderEngine.cpp, line 2062
if (layer.renderCommandBufferFrameId && layer.ooprCache &&
    layer.renderCommandBufferConsumer) {
    SFTRACE_NAME("RenderCommandBuffer");
    if (!bounds.isEmpty()) {
        canvas->clipRRect(bounds);
    }
    renderCommandBufferToCanvas(layer.ooprCache.get(),
                                layer.renderCommandBufferConsumer.get(), canvas,
                                layer.renderCommandBufferFrameId, mOoprFuncs, layer.alpha);
}
```

`SkiaRenderEngine::ensureContextsCreated()` (`SkiaRenderEngine.cpp:563-586`) wires
`mOoprFuncs` (`createHardwareSurface`, `getOrCreateBackendTexture`, `unmapExternalTexture`)
so `OoprNode` and `OoprBitmap` caches work uniformly on both Ganesh and Graphite GPU
contexts. `libskia_renderengine` (`external/skia/Android.bp:7-28, 263-278`) also links
`libft2` and `libskia_fontations_rust_ffi` unconditionally for OOPR text, dropping the
earlier split `libskia_renderengine_oopr` build targets. When an `OoprFrame` sets
`mRequiresIsolation` (for clear or destructive blend modes) or has `alpha != 1.0f`,
`renderCommandBufferToCanvas()` (`RenderBufferOps.cpp:1819-1827`) isolates the draw. It
wraps the replay in `canvas->saveLayer()` or `saveLayerAlphaf()` rather than rewriting
SurfaceView hole punches.

Because the replay draws directly onto the composition target, there is never a separate
per-app framebuffer for these layers. The compositor's single GPU context executes the
app's draw recipe at composition time. `renderCommandBufferToCanvas()` itself lives in
`frameworks/native/libs/ipcrenderbuffer/src/RenderBufferOps.cpp:1785`. It walks `mDrawingOps`
and dispatches each `IPCRenderBufferOp` back onto a real `SkCanvas`.

A standalone debug tool, `replay_render_buffer` (`replay_render_buffer.cpp`), targets
offline PNG replay. It checks `enable_rust_png()` and calls `SkPngRustEncoder::Encode` or
`SkPngEncoder::Encode` (`replay_render_buffer.cpp:123-129`) directly rather than HWUI's
`EncodePng`. In Android 17 QPR2, `loadFromFile` and `renderCommandBufferToCanvas`
(`replay_render_buffer.cpp:84-91, 112`) are commented out under `TODO(b/498329511)`
alongside `dumpToFile` in `dumpRenderCommandBuffers` (13.41.3).

#### One OOPR frame, end to end

```mermaid
sequenceDiagram
    participant UI as UI thread
    participant RT as RenderThread<br/>(SkiaIpcPipeline)
    participant SF as SurfaceFlinger
    participant RE as RenderEngine

    UI->>RT: syncAndDrawFrame (display list)
    RT->>RT: IPCRecordingCanvas records ops into RenderCommandBuffer
    RT->>RT: OoprClientCache.flushToCanvasAndBuildTransaction (OoprTransaction)
    RT->>SF: Transaction.setRenderCommandBuffer + mOoprTransactions
    SF->>SF: OoprServer.handleOoprTransaction caches bitmap bindings
    SF->>SF: Layer picks up renderCommandBufferFrameId
    SF->>RE: composite layer
    RE->>RE: drainOoprLayers + materialize GraphicBuffers as SkImages
    RE->>RE: renderCommandBufferToCanvas (replay ops)
    RE-->>SF: composited pixels
```

The net architectural effect is that, for an allowlisted app, GPU rendering moves out of
the app process entirely. The app process records and ships a display list plus shared
buffers. SurfaceFlinger's RenderEngine does the actual drawing in one shared GPU context.

The payoff has three parts. There are fewer per-app GPU contexts (less driver memory). The
compositor can skip the drawing of fully occluded layers. An app process needs no GPU
driver mapping of its own.

In `android17-qpr2-release`, `com.android.graphics.libgui.flags.out_of_process_rendering`
(`frameworks/native/libs/gui/libgui_flags.aconfig:113-118`) has no `ENABLED` release
override in `build/release/aconfig/cp4a/` or `trunk_staging/`. It remains disabled by
default. When the flag is enabled, `ActivityManagerService`
(`ActivityManagerService.java:5837-5856`) auto-enables OOPR for SystemUI and Home on
Graphite devices, with `viewroot.ipc_rendering_packages` as a fallback. Most apps still
run the in-process SkiaGL/SkiaVulkan pipelines of 13.6.

### 13.41.7 Many Clients, Many Windows, One GPU Context

The single-window walkthrough above hides where OOPR actually earns its keep: a screen
almost never shows one window. A screen can show a launcher with a live wallpaper, or two
apps in split-screen. It can also show a freeform desktop with several windows, or one app
with a main window plus a dialog. These are all common cases, and OOPR is structured
around them. Two boundaries matter, and they are deliberately *different*.

**Per window: an independent command channel.** Each window is a separate
`ViewRootImpl` with its own `HardwareRenderer`, so each gets its own `SkiaIpcPipeline`,
its own `IPCRecordingCanvas`, and therefore its own `RenderCommandBuffer`. A multi-window
app records each window's frame into a separate sealed `memfd` channel
(`OoprQueue.cpp:47`) and attaches it to that window's `SurfaceControl`. On the server,
every layer carries `renderCommandBufferConsumer` and `renderCommandBufferFrameId` in
`LayerSnapshot` (`LayerSnapshot.h:173`, `LayerSnapshot.cpp:692-693`). The compositor
therefore picks up each window's frames independently.

**Per process: one shared resource token and cache.** `OoprClient::getInstance()` is a
process-wide singleton with a single `renderResourceToken` (a `BBinder`) and a single
`OoprClientCache`. Every `SkiaIpcPipeline` in the process tags its `SurfaceControl`
with that same token (`SkiaIpcPipeline::setSurfaceControl` calls
`setRenderResourceToken(sc, getDefaultRenderResourceToken())`). The payoff: a hardware
bitmap an app uploads once is registered once and reused by *all* of that app's windows,
not re-sent per window. On the server, `LayerSnapshotBuilder` resolves each layer's cache
by token, so layers sharing a token share one `OoprServerCache`:

```cpp
// frameworks/native/services/surfaceflinger/FrontEnd/LayerSnapshotBuilder.cpp, line 1504
if (forceUpdate || snapshot.clientChanges & layer_state_t::eRenderResourceTokenChanged) {
    snapshot.renderResourceToken = requested.renderResourceToken;
    if (snapshot.renderResourceToken && args.ooprServer) {
        snapshot.ooprCache = args.ooprServer->getCache(snapshot.renderResourceToken);
    } else {
        snapshot.ooprCache = nullptr;
    }
}
```

Two windows of the same app resolve to the *same* server cache. Two different apps get two
different caches. The server-side `mCaches` map (`OoprServer.h:41`)
therefore holds one `OoprServerCache` per client process. When that process dies,
the `DeathRecipient` reaps all of its resources in one `mCaches.erase(binder)`.

#### Multiple OOPR clients composited in one GPU context

```mermaid
flowchart LR
    subgraph PA["App A process (multi-window)"]
        A1["Window A1<br/>SkiaIpcPipeline + cmd buffer"]
        TA["OoprClient singleton<br/>token Ta, shared resource cache"]
        A2["Window A2 / dialog<br/>SkiaIpcPipeline + cmd buffer"]
        A1 -->|"shares token Ta"| TA
        A2 -->|"shares token Ta"| TA
    end
    subgraph PB["App B process (split-screen)"]
        TB["OoprClient singleton<br/>token Tb, shared resource cache"]
        B1["Window B1<br/>SkiaIpcPipeline + cmd buffer"]
        B1 -->|"shares token Tb"| TB
    end
    subgraph SF["SurfaceFlinger: one GPU context"]
        SCA["OoprServerCache for Ta"]
        RE["threaded RenderEngine<br/>replays every visible layer"]
        SCB["OoprServerCache for Tb"]
        SCA --> RE
        SCB --> RE
        RE --> OUT["single composited frame"]
    end
    A1 -->|"layer + cmd buffer"| RE
    TA -->|"TransactionState.mOoprTransactions<br/>(OoprTransaction)"| SCA
    A2 -->|"layer + cmd buffer"| RE
    TB -->|"TransactionState.mOoprTransactions<br/>(OoprTransaction)"| SCB
    B1 -->|"layer + cmd buffer"| RE
    style RE fill:#9C27B0,color:#fff
    style OUT fill:#4CAF50,color:#fff
```

All of those command buffers converge on SurfaceFlinger's *one* threaded RenderEngine
(13.41.1). It replays the ops of each visible layer into the single composited frame, with
a single GPU context. Compare the two models for a screen with N visible OOPR windows
spread across several apps:

| | Classic in-process HWUI | OOPR |
|---|---|---|
| GPU contexts | one per app process + SurfaceFlinger | SurfaceFlinger only |
| What each app ships | a finished GraphicBuffer per window | a recorded command buffer + shared resource handles |
| Duplicated driver/GPU memory | per process | none in app processes |
| Occluded window | still rendered by the app, then discarded | recipe need not be replayed at all |
| App process GPU driver mapping | required | not required |

The last two rows are the structural wins. The draw work happens at composition time
inside the compositor. The compositor already computes the visible region and occlusion of
every layer. For that reason, it can decline to replay the command buffer of a fully covered window. An
occluded app's frame therefore costs nothing to "render."

An OOPR app never touches the GPU. Its process therefore needs no GPU driver mapping at
all, which shrinks both its memory footprint and its attack surface. These benefits scale
with the number of simultaneously visible windows. This is exactly why the feature is
framed around multi-window and multi-client layouts, not a single foreground app.

### 13.41.8 Frame Lifecycle and Cross-Process Sync

A frame's home is the `IpcRenderRegion` in shared memory (`OoprQueue.h:289`). It holds an
`OoprQueue<OoprFrame>` (`kQueueSize = 4` frame slots, each with a `256 MiB` virtual memory
reservation backed lazily by `memfd`). The queue is the cross-process sync primitive. It
carries three cache-line-aligned (`kCacheLineSize = 128`) atomic counters:

```cpp
// frameworks/native/libs/gui/include/gui/OoprQueue.h, line 126
alignas(kCacheLineSize) std::atomic<uint64_t> mHi;                 // next write slot
alignas(kCacheLineSize) std::atomic<uint64_t> mLo;                 // oldest unconsumed frame
alignas(kCacheLineSize) std::atomic<uint64_t> mLastDrainedFrameId; // last drained scene ops
// mLo == mHi  => empty ; mHi == mLo + kQueueSize => full ; release/acquire, no lock
```

The producer writes `mFrames[mHi % 4]` then bumps `mHi`; the consumer drains side effects,
reads `mFrames[mLo % 4]`, and bumps `mLo`. No mutex ever crosses the process boundary --
the release/acquire ordering on those counters is the entire synchronization. A frame
moves through five stages:

1. **Record** (app RenderThread, `SkiaIpcPipeline::draw`).
   `IPCRecordingCanvas::startRecording()` calls
   `RenderCommandBufferProducer::startRecording()`, which resets memory in the write slot
   `mFrames[mHi % 4]` and hands back an `OoprFrame`. The RenderThread replays the RenderNode
   display lists into `mSceneOps`, `mOffscreenPasses`, `mDrawingOps`, and `mCleanupOps`,
   while `flushToCanvasAndBuildTransaction()` fills `mOoprTransaction` with any pending
   `GraphicBuffer` bindings. Then `endRecording()` trims unused tail pages with
   `fallocate(FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE)` (`OoprQueue.cpp:135-146`) and
   commits `mHi + 1` with a release store. The frame number is `mHi` (`getProducerFrameId()`).
2. **Post and sync** (`SkiaIpcPipeline::swapBuffers`, line 242). It marks the swap, attaches
   `mOoprTransaction` via `addOoprTransaction()`, and calls
   `setRenderCommandBufferFrameId(mSurfaceControl, mCurrentFrameId)`. This is the
   handshake: it tells SurfaceFlinger "for this layer, latch recorded frame N." It then
   attaches a transaction-completed callback, merges any pending geometry transactions
   targeted at this frame number (`mergePendingTransactions`), and applies them. The
   layer's geometry change and its render-command frame id ride the *same* atomic
   transaction.
3. **Drain and acquire** (SurfaceFlinger, `drainRenderCommandBuffer` in
   `RenderBufferOps.cpp:1865`). It walks queued frames up to `targetFrameId`:

   ```cpp
   // frameworks/native/libs/ipcrenderbuffer/src/RenderBufferOps.cpp, line 1884
   if (currentFrameId > ipcRegion->mCmds.getLastDrainedFrameId()) {
       executeOps(&frame->mSceneOps, updateCtx);
       for (const auto* pass = frame->mOffscreenPasses.mHead.get(); pass;
            pass = pass->next.get()) {
           executeOffscreenPass(pass, cache);
       }
       ipcRegion->mCmds.setLastDrainedFrameId(currentFrameId);
   }
   if (currentFrameId < targetFrameId) {
       executeOps(&frame->mCleanupOps, updateCtx);
       ipcRegion->mCmds.pop();
   }
   ```

   `mLastDrainedFrameId` tracks which frames already ran their scene updates and offscreen
   passes. SurfaceFlinger executes every state mutation in order and skips `mDrawingOps`
   for superseded frames.
4. **Replay** (RenderEngine, `renderCommandBufferToCanvas`, 13.41.6) draws `mDrawingOps`
   for the target frame into the composited output.
5. **Retire** (`SkiaIpcPipeline::transactionCallback`, line 214). When the transaction
   completes, SurfaceFlinger reports `SurfaceControlStats`. The client matches them to the
   pending `SurfaceControl`. It fills a per-frame `FrameEvents` slot (a ten-deep ring)
   with the latch time, the GPU-composition-done fence, and the display present fence.
   `getFrameTimestamps()` reads those back by frame number.

#### One OOPR frame through the lock-free queue

```mermaid
sequenceDiagram
    participant RT as RenderThread<br/>producer
    participant Q as Shared memfd<br/>OoprQueue
    participant TX as Binder<br/>transaction
    participant SF as SurfaceFlinger<br/>consumer
    participant RE as RenderEngine

    RT->>Q: startRecording, getWritePtr at mFrames[mHi mod 4]
    RT->>Q: record mSceneOps, mOffscreenPasses, mDrawingOps
    RT->>Q: endRecording, fallocate trim, commit increments mHi
    Note over RT,Q: frameNumber = mHi
    RT->>TX: addOoprTransaction + setRenderCommandBufferFrameId
    TX->>SF: handleOoprTransaction + latch frame id
    SF->>Q: drainRenderCommandBuffer up to targetFrameId, advance mLo
    RE->>RE: renderCommandBufferToCanvas replays mDrawingOps
    SF-->>RT: transaction completed: latch + present fences
    Note over RT: FrameEvents[frameNumber] filled,<br/>getFrameTimestamps works
```

Crucially, the timing path survives the move out of process. `setFrameTimelineInfo()`
forwards the vsync id, input event id, and the rest of the `FrameTimeline` data (ch14)
into the transaction at the matching frame number. So the frame is still attributed to the
correct vsync timeline for ADPF and jank classification. The present and GPU-composition
fences come back through `transactionCallback`. So an OOPR app reports the same
`FrameMetrics` and present-time timeline as a normally-rendered app, even though it issued
no GPU work itself. The timing is recovered from SurfaceFlinger's composition and mapped
back per frame number.

### 13.41.9 How OOPR Addresses Performance

OOPR is not just an isolation feature; the frame path above removes two costs that the
classic in-process pipeline pays on every frame.

**No GPU work on the app's RenderThread.** Normally the RenderThread both records the
display list *and* drives the GPU: EGL/Vulkan context, shader compilation, command
submission, `eglSwapBuffers`. Under OOPR the RenderThread only serializes ops into shared
memory. There is no GPU context to make current, nothing to submit, and nothing to swap.
So it finishes its frame far sooner, and the heavy GPU work moves to SurfaceFlinger's
already-threaded RenderEngine (13.41.1).

The pipeline advertises this directly. `getLastDequeueDuration()` returns 0 and
`setWaitForBufferReleaseCallback()` is a no-op, because there is no GPU buffer to dequeue
or release-fence to wait on.

**No BufferQueue round-trip.** A classic window publishes frames through
`dequeueBuffer`/`queueBuffer` and waits on buffer-release fences. This is the source of
dequeue stalls and triple-buffering latency. OOPR replaces the per-window BufferQueue with
the four-deep lock-free command queue. `endRecording()` trims unused tail pages with
`fallocate(FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, ...)` (`OoprQueue.cpp:135-148`)
before `commit()` publishes `mHi + 1` (`OoprQueue.h:192-197`), avoiding per-op copies and
blocking buffer waits. Large pixels are shared once as GraphicBuffers referenced by id,
and not re-copied each frame.

#### Per-frame path: classic BufferQueue vs OOPR command channel

```mermaid
graph TB
    subgraph CL["Classic in-process pipeline (per app, per window)"]
        C1["RenderThread records display list"]
        C2["GPU draws into a GraphicBuffer<br/>(app's own GPU context)"]
        C3["dequeueBuffer / queueBuffer<br/>through a BufferQueue"]
        C4["wait on buffer-release fence<br/>(dequeue stalls, triple buffering)"]
        C1 --> C2 --> C3 --> C4
    end
    subgraph OO["OOPR pipeline"]
        O1["RenderThread records display list"]
        O2["serialize ops to lock-free queue<br/>(no GPU, no syscall per op)"]
        O3["apply transaction with frame id"]
        O4["SurfaceFlinger replays + composites<br/>(one shared GPU context)"]
        O1 --> O2 --> O3 --> O4
    end
    style C2 fill:#E53935,color:#fff
    style C4 fill:#E53935,color:#fff
    style O2 fill:#2196F3,color:#fff
    style O4 fill:#9C27B0,color:#fff
```

**Backpressure without blocking.** The queue is a lock-free
single-producer/single-consumer ring, so neither side ever takes a cross-process lock.
`drainRenderCommandBuffer` bounds latency: it drains scene updates and skips drawing stale
frames up to `targetFrameId`. `SurfaceFlinger::transactionReadyBufferCheck()`
(`SurfaceFlinger.cpp:5858-5873`) also enforces frame-number backpressure on non-buffer
OOPR updates when a pending frame is still waiting to present.

The four-slot ring caps how far ahead a fast app can record. Once `mRenderRegion->mCmds.isFull()`
becomes true, `startRecording()` returns false (`OoprQueue.cpp:96-99`) and the frame is
dropped rather than queued or waited on.

**System-wide wins compound (13.41.7).** The design collapses every visible window onto
SurfaceFlinger's single GPU context. This removes per-app GPU context-switch overhead and
duplicated driver memory. It lets the compositor skip replaying fully occluded windows. It
also lets app processes avoid mapping the GPU driver at all. These savings grow with the
number of simultaneously visible windows.

The design buys all of this and still keeps observability. Full `FrameMetrics`, present
fences, and FrameTimeline/vsync attribution still flow back (13.41.8), so JankTracker and
ADPF (ch14) keep working. The only new per-frame cost is to serialize a display list and
to cross one binder transaction. Both are bounded: the display list rides shared-memory
lock-free transport, and resources are registered once, not per frame.

In `android17-qpr2-release`, `com.android.graphics.libgui.flags.out_of_process_rendering`
(`frameworks/native/libs/gui/libgui_flags.aconfig:113-118`) has no `ENABLED` release
override in `build/release/aconfig/cp4a/` or `trunk_staging/`, so OOPR remains disabled
by default. When enabled, it targets SystemUI and Home on Graphite devices (with
`viewroot.ipc_rendering_packages` as a fallback). A few paths are explicitly unfinished
in the tree: continuous sync in `syncNextTransaction` and `getLastDequeueDuration` both
carry TODOs. So the feature complements the in-process SkiaGL/SkiaVulkan pipelines of 13.6,
and does not replace them.

### 13.41.10 GPU, CPU, Perfetto, and HAL Adaptations

Splitting one frame across two processes touches every layer of the stack differently.
Three layers gain genuinely new machinery; one is deliberately left untouched.

**Perfetto / tracing.** OOPR turns a single in-process frame into slices in two processes,
and the code is instrumented so that a trace can join them. On the client and server,
`RenderBufferOps.cpp` and `OoprServer.cpp` emit `OOPR_*` atrace slices such as
`OOPR_drainRenderCommandBuffer`, `OOPR_sceneOps`, `OOPR_offscreenPasses`,
`OOPR_renderCommandBufferToCanvas`, and `OOPR_register_bitmap_binding`. The recording
itself is an `ATRACE_CALL()` slice in `SkiaIpcPipeline::draw`. On the server, the replay
is wrapped in `SFTRACE_NAME("RenderCommandBuffer")` (`SkiaRenderEngine.cpp:2064`).

The cross-process correlation key is the frame number.
`SkiaIpcPipeline::getFrameTimestamps` emits an `ATRACE_FORMAT_INSTANT` that carries
`frameNumber`, `presentTime`, and `acquireFence` (gated by the `debug_gpu_present_times`
flag, line 442). So a Perfetto trace can line up the app's record slice, SurfaceFlinger's
replay slice, and the present / GPU-composition fences on one timeline. For offline work,
`SurfaceFlinger::dumpRenderCommandBuffers()` (`--render-command-buffer`) and the
standalone `replay_render_buffer` tool exist in the tree. However, `dumpToFile`,
`loadFromFile`, and `renderCommandBufferToCanvas` are temporarily commented out under
`TODO(b/498329511)` (`SurfaceFlinger.cpp:7692-7693`, `replay_render_buffer.cpp:84-91, 112`).
`RenderBufferOps.cpp:1924-1946` provides `opToString` and `opTypeToString` for formatting
recorded ops.

**Capture and readback tooling.** An OOPR app holds no rendered pixels of its own, so the
in-process readback paths have nothing to read. `SkiaIpcPipeline::getSurface()` returns
`nullptr`, and the pipeline keeps no GPU context. So a screenshot or per-window pixel
readback of an OOPR window comes from SurfaceFlinger's composited result, not from the
app's RenderThread. (The `RenderProxy::copySurfaceInto` / picture-capture paths used by
the GPU pipelines assume an app-side surface.)

Hierarchy-level inspection is unaffected. Android Studio's Layout Inspector and similar
tools are IDE-side. They still receive the live `View` tree and `RenderNode` hierarchy
from the app. The app records them exactly as before. Only the *pixels* move. The
platform's own OOPR debugging entry points are the three above: the
`--render-command-buffer` dumpsys hook, the `replay_render_buffer` tool, and the
frameNumber-keyed Perfetto slices.

**GPU.** The whole point is that per-app GPU contexts disappear: SurfaceFlinger's single
Skia RenderEngine context does all of the drawing. Shared bitmap pixel resources cross as
`AHardwareBuffer`-backed `GraphicBuffer`s allocated with `AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE`.
SurfaceFlinger imports them into its `SkiaGpuContext` (Graphite under OOPR) as
`SkiaBackendTexture` objects (`SkiaRenderEngine.cpp:612-616, 665-675`).

RenderEngine wraps each imported buffer in `AutoBackendTexture::LocalRef` (`AutoBackendTexture.h:41`)
via `getOrCreateBackendTexture()`, then calls `makeImage()` for sampling (`SkiaRenderEngine.cpp:575-580`).
So the textures are sampled by handle and never re-uploaded. One consequence follows: because the
app issues no GPU commands at all, its `debug.hwui.renderer` choice (skiagl versus skiavk,
13.5) is moot under OOPR. The only GPU backend that matters is the one SurfaceFlinger's
RenderEngine runs.

**CPU.** The transport is engineered to keep the producer and consumer off each other's
cache lines and off the kernel. The queue's atomic counters (`mHi`, `mLo`,
`mLastDrainedFrameId`) are aligned to `kCacheLineSize` (128 bytes) so producer and consumer
never false-share. Each frame slot reserves virtual space in a sealed `memfd` and trims
unused tail pages with `fallocate(FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE)`. Publishing
a frame is a single release store (`mHi + 1`), not a blocking syscall.

On the app side the RenderThread now does pure CPU serialization with no GPU driver thread
and no GPU stalls. This makes its per-frame CPU both lower and more predictable.

**HAL.** There is no new vendor HAL, and that is deliberate. OOPR rides the existing
stack. **gralloc** allocates the shared GraphicBuffers. The **Composer / HWC HAL**
composites and scans out SurfaceFlinger's output exactly as before. OOPR changes only
*what fills a layer* (replayed commands instead of an app-posted buffer), not the
composition or display contract.

The only genuinely new interface surface is the framework-internal `ISurfaceComposer` /
`Transaction` binder API (`libgui` C++ and AIDL). It includes
`ISurfaceComposer::isGraphiteEnabled()`, `OoprTransaction` (batched in
`TransactionState::mOoprTransactions` and merged on `Transaction::merge()`),
`setRenderCommandBuffer` / `setRenderResourceToken` / `setRenderCommandBufferFrameId`, and
the `eRenderCommandBuffer*` layer-state bits. This is a binder interface inside the
platform, not a vendor HAL, so it needs no SoC or vendor changes to enable.

#### What OOPR adds versus what it rides

```mermaid
graph TB
    subgraph ADD["New OOPR machinery: framework + SurfaceFlinger + libgui (no vendor/HAL change)"]
        FW["HWUI client: SkiaIpcPipeline, OoprClient, IPCRecordingCanvas"]
        AIDL["ISurfaceComposer / Transaction binder API: OoprTransaction,<br/>setRenderCommandBuffer, render-command frame-id state bits"]
        SFL["SurfaceFlinger: OoprServer + RenderEngine replay"]
        CPU["CPU transport: cache-aligned lock-free OoprQueue<br/>in sealed memfd with hole-punch page trimming"]
        TR["Perfetto: ATRACE / SFTRACE slices joined by frameNumber + fences"]
    end
    subgraph RIDE["Existing layers it rides unchanged"]
        GPU["One Skia RenderEngine GPU context (Graphite or Ganesh)"]
        GR["gralloc HAL: shared GraphicBuffers (GPU_SAMPLED_IMAGE)"]
        HWC["Composer / HWC HAL: composites and scans out as usual"]
    end
    FW --> AIDL --> SFL
    FW --> CPU --> SFL
    SFL --> GPU --> HWC
    FW --> GR --> GPU
    SFL --> TR
    style GPU fill:#9C27B0,color:#fff
    style HWC fill:#607D8B,color:#fff
```

### 13.41.11 OOPR in the Composition Mix: Game Engines, TextureView, Flattening, and Occlusion

OOPR records *Skia 2D canvas ops* from HWUI. A whole class of windows never goes through
HWUI at all, and the design is careful to leave them alone.

**Engine-rendered game windows.** A title built on Unity, Unreal, or Godot renders with
its own Vulkan or GLES context straight into a `Surface`. This is almost always a
`SurfaceView`, which is a *separate* `SurfaceControl` sibling to the app's view hierarchy,
or a native window from `GameActivity` / `NativeActivity`. None of that touches HWUI's
`RecordingCanvas`. The engine produces finished `GraphicBuffer`s and posts them through
BufferQueue/BLAST exactly as always.

OOPR therefore simply does not apply. There is nothing to record. An arbitrary 3D
frame (custom shaders, depth, compute) is not expressible in the `OoprOpType`
(`RenderBufferOps.h:144`) 2D-canvas vocabulary (13.41.4). OOPR is enabled at process bind
time for HWUI rendering (`ActivityManagerService.java:5837-5856`,
`ActivityThread.java:8335-8354`), and a game's GPU surface bypasses HWUI. So a
`SurfaceView`-based game composites as a normal buffer-backed layer whether or not OOPR is
enabled for the process.

**The TextureView boundary.** The one place engine content *would* flow through HWUI is
`TextureView`. It is drawn as a hardware texture inside the view hierarchy, not as a
sibling surface. Here OOPR has an explicit limit: `SkiaIpcPipeline::createTextureLayer()`
returns `nullptr` (and `setHardwareBuffer()` / `hasHardwareBuffer()` are stubs).

So the IPC pipeline does not currently host `TextureView` / `SurfaceTexture`-backed
layers. An app that composites engine output through a `TextureView` is thus not a
candidate for OOPR today. `SurfaceView` is the path that coexists cleanly.

**Mixed scene: who combines and who reduces.** The common shape is a game `SurfaceView`
(engine GPU output) with a thin HWUI overlay on top (menus, HUD, system bars drawn from Views).
With OOPR on, only the overlay records commands; the game layer stays buffer-backed.
SurfaceFlinger composites both, and this is where its composition optimizations do the
combination and the reduction:

- **Combination -- the Planner / Flattener.** The CompositionEngine *Planner* and
  *Flattener*
  (`frameworks/native/services/surfaceflinger/CompositionEngine/include/compositionengine/impl/planner/`)
  watch for a "Run" of layers that have been static for several frames. They *flatten*
  these layers into a single **CachedSet**: one GPU-composited buffer that the hardware
  composer then scans out. So a stack of unchanging layers costs one composite instead of
  many. An OOPR layer participates like any other. Once RenderEngine replays it, the
  result is just a layer the Flattener can fold into a CachedSet.
- **Reduction -- occlusion and HWC offload.** SurfaceFlinger computes each layer's visible
  region and assigns a composition type. Layers the hardware composer can handle go to
  **HWC (DEVICE)** and never touch the GPU. Only the rest fall to **RenderEngine
  (CLIENT)**, and fully occluded layers are dropped. OOPR adds one extra reduction
  (13.41.7): the command buffer of a covered OOPR layer need not be replayed at all. So an
  occluded HWUI window costs nothing to render.

A mixed game + HWUI-overlay scene under OOPR:

```mermaid
graph TD
    subgraph GAME["Game window (Unity / Unreal / Godot)"]
        GE["Engine's own Vulkan/GLES context"] --> GB["Finished GraphicBuffer<br/>(SurfaceView, posted via BLAST)"]
    end
    subgraph UIW["HWUI overlay window (OOPR enabled)"]
        REC["SkiaIpcPipeline records HUD/overlay ops"] --> CB["RenderCommandBuffer"]
    end
    GB --> L1["SF layer: buffer-backed (not OOPR)"]
    CB --> L2["SF layer: OOPR (replayed by RenderEngine)"]
    L1 --> SF["SurfaceFlinger composition"]
    L2 --> SF
    SF --> COMBINE["Combine: Flattener folds static<br/>layers into a CachedSet"]
    SF --> REDUCE["Reduce: occlusion culling +<br/>HWC DEVICE offload"]
    COMBINE --> OUT["Scanout"]
    REDUCE --> OUT
    style GE fill:#E53935,color:#fff
    style OUT fill:#4CAF50,color:#fff
```

Performance-wise this is the desired split. A game pays no OOPR penalty: its heavy GPU
work is untouched and could not be moved into the compositor anyway. The lightweight View
overlay is the only part that records. OOPR is an HWUI-only optimization that slots into
the existing composition pipeline. Engine-rendered surfaces keep their own GPU path.
SurfaceFlinger's flattening and occlusion/HWC machinery does the cross-layer combination
and reduction for the whole mixed scene.

### 13.41.12 Robustness: Frame Drops and GPU Isolation

OOPR moves rendering across a process boundary and onto one shared GPU context. This
raises two fair worries. One is what happens when a single app drops frames. The other is
what stops one app from seizing the GPU for everyone.

**Frame-drop containment.** Each window owns its own four-deep `RenderCommandBuffer` ring
and posts frames through a transaction that carries a frame id (13.41.8). If an app misses
a vsync, it simply does not advance its frame id. SurfaceFlinger, which runs on its *own*
vsync cadence, composites that layer from its last committed frame. It replays the
previous command buffer or, if the layer has gone static, the flattened CachedSet of
13.9.8. A slow buffer-producing app behaves in exactly the same way today: it shows its
previous buffer.

The queue is a lock-free single-producer/single-consumer ring, and
`drainRenderCommandBuffer()` never blocks. It drains scene updates up to `targetFrameId`
and skips drawing superseded frames. So one client's slowness cannot stall the
compositor or any other client.

A *fast* client that runs ahead is bounded too. Once the four-slot ring is full,
`startRecording()` returns false (`OoprQueue.cpp:96-99`) and the frame is dropped rather than
queued. SurfaceFlinger skips to the newest frame, so no backlog accumulates. OOPR preserves
the per-client frame-drop isolation of the classic buffer model rather than coupling
clients together.

A slow client does not stall its neighbors:

```mermaid
graph TD
    A1["Client A: posts frame N+1<br/>(frame id advances)"] --> SF["SurfaceFlinger composites<br/>on its own vsync"]
    B1["Client B: misses the frame<br/>(frame id stays at M)"] --> SF
    SF --> RA["Layer A: replay frame N+1"]
    SF --> RB["Layer B: reuse last frame M<br/>(or its flattened CachedSet)"]
    RA --> OUT["Composited frame"]
    RB --> OUT
    style RB fill:#FF9800,color:#fff
    style OUT fill:#4CAF50,color:#fff
```

**Avoiding GPU seize.** The sharper worry comes from one fact: every OOPR client now
replays in SurfaceFlinger's *single* GPU context (13.41.7). One app's heavy or
pathological frame could therefore monopolize the GPU and stall composition for everyone.
Several properties bound that:

1. **The recorded work is bounded and 2D.** An `OoprFrame` records *canvas ops*, not
   arbitrary GPU shaders or compute dispatches. Each slot in `OoprQueue` reserves `256 MiB`
   of virtual space backed lazily by `memfd`, with `fallocate` trimming unused pages after
   each frame. Because there is no compute or unbounded 3D pipeline, the worst-case replay
   cost stays constrained compared to an app's own GPU context. (This is also why
   engine-rendered games are deliberately left out of OOPR, 13.41.11: arbitrary 3D work
   has no bounded recorded form.)
2. **SurfaceFlinger controls submission; the app does not.** An OOPR app never touches the GPU
   -- it ships a recipe. SurfaceFlinger replays recorded lists at composition time, in an order
   and cadence it controls, on its display-priority threaded RenderEngine (13.41.1). There is no
   path for a client to issue commands straight into the shared context.
3. **Work is reduced before it runs.** Occluded layers are not replayed (13.41.11), and
   static layers collapse into CachedSets (13.9.8). The Flattener's render scheduling
   *defers* an expensive cached-set render when the render would blow the frame's
   `renderDeadline`. It weighs `now + cachedSetRenderDuration` against the deadline, and
   it defers up to `maxDeferRenderAttempts` times.
4. **No first-use compile stalls.** Pipeline precompilation and warmup (13.43.3) plus the
   cache-management policy (13.43.4) help here. They stop a client's first use of a
   pipeline from seizing the context with a synchronous shader or pipeline compile.

To be honest about the limit: none of this is hard GPU *preemption*. A valid-but-expensive
op list within a `256 MiB` virtual `OoprQueue` slot (`OoprQueue.h:119`) still costs real GPU
time in SurfaceFlinger's context. The physical GPU was always a single shared, serialized
resource. It is time-sliced across every app context plus the compositor.

OOPR consolidates the *contexts* (fewer switches, less driver memory). It does not change
the fact that the hardware is shared. The design *bounds and reduces* per-client cost, and
it does not guarantee isolation. This is one more reason OOPR stays off by default
(`out_of_process_rendering`) and scoped to SystemUI and Home on Graphite devices (13.41.4).

### 13.41.13 Per-Window Frame Rate and the Frame-Rate Ceiling

OOPR changes *where* a frame is rendered, not *when* it is scheduled. Different windows
therefore keep running at different frame rates, exactly as they do today. Two mechanisms
ride the same per-window transaction OOPR already uses (13.41.8), because an OOPR window
is still an ordinary `SurfaceControl`:

- **Frame-rate votes.** An app's `Surface.setFrameRate` / `ANativeWindow_setFrameRate` becomes a
  per-layer frame-rate vote on the window's `SurfaceControl`. SurfaceFlinger's `Scheduler` and
  `RefreshRateSelector` aggregate the votes from every layer and pick a display refresh rate;
  OOPR layers vote identically.
- **FrameTimeline per frame.** `SkiaIpcPipeline::setFrameTimelineInfo()` forwards the full
  `FrameTimelineInfo`: `vsyncId`, `useForRefreshRateSelection`, jitter, animation time.
  The data is keyed by frame number and merged into the transaction at the matching frame
  (13.41.8). So each recorded frame is attributed to the correct vsync timeline and feeds
  refresh-rate selection, just like a normally-rendered window.

A single display runs at one physical refresh rate at a time. Per-layer votes plus
frame-rate matching let a 60 Hz UI, a 120 Hz game surface, and a 24 fps video coexist. The
panel refreshes at the chosen high rate and lower-rate layers present every Nth vsync,
while SurfaceFlinger composites each layer's latest committed frame.

Across displays (multi-display modeset, 13.44) each display has its own rate. A window's
per-`SurfaceControl` command buffer follows whichever display it is on. The recording
cadence itself is still driven by the app's `Choreographer`/vsync. The app records when it
*would* have drawn, so nothing about the frame-rate contract changes.

```mermaid
graph TD
    W1["UI window: votes 60 Hz"] --> SCH["SF Scheduler / RefreshRateSelector:<br/>aggregate per-layer votes +<br/>FrameTimelineInfo (useForRefreshRateSelection)"]
    W2["Game window: votes 120 Hz"] --> SCH
    W3["Video layer: votes 24 fps"] --> SCH
    SCH --> DR["Pick display refresh rate (e.g. 120 Hz)"]
    DR --> COMP["Composite each layer's latest committed frame;<br/>lower-rate layers present every Nth vsync"]
    style DR fill:#9C27B0,color:#fff
    style COMP fill:#4CAF50,color:#fff
```

**Highest frame rate.** There is no OOPR-specific cap. The ceiling is the display's
maximum refresh rate (a 120 Hz / 144 Hz / LTPO panel) and SurfaceFlinger's
replay-plus-composite throughput. These are the same two limits that bound any layer. If
anything the *producer* side scales better under OOPR.

Recording a command list is GPU-free and cheap on the app's RenderThread. So recording is
less likely to be the bottleneck than a GPU-bound in-process renderer. The per-window ring
holds four frames (up to four frames of lookahead, 13.41.8), and frame numbers are a
monotonic `uint64`. So neither imposes a practical rate limit. In short, a high-refresh
OOPR window is bounded by the panel and the compositor, not by the IPC path.

---

## 13.42 Android 17: Display LUTs for HDR Tone Mapping

### 13.42.1 What Display LUTs Are

A long-standing cost in the graphics pipeline is HDR-to-SDR tone mapping. When an HDR
layer is shown on a panel that cannot reach the content's peak brightness, the colors must
be remapped. Android 17 introduces a *display LUT* (look-up table) path. It lets this
remapping be expressed as a 1D or 3D table. The table is generated once per buffer. Either
RenderEngine's GPU shader or the display hardware (via HWC) applies it.

The HAL contract lives under
`hardware/interfaces/graphics/composer/aidl/android/hardware/graphics/composer3/`:

| AIDL file | Purpose |
|-----------|---------|
| `Luts.aidl` | A shared-memory (`ParcelFileDescriptor`) blob of 32-bit-float LUT data plus `offsets[]` and per-LUT `LutProperties[]` |
| `LutProperties.aidl` | Per-LUT metadata: dimension and sampling key |
| `DisplayLuts.aidl` | Per-display aggregation; lets the HWC hand candidate LUTs back to SurfaceFlinger |

`LutProperties.aidl` defines the two enums that describe a LUT:

```aidl
// hardware/interfaces/graphics/composer/aidl/android/hardware/graphics/composer3/LutProperties.aidl
@VintfStability enum Dimension { ONE_D = 1, THREE_D = 3 }
@VintfStability enum SamplingKey { RGB, MAX_RGB, CIE_Y }
```

A 1D LUT remaps each channel independently; a 3D LUT is an RGB cube sampled with
trilinear interpolation. The `SamplingKey` selects how the lookup index is derived:
per-channel `RGB`, the channel maximum `MAX_RGB`, or luminance `CIE_Y`.

### 13.42.2 Plumbing Through SurfaceFlinger

A layer carries its LUTs in `LayerState`:

```cpp
// frameworks/native/libs/gui/include/gui/LayerState.h, line 591
std::shared_ptr<gui::DisplayLuts> luts;
```

The `gui::DisplayLuts` C++ class
(`frameworks/native/libs/gui/include/gui/DisplayLuts.h`) wraps the LUT file descriptor,
the offsets, and a vector of `Entry{dimension, size, samplingKey}` records, exposing the
descriptor through `getLutFileDescriptor()`.

SurfaceFlinger's composition engine tracks up to three LUT sources per output layer in
`OutputLayerCompositionState`
(`frameworks/native/services/surfaceflinger/CompositionEngine/include/compositionengine/impl/OutputLayerCompositionState.h`).
The first is the app-supplied `appLuts`. The second is the HWC-supplied `hwc->luts`,
filled in by `OutputLayer::applyDeviceLayerLut()` from the HWC's command result. The third
is `generatedLuts`, computed from the buffer's Adaptive Global Tone Map (AGTM) metadata.

The file-local `createLutsFromAgtm()` helper does the generation.
`OutputLayer::updateLuts()` calls it
(`frameworks/native/services/surfaceflinger/CompositionEngine/src/OutputLayer.cpp`, line
76). The helper parses SMPTE 2094-50 AGTM data and derives a target HDR/SDR ratio from the
display's brightness and SDR white point. Then it bakes a tone-mapping LUT into an ashmem
region.

### 13.42.3 Applying the LUT in RenderEngine

When composition falls to the GPU, the Skia RenderEngine applies the LUT through a Skia
runtime-effect shader implemented in
`frameworks/native/libs/renderengine/skia/filters/LutShader.cpp`. The shader branches on
the LUT dimension and sampling key. It does linear interpolation for 1D tables and
trilinear interpolation for 3D tables. The 3D cube is flattened as
`index = z + N * (y + N * x)`.

The entry point is `LutShader::lutShader()`, declared in
`frameworks/native/libs/renderengine/skia/filters/LutShader.h` (line 35). It maps and
mmaps the LUT file descriptor and builds one runtime shader per `LutProperties` entry.
`renderengine::LayerSettings`
(`frameworks/native/libs/renderengine/include/renderengine/LayerSettings.h`) carries the
`std::shared_ptr<gui::DisplayLuts> luts` down into the draw call.

```mermaid
graph TD
    A["HDR buffer<br/>(AGTM / SMPTE 2094-50)"] --> B["createLutsFromAgtm()<br/>(via OutputLayer::updateLuts)"]
    B --> C["gui::DisplayLuts<br/>(ashmem fd + LutProperties)"]
    C --> D{"Composition path"}
    D -->|"HWC (DEVICE)"| E["HWC applies LUT<br/>in display hardware"]
    D -->|"GPU (CLIENT)"| F["LutShader runtime effect"]
    F --> G["1D linear / 3D trilinear<br/>tone-mapped output"]

    style A fill:#4CAF50,color:#fff
    style C fill:#FF9800,color:#fff
    style F fill:#2196F3,color:#fff
```

Tone mapping in a LUT means the expensive per-pixel transfer-function math runs once, when
the table is built. After that, both the GPU shader and the display controller can apply
the table cheaply. A display that supports LUTs natively can also skip GPU composition for
the layer entirely.

---

## 13.43 Android 17: Graphite in SurfaceFlinger RenderEngine

### 13.43.1 The Graphite Backend

Skia's Graphite backend -- designed for explicit modern APIs and multi-threaded
recording -- reaches production AOSP code in Android 17, specifically inside
SurfaceFlinger's RenderEngine. The implementation is
`GraphiteVkRenderEngine`
(`frameworks/native/libs/renderengine/skia/GraphiteVkRenderEngine.cpp`), a Vulkan-only
engine that reports `SkiaBackend::Graphite`:

```cpp
// frameworks/native/libs/renderengine/skia/GraphiteVkRenderEngine.h, line 59
SkiaBackend backend() const override { return SkiaBackend::Graphite; }
```

`RenderEngine::create()` dispatches to it when the requested backend is Graphite,
otherwise to the Ganesh engines:

```cpp
// frameworks/native/libs/renderengine/RenderEngine.cpp, line 46
if (args.skiaBackend == SkiaBackend::Graphite) {
    // ... GraphiteVkRenderEngine::create(args)
}
// ... else GaneshVkRenderEngine::create(args) or the GL engine
```

(The chosen backend factory is actually wrapped in a `createInstanceFactory` lambda, which
also initializes the Graphite disk cache. The lambda is handed to
`RenderEngineThreaded::create()`, which `RenderEngine::create()` always returns.)

Supporting code lives under
`frameworks/native/libs/renderengine/skia/compat/` (for example
`GraphiteBackendTexture`, `GraphiteGpuContext`, `GraphitePipelineManager`), which adapts
Graphite's resource and pipeline model to the same `SkiaRenderEngine` interface Ganesh
uses.

That `GraphiteVkRenderEngine` is *Vulkan-only* is the point of a longer trajectory. The
`vulkan_renderengine` flag is described in the tree as "Use Vulkan backend in RenderEngine
prior to switching to Graphite." So the path is GL (`SkiaGLRenderEngine`) to
Ganesh-on-Vulkan (`GaneshVkRenderEngine`) to Graphite, and there is no Graphite GL
backend. So the step that enables Graphite also retires the GL composition path on a device.

This is the compositor side of Android 17's platform-wide move to Vulkan. The release also
ships the ANGLE (GLES-over-Vulkan) drivers in every base image, and lets a product make
ANGLE the default GLES implementation (13.4). So app GLES and the compositor's
RenderEngine can both run on Vulkan, which leaves the vendor GL driver out of the hot
path.

### 13.43.2 The Rollout Sysprop, Flags, and Init Retry

Graphite selection in `frameworks/native/services/surfaceflinger/` combines a read-only
sysprop (`ro.surface_flinger.renderengine_graphite_vulkan` in
`sysprop/SurfaceFlingerProperties.sysprop:577-582`) with three R/W rollout flags:

| Flag / Sysprop | Meaning |
|----------------|---------|
| `ro.surface_flinger.renderengine_graphite_vulkan` | Read-only sysprop (`renderengine_graphite_vulkan`) that selects Graphite Vulkan on the device |
| `graphite_renderengine_preview_rollout` | R/W flag enabling Graphite if the `debug.renderengine.graphite_preview_optin` sysprop is set |
| `graphite_renderengine_preview2_rollout` | Second-wave R/W rollout flag (paired with `debug.renderengine.graphite_preview2_optin`) |
| `graphite_renderengine_desktop_rollout` | R/W rollout flag for desktop devices (paired with `debug.renderengine.graphite_desktop_optin`) |

SurfaceFlinger combines them in `isDeviceConfiguredForGraphite()` (replacing the older
`graphite_renderengine` and `force_compile_graphite_renderengine` flags):

```cpp
// frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp, line 967
bool isDeviceConfiguredForGraphite() {
    return renderengine_graphite_vulkan(false) ||
            (FlagManager::getInstance().graphite_renderengine_preview_rollout() &&
             base::GetBoolProperty(PROPERTY_DEBUG_RENDERENGINE_GRAPHITE_PREVIEW_OPTIN, false)) ||
            (FlagManager::getInstance().graphite_renderengine_preview2_rollout() &&
             base::GetBoolProperty(PROPERTY_DEBUG_RENDERENGINE_GRAPHITE_PREVIEW2_OPTIN, false)) ||
            (FlagManager::getInstance().graphite_renderengine_desktop_rollout() &&
             base::GetBoolProperty(PROPERTY_DEBUG_RENDERENGINE_GRAPHITE_DESKTOP_OPTIN, false));
}
```

`chooseRenderEngineType()` (`SurfaceFlinger.cpp:979`) sets `SkiaBackend::Graphite` and
`GraphicsApi::Vk` when `isDeviceConfiguredForGraphite()` (or `debug.renderengine.graphite` on
debuggable builds) holds. When initializing Vulkan, `SkiaVkRenderEngine::setupVulkanInstanceAndDevices()`
(`SkiaVkRenderEngine.cpp:89-143`) retries transient failures up to `kMaxInitRetries` (10)
with a `25ms` fixed delay instead of silently falling back to GaneshGL.

#### Graphite backend selection in SurfaceFlinger

```mermaid
graph TD
    A["chooseRenderEngineType()"] --> B{"isDeviceConfiguredForGraphite()<br/>or debuggable opt-in?"}
    B -->|"Yes"| E["SkiaBackend::Graphite<br/>GraphiteVkRenderEngine"]
    B -->|"No"| C{"debug.renderengine.backend<br/>set?"}
    C -->|"skiagl / skiavk / *threaded"| F["Honor explicit Ganesh backend"]
    C -->|"unset"| G["Builder default (Ganesh)"]

    style E fill:#4CAF50,color:#fff
    style F fill:#FF9800,color:#fff
```

Note the scope: this is RenderEngine (system compositor) only. HWUI's per-app
`RenderPipelineType` enum (Section 13.1.4) still has no Graphite variant in Android 17,
so application rendering continues on Ganesh.

### 13.43.3 Pipeline Precompilation and Warmup

Ganesh caches *compiled shaders* in a persistent blob cache (the persistent shader cache
of 13.19). Graphite instead compiles whole *pipelines* (pipeline state objects). A cold
pipeline compiled on first use is a jank source. Android 17 addresses this with two
pieces.

`GraphitePipelineManager::PrecompilePipelines()`
(`frameworks/native/libs/renderengine/skia/compat/GraphitePipelineManager.cpp`)
precompiles a curated pipeline set through a Graphite `PrecompileContext`. The list is
maintained upstream in Skia, where iterating and testing is easier.

The new `PipelineCallbackHandler` (`skia/compat/PipelineCallbackHandler.h`, new in 17) is
the instrumentation around it. Skia invokes its callback on every pipeline-cache event.
`PipelineCacheOp::kAddingPipeline` marks a pipeline that is compiled and added.
`kPipelineFound` marks a precompiled pipeline that is reused, with a `fromPrecompile`
flag.

The events are bracketed by `beginWarmup()` / `endWarmup()`. The handler can also
persist serialized pipeline keys across reboots using `SerializedPipelineKeyCache`
(`frameworks/native/libs/renderengine/skia/SerializedPipelineKeyCache.{h,cpp}`) and
`SharedSkiaDiskCache` (`SharedSkiaDiskCache.{h,cpp}`). Those classes write a protobuf
cache file (`/data/misc/surfaceflinger/skia_graphite_serialized_keys`) keyed by
`ro.build.id`, `ro.soc.manufacturer`, `ro.soc.model`, and `driverVersion`
(`SerializedKeyProtoUtils.cpp:60-115`), and `GraphiteVkRenderEngine::primeCache()`
(`GraphiteVkRenderEngine.cpp:94-119`) precompiles those saved keys on startup.
`PipelineCallbackHandler::report()` feeds dumpsys, so precompile coverage -- how many
runtime compiles the warmup avoided -- is measurable.

### 13.43.4 Cache-Management Policy

A subtler but real performance fix is the new `CacheManagementPolicy` enum in
`SkiaRenderEngine.h`. SurfaceFlinger now alternates between its *protected* and
*unprotected* GPU contexts far more often than before -- sometimes between frames. The old
behavior purged purgeable resources on every context switch (`kUponContextSwitch`, which
calls `purgeUnlockedScratchResources()`). This threw away resources that were about to be
reused, and forced costly recreation.

Android 17 lets each context choose a policy. `kClearStaleResourcesPostRender` purges only
resources unused for a duration after a render (`purgeResourcesNotUsedIn`).
`kOnlyWhenOverBudget` defers entirely to Skia's own budgeting (no RenderEngine action
needed). `GraphiteVkRenderEngine` itself is the first backend to move off the default
`kUponContextSwitch`. It adopts `kClearStaleResourcesPostRender` for both its protected
and unprotected contexts. A source `TODO` (b/471228757) tracks the work to converge all
backends on a single policy.

### 13.43.5 HDR Tone Mapping and Blur

Two smaller Skia threads round out the release. First, the layer paint gained an optional
`skhdr::AdaptiveGlobalToneMap` (AGTM) and `ColorSpaceOptions` (`SkiaRenderEngine.h`), Skia's
adaptive global tone-mapping path. It complements the display-LUT HDR work in 13.42.

Second, the background-blur pipeline picked up refinements. The pipeline includes the Kawase
dual-filter, the Gaussian filter, and `RuntimeEffectManager` under `skia/filters/`. The
`small_blur_region_improvements` flag (`surfaceflinger_flags_new.aconfig:602-609`) gates
quality and cost improvements for small blur regions, while the earlier `restore_blur_step`
flag graduated and was removed from the tree.

---

## 13.44 Android 17: Multi-Display Modeset

### 13.44.1 The Modeset State Machine

Android grows beyond phones to connected and desktop displays. As a result, switching
display modes (resolution and refresh rate) must be coordinated across several displays at
once. It must also avoid the data races that a naive "set it on the next frame" approach
invites. Android 17 reworks this around an explicit state machine in
`frameworks/native/services/surfaceflinger/Display/DisplayModeController.h` (line 46).

Each physical display's mode request flows through three states -- *desired*, *pending*,
and *active*:

```cpp
// frameworks/native/services/surfaceflinger/Display/DisplayModeController.h
enum class DesiredModeAction {
    None,
    InitiateDisplayModeSwitch,
    MergeDisplayModeSwitch,
    InitiateRenderRateSwitch,
};
enum class ModeChangeResult { Changed, Rejected, Aborted };
```

`setDesiredMode()` (line 85) records the request. Multiple requests within a frame are
merged into one desired request. On the next frame, the desired request is relayed to the
HWC and becomes *pending* (tracked by `pendingModeOpt` and `isModeSetPending()`). It
becomes *active* only when the HWC signals the present fence that confirms the mode set.
`initiateModeChange()` (line 125) has single- and multi-display overloads. It ultimately
calls into the HWC:

```cpp
// frameworks/native/services/surfaceflinger/DisplayHardware/HWComposer.cpp, line 776
status_t HWComposer::setActiveModeWithConstraints(
        PhysicalDisplayId displayId, hal::HWConfigId hwcModeId,
        const hal::VsyncPeriodChangeConstraints& constraints,
        hal::VsyncPeriodChangeTimeline* outTimeline) {
    auto error = mDisplayData[displayId].hwcDisplay
            ->setActiveConfigWithConstraints(hwcModeId, constraints, outTimeline);
    // ...
}
```

### 13.44.2 The Guard Flags

Four aconfig flags in
`frameworks/native/services/surfaceflinger/surfaceflinger_flags_new.aconfig` gate the new
machinery (all in the `core_graphics` namespace):

| Flag | Description |
|------|-------------|
| `display_command_modeset` | Guards use of the new display-command-based modeset |
| `modeset_state_machine` | Prevents data races causing modeset failures and deadlocks (bugfix) |
| `modeset_multi_display` | Allows multiple displays to be modeset at the same time |
| `synced_resolution_switch` | Synchronizes a resolution modeset with framebuffer resizing |

`modeset_state_machine` is checked at many points in the commit and mode-switch paths
of `SurfaceFlinger.cpp`. When the flag is enabled, it routes mode changes through
`DisplayModeController`'s pending/finalize logic instead of the legacy code.

### 13.44.3 Atomic Modeset via DisplayCommand

The new path can also batch a mode set into the same atomic HWC command stream as the
rest of a frame. The composer3 `DisplayCommand.aidl` gained an `ActiveConfigCommand`
field. `ActiveConfigCommand.aidl` carries the target config plus a seamless
requirement:

```aidl
// hardware/interfaces/graphics/composer/aidl/android/hardware/graphics/composer3/ActiveConfigCommand.aidl
parcelable ActiveConfigCommand {
    int configId;            // config to make active
    boolean seamlessRequired; // fail if a seamless transition is impossible
}
```

If `seamlessRequired` is set and a seamless transition is not possible, the command
fails. If the transition is not seamless, the display mode must be updated even when no
present or validate command accompanies it. When the mode set is in the display command,
several displays can change mode in lockstep.

```mermaid
graph TD
    A["DisplayManager policy"] --> B["DMC::setDesiredMode()<br/>(desired)"]
    B --> C["commit: takeDesiredMode<br/>if resolution matches"]
    C --> D["DMC::initiateModeChange()<br/>(pending)"]
    D --> E["HWC setActiveModeWithConstraints<br/>or ActiveConfigCommand"]
    E --> F["Present fence signals"]
    F --> G["DMC::finalizeModeChange()<br/>(active)"]

    style B fill:#4CAF50,color:#fff
    style D fill:#FF9800,color:#fff
    style G fill:#2196F3,color:#fff
```

---

## 13.45 RenderScript (Deprecated)

RenderScript was AOSP's data-parallel compute and image-processing framework. It had a
C99-derived kernel language. The platform JIT-compiled the kernels and dispatched them across
CPU cores (and, on some devices, the GPU) for tasks like image filters and blur. Its runtime
and HAL live in `frameworks/rs/`. This includes the `libRS_internal` engine, the
`libRSDriver` reference driver, the multicore CPU backend in `cpu_ref/`, and the GPU/driver
glue in `driver/`. Its LLVM-based offline compiler chain lives in
`frameworks/compile/{slang,libbcc,mclinker}`.

RenderScript is deprecated and has no in-tree successor runtime. Every public entry point in
`frameworks/rs/rsApiStubs.h` carries an `__DEPRECATED_IN(31, "RenderScript is deprecated. See
...")` annotation, and the corresponding SDK `android.renderscript` classes have been
`@Deprecated` since API 31 (Android 12). Developers are directed to platform alternatives
instead.

Vulkan compute serves general-purpose GPU work. `RenderEffect` serves blur and visual
effects. GPU shaders (AGSL/RuntimeShader, backed by SkSL) serve custom image effects. The
runtime and compiler chain remain in the tree only for legacy app compatibility. Nothing in
the modern pipeline described above depends on them.

---

## 13.46 Android 17 QPR2: Graphics APEX, BufferQueue, HWUI, and RenderEngine Updates

### 13.46.1 `com.android.graphics` Mainline APEX and Vulkan Layer Refactor

Android 17 QPR2 introduces `packages/modules/Graphics` (`com.android.graphics` APEX) and
`prebuilts/module_sdk/Graphics` (`packages/modules/Graphics/apex/Android.bp:30-53`,
`manifest.json:1-7`). The module builds multilib (`compile_multilib: "both"`), exports a
visible linker namespace (`linker.config.json:1-3`), and packages the Khronos Vulkan
Validation Layers (`libVkLayer_khronos_validation`). The module remains off by default via
`RELEASE_GRAPHICS_MODULE` (`build/release/flag_declarations/RELEASE_GRAPHICS_MODULE.textproto:1-11`,
`bool_value: false`).

Both the legacy layer loader (`frameworks/native/vulkan/libvulkan/layers_extensions.cpp:93, 165-193`)
and a refactored layer loader under `frameworks/native/vulkan/libvulkan/layers/` scan
`/apex/com.android.graphics/lib{,64}` (`DiscoveredLayerLibraries.cpp:50-51`). They load
libraries from that path inside the `"com_android_graphics"` exported linker namespace
(`DiscoveredLayerLibrary.cpp:33-45`). The refactored loader is gated by
`com.android.graphics.libvulkan.flags.next_gen_vulkan_layers` (`libvulkan_flags.aconfig:68-73`,
checked in `api.cpp:1785-1792, 1832`).

Five new `external/*` repositories support this Graphics module and GPU profiling:

| Repository | Artifacts | Role |
|------------|-----------|------|
| `external/vulkan-utility-libraries` | `libvulkan_utility_libraries` | Shared layer utilities (`apex_available` for `com.android.graphics`, `Android.bp:70-73`) |
| `external/glslang` | `libglslang` | GLSL-to-SPIR-V shader compilation (`Android.bp:49-50`) |
| `external/vulkan-profiles` | `libvulkan_profiles` | Generated Android baseline Vulkan profile headers (`Android.bp:70-74`) |
| `external/vulkan-shader-profiler` | `libVkLayer_shader_profiler`, `vulkan-shader-profiler-runner` | Perfetto-instrumented Vulkan shader profiling (`Android.bp:27-55`) |
| `external/opencl-kernel-profiler` | `opencl-kernel-profiler.so`, `opencl-kernel-profiler.lay` | Vendor OpenCL profiling layer under `Khronos/OpenCL/layers/` (`Android.bp:27-49`) |

`external/vulkan-validation-layers` links `libvulkan_utility_libraries` statically into
`libvulkan_layer_utils` (`external/vulkan-validation-layers/Android.bp:64-66`) with
`apex_available: ["com.android.graphics"]`.

Separately, `frameworks/native/vulkan/layers/device_memory_report/Android.bp:19-55` builds
`libVkLayer_DevMemReport` (`VK_LAYER_ANDROID_device_memory_report`) and packages it in the
`VkLayerDevMemReport` app. `devmemreport_layer.cpp` (`devmemreport_layer.cpp:53-64, 91-143`)
links `libperfetto_client_experimental`, hooks `VK_EXT_device_memory_report`, and emits
Perfetto `"vulkan"` counter tracks (`"Vulkan Mem: <ObjectType>"`) for `Allocate`, `Free`,
`Import`, and `Unimport` events.

### 13.46.2 Remote `BLASTBufferQueue`, `WindowInfosUpdate`, and `reparentOnBinderDeath()`

Behind `com.android.graphics.libgui.flags.use_remote_blast_buffer_queue`
(`frameworks/native/libs/gui/libgui_flags.aconfig:179-183`) and `use_blast_buffer_queue_aidl`,
`libgui` adds `IBLASTBufferQueue` (`frameworks/native/libs/gui/aidl/android/gui/IBLASTBufferQueue.aidl:35-75`).
The interface exposes `setRemote()`, `clearRemote()`, and `getSurfaceForPixelCopy()`.
Suppose a cross-process `SurfaceView` producer (such as `cameraserver`) creates a `Surface`.
`Surface::create()` (`Surface.cpp:218-243`) allocates `localBBQ` (`mLocalBLASTBufferQueue`)
and stores `mHostBLASTBufferQueue`. Later, `Surface::connect()` (`Surface.cpp:2558-2559`)
calls `setAsRemoteFor()` (`BLASTBufferQueue.cpp:328-376`) against the app host's binder.

#### Remote BLASTBufferQueue handoff for SurfaceView producers

```mermaid
flowchart LR
    PROD["Producer (e.g., cameraserver)"] -->|"direct buffer transactions"| SF["SurfaceFlinger"]
    PROD -->|"setRemote(remoteBBQ)"| IPC["IBLASTBufferQueue AIDL<br/>(App host BBQ)"]
    IPC -->|"returns BLASTBufferQueueState"| PROD
    PROD -.->|"clearRemote(state) restores host path"| IPC
```

During handoff, the host `BLASTBufferQueue::setRemote()` (`BLASTBufferQueue.cpp:278-295`)
drains pending buffer-release callbacks and returns its `BLASTBufferQueueState` so the
producer synchronizes `producerId` and buffer state. Subsequent `syncNextTransaction()`,
`mergeWithNextTransaction()`, `update()`, and `getSurfaceForPixelCopy()` calls on the host
forward to the remote queue until `clearRemote()` (`BLASTBufferQueue.cpp:297-310`) restores
host ownership.

Two additional `libgui` updates land in QPR2:

- **`ITransactionReadyCallback` AIDL**:
  `frameworks/native/libs/gui/aidl/android/gui/ITransactionReadyCallback.aidl:34-37` defines a
  `@RequiresNoPermission` interface with `onTransactionReady(in Transaction transaction)`.
  `BLASTBufferQueue::syncNextTransaction()` and `syncNextTransactionLocked()`
  (`BLASTBufferQueue.cpp:1172-1194`) store `mState.transactionReadyCallback`.
  `stopContinuousSyncTransaction()` (`BLASTBufferQueue.cpp:1196-1230`) drops `mMutex` before
  invoking `callTransactionReadyCallback()`.
- **Structured `WindowInfosUpdate`**: `WindowInfosUpdate` moves from manual C++ parceling
  to structured AIDL (`frameworks/native/libs/gui/android/gui/WindowInfosUpdate.aidl:23-28`),
  carrying `windowInfos`, `displayInfos`, `vsyncId`, and `timestamp`.
- **`reparentOnBinderDeath()`**: `SurfaceComposerClient::Transaction::reparentOnBinderDeath()`
  (`SurfaceComposerClient.h:653`, `SurfaceComposerClient.cpp:1730-1741`) sets
  `layer_state_t::eParentTokenChanged` and `parentToken` (`LayerState.h:320, 463`).

The Warren Buffers (`wb_*`) and extended allocation flags (`READ_ONLY`, `ENABLED`) migrate
consumers off legacy `IGraphicBufferProducer` (`IGBP`) paths:

| Flag | Config | Scope | Key Site |
|------|--------|-------|----------|
| `wb_ring_buffer` | `cp3a` | Removes slot dependency in Ring Buffer Consumer | `libgui_flags.aconfig:36-41` |
| `wb_framebuffersurface2` | `cp3a` | Selects `FramebufferSurface` over legacy | `SurfaceFlinger.cpp:4976-4991` |
| `bq_extendedallocate` | `cp4a` | Passes `AHardwareBufferLongOptions` via `setAdditionalOptions()` | `Surface.cpp:2460-2476`, `BufferQueueProducer.cpp:2072-2094` |
| `wb_aaos` | `cp4a` | Switches AAOS proxy to `Surface2HGraphicBufferProducer` | `AutomotiveDisplayProxyService.cpp:22` |
| `wb_media_migration` | `cp4a` | Migrates media JNI and `ImageReader` off `IGBP` | `libgui_flags.aconfig:60-65` |
| `wb_surfacetexture` | `cp4a` | Makes untracked `releaseBuffer()` a no-op | `BufferItemConsumer.cpp:318-321` |

### 13.46.3 HWUI Updates: Backdrop Effects, Rust PNG, Paint, and Pipeline Flags

Several HWUI, graphics, and `View` updates land across `frameworks/base/libs/hwui/`,
`frameworks/base/graphics/java/android/graphics/`, and
`frameworks/base/core/java/android/view/`:

- **Public backdrop `RenderEffect`**: `View.setBackdropRenderEffect(@Nullable RenderEffect)`
  (`View.java:24389-24395`) and `RenderNode.setBackdropRenderEffect()`
  (`RenderNode.java:1022-1026`) become public APIs gated by
  `com.android.graphics.hwui.flags.set_backdrop_render_effect_api`
  (`hwui_flags.aconfig:263-269`). A companion `progressive_blur_api` flag
  (`hwui_flags.aconfig:334-339`) declares the progressive blur rollout gate.
- **Rust PNG codec**: `EnsureDecodersRegistered()` (`frameworks/base/libs/hwui/hwui/CodecRegistration.cpp:27-34`)
  registers `SkPngRustDecoder::Decoder()`, and `EncodePng()` (`utils/PngEncoder.h:48-61`)
  dispatches to `SkPngRustEncoder::Encode()`. Both paths are gated by
  `com.android.graphics.hwui.flags.enable_rust_png` (`hwui_flags.aconfig:241-246`).
- **`android::Paint` encapsulation**: `android::Paint` (`hwui/Paint.h:44-74`) drops public
  `SkPaint` inheritance, wraps `mSkPaint` as a private member, and exposes `toSkPaint()` for
  rendering backends alongside `native_paint_auxiliary_effects` (`hwui_flags.aconfig:319-325`).
- **Vulkan default and fallback, wide gamut, and render-ahead**: When enabled,
  `vulkan_default_and_fallback` (`frameworks/base/libs/hwui/aconfig/hwui_flags.aconfig:288-293`,
  `Properties.cpp:218-245`) defaults HWUI to Vulkan with GL fallback on init failure.
  In `android17-qpr2-release`, this flag stays off by default. When fewer than two graphics queues
  exist, `VulkanManager` creates a separate upload device (`VulkanManager.cpp:300-306, 479-487`).
  `wide_color_gamut_by_default` (`hwui_flags.aconfig:312-317`, `ViewRootImpl.java:2527, 2578, 7377`)
  lets `ViewRootImpl` select `COLOR_MODE_WIDE_COLOR_GAMUT` by default on capable displays
  and apply client-side color-mode updates without a full relayout IPC. The `render_ahead`
  flag (`view_flags.aconfig:4-9`) and `ro.hwui.render_ahead` (`HWUIProperties.sysprop:11-16`)
  declare configuration for proactive frame rendering during input idleness. No callers
  exist in `frameworks/base` or `frameworks/native` yet.
- **`ImageDecoder` allocation limit and gainmap failure**: `ImageDecoder.setAllocationLimit()`
  (`ImageDecoder.java:1813-1827`) caps per-decode memory (default 536,900,000 bytes, about
  0.5 GiB, at `ImageDecoder.java:1269`) behind `image_decoder_allocation_limit`
  (`hwui_flags.aconfig:187-192`). `ImageDecoder.onPartialImage()`
  (`ImageDecoder.java:3064-3076`) throws `DecodeException.GAINMAP_EXTRACTION_FAILED` for
  target SDK above 37 when `image_decoder_gainmap_fail` (`hwui_flags.aconfig:169-175`) is
  set. Both flags are enabled `READ_ONLY` in `cp4a`.

### 13.46.4 `ImageDecoderSandboxService` (Sandboxed Image Decoding)

Android 17 QPR2 introduces an isolated native service for untrusted image decoding behind
`com.android.graphics.hwui.flags.image_decoder_sandbox`
(`frameworks/base/libs/hwui/aconfig/hwui_flags.aconfig:249-254`). The flag remains off by
default in `cp4a` and `trunk_staging`, while apps can opt in via
`ImageDecoder.setSandboxEnabled(true)` (`ImageDecoder.java:2807-2814`).

`ImageDecoder.enableSandboxing()` (`ImageDecoder.java:2816-2871`) binds
`android.graphics.ImageDecoderSandboxService`
(`frameworks/base/core/res/AndroidManifest.xml:11753-11763`) with `BIND_AUTO_CREATE |
BIND_IMPORTANT | BIND_EXTERNAL_SERVICE`. The manifest marks the service with
`android:isolatedProcess="true"` and `android:process=":image_decoder_sandbox"`, loading
`libimagedecoder_sandbox.so` (`frameworks/base/services/imagedecoder/Android.bp:21-79`).

`Source.setTrusted()` (`ImageDecoder.java:283-293`) lets callers mark verified inputs as
trusted so `shouldSandbox()` (`ImageDecoder.java:2920-2937`) bypasses IPC. Bundled
resource and asset sources default to trusted (`ImageDecoder.java:687, 777, 878`), while
files, URIs, buffers, and file descriptors default to untrusted. When enabled, system apps
automatically route untrusted decodes through the sandbox (`ImageDecoder.java:2931-2934`).

The binder boundary splits factory creation from per-image decoding:

- `IImageDecoderService` (`frameworks/base/graphics/aidl/android/graphics/IImageDecoderService.aidl:28-51`)
  exposes `ping()`, `crash()`, and `createDecoder(pfd, offset, length, preferAnimation)`.
- `createDecoder()` returns `ImageDecoderInfo` holding an `IImageDecoder` handle
  (`IImageDecoder.aidl:29-41`) for `getSampledSize()` and `decodeBitmap()`.
- `ImageDecoderService.cpp` (`frameworks/base/services/imagedecoder/ImageDecoderService.cpp:17-65, 102-261, 263-439`)
  registers codecs in `native_service_createService()`. It duplicates the input descriptor
  into `SkFILEStream` and falls back to `MediaCodec` (`kHeifAvifImageFormat`) for HEIF/AVIF.
  It then decodes into ashmem bitmaps (`Bitmap::allocateAshmemBitmap()`) and returns
  `ashmemPfd` handles plus serialized color spaces and gainmaps.

### 13.46.5 EGL/ANGLE Driver Loading and `SkiaRenderEngine` / Scheduler Flags

Several EGL, ANGLE, `SkiaRenderEngine`, and SurfaceFlinger flags land in `cp3a` and `cp4a`
(`READ_ONLY`, `ENABLED`):

- **Early EGL initialization (`cp4a`)**: `android.os.Flags.early_init_egl_driver`
  (`frameworks/base/core/java/android/os/flags.aconfig:229-233`) lets `GraphicsEnvironment`
  (`GraphicsEnvironment.java:188-191, 774-788`) set `mForceEGLEarlyLoad` for explicit
  `ANGLE` or `NATIVE` choices and call `nativeEarlyInitEgl()`
  (`android_os_GraphicsEnvironment.cpp:121-123`) to invoke `eglGetDisplay(EGL_DEFAULT_DISPLAY)`.
- **EGL loader flags (`cp3a`)**: `egl_clean_up_angle_name_space` (`egl_flags.aconfig:12-17`,
  `Loader.cpp:197-203`) simplifies ANGLE namespace unloading checks.
  `egl_loader_cache_loaded_driver_suffix` (`egl_flags.aconfig:20-24`,
  `Loader.cpp:214-230, 766-785`) caches `cnx->driverLoadedSuffix` so `Loader` detects
  vendor-ANGLE vs. system-ANGLE mismatches.
- **Vendor ANGLE overrides (`cp4a`)**: `vendor_angle_feature_overrides` lets
  `FeatureOverrideParser::parseFeatureOverrides()`
  (`frameworks/native/services/gpuservice/feature_override/FeatureOverrideParser.cpp:221-224`)
  merge `/vendor/etc/angle/feature_config_vk.binarypb` (`GpuService.cpp:61, 68`) onto system
  feature overrides.
- **`SkiaRenderEngine` blur throttling (`cp4a`)**: `lower_blur_fps`
  (`surfaceflinger_flags_new.aconfig:421-426`) adds `mPersistentBlurCache` in
  `SkiaRenderEngine` (`SkiaRenderEngine.cpp:707-713, 1505-1600`). Layers setting
  `blurThrottlingTargetFps` reuse cached `SkImage` snapshots across frames, and
  `cleanupPostRender()` evicts expired entries.
- **VRR VSYNC prediction (`cp4a`)**: `recompute_vsync_before_dispatch`
  (`surfaceflinger_flags_new.aconfig:665-670`, `VsyncSchedule.cpp:64-66`) adjusts VRR target
  frame times right before dispatch. `use_last_vsync_predict_v2`
  (`surfaceflinger_flags_new.aconfig:645-649`, `VsyncSchedule.cpp:124-129`) uses a
  two-sample baseline (`historySize = 2`, `minSamples = 2`) for VRR displays with present
  fences to handle idle drift.
- **Cropped mirror layers (`cp3a`)**: `mirror_with_crop`
  (`surfaceflinger_flags_new.aconfig:450-454`) lets `SurfaceComposerClient::mirrorSurface()`
  (`SurfaceComposerClient.cpp:2897-2900`) accept a `cropBy` layer. `LayerSnapshotBuilder`
  (`LayerSnapshotBuilder.cpp:836-849, 1575-1589`) runs `updateMirrorLayerCrops()`,
  retraverses changed snapshots, and offsets `localTransform` by the crop origin.

---

## 13.47 Try It: Trace a Frame

### 13.47.1 Using Perfetto to Trace Frame Rendering

Perfetto (the system-wide tracing tool) is the primary way to observe the graphics
pipeline in action. The ATRACE calls scattered throughout the code (`ATRACE_CALL()`,
`ATRACE_NAME()`, `ATRACE_FORMAT()`) produce trace events that Perfetto captures.

**Step 1: Capture a trace with GPU and graphics categories.**

```bash
# On a rooted device or emulator:
adb shell perfetto \
  -c - --txt \
  -o /data/misc/perfetto-traces/trace.perfetto-trace \
<<EOF
buffers: {
    size_kb: 63488
    fill_policy: RING_BUFFER
}
data_sources: {
    config {
        name: "linux.ftrace"
        ftrace_config {
            ftrace_events: "ftrace/print"
            atrace_categories: "gfx"
            atrace_categories: "view"
            atrace_categories: "input"
            atrace_apps: "com.example.myapp"
        }
    }
}
duration_ms: 10000
EOF
```

**Step 2: Interact with the app during the 10-second capture window.**

**Step 3: Pull and analyze the trace.**

```bash
adb pull /data/misc/perfetto-traces/trace.perfetto-trace .
# Open at https://ui.perfetto.dev
```

### 13.47.2 What to Look For in the Trace

In the Perfetto UI, you will see these key tracks:

```mermaid
graph LR
    subgraph "Perfetto Trace Tracks"
        A["UI Thread<br/>- Choreographer#doFrame<br/>- performTraversals<br/>- draw"]
        B["RenderThread<br/>- DrawFrames<br/>- syncFrameState<br/>- flush commands"]
        C["GPU Completion<br/>- Actual GPU work time"]
        D["SurfaceFlinger<br/>- commit<br/>- composite"]
        E["HWC<br/>- present"]
    end

    A --> B
    B --> C
    C --> D
    D --> E
```

### 13.47.3 Key Trace Events

| Trace Event | Source File | Meaning |
|-------------|------------|---------|
| `Choreographer#doFrame` | `Choreographer.java` | VSYNC-triggered frame start |
| `Record View#draw()` | `ThreadedRenderer.java` | Canvas recording phase |
| `DrawFrames <vsyncId>` | `DrawFrameTask.cpp:91` | RenderThread frame start |
| `syncFrameState` | `DrawFrameTask.cpp:170` | Property/DL sync |
| `flush commands` | `SkiaOpenGLPipeline.cpp:181` | GPU command submission |
| `eglSwapBuffers` | `eglApi.cpp:260` | Buffer presentation |
| `dequeueBuffer` | `BufferQueueProducer.cpp` | Buffer acquisition |
| `queueBuffer` | `BufferQueueProducer.cpp` | Buffer completion |

### 13.47.4 Measuring Frame Timing with `dumpsys gfxinfo`

```bash
# Enable frame stats collection
adb shell setprop debug.hwui.profile true

# Run your app, then:
adb shell dumpsys gfxinfo com.example.myapp

# Output includes per-frame timing:
# Draw    Prepare Process  Execute
# 1.20    0.82    5.43     3.21
# 0.98    0.73    4.87     2.95
```

The four columns correspond to:

- **Draw**: UI thread recording time
- **Prepare**: Sync time (texture uploads, etc.)
- **Process**: RenderThread GPU command recording
- **Execute**: GPU execution and swap time

### 13.47.5 GPU Memory Debugging

```bash
# Dump HWUI memory usage
adb shell dumpsys gfxinfo com.example.myapp meminfo

# Output shows:
# Pipeline=Skia (Vulkan)
# Memory policy:
#   Max surface area: 2764800
#   Max resource usage: 22.12MB (x8)
#   Background retention: 50%
# CPU Caches:
#   Bitmaps: 2.45 MB
#   Glyph Cache: 1.23 MB
# GPU Caches:
#   Textures: 15.67 MB
#   Buffers: 3.21 MB
```

### 13.47.6 Vulkan Validation Layers

Enable Vulkan validation for debugging:

```bash
# Enable validation layers
adb shell setprop debug.vulkan.layers VK_LAYER_KHRONOS_validation

# Or per-app via developer settings:
# Settings > Developer options > Graphics driver preferences
# Select the target app and enable "Vulkan validation"
```

### 13.47.7 GPU Rendering Profile Bars

The on-device GPU rendering profiler visualizes frame timing as color-coded bars:

```bash
# Enable via developer options or:
adb shell setprop debug.hwui.profile visual_bars
```

The bars show (`FrameInfoVisualizer.cpp`):

- **Blue**: Draw (UI thread)
- **Light blue**: Prepare (sync)
- **Red**: Process (RenderThread)
- **Orange**: Execute (swap/completion)
- **Threshold lines**: green, lime, and red horizontal lines at 80%, 100%, and
  150% of the frame budget. The frame budget is the display's frame interval, not a fixed
  16 ms.

### 13.47.8 ANGLE Debugging

To force a specific app to use ANGLE:

```bash
# Enable ANGLE for a specific package
adb shell settings put global angle_gl_driver_selection_pkgs \
    com.example.myapp
adb shell settings put global angle_gl_driver_selection_values \
    angle
```

### 13.47.9 Inspecting the Render Pipeline

```bash
# Check which pipeline is active
adb shell getprop debug.hwui.renderer
# Returns: "skiavk" or "skiagl"

# Force a specific pipeline (requires reboot)
adb shell setprop debug.hwui.renderer skiavk
adb shell stop
adb shell start
```

### 13.47.10 Building and Testing Graphics Changes

When modifying HWUI:

```bash
# Build HWUI
cd frameworks/base/libs/hwui
mm -j$(nproc)

# Run HWUI unit tests
adb sync
adb shell /data/nativetest64/hwui_unit_tests/hwui_unit_tests

# Run rendering tests
adb shell am instrument -w \
    android.uirendering.cts/android.uirendering.cts.runner.UiRenderingRunner
```

When modifying the Vulkan loader:

```bash
# Build the Vulkan loader
cd frameworks/native/vulkan
mm -j$(nproc)

# Run loader tests
adb sync
adb shell /data/nativetest64/libvulkan_test/libvulkan_test
```

### 13.47.11 SKP Capture for Debugging

HWUI supports capturing Skia Picture (SKP) files that record all drawing commands
for offline analysis:

```bash
# Enable SKP capture
adb shell setprop debug.hwui.capture_skp_enabled true

# Optionally capture several consecutive frames into one file
adb shell setprop debug.hwui.capture_skp_frames 1

# Setting (or changing) the filename property triggers the capture:
# the app process itself writes the file, so target a path it can
# write, e.g. its own cache directory
adb shell setprop debug.hwui.skp_filename \
    /data/data/com.example.myapp/cache/frame.skp

# Pull the captured file
adb pull /data/data/com.example.myapp/cache/frame.skp

# Analyze with Skia's viewer tool or https://debugger.skia.org
```

SKP files contain:

- Every `SkCanvas` draw call with full parameters
- All referenced `SkImage` data (bitmaps)
- `SkPaint` state for each operation
- Transform and clip state changes

This is invaluable for debugging rendering issues because you can replay the
exact sequence of draw calls in Skia's debugger tool.

### 13.47.12 Overdraw Debugging

HWUI can visualize overdraw (regions drawn multiple times per frame):

```bash
# Enable overdraw visualization
adb shell setprop debug.hwui.overdraw show

# Color coding:
# No color    = drawn once (ideal)
# Blue        = drawn twice
# Green       = drawn three times
# Pink        = drawn four times
# Red         = drawn five or more times (problematic)
```

```mermaid
graph TD
    A["No Overdraw<br/>(1x draw)"] -->|"Normal"| B["Optimal Performance"]
    C["2x Overdraw<br/>(Blue)"] -->|"Common"| D["Usually Acceptable"]
    E["3x Overdraw<br/>(Green)"] -->|"Watch"| F["Consider Optimization"]
    G["4x+ Overdraw<br/>(Red)"] -->|"Issue"| H["Needs Optimization"]

    style A fill:#FFFFFF,color:#000
    style C fill:#6495ED,color:#fff
    style E fill:#4CAF50,color:#fff
    style G fill:#F44336,color:#fff
```

### 13.47.13 GPU Completion Timeline

For detailed GPU timing analysis:

```bash
# Enable GPU completion fence timestamps
adb shell setprop debug.hwui.profile true

# The recorded values are FrameInfoIndex entries (FrameInfo.h),
# including:
# - SyncStart: start of frame state sync
# - IssueDrawCommandsStart: start of GPU command issue
# - SwapBuffers / SwapBuffersCompleted: buffer swap timing
# - DequeueBufferDuration / QueueBufferDuration: buffer acquire/submit costs
# - GpuCompleted / CommandSubmissionCompleted: GPU completion timing
```

### 13.47.14 Inspecting BufferQueue State

```bash
# Dump BufferQueue state for all surfaces
adb shell dumpsys SurfaceFlinger --list

# Dump detailed layer info
adb shell dumpsys SurfaceFlinger

# This shows:
# - Layer name and bounds
# - Buffer size and format
# - Composition type (DEVICE/CLIENT)
# - Visible region
# - Damage region
# - Buffer queue state (slots, pending buffers)
```

### 13.47.15 Hardware Composer Debugging

```bash
# Per-layer HWC composition decisions
adb shell dumpsys SurfaceFlinger --hwclayers

# Display state (active config, resolution, refresh rate)
adb shell dumpsys SurfaceFlinger --displays

# Together these show:
# - Active config (resolution, refresh rate)
# - Layer composition decisions
# - Hardware overlay usage
# - GPU fallback reasons
```

### 13.47.16 Tracing GPU Memory

```bash
# Trace GPU memory allocations
adb shell setprop debug.hwui.trace_gpu_resources true

# Or use Perfetto with GPU memory counters:
adb shell perfetto \
  -c - --txt \
  -o /data/misc/perfetto-traces/gpu_mem.perfetto-trace \
<<EOF
buffers: {
    size_kb: 32768
}
data_sources: {
    config {
        name: "android.gpu.memory"
    }
}
duration_ms: 5000
EOF
```

### 13.47.17 Forcing Specific Render Behavior

```bash
# Force all rendering through GPU composition (no HWC overlays)
adb shell service call SurfaceFlinger 1008 i32 1

# Stop forcing GPU composition (return to normal HWC decisions)
adb shell service call SurfaceFlinger 1008 i32 0

# Show surface update flashes
adb shell service call SurfaceFlinger 1002

# These are useful for diagnosing composition-related issues
```

### 13.47.18 Interactive GPU Debugging with RenderDoc

For advanced GPU debugging, RenderDoc can be used on Android:

```bash
# Install RenderDoc server on device
adb install renderdoc-server.apk

# Connect from desktop RenderDoc application
# Capture individual frames
# Inspect:
#   - All GPU draw calls
#   - Shader source code
#   - Texture/buffer contents
#   - Pipeline state at each draw
#   - GPU timing per draw call
```

### 13.47.19 Monitoring Frame Drops

```bash
# Watch for jank in real-time
adb shell dumpsys gfxinfo com.example.myapp framestats

# Output columns follow FrameInfoNames (FrameInfo.cpp), 25 in total:
# Flags,FrameTimelineVsyncId,IntendedVsync,Vsync,InputEventId,
# HandleInputStart,AnimationStart,PerformTraversalsStart,DrawStart,
# FrameDeadline,FrameStartTime,FrameInterval,WorkloadTarget,
# AnimationTime,SyncQueued,SyncStart,IssueDrawCommandsStart,
# SwapBuffers,FrameCompleted,DequeueBufferDuration,
# QueueBufferDuration,GpuCompleted,SwapBuffersCompleted,
# DisplayPresentTime,CommandSubmissionCompleted
```

Most columns are nanosecond timestamps (`DequeueBufferDuration` and
`QueueBufferDuration` are durations). The difference between consecutive
timestamps reveals exactly where time was spent in each frame phase.

---

## Summary

This chapter has traced Android's graphics pipeline from application code to display
hardware, examining every layer in detail:

| Layer | Key Files |
|-------|-----------|
| EGL/GLES Loader | `eglApi.cpp`, `egl.cpp`, `Loader.cpp` |
| MultifileBlobCache | `MultifileBlobCache.cpp/.h` |
| Vulkan Loader | `api.cpp`, `driver.cpp`, `swapchain.cpp` |
| HWUI Core | `RenderNode.h`, `RenderProperties.h`, `Canvas.h` |
| HWUI Display List | `DisplayList.h`, `CanvasOpTypes.h` |
| RenderThread | `RenderThread.cpp`, `DrawFrameTask.cpp` |
| EglManager | `EglManager.cpp` |
| VulkanManager | `VulkanManager.cpp` |
| CacheManager | `CacheManager.cpp` |
| SkiaGL Pipeline | `SkiaOpenGLPipeline.cpp` |
| SkiaVulkan Pipeline | `SkiaVulkanPipeline.cpp` |
| Skia (external) | `src/gpu/ganesh/`, `include/core/` |

The architecture reflects decades of evolution:

1. **Android 1.0-2.x**: Software rendering only
2. **Android 3.0**: Hardware-accelerated rendering introduced (HWUI v1)
3. **Android 4.0**: GPU rendering default for all apps
4. **Android 5.0**: RenderThread added for async GPU work
5. **Android 7.0**: Vulkan 1.0 support
6. **Android 9.0**: Skia-based pipeline (replacing legacy OpenGL display list renderer)
7. **Android 10.0**: ANGLE integration for GL-on-Vulkan
8. **Android 12.0**: SkiaVulkan pipeline productionized (opt-in per device via
   `ro.hwui.use_vulkan`)
9. **Android 13.0+**: Skia Graphite backend development begins
10. **Android 17**: Graphite reaches production in SurfaceFlinger RenderEngine
    (`GraphiteVkRenderEngine`). Display LUTs offload HDR tone mapping to per-layer Skia
    shaders. A modeset state machine coordinates mode switches across multiple displays.
    A threaded RenderEngine offloads virtual-display GPU composition off the main
    thread.
11. **Android 17 QPR2**: `com.android.graphics` introduces a mainline APEX and refactored
    Vulkan layer loader alongside five new `external/*` Vulkan/OpenCL repos and
    `libVkLayer_DevMemReport`. SurfaceFlinger wires `OoprServer`, `OoprQueue` over sealed
    `memfd`, backpressure, `lower_blur_fps`, VRR VSYNC prediction, `mirror_with_crop`, and
    `isGraphiteEnabled()`, while RenderEngine adds Vulkan init retry and
    `SerializedPipelineKeyCache`. `libgui` adds remote `BLASTBufferQueue`,
    `ITransactionReadyCallback`, Warren Buffers `wb_*` migrations, structured
    `WindowInfosUpdate`, and `reparentOnBinderDeath()`. HWUI adds `ImageDecoderSandboxService`,
    public `setBackdropRenderEffect()`, Rust PNG codecs, ADPF Timeline telemetry, and
    `android::Paint` encapsulation, alongside `early_init_egl_driver` and vendor ANGLE
    feature overrides.

The key design principle throughout is **separation of concerns with minimal
cross-thread synchronization**. The UI thread records, the RenderThread renders,
SurfaceFlinger composes, and HWC presents -- each with well-defined handoff points
and fence-based synchronization rather than locks.
