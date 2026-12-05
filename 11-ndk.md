# Chapter 11: NDK -- Native Development Kit

The Android NDK (Native Development Kit) is the gateway through which
applications written in C and C++ access the Android platform. Unlike the
Java/Kotlin framework APIs that evolve freely across releases, NDK APIs carry a
strict stability guarantee. A symbol exported in API level 21 must remain
available and ABI-compatible on every later release.

This constraint
fundamentally shapes three things. It shapes how the NDK is built. It shapes how
its headers and stub libraries are generated inside AOSP. It also shapes how three nested
library categories -- NDK, LL-NDK, and VNDK -- divide the native world into
stable tiers.

This chapter follows the NDK from the perspective of the platform builder. We
start with the architecture that separates app-facing APIs from internal
framework code. Then we inspect the Soong module types (`ndk_library`,
`ndk_headers`, `llndk_libraries_txt`, `vndk_prebuilt_shared`) that generate the
sysroot shipped to app developers.

Next we trace how the LL-NDK and VNDK layers
extend the same stability principles to vendor code. We examine the framework
bindings for Camera, Media, and Binder that expose native services through NDK
headers. We explore the `ndk_translation_package` module type that packages
NativeBridge dependencies. We conclude with a hands-on exercise that ties it
all together.

Throughout this chapter, we reference real files in the AOSP source tree. Every
path, struct definition, and build rule cited here can be found in that tree.

---

## 11.1 NDK Architecture Overview

### 11.1.1 What the NDK Is -- and What It Is Not

The NDK is a set of **stable C/C++ APIs** that application developers can call
from native code. Native code is loaded through `System.loadLibrary()` or runs
in a purely native `NativeActivity`. "Stable" means two things:

1. **ABI stability** -- the symbol name, calling convention, and data-structure
   layout of every function exported in a given API level never change.
2. **Header stability** -- every header installed into the NDK sysroot is
   verified to be self-contained and valid C at build time.

The NDK is explicitly _not_ the totality of native code in the platform. Most
of the C/C++ code under `frameworks/`, `system/`, and `hardware/` is
**framework-internal** and is never exposed to applications. The boundary
between "NDK" and "non-NDK" is enforced at two levels:

- **Build time**: the `ndk_library` and `ndk_headers` Soong module types control
  exactly which symbols and headers are placed into the sysroot.
- **Runtime**: the dynamic linker's namespace isolation prevents apps from
  `dlopen()`-ing libraries that are not on the NDK or LL-NDK lists.

### 11.1.2 The NDK Call Stack

The following diagram traces a typical call from Java application code through
JNI into NDK APIs and down to system libraries:

```mermaid
graph TD
    A["Java/Kotlin Application Code"] --> B["JNI Layer<br/>(System.loadLibrary)"]
    B --> C["Application Native Code<br/>(libmyapp.so)"]
    C --> D["NDK APIs<br/>(libc, liblog, libmediandk,<br/>libcamera2ndk, libaaudio, ...)"]
    D --> E["Platform System Libraries<br/>(libbinder, libgui, libcutils,<br/>libstagefright, ...)"]
    E --> F["Kernel Interfaces<br/>(ioctl, Binder driver,<br/>ashmem, ion)"]

    style A fill:#4a90d9,color:white
    style B fill:#7b68ee,color:white
    style C fill:#50c878,color:white
    style D fill:#ff8c00,color:white
    style E fill:#dc143c,color:white
    style F fill:#333,color:white
```

Each layer in the diagram represents a different stability domain:

| Layer | Stability guarantee | Who consumes it |
|-------|-------------------|----------------|
| NDK APIs | ABI-stable across releases | App developers |
| Platform system libs | No stability guarantee | Framework developers |
| Kernel interfaces | Stable via kernel ABI | All native code |

### 11.1.3 NDK vs Framework Native Code

It is essential to distinguish between "native code that uses the NDK" and
"native code that is part of the platform". Consider two concrete examples:

**App using the NDK** -- a game engine links against `libc.so`, `liblog.so`,
`libEGL.so`, `libGLESv3.so`, and `libaaudio.so`. These libraries are all on the
NDK list. The game ships an APK containing `lib/arm64-v8a/libgame.so`. The
platform guarantees that the APIs it calls work identically on any device
that runs the same or a higher API level.

**Framework native code** -- the `SurfaceFlinger` compositor links against
`libgui.so`, `libui.so`, `libbinder.so`, `libhidlbase.so`, and dozens of
other internal libraries. None of these carry an NDK stability guarantee. A device
manufacturer can (and must) rebuild `SurfaceFlinger` against the exact platform
tree.

The build system enforces this distinction. When a module sets
`sdk_version: "current"`, Soong resolves its shared library dependencies against
the NDK stub libraries rather than the real platform implementations. If the
module tries to use a non-NDK symbol, linking fails at build time.

### 11.1.4 Sysroot Generation Flow

The NDK sysroot is not a hand-curated directory of headers and libraries. It is
an output of the AOSP build. The build system assembles it from three
categories of artifacts, orchestrated by `build/soong/cc/ndk_sysroot.go`.

Two
of them have dedicated Soong module types -- `ndk_headers` (with
`preprocessed_ndk_headers`) and `ndk_library`. The bionic static
libraries come from ordinary `cc_library` modules. The `ndk` singleton
registered in the same file collects their sysroot-installed outputs. The file
even carries a `TODO(danalbert): Write ndk_static_library rule.` comment that
notes the missing module type:

```mermaid
graph LR
    subgraph "Sysroot Inputs"
        NH["ndk_headers<br/>(headers)"]
        NL["ndk_library<br/>(stub .so)"]
        BS["Bionic static libs from<br/>regular cc modules<br/>(libc.a, libm.a)"]
    end

    subgraph "NDK Sysroot"
        INC["sysroot/usr/include/**"]
        LIB["sysroot/usr/lib/&lt;triple&gt;/&lt;api&gt;/"]
        STA["sysroot/usr/lib/&lt;triple&gt;/"]
    end

    NH --> INC
    NL --> LIB
    BS --> STA

    INC --> TS["ndk.timestamp"]
    LIB --> TS
    STA --> TS

    style NH fill:#4a90d9,color:white
    style NL fill:#ff8c00,color:white
    style BS fill:#50c878,color:white
```

The comment at the top of `build/soong/cc/ndk_sysroot.go` spells out these four
components explicitly:

```
// The platform needs to provide the following artifacts for the NDK:
// 1. Bionic headers.
// 2. Platform API headers.
// 3. NDK stub shared libraries.
// 4. Bionic static libraries.
```

The file `ndk_sysroot.go` registers three module types and a singleton:

```go
// build/soong/cc/ndk_sysroot.go (lines 81-86)
func RegisterNdkModuleTypes(ctx android.RegistrationContext) {
    ctx.RegisterModuleType("ndk_headers", NdkHeadersFactory)
    ctx.RegisterModuleType("ndk_library", NdkLibraryFactory)
    ctx.RegisterModuleType("preprocessed_ndk_headers", preprocessedNdkHeadersFactory)
    ctx.RegisterParallelSingletonType("ndk", NdkSingleton)
}
```

The `NdkSingleton` walks every module in the tree, collecting headers, stub
libraries, and static libraries. It writes three timestamp files that stage the
sysroot at different levels of completeness:

- `ndk_headers.timestamp` -- depends only on headers; it is consumed inside
  Soong. It is an implicit dependency of the C-compatibility header check
  (`build/soong/cc/ndk_sysroot.go:141`). It is also an implicit dependency of
  every compile in a module with `sdk_version` set
  (`build/soong/cc/compiler.go:949`)
- `ndk_base.timestamp` -- depends on headers + stub shared libraries; this is
  the one the Make side pulls in, as an extra dependency of SDK-variant
  binaries (`build/make/core/binary.mk:215`)
- `ndk.timestamp` -- depends on the base + static libraries; it backs the
  phony `ndk` goal (`build/make/core/main.mk:1648`)

Building with `m ndk` triggers generation of all sysroot artifacts.

---

## 11.2 NDK API Surface

### 11.2.1 Overview of NDK Libraries

The NDK API surface is the union of every `ndk_library` module declared in AOSP.
These are the libraries that app developers can link against. Searching the tree
for `ndk_library {` reveals the complete list:

| Library | First API | Source location |
|---------|-----------|----------------|
| `libc` | 9 | `bionic/libc/Android.bp` |
| `libm` | 9 | `bionic/libm/Android.bp` |
| `libdl` | 9 | `bionic/libdl/Android.bp` |
| `libstdc++` | 9 | `bionic/libc/Android.bp` |
| `liblog` | 9 | `system/logging/liblog/Android.bp` |
| `libz` | 9 | `external/zlib/Android.bp` |
| `libandroid` | 9 | `frameworks/base/native/android/Android.bp` |
| `libEGL` | 9 | `frameworks/native/opengl/libs/Android.bp` |
| `libGLESv1_CM` | 9 | `frameworks/native/opengl/libs/Android.bp` |
| `libGLESv2` | 9 | `frameworks/native/opengl/libs/Android.bp` |
| `libGLESv3` | 18 | `frameworks/native/opengl/libs/Android.bp` |
| `libjnigraphics` | 9 | `frameworks/base/native/graphics/jni/Android.bp` |
| `libOpenSLES` | 9 | `frameworks/wilhelm/Android.bp` |
| `libOpenMAXAL` | 14 | `frameworks/wilhelm/Android.bp` |
| `libmediandk` | 21 | `frameworks/av/media/ndk/Android.bp` |
| `libcamera2ndk` | 24 | `frameworks/av/camera/ndk/Android.bp` |
| `libnativewindow` | 26 | `frameworks/native/libs/nativewindow/Android.bp` |
| `libaaudio` | 26 | `frameworks/av/media/libaaudio/Android.bp` |
| `libvulkan` | 24 | `frameworks/native/vulkan/libvulkan/Android.bp` |
| `libbinder_ndk` | 29 | `frameworks/native/libs/binder/ndk/Android.bp` |
| `libamidi` | 29 | `frameworks/base/media/native/midi/Android.bp` |
| `libsync` | 26 | `system/core/libsync/Android.bp` |
| `libneuralnetworks` | 27 | `packages/modules/NeuralNetworks/runtime/Android.bp` |
| `libicu` | 31 | `external/icu/libicu/Android.bp` |
| `libnativehelper` | 31 (`"S"`) | `system/extras/module_ndk_libs/libnativehelper/Android.bp` |
| `libopenxr` | 38 | `frameworks/native/libs/openxr/Android.bp` |

Each entry in this table corresponds to a Soong `ndk_library` block such as:

```
// frameworks/av/camera/ndk/Android.bp (lines 51-56)
ndk_library {
    name: "libcamera2ndk",
    symbol_file: "libcamera2ndk.map.txt",
    first_version: "24",
    unversioned_until: "current",
}
```

### 11.2.2 API Categories

The NDK APIs span a wide range of functionality. Here is a conceptual grouping:

```mermaid
graph TD
    NDK["NDK API Surface"]

    NDK --> BIONIC["Bionic<br/>libc, libm, libdl"]
    NDK --> GRAPHICS["Graphics<br/>libEGL, libGLESv2,<br/>libGLESv3, libvulkan"]
    NDK --> MEDIA["Media<br/>libmediandk, libaaudio,<br/>libOpenSLES, libOpenMAXAL"]
    NDK --> CAMERA["Camera<br/>libcamera2ndk"]
    NDK --> WINDOW["Windowing<br/>libnativewindow,<br/>libandroid"]
    NDK --> IPC["IPC<br/>libbinder_ndk"]
    NDK --> UTIL["Utility<br/>liblog, libz,<br/>libsync, libicu"]
    NDK --> ML["Machine Learning<br/>libneuralnetworks"]
    NDK --> XR["XR<br/>libopenxr"]

    style NDK fill:#333,color:white
    style BIONIC fill:#4a90d9,color:white
    style GRAPHICS fill:#7b68ee,color:white
    style MEDIA fill:#50c878,color:white
    style CAMERA fill:#ff8c00,color:white
    style WINDOW fill:#dc143c,color:white
    style IPC fill:#8b4513,color:white
    style UTIL fill:#666,color:white
    style ML fill:#9932cc,color:white
    style XR fill:#008080,color:white
```

### 11.2.3 Key NDK APIs

This section examines the most important NDK APIs that applications use.

#### AHardwareBuffer

`AHardwareBuffer` provides a cross-process handle to GPU-allocated memory.
Introduced in API 26 as part of `libnativewindow`, it allows sharing graphical
buffers between the CPU, GPU, camera, and video decoder without copying.

Key functions (from `libnativewindow`):

- `AHardwareBuffer_allocate()` -- allocate a buffer with specified format and
  usage flags
- `AHardwareBuffer_lock()` -- map the buffer for CPU access
- `AHardwareBuffer_sendHandleToUnixSocket()` -- share across processes
- `AHardwareBuffer_recvHandleFromUnixSocket()` -- receive from another process

#### ANativeWindow

`ANativeWindow` is the native side of `android.view.Surface`. It is the primary
interface for applications that render frames directly (OpenGL ES, Vulkan, or
software rendering). Available since API 9 through `libandroid`:

- `ANativeWindow_fromSurface()` -- convert a Java Surface to a native handle
- `ANativeWindow_setBuffersGeometry()` -- configure buffer dimensions
- `ANativeWindow_lock()` / `ANativeWindow_unlockAndPost()` -- software rendering

#### AAudio

AAudio (Android Audio) replaced OpenSL ES as the recommended low-latency audio
API starting with API 26. Defined in `libaaudio`:

- `AAudio_createStreamBuilder()` -- create a stream builder
- `AAudioStreamBuilder_setPerformanceMode()` -- request low latency
- `AAudioStream_requestStart()` / `AAudioStream_requestStop()` -- control
  playback

The NDK headers for AAudio are declared in:
```
// frameworks/av/media/libaaudio/Android.bp (lines 24-31)
ndk_headers {
    name: "libAAudio_headers",
    from: "include",
    to: "",
    srcs: ["include/aaudio/AAudio.h"],
    license: "include/aaudio/NOTICE",
}
```

#### ACamera

The Camera NDK, introduced at API 24 in `libcamera2ndk`, exposes the Camera2
API to native code. We will examine its implementation in detail in Section 16.5.6.

#### ASensor

The sensor API is part of `libandroid` and provides access to accelerometer,
gyroscope, and other hardware sensors:

- `ASensorManager_getInstance()` -- get the sensor manager
- `ASensorManager_getDefaultSensor()` -- get a specific sensor
- `ASensorEventQueue_enableSensor()` -- start receiving events

### 11.2.4 Native App Glue

The NDK includes a helper library called "native app glue" that simplifies
writing purely native applications. It is shipped as source code at:

```
prebuilts/ndk/current/sources/android/native_app_glue/
    android_native_app_glue.c
    android_native_app_glue.h
```

The glue library provides a threading model where the application runs its main
loop in a separate thread from the Activity's UI thread. The core data structure
is `struct android_app`:

```c
// prebuilts/ndk/current/sources/android/native_app_glue/
//     android_native_app_glue.h (lines 109-183)
struct android_app {
    void* userData;
    void (*onAppCmd)(struct android_app* app, int32_t cmd);
    int32_t (*onInputEvent)(struct android_app* app, AInputEvent* event);
    ANativeActivity* activity;
    AConfiguration* config;
    void* savedState;
    size_t savedStateSize;
    ALooper* looper;
    AInputQueue* inputQueue;
    ANativeWindow* window;
    ARect contentRect;
    int activityState;
    int destroyRequested;
    // ... private implementation fields
};
```

The app receives lifecycle events through command codes:

| Command | Meaning |
|---------|---------|
| `APP_CMD_INIT_WINDOW` | A new `ANativeWindow` is ready |
| `APP_CMD_TERM_WINDOW` | The window is being destroyed |
| `APP_CMD_GAINED_FOCUS` | The activity has gained input focus |
| `APP_CMD_LOST_FOCUS` | The activity has lost input focus |
| `APP_CMD_RESUME` | The activity has been resumed |
| `APP_CMD_PAUSE` | The activity has been paused |
| `APP_CMD_SAVE_STATE` | The app should save state |
| `APP_CMD_DESTROY` | The activity is being destroyed |

The application entry point is `android_main()` rather than `main()`:

```c
// prebuilts/ndk/current/sources/android/native_app_glue/
//     android_native_app_glue.h (line 346)
extern void android_main(struct android_app* app);
```

### 11.2.5 Symbol Map Files

Every NDK library is controlled by a `.map.txt` symbol file. This file is the
definitive specification of the library's API surface. Here is an excerpt from
the Camera NDK symbol file:

```
// frameworks/av/camera/ndk/libcamera2ndk.map.txt (excerpt)
LIBCAMERA2NDK {
  global:
    ACameraCaptureSession_abortCaptures;
    ACameraCaptureSession_capture;
    ACameraCaptureSession_captureV2; # introduced=33
    ACameraCaptureSession_logicalCamera_capture; # introduced=29
    ACameraCaptureSession_close;
    ACameraCaptureSession_getDevice;
    ACameraCaptureSession_setRepeatingRequest;
    ACameraCaptureSession_stopRepeating;
    ACameraCaptureSession_updateSharedOutput; # introduced=28
    ACameraDevice_close;
    ACameraDevice_createCaptureRequest;
    ACameraDevice_createCaptureRequest_withPhysicalIds; # introduced=29
    ACameraDevice_createCaptureSession;
    ACameraDevice_getId;
    ACameraManager_create;
    ACameraManager_delete;
    ACameraManager_deleteCameraIdList;
    ACameraManager_getCameraCharacteristics;
    ACameraManager_getCameraIdList;
    ACameraManager_openCamera;
    ACameraManager_registerAvailabilityCallback;
    ACameraManager_unregisterAvailabilityCallback;
    ACameraMetadata_copy;
    ACameraMetadata_free;
    ACameraMetadata_getAllTags;
    ACameraMetadata_getConstEntry;
    ACameraMetadata_getTagFromName; # introduced=35
    ACameraMetadata_isLogicalMultiCamera; # introduced=29
    ACameraMetadata_fromCameraMetadata; # introduced=30
    ACameraOutputTarget_create;
    ACameraOutputTarget_free;
    ACaptureRequest_addTarget;
    ACaptureRequest_copy; # introduced=28
    ACaptureRequest_free;
    ACaptureRequest_getAllTags;
    ACaptureRequest_getConstEntry;
    ACaptureRequest_setEntry_double;
    ACaptureRequest_setEntry_float;
    ACaptureRequest_setEntry_i32;
    ACaptureRequest_setEntry_i64;
    ACaptureRequest_setEntry_rational;
    ACaptureRequest_setEntry_u8;
    ACaptureSessionOutputContainer_add;
    ACaptureSessionOutputContainer_create;
    ACaptureSessionOutputContainer_free;
    ACaptureSessionOutputContainer_remove;
    ACaptureSessionOutput_create;
    ACaptureSessionOutput_free;
  local:
    *;
};
```

Key aspects of the symbol map format:

- **`global:`** -- symbols listed here are exported from the stub library
- **`local: *;`** -- all other symbols are hidden (this is the default catch-all)
- **`# introduced=N`** -- the symbol was added at API level N; the `ndkstubgen`
  tool excludes it from stubs for earlier API levels
- **`# systemapi`** -- the symbol is only available to system apps, not regular
  third-party apps
- Symbols without an `# introduced=` annotation are available from the
  library's `first_version` (e.g., API 24 for `libcamera2ndk`)

This format allows precise per-symbol API level tracking within a single file.
When `ndkstubgen` generates stubs for API 28, it includes all symbols that
were introduced at or before API 28. It excludes symbols introduced at API 29
or later.

### 11.2.6 Bionic NDK Headers

The bionic C library contributes the largest collection of NDK headers. In
`bionic/libc/Android.bp`, there are multiple `ndk_headers` modules:

```
// bionic/libc/Android.bp (lines 2365-2376)
ndk_headers {
    name: "common_libc",
    from: "include",
    to: "",
    srcs: ["include/**/*.h"],
    license: "NOTICE",
    skip_verification: true,
}
```

Additional header modules cover kernel UAPI headers (updated to Linux `v7.1` in
`bionic/libc/kernel/uapi/linux/version.h:9-10`), architecture-specific headers,
and more:

```
// bionic/libc/Android.bp (lines 2378-2396)
ndk_headers {
    name: "libc_uapi",
    from: "kernel/uapi",
    to: "",
    srcs: [
        "kernel/uapi/asm-generic/**/*.h",
        // ...
    ],
    license: "NOTICE",
    skip_verification: true,
}
```

These bionic headers form the foundation of the NDK sysroot and include:

- Standard C library headers (`stdio.h`, `stdlib.h`, `string.h`, etc.)
- POSIX headers (`pthread.h`, `unistd.h`, `sys/mman.h`, etc.)
- Linux kernel UAPI headers (`linux/*.h`, `asm/*.h`)
- Android-specific extensions (`android/log.h`, `android/dlext.h`)

### 11.2.7 CPU Features

The `cpufeatures` library allows native code to query CPU capabilities at
runtime. Located at:

```
prebuilts/ndk/current/sources/android/cpufeatures/
    cpu-features.c
    cpu-features.h
```

The primary API consists of two functions:

```c
// prebuilts/ndk/current/sources/android/cpufeatures/cpu-features.h (line 58)
extern AndroidCpuFamily android_getCpuFamily(void);

// cpu-features.h (line 65)
extern uint64_t android_getCpuFeatures(void);
```

The `android_getCpuFamily()` function returns one of:

- `ANDROID_CPU_FAMILY_ARM`
- `ANDROID_CPU_FAMILY_ARM64`
- `ANDROID_CPU_FAMILY_X86`
- `ANDROID_CPU_FAMILY_X86_64`

The `android_getCpuFeatures()` function returns a bitmask of CPU capabilities.
For ARM64, the flags include:

```c
// cpu-features.h (lines 246-254)
enum {
    ANDROID_CPU_ARM64_FEATURE_FP      = (1 << 0),
    ANDROID_CPU_ARM64_FEATURE_ASIMD   = (1 << 1),
    ANDROID_CPU_ARM64_FEATURE_AES     = (1 << 2),
    ANDROID_CPU_ARM64_FEATURE_PMULL   = (1 << 3),
    ANDROID_CPU_ARM64_FEATURE_SHA1    = (1 << 4),
    ANDROID_CPU_ARM64_FEATURE_SHA2    = (1 << 5),
    ANDROID_CPU_ARM64_FEATURE_CRC32   = (1 << 6),
};
```

For x86/x86_64 architectures:

```c
// cpu-features.h (lines 260-271)
enum {
    ANDROID_CPU_X86_FEATURE_SSSE3  = (1 << 0),
    ANDROID_CPU_X86_FEATURE_POPCNT = (1 << 1),
    ANDROID_CPU_X86_FEATURE_MOVBE  = (1 << 2),
    ANDROID_CPU_X86_FEATURE_SSE4_1 = (1 << 3),
    ANDROID_CPU_X86_FEATURE_SSE4_2 = (1 << 4),
    ANDROID_CPU_X86_FEATURE_AES_NI = (1 << 5),
    ANDROID_CPU_X86_FEATURE_AVX    = (1 << 6),
    ANDROID_CPU_X86_FEATURE_RDRAND = (1 << 7),
    ANDROID_CPU_X86_FEATURE_AVX2   = (1 << 8),
    ANDROID_CPU_X86_FEATURE_SHA_NI = (1 << 9),
};
```

This is invaluable for libraries that provide hand-optimized SIMD paths.
Applications can check feature flags at startup. Then they branch to the most
efficient code path for the current CPU.

---

## 11.3 NDK Build Integration

The NDK build integration in AOSP is handled by four key Go source files in
`build/soong/cc/`:

| File | Purpose |
|------|---------|
| `ndk_library.go` | Stub shared library generation |
| `ndk_headers.go` | Header installation into sysroot |
| `ndk_sysroot.go` | Sysroot assembly singleton |
| `ndk_abi.go` | ABI dump and diff monitoring |

### 11.3.1 The `ndk_library` Module Type

The `ndk_library` module type is the core build primitive for NDK stub
libraries. Each NDK library is declared as a pair: an `ndk_library` module that
generates stubs, and a `cc_library_shared` module that provides the real
implementation. The stub is what app developers link against; the real library
is what runs on the device.

The module type is implemented by `NdkLibraryFactory()` in
`build/soong/cc/ndk_library.go`:

```go
// build/soong/cc/ndk_library.go (lines 665-669)
func NdkLibraryFactory() android.Module {
    module := newStubLibrary()
    android.InitAndroidArchModule(module, android.DeviceSupported,
        android.MultilibBoth)
    return module
}
```

#### Properties

The `ndk_library` module type accepts these properties:

```go
// build/soong/cc/ndk_library.go (lines 93-129)
type libraryProperties struct {
    // Relative path to the symbol map.
    Symbol_file *string `android:"path"`

    // The first API level a library was available.
    First_version *string

    // The first API level that library should have the version script
    // applied.
    Unversioned_until *string

    // If true, allow all symbols in this library to be called in
    // native-only app processes (see Section 11.6.5). Should only be
    // used by libraries with no dependency on the Android Runtime;
    // otherwise use the `artless` tag in the symbol map per-symbol.
    Bypass_artless_denylist *bool

    // DO NOT USE THIS
    // NDK libraries should not export their headers.
    Export_header_libs []string
}
```

The `Bypass_artless_denylist` property is new in Android 17. It is tied to
the *artless* symbol tag added to the NDK toolchain in the same release.
"Artless" means "no Android Runtime" -- callable from a native-only
application process (one that never starts a JVM, the subject of
Section 11.6.5). By default every `ndk_library` also produces a denylist stub
that *blocks* the symbols incompatible with such a process. Setting
`bypass_artless_denylist: true` makes that denylist empty. This declares the whole
library safe for native-only use.

To opt in selectively instead, a `.map.txt`
file can tag individual symbols with `artless`. The default-deny posture
exists because most NDK entry points reach into the Android Runtime. A call to
those entry points from a JVM-less process would fail. Bionic, `liblog`, and
similarly runtime-free libraries are the ones marked artless. Section 11.8.2
returns to the denylist's build-system machinery.

The `symbol_file` property points to a `.map.txt` file that lists every exported
symbol and the API level at which it was introduced. This is the source of truth
for the NDK API surface. For example, `libcamera2ndk.map.txt` lists every
function in the Camera NDK and the API level at which it became available.

The `first_version` property specifies the earliest API level for which stubs
should be generated. The build system generates a separate stub library for
every finalized API level from `first_version` onward. It also generates one
extra unreleased level named "current" (called `FutureApiLevel` in Soong).

#### Stub Generation Process

```mermaid
sequenceDiagram
    participant BP as Android.bp
    participant SG as ndkstubgen tool
    participant CC as Clang compiler
    participant LD as Linker
    participant SR as NDK Sysroot

    BP->>SG: symbol_file (.map.txt) + API level
    SG->>SG: Parse symbol definitions
    SG-->>CC: Generated stub.c + stub.map
    CC->>LD: Compile stub.c to stub.o
    LD->>LD: Link with version script (stub.map)
    LD-->>SR: Install stub .so to sysroot/<triple>/<api>/
```

The stub generation begins in the `compile()` method of `stubDecorator`:

```go
// build/soong/cc/ndk_library.go (lines 491-524)
func (c *stubDecorator) compile(ctx ModuleContext, flags Flags,
        deps PathDeps) Objects {
    if !strings.HasSuffix(String(c.properties.Symbol_file), ".map.txt") {
        ctx.PropertyErrorf("symbol_file", "must end with .map.txt")
    }
    // ...
    symbolFile := String(c.properties.Symbol_file)
    nativeAbiResult := ParseNativeAbiDefinition(ctx, symbolFile,
        c.apiLevel, "")
    objs := CompileStubLibrary(ctx, flags, nativeAbiResult.StubSrc,
        ctx.getSharedFlags())
    c.versionScriptPath = nativeAbiResult.VersionScript
    // ...
}
```

The `ParseNativeAbiDefinition()` function invokes the `ndkstubgen` tool:

```go
// build/soong/cc/ndk_library.go (lines 275-303)
func ParseNativeAbiDefinition(ctx android.ModuleContext,
        symbolFile string, apiLevel android.ApiLevel,
        genstubFlags string) NdkApiOutputs {

    stubSrcPath := android.PathForModuleGen(ctx, "stub.c")
    versionScriptPath := android.PathForModuleGen(ctx, "stub.map")
    symbolFilePath := android.PathForModuleSrc(ctx, symbolFile)
    symbolListPath := android.PathForModuleGen(ctx,
        "abi_symbol_list.txt")
    apiLevelsJson := android.GetApiLevelsJson(ctx)
    ctx.Build(pctx, android.BuildParams{
        Rule:        genStubSrc,
        Description: "generate stubs " + symbolFilePath.Rel(),
        Outputs: []android.WritablePath{stubSrcPath,
            versionScriptPath, symbolListPath},
        Input:     symbolFilePath,
        Implicits: []android.Path{apiLevelsJson},
        Args: map[string]string{
            "arch":     ctx.Arch().ArchType.String(),
            "apiLevel": apiLevel.String(),
            "apiMap":   apiLevelsJson.String(),
            "flags":    genstubFlags,
        },
    })
    // ...
}
```

This invokes the `genStubSrc` rule:

```go
// build/soong/cc/ndk_library.go (lines 42-47)
genStubSrc = pctx.AndroidStaticRule("genStubSrc",
    blueprint.RuleParams{
        Command: "$ndkStubGenerator --arch $arch --api $apiLevel " +
            "--api-map $apiMap $flags $in $out",
        CommandDeps: []string{"$ndkStubGenerator"},
    }, "arch", "apiLevel", "apiMap", "flags")
```

The tool reads the `.map.txt` symbol file and produces:

1. A `stub.c` source file containing placeholder implementations of every
   exported function
2. A `stub.map` version script that controls which symbols are exported
3. An `abi_symbol_list.txt` enumerating all symbols for ABI monitoring

#### Stub Compilation Flags

Stub libraries are compiled with special flags that suppress warnings about
the placeholder implementations:

```go
// build/soong/cc/ndk_library.go (lines 237-249, comments elided)
var stubLibraryCompilerFlags = []string{
    "-Wno-incompatible-library-redeclaration",
    "-Wno-incomplete-setjmp-declaration",
    "-Wno-builtin-requires-header",
    "-Wno-invalid-noreturn",
    "-Wall",
    "-Werror",
    "-fno-unwind-tables",
}
```

The `-fno-unwind-tables` flag is notable: since stubs are never actually
executed, there is no need for unwinding information. This reduces the size of
the generated stubs.

#### Version Management

Each `ndk_library` produces stubs for every API level from `first_version` to
the current release:

```go
// build/soong/cc/ndk_library.go (lines 157-167)
func ndkLibraryVersions(ctx VersionedInterfaceContext,
        from android.ApiLevel) []string {
    versionStrs := []string{}
    for _, version := range ctx.Config().FinalApiLevels() {
        if version.GreaterThanOrEqualTo(from) {
            versionStrs = append(versionStrs, version.String())
        }
    }
    versionStrs = append(versionStrs,
        android.FutureApiLevel.String())
    return versionStrs
}
```

This means that `libcamera2ndk` with `first_version: "24"` generates stubs for
API 24, 25, 26, ..., and "current" (the string `FutureApiLevel` renders to).
Each versioned stub exports only
the symbols that were available at that API level.

#### Stub Installation

Stubs are installed into a versioned path within the sysroot:

```go
// build/soong/cc/ndk_library.go (lines 596-599)
func getVersionedLibraryInstallPath(ctx ModuleContext,
        apiLevel android.ApiLevel) android.OutputPath {
    return getUnversionedLibraryInstallPath(ctx).Join(ctx,
        apiLevel.String())
}
```

This produces paths like:
```
sysroot/usr/lib/aarch64-linux-android/24/libcamera2ndk.so
sysroot/usr/lib/aarch64-linux-android/26/libaaudio.so
sysroot/usr/lib/aarch64-linux-android/29/libbinder_ndk.so
```

### 11.3.2 The `ndk_headers` Module Type

The `ndk_headers` module type installs header files into the NDK sysroot. It is
implemented in `build/soong/cc/ndk_headers.go`.

#### Properties

```go
// build/soong/cc/ndk_headers.go (lines 42-73)
type headerProperties struct {
    // Base directory of the headers being installed.
    From *string

    // Install path within the sysroot relative to usr/include.
    To *string

    // List of headers to install. Glob compatible.
    Srcs []string `android:"path"`

    // Source paths that should be excluded.
    Exclude_srcs []string `android:"path"`

    // Path to the NOTICE file associated with the headers.
    License *string `android:"path"`

    // Set to true if the headers should skip verification.
    Skip_verification *bool
}
```

The `from` and `to` properties control how header paths are mapped from the
source tree into the sysroot. The comment in the source explains the mapping:

```
// ndk_headers {
//     name: "foo",
//     from: "include",
//     to: "",
//     srcs: ["include/foo/bar/baz.h"],
// }
//
// Will install $SYSROOT/usr/include/foo/bar/baz.h.
```

#### Header Verification

Every NDK header is verified to be self-contained and valid C. This happens in
the `NdkSingleton` in `ndk_sysroot.go`:

```go
// build/soong/cc/ndk_sysroot.go (lines 122-160)
func verifyNdkHeaderIsCCompatible(ctx android.SingletonContext,
        src android.Path, dest android.Path) android.Path {
    // ...
    ctx.Build(pctx, android.BuildParams{
        Rule:        verifyCCompat,
        Description: fmt.Sprintf("Verifying C compatibility of %s",
            src),
        Output:      output,
        Input:       dest,
        Implicits:   []android.Path{
            getNdkHeadersTimestampFile(ctx)},
        Args: map[string]string{
            "ccCmd": "${config.ClangBin}/clang",
            "flags": fmt.Sprintf(
                "-target aarch64-linux-android%d --sysroot %s",
                android.FutureApiLevel.FinalOrFutureInt(),
                getNdkSysrootBase(ctx).String(),
            ),
        },
    })
    return output
}
```

This compiles each header with `-fsyntax-only` to ensure it parses cleanly as
standalone C code. Headers that have been granted `skip_verification: true`
bypass this check -- but the comment in the property definition notes that this
should be extremely rare.

#### Preprocessed Headers

Some NDK headers require preprocessing before installation (e.g., architecture-
specific definitions). The `preprocessed_ndk_headers` module type handles this:

```go
// build/soong/cc/ndk_headers.go (lines 196-219)
type preprocessedHeadersProperties struct {
    // The preprocessor to run.
    Preprocessor *string

    // Source path to the files to be preprocessed.
    Srcs []string

    // Source paths that should be excluded from the srcs glob.
    Exclude_srcs []string

    // Install path within the sysroot relative to usr/include.
    To *string

    // Path to the NOTICE file.
    License *string

    // Set to true if the headers should skip verification.
    Skip_verification *bool
}
```

### 11.3.3 ABI Monitoring

NDK ABI stability is not just a policy -- it is enforced by automated
monitoring in the build system. The implementation lives in
`build/soong/cc/ndk_abi.go`.

#### ABI Dump Generation

The system uses STG (Symbol/Type Graph), a tool that extracts ABI information
from ELF binaries using DWARF debug information:

```go
// build/soong/cc/ndk_library.go (lines 55-58)
stg = pctx.AndroidStaticRule("stg",
    blueprint.RuleParams{
        Command2: blueprint.NewCommand(stgTool,
            " -S :$symbolList --file-filter :$headersList --elf $in -o $out"),
    }, "symbolList", "headersList")
```

The `headersList` is critical: it tells STG to only monitor types that are
defined in NDK public headers. Types from internal headers are excluded from
monitoring. This prevents false positives from internal implementation details
leaking through DWARF.

The header filtering logic is in `ndk_sysroot.go`:

```go
// build/soong/cc/ndk_sysroot.go (lines 187-196)
func writeNdkAbiSrcFilter(ctx android.BuilderContext,
        headerSrcPaths android.Paths,
        outputFile android.WritablePath) {
    var filterBuilder strings.Builder
    filterBuilder.WriteString("[decl_file_allowlist]\n")
    for _, headerSrcPath := range headerSrcPaths {
        filterBuilder.WriteString(headerSrcPath.String())
        filterBuilder.WriteString("\n")
    }
    android.WriteFileRule(ctx, outputFile, filterBuilder.String())
}
```

#### ABI Diff Detection

When an ABI dump exists for a given API level, the build compares it against
the prebuilt reference dump stored in `prebuilts/abi-dumps/ndk/`:

```go
// build/soong/cc/ndk_library.go (lines 60-67)
stgdiff = pctx.AndroidStaticRule("stgdiff",
    blueprint.RuleParams{
        Command2: blueprint.NewCommand(stgdiffTool,
            " $args --stg $in -o $out || (", android.Cat, " $out && ",
            android.Echo, " 'Run $$ANDROID_BUILD_TOP/development/tools/ndk/" +
            "update_ndk_abi.sh to update the ABI dumps.' && false)"),
    }, "args")
```

If `stgdiff` detects an ABI change, the build fails with an error message
telling the developer to run `update_ndk_abi.sh`. This is an intentional
friction point: breaking NDK ABI is a serious matter that requires explicit
acknowledgment.

The diff logic checks two things:

1. **Current API level**: the built ABI must match the prebuilt dump for this
   level exactly. Any change is an error.
2. **Next API level**: the ABI must be a superset of the current level. New
   additions are allowed, but removals or modifications are not.

```go
// build/soong/cc/ndk_library.go (lines 414-488)
func (this *stubDecorator) diffAbi(ctx ModuleContext) {
    // Catch any ABI changes compared to the checked-in definition
    // ...
    ctx.Build(pctx, android.BuildParams{
        Rule: stgdiff,
        // ...
        Args: map[string]string{
            "args": "--format=small",
        },
    })
    // Also ensure the next API level is compatible
    // ...
    ctx.Build(pctx, android.BuildParams{
        Rule: stgdiff,
        // ...
        Args: map[string]string{
            "args": "--format=small --ignore=interface_addition",
        },
    })
}
```

The `--ignore=interface_addition` flag is key: it allows new symbols to appear
in the next API level but flags any removal or signature change.

#### ABI Monitoring Flow

```mermaid
graph TD
    SRC["Implementation .so<br/>(from real cc_library_shared)"] --> STG["STG Tool<br/>Extract ABI from DWARF"]
    HDR["NDK Header List<br/>(ndk_abi_headers.txt)"] --> STG
    SYM["Symbol List<br/>(abi_symbol_list.txt)"] --> STG
    STG --> DUMP["ABI Dump<br/>(abi.stg)"]
    PREBUILT["Prebuilt ABI Dump<br/>(prebuilts/abi-dumps/ndk/)"] --> DIFF["stgdiff Tool"]
    DUMP --> DIFF
    DIFF -->|Match| PASS["Build passes"]
    DIFF -->|Mismatch| FAIL["Build FAILS<br/>Run update_ndk_abi.sh"]

    style FAIL fill:#dc143c,color:white
    style PASS fill:#50c878,color:white
```

#### Bionic Exception

Interestingly, bionic libraries are currently exempted from ABI monitoring:

```go
// build/soong/cc/ndk_library.go (lines 353-368)
func (this *stubDecorator) canDumpAbi(ctx ModuleContext) bool {
    if runtime.GOOS == "darwin" {
        return false
    }
    if strings.HasPrefix(ctx.ModuleDir(), "bionic/") {
        // Bionic has enough uncommon implementation details like
        // ifuncs and asm code that the ABI tracking here has a ton
        // of false positives. That's causing pretty extreme friction
        // for development there, so disabling it until the workflow
        // can be improved.
        //
        // http://b/358653811
        return false
    }
    return ctx.Config().ReleaseNdkAbiMonitored()
}
```

This is a pragmatic concession: bionic's use of ifuncs (indirect functions for
runtime dispatch) and hand-written assembly generates DWARF information that
confuses the STG tool. Bionic ABI stability is maintained through other means
(CTS tests, manual review).

### 11.3.4 The NDK Known Libraries Registry

Every `ndk_library` module registers itself in a global list of known NDK
libraries:

```go
// build/soong/cc/ndk_library.go (lines 207-235)
func getNDKKnownLibs(config android.Config) *[]string {
    return config.Once(ndkKnownLibsKey, func() interface{} {
        return &[]string{}
    }).(*[]string)
}

func ndkLibsMutator(ctx android.BottomUpMutatorContext) {
    if ctx.ModuleType() == "ndk_headers" {
        ctx.AppendMandatoryAnalysisTargets([]string{ctx.ModuleName()})
        return
    }
    if !strings.HasSuffix(ctx.ModuleName(), ndkLibrarySuffix) {
        return
    }
    name := ctx.Module().BaseModuleName()
    // ...
    ndkKnownLibsLock.Lock()
    defer ndkKnownLibsLock.Unlock()
    ndkKnownLibs := getNDKKnownLibs(ctx.Config())
    for _, lib := range *ndkKnownLibs {
        if lib == name {
            return
        }
    }
    *ndkKnownLibs = append(*ndkKnownLibs, name)
}
```

This list is used by the build system to validate that SDK-built modules only
link against approved NDK libraries. A mutex (`ndkKnownLibsLock`) protects the
list because `ndkLibsMutator()` runs during parallel mutator execution.

### 11.3.5 End-to-End: How an NDK Library Is Built

Let us trace the complete lifecycle of `libcamera2ndk` from declaration to
sysroot installation:

```mermaid
sequenceDiagram
    participant BP as frameworks/av/camera/ndk/Android.bp
    participant SOONG as Soong Build System
    participant STUBGEN as ndkstubgen
    participant CLANG as Clang
    participant SYSROOT as NDK Sysroot
    participant STG as STG Tool
    participant ABI as prebuilts/abi-dumps/

    BP->>SOONG: ndk_library "libcamera2ndk"<br/>first_version: "24"
    SOONG->>SOONG: Generate versions [24, 25, ..., current]
    loop For each API level
        SOONG->>STUBGEN: libcamera2ndk.map.txt + api level
        STUBGEN-->>SOONG: stub.c + stub.map + symbol_list.txt
        SOONG->>CLANG: Compile stub.c with stub flags
        CLANG-->>SOONG: stub.o
        SOONG->>CLANG: Link with version script
        CLANG-->>SYSROOT: sysroot/usr/lib/<triple>/<api>/libcamera2ndk.so
    end

    Note over BP: Also: ndk_headers "libcamera2ndk_headers"
    BP->>SYSROOT: Copy include/camera/*.h to<br/>sysroot/usr/include/camera/

    SOONG->>STG: Real libcamera2ndk.so + header list
    STG-->>ABI: Compare ABI dump
    ABI-->>SOONG: Pass / Fail
```

---

## 11.4 LL-NDK -- Low-Level NDK

### 11.4.1 What Is LL-NDK?

LL-NDK (Low-Level NDK) is a subset of system libraries that are available to
**both** NDK applications **and** vendor/product native code. While regular NDK
libraries are only accessible to apps running in the app linker namespace,
LL-NDK libraries are visible across namespace boundaries.

The canonical LL-NDK libraries are the fundamental system libraries that
everything depends on:

| Library | Purpose |
|---------|---------|
| `libc.so` | C standard library (bionic) |
| `libm.so` | Math library |
| `libdl.so` | Dynamic linker interface |
| `liblog.so` | Android logging |
| `libvndksupport.so` | Vendor namespace support |
| `libnativewindow.so` | Window/buffer management |
| `libsync.so` | Fence synchronization |
| `libvulkan.so` | Vulkan graphics API |
| `libEGL.so` | EGL interface |
| `libGLESv1_CM.so` | OpenGL ES 1.x |
| `libGLESv2.so` | OpenGL ES 2.0+ |
| `libGLESv3.so` | OpenGL ES 3.x |
| `libmediandk.so` | Media framework |
| `libbinder_ndk.so` | Binder NDK interface |

### 11.4.2 LLNDK Declaration in Soong

A library declares itself as LL-NDK by including an `llndk` block within its
`cc_library` or `cc_library_shared` definition. For example, `libnativewindow`:

```
// frameworks/native/libs/nativewindow/Android.bp (lines 76-86)
cc_library {
    name: "libnativewindow",
    llndk: {
        symbol_file: "libnativewindow.map.txt",
        unversioned: true,
        override_export_include_dirs: [
            "include",
        ],
        export_llndk_headers: [
```

And `libbinder_ndk`:

```
// frameworks/native/libs/binder/ndk/Android.bp (lines 77-85)
cc_library {
    name: "libbinder_ndk",
    // ...
    llndk: {
        symbol_file: "libbinder_ndk.map.txt",
    },
```

Similarly, `libmediandk`:

```
// frameworks/av/media/ndk/Android.bp (lines 88-92)
cc_library_shared {
    name: "libmediandk",
    llndk: {
        symbol_file: "libmediandk.map.txt",
    },
```

### 11.4.3 LLNDK Properties

The LL-NDK property structure is defined in
`build/soong/cc/llndk_library.go`:

```go
// build/soong/cc/llndk_library.go (lines 36-69)
type LlndkLibraryProperties struct {
    // Relative path to the symbol map.
    Symbol_file *string `android:"path,arch_variant"`

    // Whether to export headers as -isystem instead of -I.
    Export_headers_as_system *bool

    // Whether the system library uses symbol versions.
    Unversioned *bool

    // List of llndk headers to re-export.
    Export_llndk_headers []string

    // Override export include dirs for the LLNDK variant.
    Override_export_include_dirs []string

    // Whether this module can be directly depended upon by
    // vendor/product libraries.
    Private *bool

    // If true, provide headers to other LLNDK modules.
    Llndk_headers *bool

    // Marks this module as having been distributed through an apex.
    Moved_to_apex *bool
}
```

The `Private` property is noteworthy: when set to `true`, the library is
accessible to other VNDK libraries but not directly to vendor code. This allows
the platform to use a library as an internal implementation detail of the VNDK
without exposing it to all vendor modules.

### 11.4.4 LLNDK Mutator

The `llndkMutator` in `llndk_library.go` marks modules as LL-NDK during the
build:

```go
// build/soong/cc/llndk_library.go (lines 297-322)
func llndkMutator(mctx android.BottomUpMutatorContext) {
    m, ok := mctx.Module().(VersionedLinkableInterface)
    if !ok {
        return
    }
    if shouldSkipLlndkMutator(mctx, m) {
        return
    }

    isLib := m.CcLibraryInterface()
    isPrebuiltLib := m.IsPrebuilt()
    if m.HasLlndkStubs() {
        if m.InVendorOrProduct() && isLib {
            m.SetVendorIsLlndk()
        }
        if m.InVendorOrProduct() && isPrebuiltLib {
            m.SetVendorIsLlndk()
        }
    }
    // ...
}
```

The mutator skips modules that are disabled, not device targets, or NativeBridge
targets:

```go
// build/soong/cc/llndk_library.go (lines 325-336)
func shouldSkipLlndkMutator(mctx android.BottomUpMutatorContext,
        m VersionedLinkableInterface) bool {
    if !m.Enabled(mctx) {
        return true
    }
    if !m.Device() {
        return true
    }
    if m.Target().NativeBridge == android.NativeBridgeEnabled {
        return true
    }
    return false
}
```

### 11.4.5 LLNDK Libraries List Generation

The `llndk_libraries_txt` module generates a text file listing all
LL-NDK libraries. This file is used by Make and by the linker configuration
generator. The module type is registered alongside a companion singleton
(`llndkLibrariesTxtSingletonFactory`) that validates the library names:

```go
// build/soong/cc/llndk_library.go (lines 138-147)
// llndk_libraries_txt is a singleton module whose content is a list
// of LLNDK libraries generated by Soong but can be referenced by
// other modules.
func llndkLibrariesTxtModuleFactory() android.Module {
    m := &llndkLibrariesTxtModule{}
    m.AddProperties(&m.properties)
    android.InitAndroidArchModule(m, android.DeviceSupported,
        android.MultilibFirst)
    return m
}
```

`AndroidMkEntries()` exports the Make variable `ALL_MODULES.<name>.LLNDK_LIBRARIES`
with the collected module names:

```go
// build/soong/cc/llndk_library.go (lines 279-283)
ExtraFooters: []android.AndroidMkExtraFootersFunc{
    func(w io.Writer, name, prefix, moduleDir string) {
        fmt.Fprintf(w, "ALL_MODULES.%s.LLNDK_LIBRARIES := %s\n",
            txt.Name(), strings.Join(txt.moduleNames, " "))
    },
},
```

### 11.4.6 LL-NDK vs NDK: Architecture Comparison

```mermaid
graph TD
    subgraph "Application Process"
        APP["App .so"] --> NDKLIB["NDK Libraries<br/>(stub at build time,<br/>real at runtime)"]
        APP --> LLNDKLIB1["LL-NDK Libraries<br/>(libc, liblog, ...)"]
    end

    subgraph "Vendor Process"
        VEN["Vendor .so"] --> LLNDKLIB2["LL-NDK Libraries<br/>(same libc, liblog, ...)"]
        VEN --> VNDKLIB["VNDK Libraries"]
    end

    subgraph "System Partition"
        LLNDKLIB1 --> REAL["Real system .so files<br/>/system/lib64/"]
        LLNDKLIB2 --> REAL
    end

    style APP fill:#4a90d9,color:white
    style VEN fill:#ff8c00,color:white
    style LLNDKLIB1 fill:#50c878,color:white
    style LLNDKLIB2 fill:#50c878,color:white
    style VNDKLIB fill:#9932cc,color:white
```

The key difference: LL-NDK libraries live on the system partition but are
accessible to code on the vendor partition. Regular NDK libraries like
`libcamera2ndk` are only available in the app linker namespace. LL-NDK
libraries form the minimal shared ABI between system and vendor partitions.

### 11.4.7 Moved-to-Apex LLNDK Libraries

Some LL-NDK libraries have been moved into APEX modules. The
`movedToApexLlndkLibraries` singleton tracks these:

```go
// build/soong/cc/llndk_library.go (lines 84-105)
func (s *movedToApexLlndkLibraries) GenerateBuildActions(
        ctx android.SingletonContext) {
    movedToApexLlndkLibrariesMap := make(map[string]bool)
    ctx.VisitAllModuleProxies(func(module android.ModuleProxy) {
        if library, ok := android.OtherModuleProvider(ctx, module,
                LinkableInfoProvider); ok {
            if library.HasLLNDKStubs &&
                    library.IsLLNDKMovedToApex {
                movedToApexLlndkLibrariesMap[
                    library.ImplementationModuleName] = true
            }
        }
    })
    // ...
}
```

This generates the `LLNDK_MOVED_TO_APEX_LIBRARIES` Make variable, which the
linker configuration generator uses to set up namespace fallback paths to
APEX directories.

---

## 11.5 VNDK -- Vendor NDK

### 11.5.1 The Vendor Stability Problem

Before Android 8.0 (Oreo), vendors could link against any library on the system
partition. This created a fragile coupling. When Google updated system libraries
in a platform release, vendor code often broke. The reason is that it depended on
internal symbols that changed. This forced a painful "big-bang" integration cycle for
every Android release.

The VNDK (Vendor Native Development Kit) was introduced in Android 8.0 to solve
this problem. It defines a set of system libraries that vendor code is
**permitted** to use. The guarantee is that these libraries maintain ABI
compatibility across platform updates.

A note on currency before we begin: the VNDK has been deprecated since
Android 14. Section 11.5.9 gives the details. The Android 17 platform no longer
classifies any of its own libraries as VNDK. This section explains the VNDK as
it was designed. The mechanism is still in Soong because shipping devices
carry frozen VNDK snapshots. The section then closes by mapping that design onto
the current state.

### 11.5.2 VNDK Architecture

```mermaid
graph TD
    subgraph "System Partition (/system)"
        SYSLIBS["System-only Libraries<br/>(libgui, libui, libsurfaceflinger, ...)"]
        LLNDK["LL-NDK Libraries<br/>(libc, libm, libdl, liblog, ...)"]
        VNDK_CORE["VNDK-Core Libraries<br/>(libbinder, libcamera_metadata,<br/>libcrypto, ...)"]
        VNDK_SP["VNDK-SP Libraries<br/>(Same-Process HALs:<br/>libcutils, libutils, libbase,<br/>libhardware, libc++, ...)"]
    end

    subgraph "Vendor Partition (/vendor)"
        VENDOR["Vendor Libraries<br/>& HAL Implementations"]
    end

    VENDOR -->|Allowed| LLNDK
    VENDOR -->|Allowed| VNDK_CORE
    VENDOR -->|Allowed| VNDK_SP
    VENDOR -.->|BLOCKED| SYSLIBS

    style SYSLIBS fill:#dc143c,color:white
    style LLNDK fill:#50c878,color:white
    style VNDK_CORE fill:#4a90d9,color:white
    style VNDK_SP fill:#7b68ee,color:white
    style VENDOR fill:#ff8c00,color:white
```

The VNDK is divided into several categories:

| Category | Description | Example |
|----------|-------------|---------|
| VNDK-Core | Standard VNDK libraries | `libbinder`, `libcamera_metadata`, `libcrypto`, `libjpeg` |
| VNDK-SP | Same-Process VNDK libraries (can be loaded into vendor processes alongside vendor libs) | `libcutils`, `libutils`, `libbase`, `libhardware`, `libc++`, `libhidlbase` |
| VNDK-Private | VNDK libraries not directly usable by vendor code | Internal dependencies of VNDK |
| LL-NDK | Lowest-level NDK (cross-partition) | `libc`, `libm`, `liblog` |

### 11.5.3 VNDK Declaration in Soong

A library declares itself as VNDK by including a `vndk` block. The properties
are defined in `build/soong/cc/vndk.go`:

```go
// build/soong/cc/vndk.go (lines 45-77)
type VndkProperties struct {
    Vndk struct {
        // declared as a VNDK or VNDK-SP module.
        Enabled *bool

        // declared as a VNDK-SP module, which is a subset of VNDK.
        // All these modules are allowed to link to VNDK-SP or LL-NDK
        // modules only.
        Support_system_process *bool

        // declared as a VNDK-private module.
        // Only available to other VNDK modules, not to vendor code.
        Private *bool

        // Extending another module
        Extends *string
    }
}
```

A typical VNDK declaration looks like:

```
cc_library_shared {
    name: "libbinder",
    vendor_available: true,
    vndk: {
        enabled: true,
    },
    // ...
}
```

For VNDK-SP (Same-Process) libraries, such as `libcutils`:

```
cc_library_shared {
    name: "libcutils",
    vendor_available: true,
    vndk: {
        enabled: true,
        support_system_process: true,
    },
    // ...
}
```

### 11.5.4 VNDK Link-Type Checking

The build system enforces VNDK dependency rules at build time. The linking
constraints are:

| Module type | Can link to |
|-------------|------------|
| **Vendor** | LL-NDK, VNDK-Core, VNDK-SP, other vendor libs |
| **VNDK-Core** | LL-NDK, VNDK-Core, VNDK-SP |
| **VNDK-SP** | LL-NDK, VNDK-SP only |
| **System** | Any system library |

These rules create a strict hierarchy:

```mermaid
graph BT
    LLNDK_LAYER["LL-NDK<br/>(libc, libm, liblog, ...)"]
    VNDKSP_LAYER["VNDK-SP<br/>(libcutils, libutils,<br/>libc++, libhardware, ...)"]
    VNDKCORE_LAYER["VNDK-Core<br/>(libbinder, libcrypto, ...)"]
    VENDOR_LAYER["Vendor Libraries"]

    VENDOR_LAYER --> VNDKCORE_LAYER
    VENDOR_LAYER --> VNDKSP_LAYER
    VENDOR_LAYER --> LLNDK_LAYER
    VNDKCORE_LAYER --> VNDKSP_LAYER
    VNDKCORE_LAYER --> LLNDK_LAYER
    VNDKSP_LAYER --> LLNDK_LAYER

    style LLNDK_LAYER fill:#50c878,color:white
    style VNDKSP_LAYER fill:#7b68ee,color:white
    style VNDKCORE_LAYER fill:#4a90d9,color:white
    style VENDOR_LAYER fill:#ff8c00,color:white
```

If a VNDK-SP library attempts to link against a VNDK-Core library, the build
fails with a link-type error. This strict hierarchy prevents the circular
dependency problems that plagued pre-Oreo Android.

### 11.5.5 VNDK Library List Files

The build system generates several text files that enumerate the VNDK:

```go
// build/soong/cc/vndk.go (lines 23-29)
const (
    llndkLibrariesTxt       = "llndk.libraries.txt"
    vndkCoreLibrariesTxt    = "vndkcore.libraries.txt"
    vndkSpLibrariesTxt      = "vndksp.libraries.txt"
    vndkPrivateLibrariesTxt = "vndkprivate.libraries.txt"
    vndkProductLibrariesTxt = "vndkproduct.libraries.txt"
)
```

Each file is versioned:

```go
// build/soong/cc/vndk.go (lines 78-83)
func insertVndkVersion(filename string, vndkVersion string) string {
    if index := strings.LastIndex(filename, "."); index != -1 {
        return filename[:index] + "." + vndkVersion +
            filename[index:]
    }
    return filename
}
```

So for VNDK version 34, the file names become `vndkcore.libraries.34.txt`,
`vndksp.libraries.34.txt`, etc.

### 11.5.6 VNDK Prebuilt Snapshots

When Google releases a new platform version, it also ships a VNDK snapshot --
a set of prebuilt VNDK libraries for the previous version. This allows vendors
to use an older platform's VNDK without rebuilding. The `vndk_prebuilt_shared`
module type handles this:

```go
// build/soong/cc/vndk_prebuilt.go (lines 51-73)
type vndkPrebuiltProperties struct {
    VndkProperties

    // VNDK snapshot version.
    Version *string

    // Target arch name of the snapshot.
    Target_arch *string

    // If the prebuilt snapshot lib is built with 32-bit binder.
    Binder32bit *bool

    // Prebuilt files for each arch.
    Srcs []string `android:"arch_variant"`

    // Flags for linking.
    Export_flags []string `android:"arch_variant"`

    // Check the prebuilt ELF files.
    Check_elf_files *bool `android:"arch_variant"`
}
```

A VNDK prebuilt declaration:

```
// Example from build/soong/cc/vndk_prebuilt.go comments
vndk_prebuilt_shared {
    name: "libfoo",
    version: "27",
    target_arch: "arm64",
    vendor_available: true,
    product_available: true,
    vndk: {
        enabled: true,
    },
    export_include_dirs: [
        "include/external/libfoo/vndk_include"
    ],
    arch: {
        arm64: {
            srcs: ["arm/lib64/libfoo.so"],
        },
        arm: {
            srcs: ["arm/lib/libfoo.so"],
        },
    },
}
```

The prebuilt module matches against the device configuration:

```go
// build/soong/cc/vndk_prebuilt.go (lines 196-208)
func (p *vndkPrebuiltLibraryDecorator) MatchesWithDevice(
        config android.DeviceConfig) bool {
    arches := config.Arches()
    if len(arches) == 0 ||
            arches[0].ArchType.String() != p.arch() {
        return false
    }
    if config.BinderBitness() != p.binderBit() {
        return false
    }
    if len(p.properties.Srcs) == 0 {
        return false
    }
    return true
}
```

### 11.5.7 Linker Namespace Isolation

The VNDK's stability guarantee is enforced at runtime through the dynamic
linker's namespace isolation. The configuration is generated by the
`linkerconfig` tool located at `system/linkerconfig/`.

The static `ld.config.txt` at `system/core/rootdir/etc/ld.config.txt` now
contains only a redirect:

```
# This file is no longer in use.
# Please update linker configuration generator instead.
# You can find the code from /system/linkerconfig
```

The generated configuration (visible in test golden files at
`system/linkerconfig/testdata/golden_output/vendor_with_vndk/ld.config.txt`)
shows the namespace architecture:

For the **vendor** section:

```
[vendor]
additional.namespaces = ...,system,vndk
namespace.default.isolated = true
namespace.default.search.paths = /odm/${LIB}
namespace.default.search.paths += /vendor/${LIB}
namespace.default.search.paths += /vendor/${LIB}/hw
namespace.default.search.paths += /vendor/${LIB}/egl
```

Vendor code in the `default` namespace can only load libraries from
`/odm/${LIB}` and `/vendor/${LIB}`. To access system libraries, it must go
through explicit links to other namespaces:

```
namespace.default.links = rs,system,vndk,...
namespace.default.link.system.shared_libs = libc.so:libm.so:libdl.so:
    liblog.so:libbinder_ndk.so:libmediandk.so:libnativewindow.so:
    libvulkan.so:libEGL.so:libGLESv1_CM.so:libGLESv2.so:libGLESv3.so:
    libsync.so:libvndksupport.so:...
namespace.default.link.vndk.shared_libs = libcutils.so:libutils.so:
    libbase.so:libhidlbase.so:libc++.so:...
```

The `link.system.shared_libs` list corresponds to LL-NDK libraries.
The `link.vndk.shared_libs` list corresponds to VNDK libraries.

```mermaid
graph TD
    subgraph "Vendor Process Namespaces"
        DEF["default namespace<br/>/vendor/lib64/<br/>/odm/lib64/"]
        SYS["system namespace<br/>/system/lib64/"]
        VNDK_NS["vndk namespace<br/>/apex/com.android.vndk.v*/lib64/"]
    end

    DEF -->|"LL-NDK libs<br/>(libc, liblog, ...)"| SYS
    DEF -->|"VNDK libs<br/>(libcutils, ...)"| VNDK_NS

    DEF -.->|"BLOCKED:<br/>libgui, libui,<br/>other internal libs"| SYS

    style DEF fill:#ff8c00,color:white
    style SYS fill:#4a90d9,color:white
    style VNDK_NS fill:#9932cc,color:white
```

### 11.5.8 VNDK-SP: Same-Process Libraries

VNDK-SP (Same-Process) libraries are a special subset that can be loaded into
the same process as vendor code without going through an IPC boundary. This is
necessary for HALs that are loaded as shared libraries directly into system
processes (e.g., the graphics HAL loaded into SurfaceFlinger).

The key constraint on VNDK-SP is tighter than regular VNDK: VNDK-SP libraries
can only depend on other VNDK-SP libraries or LL-NDK libraries. This prevents
circular dependencies between system and vendor code loaded in the same process.

### 11.5.9 VNDK Deprecation: the State in Android 17

Starting with Android 14, Google began retiring the VNDK, and by Android 17 the
retirement is effectively complete for *new* platform code. The Vendor API
Level (`RELEASE_BOARD_API_LEVEL`, configured under
`build/release/flag_values/`) replaces the VNDK version as the
system/vendor compatibility knob. Vendor code links directly against
system libraries. The linker config generator provides namespace isolation,
and there is no dedicated VNDK directory.

The clearest evidence is in the tree itself. In the Android 17 source there is
**no `vndk: {}` block left in any `frameworks/`, `system/`, or `hardware/`
module**. Libraries like `libcutils` and `libutils` that the earlier sections
of this chapter listed as VNDK-SP no longer carry the `vndk:` property at
all. They are plain `cc_library` modules with `vendor_available: true` where
vendor access is still needed.

The VNDK only survives as **frozen prebuilt
snapshots** under `prebuilts/vndk/` (`v31` through `v34`). These snapshots let
an older vendor image built against, say, VNDK 34 still run on a newer system
image. There is no `v35`, `v36`, or `v37` snapshot, because the platform no
longer produces a new VNDK each release.

The Soong machinery described in this section is `vndk.go`, the
`vndk_prebuilt_shared` module type, and the `vndkcore.libraries.<ver>.txt` family
of files. It therefore remains in `build/soong/cc/` to *consume* those frozen
snapshots, not to mint new ones. Read this section as the history and the
backward-compatibility mechanism. It does not describe how libraries are
classified in a fresh Android 17 build. For current builds, the LL-NDK layer of
Section 11.4 is the live system/vendor ABI boundary.

---

## 11.6 NDK Framework Bindings

The NDK does not merely expose low-level system functions. It also provides C
bindings to major Android framework services: Camera, Media, and Binder. These
bindings follow a consistent architecture: a C API layer that wraps internal
C++ framework objects, with strict symbol visibility control.

### 11.6.1 Camera NDK (`libcamera2ndk`)

The Camera NDK is located at `frameworks/av/camera/ndk/`. It exposes the
Camera2 API -- the same camera pipeline used by the Java
`android.hardware.camera2` package -- through C functions.

#### Source Structure

```
frameworks/av/camera/ndk/
    Android.bp                      # Build rules
    NdkCameraCaptureSession.cpp     # Capture session API
    NdkCameraDevice.cpp             # Device open/close/create request
    NdkCameraManager.cpp            # Camera enumeration and callbacks
    NdkCameraMetadata.cpp           # Metadata (settings, results)
    NdkCaptureRequest.cpp           # Capture request construction
    impl/                           # Internal implementation
        ACameraCaptureSession.cpp
        ACameraDevice.cpp
        ACameraManager.cpp
        ACameraMetadata.cpp
    ndk_vendor/                     # Vendor variant (uses AIDL HAL)
        impl/
            ACameraDevice.cpp
            ACameraManager.cpp
            utils.cpp
    include/camera/                 # Public NDK headers
        NdkCameraCaptureSession.h
        NdkCameraDevice.h
        NdkCameraError.h
        NdkCameraManager.h
        NdkCameraMetadata.h
        NdkCameraMetadataTags.h
        NdkCameraWindowType.h
        NdkCaptureRequest.h
    libcamera2ndk.map.txt           # Symbol export map
```

#### NDK and Header Declarations

The Camera NDK declares both its stub library and its headers in the same
`Android.bp`:

```
// frameworks/av/camera/ndk/Android.bp (lines 51-64)
ndk_library {
    name: "libcamera2ndk",
    symbol_file: "libcamera2ndk.map.txt",
    first_version: "24",
    unversioned_until: "current",
}

ndk_headers {
    name: "libcamera2ndk_headers",
    from: "include/camera",
    to: "camera",
    srcs: ["include/camera/**/*.h"],
    license: "NOTICE",
}
```

#### Implementation Pattern

The Camera NDK functions follow a consistent pattern: a thin C wrapper that
delegates to an internal C++ implementation. Here is `ACameraManager_create()`:

```cpp
// frameworks/av/camera/ndk/NdkCameraManager.cpp (lines 37-42)
EXPORT
ACameraManager* ACameraManager_create() {
    ATRACE_CALL();
    return new ACameraManager();
}
```

And `ACameraDevice_close()`:

```cpp
// frameworks/av/camera/ndk/NdkCameraDevice.cpp (lines 30-40)
EXPORT
camera_status_t ACameraDevice_close(ACameraDevice* device) {
    ATRACE_CALL();
    if (device == nullptr) {
        ALOGE("%s: invalid argument! device is null",
              __FUNCTION__);
        return ACAMERA_ERROR_INVALID_PARAMETER;
    }
    delete device;
    return ACAMERA_OK;
}
```

The `EXPORT` macro is defined as `__attribute__((visibility("default")))`, and
the library is compiled with `-fvisibility=hidden`. This ensures that only
functions explicitly marked with `EXPORT` appear in the shared library's dynamic
symbol table:

```
// frameworks/av/camera/ndk/Android.bp (lines 102-105)
cflags: [
    "-DEXPORT=__attribute__((visibility(\"default\")))",
    "-fvisibility=hidden",
],
```

#### Vendor vs Non-Vendor Variants

The Camera NDK has two variants. The standard library (`libcamera2ndk`) uses
the framework's internal `CameraService` binder interface:

```cpp
// frameworks/av/camera/ndk/NdkCameraManager.cpp (lines 26-32)
#ifdef __ANDROID_VNDK__
#include "ndk_vendor/impl/ACameraManager.h"
#else
#include "impl/ACameraManager.h"
#include <com_android_internal_camera_flags.h>
namespace flags = com::android::internal::camera::flags;
#endif
```

The vendor variant (`libcamera2ndk_vendor`) is built with `-D__ANDROID_VNDK__`
and talks to the *vendor-stable* `android.frameworks.cameraservice.{common,
device,service}` AIDL interfaces instead of the framework-internal
`android.hardware.ICameraService` binder interface. Requests still go through
the same cameraserver process. The camera service registers this AIDL front-end
via `AidlCameraService::registerService()`
(`frameworks/av/services/camera/libcameraservice/aidl/AidlCameraService.cpp`).
So vendor code gets a stable interface to the system camera service. It does not
get a way around the service.

#### Camera NDK Call Flow

```mermaid
sequenceDiagram
    participant App as Native App
    participant CNDK as libcamera2ndk.so
    participant Impl as ACameraManager (impl)
    participant CS as CameraService (Binder)
    participant HAL as Camera HAL

    App->>CNDK: ACameraManager_create()
    CNDK->>Impl: new ACameraManager()

    App->>CNDK: ACameraManager_getCameraIdList()
    CNDK->>Impl: getCameraIdList()
    Impl->>CS: addListener(listener) [Binder IPC, first connect only]
    CS-->>Impl: CameraStatus[] (cached in mDeviceStatusMap)
    Impl->>Impl: read cached mDeviceStatusMap
    Impl-->>CNDK: ACameraIdList*
    CNDK-->>App: camera_status_t

    App->>CNDK: ACameraManager_openCamera()
    CNDK->>Impl: openCamera()
    Impl->>CS: connectDevice() [Binder IPC]
    CS->>HAL: open()
    HAL-->>CS: Device handle
    CS-->>Impl: ICameraDeviceUser
    Impl-->>CNDK: ACameraDevice*
    CNDK-->>App: camera_status_t
```

### 11.6.2 Media NDK (`libmediandk`)

The Media NDK at `frameworks/av/media/ndk/` provides native access to media
codecs, extractors, DRM, and image readers.

#### Source Structure

```
frameworks/av/media/ndk/
    Android.bp                  # Build rules
    NdkMediaCodec.cpp          # MediaCodec wrapper
    NdkMediaCodecInfo.cpp      # Codec capability queries
    NdkMediaCodecStore.cpp     # Codec enumeration
    NdkMediaCrypto.cpp         # DRM/crypto support
    NdkMediaDataSource.cpp     # Data source abstraction
    NdkMediaDrm.cpp            # DRM session management
    NdkMediaExtractor.cpp      # Container format parsing
    NdkMediaFormat.cpp         # Key-value format metadata
    NdkMediaMuxer.cpp          # Container muxing
    NdkImage.cpp               # Image buffer access
    NdkImageReader.cpp         # Image reader (camera, video)
    libmediandk.map.txt        # Symbol export map
```

#### NDK Declarations

```
// frameworks/av/media/ndk/Android.bp (lines 50-63)
ndk_library {
    name: "libmediandk",
    symbol_file: "libmediandk.map.txt",
    first_version: "21",
    unversioned_until: "current",
}

ndk_headers {
    name: "libmediandk_headers",
    from: "include/media",
    to: "media",
    srcs: ["include/media/**/*.h"],
    license: "NOTICE",
}
```

The Media NDK is one of the most widely used NDK libraries. It was introduced
at API 21 and has been expanded significantly over the years. The Media NDK is also marked as LL-NDK, making it accessible to vendor code:

```
// frameworks/av/media/ndk/Android.bp (lines 88-92)
cc_library_shared {
    name: "libmediandk",
    llndk: {
        symbol_file: "libmediandk.map.txt",
    },
```

#### Key APIs

The Media NDK exposes several major API families:

**MediaCodec** -- hardware-accelerated video/audio encoding and decoding:

- `AMediaCodec_createDecoderByType()` -- create a decoder for a MIME type
- `AMediaCodec_configure()` -- configure with format parameters
- `AMediaCodec_start()` / `AMediaCodec_stop()` -- lifecycle
- `AMediaCodec_dequeueInputBuffer()` / `AMediaCodec_queueInputBuffer()`
- `AMediaCodec_dequeueOutputBuffer()` / `AMediaCodec_releaseOutputBuffer()`

**MediaExtractor** -- container format demuxing:

- `AMediaExtractor_new()` -- create an extractor
- `AMediaExtractor_setDataSource()` -- set the input
- `AMediaExtractor_getTrackCount()` / `AMediaExtractor_getTrackFormat()`
- `AMediaExtractor_readSampleData()` -- read compressed samples

**ImageReader** -- acquiring image buffers from camera or video:

- `AImageReader_new()` -- create a reader with format/dimensions
- `AImageReader_acquireNextImage()` -- acquire the next available image
- `AImage_getPlaneData()` -- access pixel data

### 11.6.3 Binder NDK (`libbinder_ndk`)

The Binder NDK at `frameworks/native/libs/binder/ndk/` provides a C interface
to Android's Binder IPC mechanism. This is critical for AIDL services that
need to be accessed from native code.

#### Source Structure

```
frameworks/native/libs/binder/ndk/
    Android.bp                 # Build rules
    ibinder.cpp               # AIBinder implementation
    ibinder_jni.cpp           # JNI integration
    libbinder.cpp             # Platform interop (AIBinder_to/fromPlatformBinder,
                              #   AParcel_viewPlatformParcel)
    parcel.cpp                # AParcel data marshaling
    parcel_jni.cpp            # Parcel JNI bridge
    persistable_bundle.cpp    # PersistableBundle support
    process.cpp               # Process state management
    service_manager.cpp       # Service registration/lookup
    binder_rpc.cpp            # RPC Binder support
    stability.cpp             # Stability enforcement
    status.cpp                # AStatus wrapper
    include_ndk/android/      # NDK headers
        binder_ibinder.h
        binder_ibinder_jni.h
        binder_parcel.h
        binder_parcel_jni.h
        binder_status.h
        persistable_bundle.h
    include_cpp/              # C++ convenience wrappers
    include_platform/         # Platform-internal headers
```

#### NDK and LLNDK Declarations

The Binder NDK is both an NDK library (for apps) and an LL-NDK library (for
vendor code):

```
// frameworks/native/libs/binder/ndk/Android.bp (lines 78-138, 283-291)
cc_library {
    name: "libbinder_ndk",
    // ...
    llndk: {
        symbol_file: "libbinder_ndk.map.txt",
    },
    // ...
    stubs: {
        symbol_file: "libbinder_ndk.map.txt",
        versions: [
            "29",
            "30",
        ],
    },
}

ndk_library {
    name: "libbinder_ndk",
    symbol_file: "libbinder_ndk.map.txt",
    first_version: "29",
    export_header_libs: [
        "libbinder_headers_platform_shared_ndk",
    ],
}
```

#### Implementation Pattern

The Binder NDK wraps `libbinder`'s C++ classes in C-compatible types. The
implementation in `ibinder.cpp` shows the pattern:

```cpp
// frameworks/native/libs/binder/ndk/ibinder.cpp (lines 17-42)
#include <android/binder_ibinder.h>
#include <android/binder_stability.h>
#include <android/binder_status.h>
#include <binder/Functional.h>
#include <binder/IPCThreadState.h>
// ...

using ::android::IBinder;
using ::android::Parcel;
using ::android::sp;
using ::android::status_t;
// ...

// frameworks/native/libs/binder/ndk/ibinder.cpp (lines 99-100)
AIBinder::AIBinder(const AIBinder_Class* clazz) : mClazz(clazz) {}
AIBinder::~AIBinder() {}
```

#### Key APIs

The Binder NDK provides:

**Service Management:**

- `AServiceManager_addService()` -- register a service
- `AServiceManager_getService()` -- look up a service by name
- `AServiceManager_waitForService()` -- block until a service appears

**Binder Objects:**

- `AIBinder_Class_define()` -- define a binder interface class
- `AIBinder_new()` -- create a local binder object
- `AIBinder_prepareTransaction()` / `AIBinder_transact()` -- IPC calls
- `AIBinder_linkToDeath()` / `AIBinder_unlinkToDeath()` -- death notifications

**Parcels:**

- `AParcel_writeInt32()` / `AParcel_readInt32()` -- marshaling primitives
- `AParcel_writeString()` / `AParcel_readString()` -- string marshaling
- `AParcel_writeStrongBinder()` / `AParcel_readStrongBinder()` -- pass binders

**AIDL Integration:**
AIDL-generated code for NDK backends produces C++ wrappers that call through
the `libbinder_ndk` C API. This allows services defined in AIDL to be
implemented and consumed in pure native code without any Java dependency.

#### Binder NDK Call Flow

```mermaid
sequenceDiagram
    participant Client as Client Process
    participant BNDK as libbinder_ndk.so
    participant Binder as libbinder.so
    participant Driver as /dev/binder
    participant SM as servicemanager
    participant Server as Server Process

    Client->>BNDK: AServiceManager_getService("foo")
    BNDK->>Binder: ServiceManager::getService()
    Binder->>Driver: ioctl(BINDER_WRITE_READ)
    Driver->>SM: Deliver transaction
    SM-->>Driver: Reply with handle to "foo"
    Driver-->>Binder: Reply data
    Binder-->>BNDK: sp<IBinder>
    BNDK-->>Client: AIBinder*

    Client->>BNDK: AIBinder_prepareTransaction(binder, &parcel)
    Client->>BNDK: AParcel_writeInt32(parcel, 42)
    Client->>BNDK: AIBinder_transact(binder, code, &in, &out, 0)
    BNDK->>Binder: IBinder::transact()
    Binder->>Driver: ioctl(BINDER_WRITE_READ)
    Driver->>Server: Deliver transaction
    Server-->>Driver: Reply
    Driver-->>Binder: Reply parcel
    Binder-->>BNDK: Parcel
    BNDK-->>Client: AParcel* (output)
```

### 11.6.4 Framework Binding Architecture Summary

All three framework bindings share a common architecture:

```mermaid
graph TD
    subgraph "NDK Layer (C API)"
        CAMERA_C["Camera NDK<br/>ACameraManager_*<br/>ACameraDevice_*"]
        MEDIA_C["Media NDK<br/>AMediaCodec_*<br/>AMediaExtractor_*"]
        BINDER_C["Binder NDK<br/>AIBinder_*<br/>AParcel_*"]
    end

    subgraph "Implementation Layer (C++)"
        CAMERA_IMPL["ACameraManager<br/>ACameraDevice<br/>ACaptureRequest"]
        MEDIA_IMPL["libmedia<br/>libstagefright<br/>libmedia_codeclist"]
        BINDER_IMPL["libbinder<br/>IPCThreadState<br/>Parcel"]
    end

    subgraph "Service Layer (Binder IPC)"
        CAMERA_SVC["CameraService"]
        MEDIA_SVC["mediaserver / Codec2 HAL (media.c2)<br/>IDrmFactory HAL"]
        SM["ServiceManager"]
    end

    CAMERA_C --> CAMERA_IMPL
    MEDIA_C --> MEDIA_IMPL
    BINDER_C --> BINDER_IMPL

    CAMERA_IMPL --> CAMERA_SVC
    MEDIA_IMPL --> MEDIA_SVC
    BINDER_IMPL --> SM

    style CAMERA_C fill:#ff8c00,color:white
    style MEDIA_C fill:#ff8c00,color:white
    style BINDER_C fill:#ff8c00,color:white
    style CAMERA_IMPL fill:#4a90d9,color:white
    style MEDIA_IMPL fill:#4a90d9,color:white
    style BINDER_IMPL fill:#4a90d9,color:white
```

The common pattern is:

1. **C header** (`NdkFoo.h`) -- defines the public API with opaque pointer types
2. **C source** (`NdkFoo.cpp`) -- thin wrappers marked with `EXPORT`
3. **C++ implementation** (`impl/AFoo.cpp`) -- actual logic using framework APIs
4. **Symbol map** (`libfoo.map.txt`) -- controls which symbols are exported
5. **Visibility control** -- varies per library. The Camera NDK compiles with
   `-fvisibility=hidden` and marks public entry points with the `EXPORT` macro.
   `libmediandk` uses the `EXPORT` macro plus its version script but no
   `-fvisibility=hidden`. `libbinder_ndk` uses neither macro nor flag and
   relies on its version script alone. It also has no `NdkFoo.cpp` /
   `impl/AFoo.cpp` split

### 11.6.5 Native Activity Thread (Rust) -- Pure-Native Service Processes

Sections 11.6.1 through 11.6.3 covered NDK *bindings*. These are C APIs that
let native code reach into framework subsystems. Those subsystems have
implementations in Java or C++. API level 37 adds a complementary capability:
a native-only application process that hosts `ANativeService` instances
without ever loading a JVM. The implementation lives in
`frameworks/base/libs/native_activity_thread/`, a Rust crate
(`libnative_activity_thread`) loaded by zygote-forked processes whose
manifest declares a native service entry point. This subsection walks
through what the crate does and why it represents a structural change in
how Android can host application code.

#### The ANativeService Contract

The public C surface is in `frameworks/native/include/android/native_service.h`,
and every function in it is annotated `__INTRODUCED_IN(37)`. The typedefs, the
trim-memory enum, and the `ANativeService_onCreate` extern declaration record
API 37 only in their doc comments. The service handle
is opaque. The entry point is a free function that the loader resolves by name.
The lifecycle callbacks are *registered* through setter functions rather than
filled into a struct:

```c
// Source: frameworks/native/include/android/native_service.h:67
typedef struct ANativeService ANativeService;

// Entry point. The loader resolves this symbol and calls it once per service.
typedef void ANativeService_createFunc(ANativeService* _Nonnull service);
extern ANativeService_createFunc ANativeService_onCreate;

// Trim-memory levels (a deliberately small subset of Java's ComponentCallbacks2).
typedef enum ANativeServiceTrimMemoryLevel : int32_t {
    ANATIVE_SERVICE_TRIM_MEMORY_UI_HIDDEN  = 20,
    ANATIVE_SERVICE_TRIM_MEMORY_BACKGROUND = 40,
} ANativeServiceTrimMemoryLevel;

// Per-binding callback signatures. A binding is keyed by a uint64_t bindToken.
typedef AIBinder* _Nullable (*ANativeService_onBindCallback)(
    ANativeService* _Nonnull service, uint64_t bindToken,
    const char* _Nullable action, const char* _Nullable data);
typedef bool (*ANativeService_onUnbindCallback)(
    ANativeService* _Nonnull service, uint64_t bindToken);
typedef void (*ANativeService_onRebindCallback)(
    ANativeService* _Nonnull service, uint64_t bindToken);
typedef void (*ANativeService_onDestroyCallback)(ANativeService* _Nonnull service);
typedef void (*ANativeService_onTrimMemoryCallback)(
    ANativeService* _Nonnull service, ANativeServiceTrimMemoryLevel level);

// Setters the app calls from onCreate (lines 212-274).
void ANativeService_setOnBindCallback(ANativeService* _Nonnull, ANativeService_onBindCallback _Nonnull) __INTRODUCED_IN(37);
void ANativeService_setOnUnbindCallback(ANativeService* _Nonnull, ANativeService_onUnbindCallback _Nullable) __INTRODUCED_IN(37);
void ANativeService_setOnRebindCallback(ANativeService* _Nonnull, ANativeService_onRebindCallback _Nullable) __INTRODUCED_IN(37);
void ANativeService_setOnDestroyCallback(ANativeService* _Nonnull, ANativeService_onDestroyCallback _Nullable) __INTRODUCED_IN(37);
void ANativeService_setOnTrimMemoryCallback(ANativeService* _Nonnull, ANativeService_onTrimMemoryCallback _Nullable) __INTRODUCED_IN(37);
```

The app's `.so` exports a single entry point (`ANativeService_onCreate` by
default, overridable through the `android.app.PROPERTY_NATIVE_SERVICE_FUNCTION_NAME`
`<property>` in the manifest -- distinct from `NativeActivity`'s older
`android.app.func_name` meta-data). The framework calls that function once per
service instance on the process's main thread. Inside it, the app registers the
callbacks it cares about with the `ANativeService_setOn*Callback` setters. Every
callback except `onBind` accepts a NULL implementation, in which case the system
runs a default that does nothing. From there the framework invokes the registered
pointers on the service's main thread to dispatch lifecycle events
(`onBind`/`onUnbind`/`onRebind`/`onDestroy`/`onTrimMemory`). It identifies each
binding by its `uint64_t bindToken`.

This is intentionally narrower than Java `Service`: there is no
`onStartCommand`, no `Application.onCreate`, no `Activity`. The Rust
implementation makes the second point explicit. When ActivityManager sends a
`bindApplication` request, the handler does the process-level setup it can. It
resets the time zone and loads the shared font map. Then it *finishes the
attach without ever creating an `Application`*:

```rust
// Source: frameworks/base/libs/native_activity_thread/src/
//   native_activity_thread.rs:317
fn handle_bind_application_request(&mut self, req: BindApplicationRequest) -> Result<()> {
    // ... reset_time_zone(); load_system_font_map(req.system_font_map_fd) ...
    // We don't support calling Application.onCreate in native processes.
    self.activity_manager
        .finishAttachApplication(self.start_seq, 0)
        .context("Failed to call finishAttachApplication")
}
```

The motivation is the same as for `NativeActivity` from API 9. Code that is
latency-, memory-, or license-sensitive (game runtimes, media engines,
ML inference) has no reason to pay for a JVM. The difference is
scope: `NativeActivity` carved out *one* component type; the native
activity thread carves out *the whole process*.

#### Crate Layout

The crate is written in Rust: eight top-level source files, a
`library_loader/` submodule directory, and a single bindgen wrapper:

| File | Role |
|------|------|
| `src/lib.rs` | Entry point `run_native_activity_thread(start_seq)`. Starts the binder thread pool, looks up `IActivityManagerStructured`, attaches as `INativeApplicationThread`, runs the looper. |
| `src/native_activity_thread.rs` | Per-process state -- service map, process-state cache. Implements `HandlerCallback<NativeApplicationThreadRequest>`. |
| `src/native_application_thread.rs` | Binder server side that implements `INativeApplicationThread`. Marshals each scheduled method into a typed `NativeApplicationThreadRequest` and sends it to the main thread. |
| `src/task.rs` | Rust-friendly `Handler` over the C `ALooper` API. Uses an `eventfd` + `mpsc::channel` to wake the main thread when work arrives from a binder thread. |
| `src/library_loader.rs` | `NamespaceFactory`, `LinkerNamespace`, and `LoadedLibrary` -- per-service isolated linker namespaces built on `android_create_namespace` + `android_dlopen_ext`. |
| `src/font.rs`, `src/preload.rs`, `src/utils.rs` | Shared-font-map loading, library preloading, and small FFI/string helpers. |
| `src/bindings.h` | The single `rust_bindgen` wrapper header that pulls in `dlext.h`, the looper header, and `native_service.h` and emits Rust types + `extern "C"` declarations. |

The build wires that wrapper as one `rust_bindgen` module and feeds it to the
`rust_library` as an `rlib`:

```blueprint
// Source: frameworks/base/libs/native_activity_thread/Android.bp:21
rust_bindgen {
    name: "libnative_activity_thread_bindgen",
    wrapper_src: "src/bindings.h",
    source_stem: "native_activity_thread_bindings",
    // header_libs + shared_libs: libandroid, libbinder_ndk, libcutils, libdl_android, ...
}

rust_library {
    name: "libnative_activity_thread",
    defaults: ["libnative_activity_thread_defaults"], // srcs: ["src/lib.rs"]
    // defaults pull in: activitymanager_structured_aidl-rust, libbinder_rs,
    //   native_application_thread_aidl-rust, libactivity_manager_procstate_aidl-rust,
    //   libanyhow/libatrace_rust/liblogger/liblibc/... and the bindgen rlib above,
    //   plus shared_libs for libminikin (the system font bridge).
}
```

The crate's `default_visibility` is `["//system/zygote:__subpackages__"]` --
only the zygote can link it, because only the zygote should be deciding
to start a native-only process.

#### Process Bring-Up Sequence

When zygote forks a native-only app process, it calls
`run_native_activity_thread(start_seq)`. The function never returns; it
hands the thread over to `ALooper`:

```mermaid
sequenceDiagram
    participant Zygote as zygote
    participant Proc as new native process
    participant AM as IActivityManagerStructured
    participant Main as Main thread (ALooper)
    participant Binder as Binder thread pool

    Zygote->>Proc: fork into libnative_activity_thread entry
    Proc->>Proc: logger init, signal catcher, start_thread_pool
    Proc->>AM: lookup activity_structured
    Proc->>Main: Handler::new_on_current_thread(NativeActivityThread)
    Note over Main: eventfd registered with ALooper<br/>plus mpsc receiver
    Proc->>Binder: BnNativeApplicationThread::new_binder(sender)
    Proc->>AM: attachNativeApplication(binder, start_seq)
    Proc->>Main: run_thread_loop() ALooper_pollOnce
    AM->>Binder: scheduleCreateService(token, libs, symbol, ...)
    Binder->>Binder: marshal CreateService request
    Binder->>Main: mpsc send + eventfd_write
    Main->>Main: ALooper wakes, drains mpsc, dispatches
    Main->>Main: create namespace, dlopen lib, call create_func
    Main->>AM: serviceDoneExecuting(token, ANON, 0, 0)
```

Two design choices deserve attention:

- **Single main thread, single state.** `NativeActivityThread` owns the
  service map and the cached process state; binder threads never touch
  application state directly. (The namespace factory is not a field of
  this struct. It is a process-global
  `OnceLock<Mutex<NamespaceFactory>>` in `library_loader.rs` that only
  hands out serial numbers for namespace names.) Every request
  is serialized through the
  mpsc channel, woken via the eventfd registered with the looper. This
  mirrors the Java `ActivityThread`'s `H` handler exactly, but using
  Rust's `mpsc` and an explicit eventfd instead of `Looper` /
  `Message`.
- **One IPC interface, two AIDLs.** `INativeApplicationThread` is the
  *server* (the framework calls into the process to schedule work).
  `IActivityManagerStructured` is the *client* (the process calls back
  to ActivityManager to report progress). The pair replaces Java's
  `IApplicationThread` / `IActivityManager` with smaller, native-only
  surfaces.

#### Per-Service Linker Namespaces

A native application process can host multiple services from
different libraries, and those libraries must not see each other's
symbols. `library_loader.rs` enforces this by giving every service its
own isolated linker namespace, wrapped in a safe `LinkerNamespace::create`
helper over bionic's `android_create_namespace`:

```rust
// Source: frameworks/base/libs/native_activity_thread/src/library_loader.rs:220-237
let mut ns_flags = ANDROID_NAMESPACE_TYPE_ISOLATED as u64;
if is_shared {
    ns_flags |= ANDROID_NAMESPACE_TYPE_SHARED as u64;
}
// (pre-API-24 apps additionally get ANDROID_NAMESPACE_TYPE_EXEMPT_LIST_ENABLED)

let app_ns = LinkerNamespace::create(
    namespace_name,
    &final_library_path.join(":"),   // search paths
    &permitted_path.join(":"),       // permitted-paths allowlist
    None,                            // no parent
    ns_flags,
)?;
app_ns.link_public_libraries(api_domain, is_shared, target_sdk_version, &uses_libraries)?;
// ... link_apex_public / link_vendor_public / link_vndksp / link_product_public ...
```

The namespace is built `ISOLATED`, so it cannot see arbitrary libraries in the
process. For shared libraries, it is also built `SHARED`. The framework uses the
same flag combination for the WebView and Java app classloaders.

The `permitted_path` allowlist restricts which paths the namespace can load
from. This prevents one service from reaching into another service's private
dependencies. The explicit `link_*` calls then bridge the new namespace to the
public library sets. These are the NDK/LL-NDK libraries, APEX public libraries,
and vendor and product public libraries. A service can therefore still reach the platform
surface this chapter describes. Each `LoadedLibrary` (the `dlopen` handle, loaded with
`android_dlopen_ext`) calls `dlclose` on drop, so destroying a service tears
down its namespace too.

This is also why the AIDL `scheduleCreateService` carries `zipPaths`,
`libraryPaths`, `permittedLibsDir`, `libraryName`, and `baseSymbolName` (plus
`targetSdkVersion`, `isShared`, and `processState`) rather than just a class
name. The framework cannot pre-link anything -- every service load is a fresh
namespace + `dlopen` + `dlsym` round. The round ends with a `transmute` of the
resolved symbol to `ANativeService_createFunc` and a call into it.

#### Memory Trimming and Process State

`scheduleTrimMemory` and `setProcessState` keep the native process
participating in the same lifecycle the rest of the system uses:

```rust
// Source: frameworks/base/libs/native_activity_thread/src/
//   native_activity_thread.rs:300
fn handle_trim_memory_request(&mut self, level: i32) -> Result<()> {
    if self.process_state <= ProcessStateEnum::IMPORTANT_FOREGROUND.0
        && level >= ANATIVE_SERVICE_TRIM_MEMORY_BACKGROUND
    {
        return Ok(());  // foreground processes ignore "background" and heavier hints
    }
    for service in self.services.values_mut() {
        if let Some(on_trim_memory) = service.service.callbacks.onTrimMemory {
            let native_service = service.service.as_mut();
            unsafe { on_trim_memory(native_service, level) };
        }
    }
    Ok(())
}
```

The native side exposes only two trim levels
(`UI_HIDDEN = 20`, `BACKGROUND = 40`). This is a deliberately smaller set than
Java's `ComponentCallbacks2` constants. The header tells callers to test
with `>=` rather than equality, so new intermediate levels stay
forward-compatible. The Rust gate uses that same `>=` comparison to
short-circuit the foreground case. A service that runs at or above
`IMPORTANT_FOREGROUND` does not receive `BACKGROUND`-or-heavier trim calls
during transient state changes. Process state itself arrives through
`setProcessState`, cached in `self.process_state` so this gate can consult it.

#### Place in the NDK Story

This crate fits the broader NDK arc: every API in Section 11.6 trades
JVM-mediated convenience for direct C control. Camera2, Media, and
Binder NDK let an app *use* framework services without crossing into
Java. The native activity thread takes the next step, letting an app
*be* a framework client without a JVM at all. That has knock-on
consequences worth noting in any native-only design discussion:

- No `Application` class and no `ContextWrapper` -- `Context` simply does not
  exist in this process. Anything that needs a `Context` (most of the
  platform's high-level APIs) is unavailable.
- Services only. No `Activity`, no `BroadcastReceiver`, no
  `ContentProvider`. Components that need to surface UI or accept
  arbitrary broadcasts still require a Java process.
- Linker-namespace isolation is *intra-process*, not cross-process. Two
  services in the same native app cannot access each other's private
  libraries, but they share the same address space.
- The Binder thread pool is started by `ProcessState::start_thread_pool()`
  during bring-up, so the process is a normal Binder participant from
  the moment it attaches.

For most apps, a JVM-hosted Service is still the right choice for the ecosystem
of libraries, the tooling, and the ABI-churn protection. The native activity
thread is for the cases where it is worth the loss to avoid the JVM. These cases
include long-running on-device inference and audio/video pipelines where each
megabyte of heap matters. They also include ports of native codebases
(emulators, runtimes) that already carry their own service abstraction.

---

## 11.7 NDK Translation Packages

### 11.7.1 What Are NDK Translation Packages?

NDK translation packages are a build-system mechanism to package libraries
and binaries that **NativeBridge** requires. NativeBridge is the system that
translates native code from one architecture to another. For example, it runs
ARM code on an x86 device. The `ndk_translation_package` module type, introduced in 2025 at
`build/soong/cc/ndk_translation_package.go`, gathers translation-related
dependencies and produces a distributable zip archive.

### 11.7.2 The `ndk_translation_package` Module Type

The module type is registered as:

```go
// build/soong/cc/ndk_translation_package.go (lines 28-29)
func init() {
    android.RegisterModuleType("ndk_translation_package",
        NdkTranslationPackageFactory)
}
```

The factory creates a module that targets multiple architectures:

```go
// build/soong/cc/ndk_translation_package.go (lines 32-37)
func NdkTranslationPackageFactory() android.Module {
    module := &ndkTranslationPackage{}
    module.AddProperties(&module.properties)
    android.InitAndroidMultiTargetsArchModule(module,
        android.DeviceSupported, android.MultilibCommon)
    return module
}
```

### 11.7.3 Properties

The `ndk_translation_package` module type has a rich set of dependency
properties that reflect the multi-architecture nature of translation:

```go
// build/soong/cc/ndk_translation_package.go (lines 46-80)
type ndkTranslationPackageProperties struct {
    // Dependencies with native bridge variants that should be
    // packaged (e.g. arm and arm64 on an x86_64 device)
    Native_bridge_deps proptools.Configurable[[]string]

    // Non-native bridge variants that should be packaged
    // (e.g. x86 and x86_64 on an x86_64 device)
    Device_both_deps []string

    // Non-native bridge variants with lib64
    Device_64_deps []string

    // Non-native bridge variants with lib32
    Device_32_deps []string

    // Non-native bridge first variant
    Device_first_deps []string

    // First variant, always into lib/ directories
    Device_first_to_32_deps []string

    // Dependencies for build file generation only
    Device_both_extra_allowed_deps []string
    Device_32_extra_allowed_deps   []string

    // Version for sysprops
    Version *string

    // Path to Android.bp generator
    Android_bp_gen_path *string

    // Path to product.mk generator
    Product_mk_gen_path *string

    // Whether to generate build files (default true)
    Generate_build_files *bool
}
```

### 11.7.4 Dependency Resolution

The `DepsMutator` maps each dependency category to the appropriate architecture
variant:

```go
// build/soong/cc/ndk_translation_package.go (lines 108-127)
func (n *ndkTranslationPackage) DepsMutator(
        ctx android.BottomUpMutatorContext) {
    for index, t := range ctx.MultiTargets() {
        if t.NativeBridge == android.NativeBridgeEnabled {
            ctx.AddFarVariationDependencies(t.Variations(),
                ndkTranslationPackageTag,
                n.properties.Native_bridge_deps.GetOrDefault(
                    ctx, nil)...)
        } else if t.Arch.ArchType == android.X86_64 {
            ctx.AddFarVariationDependencies(t.Variations(),
                ndkTranslationPackageTag,
                n.properties.Device_64_deps...)
            ctx.AddFarVariationDependencies(t.Variations(),
                ndkTranslationPackageTag,
                n.properties.Device_both_deps...)
        } else if t.Arch.ArchType == android.X86 {
            ctx.AddFarVariationDependencies(t.Variations(),
                ndkTranslationPackageTag,
                n.properties.Device_32_deps...)
            // ...
        }
        if index == 0 { // Primary arch
            ctx.AddFarVariationDependencies(t.Variations(),
                ndkTranslationPackageTag,
                n.properties.Device_first_deps...)
        }
    }
}
```

This allows the package to collect:

- **NativeBridge variants** -- ARM/ARM64 libraries compiled for an x86 device
  that the translation layer will use
- **Device variants** -- x86/x86_64 libraries needed by the host side of the
  translation

### 11.7.5 RISC-V Consideration

The dependency tag includes a special allowance for disabled RISC-V modules:

```go
// build/soong/cc/ndk_translation_package.go (lines 90-93)
func (_ ndkTranslationPackageDepTag) AllowDisabledModuleDependency(
        target android.Module) bool {
    return target.Target().NativeBridge ==
            android.NativeBridgeEnabled &&
        target.Target().Arch.ArchType == android.Riscv64
}
```

This is forward-looking: RISC-V native bridge support is still emerging, and
some translation dependencies may not have RISC-V variants yet. Rather than
breaking the build, the module type gracefully handles missing RISC-V
dependencies.

### 11.7.6 Package Generation

The `GenerateAndroidBuildActions` method collects all dependency files and
packages them into a zip archive:

```go
// build/soong/cc/ndk_translation_package.go (lines 129-181)
func (n *ndkTranslationPackage) GenerateAndroidBuildActions(
        ctx android.ModuleContext) {
    var files []android.PackagingSpec
    var files64 []android.PackagingSpec

    ctx.VisitDirectDepsProxy(func(child android.ModuleProxy) {
        tag := ctx.OtherModuleDependencyTag(child)
        commonInfo := android.OtherModulePointerProviderOrDefault(ctx, child,
            android.CommonModuleInfoProvider)
        info := android.GetInstallFilesCommon(commonInfo)
        // ... categorize files by architecture
        files = append(files, info.PackagingSpecs...)
    })

    outZip := android.PathForModuleOut(ctx,
        ctx.ModuleName()+".zip")
    builder := android.NewRuleBuilder(pctx, ctx)
    cmd := builder.Command().
        BuiltTool("soong_zip").
        FlagWithOutput("-o ", outZip)

    // Generate build files if enabled
    if proptools.BoolDefault(
            n.properties.Generate_build_files, true) {
        outBp := n.genAndroidBp(ctx, files)
        outArm64ArmMk, outArm64Mk := n.genProductMk(ctx,
            files, files64, extraFiles, extraFiles64)
        // ...
    }

    for _, file := range files {
        cmd.
            FlagWithArg("-e ", "system/"+
                file.RelPathInPackage()).
            FlagWithInput("-f ", file.SrcPath())
    }

    builder.Build("ndk_translation_package.zip", ...)
}
```

### 11.7.7 Build File Generation

The package generates two types of build files:

1. **Android.bp** -- for building the translation package as part of the
   platform build
2. **product.mk** -- for inclusion in device makefiles

The Android.bp generator:

```go
// build/soong/cc/ndk_translation_package.go (lines 184-199)
func (n *ndkTranslationPackage) genAndroidBp(
        ctx android.ModuleContext,
        files []android.PackagingSpec) android.Path {
    genDir := android.PathForModuleOut(ctx, "android_bp_dir")
    generator := android.PathForModuleSrc(ctx,
        proptools.String(n.properties.Android_bp_gen_path))
    builder := android.NewRuleBuilder(pctx, ctx).
        SandboxDisabled().Sbox(
            genDir,
            android.PathForModuleOut(ctx,
                "Android.bp.sbox.textproto"),
        )
    outBp := genDir.Join(ctx, "Android.bp")
    builder.Command().
        Input(generator).
        Implicits(specsToSrcPaths(files)).
        Flag(strings.Join(
            filesRelativeToInstallDir(ctx, files), " ")).
        FlagWithOutput("> ", outBp)
    builder.Build("ndk_translation_package.Android.bp", ...)
    return outBp
}
```

The product.mk generator creates two variants -- one for ARM64+ARM and one
for ARM64-only:

```go
// build/soong/cc/ndk_translation_package.go (lines 203-239)
func (n *ndkTranslationPackage) genProductMk(
        ctx android.ModuleContext,
        files, files64, extraFiles, extraFiles64
        []android.PackagingSpec) (android.Path, android.Path) {
    // Both arches
    // ...
    builder.Command().
        Input(generator).
        FlagWithArg("--version=",
            proptools.String(n.properties.Version)).
        Flag("--arm64 --arm").
        // ...
    // ARM64 only
    // ...
    builder.Command().
        Input(generator).
        FlagWithArg("--version=",
            proptools.String(n.properties.Version)).
        Flag("--arm64").
        // ...
}
```

### 11.7.8 NDK Translation Package Architecture

```mermaid
graph TD
    subgraph "ndk_translation_package Module"
        PROPS["Properties<br/>native_bridge_deps<br/>device_64_deps<br/>device_32_deps"]
        DEPS["DepsMutator<br/>Resolve multi-arch<br/>dependencies"]
        GEN["GenerateAndroidBuildActions<br/>Package into .zip"]
    end

    subgraph "Inputs"
        NB_ARM["NativeBridge ARM libs<br/>(translated libraries)"]
        NB_ARM64["NativeBridge ARM64 libs<br/>(translated libraries)"]
        HOST_X86["Host x86 libs<br/>(translator runtime)"]
        HOST_X64["Host x86_64 libs<br/>(translator runtime)"]
    end

    subgraph "Outputs"
        ZIP["ndk_translation.zip<br/>system/lib/<br/>system/lib64/<br/>system/bin/"]
        BP["Android.bp<br/>(generated)"]
        MK["product_arm64_arm.mk<br/>product_arm64.mk<br/>(generated)"]
    end

    NB_ARM --> DEPS
    NB_ARM64 --> DEPS
    HOST_X86 --> DEPS
    HOST_X64 --> DEPS

    PROPS --> DEPS
    DEPS --> GEN
    GEN --> ZIP
    GEN --> BP
    GEN --> MK

    style PROPS fill:#4a90d9,color:white
    style ZIP fill:#50c878,color:white
    style BP fill:#ff8c00,color:white
    style MK fill:#ff8c00,color:white
```

### 11.7.9 Connection to NativeBridge

The NDK translation package is the packaging layer for NativeBridge
implementations. The NativeBridge interface itself is the
`NativeBridgeCallbacks` structure, which translation engines implement. The
structure is defined in `art/libnativebridge/include/nativebridge/native_bridge.h`.
`frameworks/libs/binary_translation/native_bridge/` contains one such
implementation (berberis), which fills in that structure. The
translation package bundles all the shared libraries, configuration files, and
host-side tools that a NativeBridge implementation needs to run on the device.

On a device with NativeBridge enabled (e.g., an x86 device that runs ARM apps),
the translation package provides libraries. The `libnativebridge.so`
runtime loads these libraries to perform instruction translation. The `Native_bridge_deps`
property specifically targets the translated (guest) architecture variants,
while the `Device_*_deps` properties target the host architecture variants.

---

## 11.8 NDK Additions in Android 17 (API Level 37)

Android 17 finalizes NDK **API level 37**. The level is defined in
`build/soong/android/api_levels.go`, where the codename `CinnamonBun` maps to
37 (just past `Baklava` = 36, which was Android 16's level):

```go
// build/soong/android/api_levels.go (lines 504-505)
"Baklava":     36,
"CinnamonBun": 37,
```

Stub libraries are therefore generated for every level through 37 plus the
`future` (`10000`) sentinel, exactly as Section 11.3.1 described. Every NDK
symbol added this cycle is tagged `# introduced=37` in a `.map.txt` file and
`__INTRODUCED_IN(37)` in its header. Therefore a build that targets an older
`minSdkVersion` still cannot link the new entry points. This section catalogs
what those new symbols are and walks through the one structural build-system
addition that came with them: the *artless* denylist.

### 11.8.1 New APIs by Library

The API-37 additions span at least seven NDK libraries. Each row below is checked
against the public header (`__INTRODUCED_IN(37)`) and, where noted, the
library's symbol map (`# introduced=37`):

| Library | New API (selected) | Source header |
|---------|--------------------|---------------|
| `libnativewindow` | `ANativeWindow_setProducerThrottlingEnabled`, `ANativeWindow_isProducerThrottlingEnabled` | `frameworks/native/libs/nativewindow/include/android/native_window.h` |
| `libbinder_ndk` | `AIBinder_addFrozenStateChangeCallback`, `AIBinder_removeFrozenStateChangeCallback`, `AIBinder_FrozenStateChangeCallback_new`/`_delete`, `AParcel_getDataCapacity`, `AParcel_setDataCapacity`, `APersistableBundle_putByteVector`/`getByteVector`/`getByteVectorKeys` | `frameworks/native/libs/binder/ndk/include_ndk/android/binder_ibinder.h`, `binder_parcel.h`, `persistable_bundle.h` |
| `libaaudio` | `AAudioStream_setPlaybackParameters`/`getPlaybackParameters`, `AAudioStream_flushFromFrame`, `AAudio_getFlushFromFrameSupport`, `AAudioStreamBuilder_setPartialDataCallback`/`setRoutingChangedCallback` | `frameworks/av/media/libaaudio/include/aaudio/AAudio.h` |
| `libmediandk` | `AImageReader_setDefaultBufferSize`/`setDefaultBufferDataSpace`/`setDefaultAHardwareBufferFormat`, `AImage_getTransform`, `ACodecEncoderCapabilities_getSupportedLayeringSchemas`, and new `AMEDIAFORMAT_KEY_*` keys (`HORIZONTAL_FLIP`, `CSD_VVC`, `HDR_ST2094_50_INFO`; `VIDEO_BITRATE_LAYERING` is declared in the header at API 37 but not yet listed in `libmediandk.map.txt`) | `frameworks/av/media/ndk/include/media/NdkImageReader.h`, `NdkImage.h`, `NdkMediaCodecInfo.h`, `NdkMediaFormat.h` |
| `libc` (bionic) | `free_sized`, `free_aligned_sized`, `sched_setattr`, `sched_getattr` | `bionic/libc/include/stdlib.h`, `bionic/libc/include/sched.h` |
| `libandroid` | `android_getnetworkblockedreason` (multinetwork) | `frameworks/native/include/android/multinetwork.h` |
| `liblog` | `__android_log_logd_logger_with_timestamp` | `system/logging/liblog/include/android/log.h` |

A few of these are worth a closer look.

**Producer throttling on `ANativeWindow`.** By default, a Vulkan or EGL producer
is CPU-throttled at queue time. `eglSwapBuffers()` or `vkPresentKHR()` stalls the
CPU while the consumer still processes the previous buffer. The two new
accessors turn that queue-time stall on or off:

```c
// frameworks/native/libs/nativewindow/include/android/native_window.h:414
int32_t ANativeWindow_setProducerThrottlingEnabled(
        ANativeWindow* _Nonnull window, bool enabled) __INTRODUCED_IN(37);
int32_t ANativeWindow_isProducerThrottlingEnabled(
        ANativeWindow* _Nonnull window, bool* _Nonnull outEnabled) __INTRODUCED_IN(37);
```

Disabled throttling does not remove all back-pressure. A CPU that outruns the GPU
still blocks later, at dequeue time, according to the depth of the buffer queue.
These accessors do not affect that path. The setter also has no effect in
asynchronous mode, where throttling is always on. The header recommends
disabling the queue-time stall and doing proper synchronization explicitly; the
default only survives because some Vulkan apps inadvertently rely on it.

**Binder freeze-state callbacks.** App-standby and cached-process freezing mean
a remote binder's process can be frozen out from under a caller. The new
`AIBinder_FrozenStateChangeCallback` family lets native code register for
transitions, mirroring the C++ `IBinder::FrozenStateChangeCallback`. These join
a set of new platform/`systemapi` binder symbols collected under a fresh version
node in the symbol map:

```
// frameworks/native/libs/binder/ndk/libbinder_ndk.map.txt:225
LIBBINDER_NDK37 { # introduced=37
  global:
    ABinderProcess_disableBackgroundScheduling; # systemapi llndk
    AServiceManager_checkServiceAccess; # systemapi llndk
    AIBinder_setMinRpcThreads; # systemapi
    AServiceManager_registerLazyServiceWithFlags; # systemapi llndk
    AIBinder_FrozenStateChangeCallback_new;
    AIBinder_FrozenStateChangeCallback_delete;
    AIBinder_addFrozenStateChangeCallback;
    AIBinder_removeFrozenStateChangeCallback;
    AIBinder_requiresVintfDeclaration; # systemapi llndk
    AIBinder_isVendorStable; # systemapi llndk
    AIBinder_isSystemStable; # systemapi llndk
    APersistableBundle_putByteVector;
    APersistableBundle_getByteVector;
    APersistableBundle_getByteVectorKeys;
    AParcel_getDataCapacity;
    AParcel_setDataCapacity;
};
```

The `# systemapi` annotations are important. Symbols so marked (Section 11.2.5)
are available to system apps and LL-NDK consumers but excluded from the
third-party app sysroot. So `AServiceManager_checkServiceAccess` and
`AIBinder_setMinRpcThreads` do not widen the public NDK for ordinary apps. By
contrast, `AIBinder_FrozenStateChangeCallback_new()` and its companion functions
carry no `# systemapi` or `# llndk` tag, so any app targeting API 37 can use
them (`frameworks/native/libs/binder/ndk/ibinder.cpp:674-680, 1009-1019`). Note
that `AIBinder_FrozenStateChangeCallback_new()` requires a non-null
`onStateChanged` callback, and `AIBinder_addFrozenStateChangeCallback()` requires
a non-null `onUnlinked` callback.

**`free_sized` / `free_aligned_sized` in bionic.** These match the C23 standard
library additions. A caller that knows the original allocation size (or size and
alignment) can pass it back to the allocator. This lets bionic's `malloc`
implementation skip a size lookup (full allocator dispatch landed in Android 17
QPR2, covered in Section 11.9.3):

```c
// bionic/libc/include/stdlib.h:184, 191
void free_sized(void* _Nullable __ptr, size_t __size) __INTRODUCED_IN(37);
void free_aligned_sized(void* _Nullable __ptr, size_t __alignment,
                        size_t __size) __INTRODUCED_IN(37);
```

`sched_setattr`/`sched_getattr` similarly expose the Linux deadline-scheduler
attribute syscalls to native code.

### 11.8.2 The Artless Denylist Build Machinery

Section 11.3.1 introduced the new `bypass_artless_denylist` property on
`ndk_library`. The machinery behind it lives in a build file added this cycle,
`build/soong/cc/artless_denylist.go` (Copyright 2026). It builds the runtime
enforcement layer that determines which NDK symbols are safe to call from the
native-only application processes of Section 11.6.5. These processes have no
Android Runtime ("artless"). The build generates the abort stubs and a
blocked-symbol list; the actual rejection happens at runtime.

The file registers two singleton module types and a build rule that runs
`ndkstubgen` in a new mode:

```go
// build/soong/cc/artless_denylist.go (lines 29-41)
func RegisterBuildComponents(ctx android.RegistrationContext) {
    ctx.RegisterModuleType("all_artless_denylists", AllArtlessDenylistsFactory)
    ctx.RegisterModuleType("all_artless_blocked_symbol_files",
        AllArtlessBlockedSymbolFilesFactory)
}

var genNativeStubSrc = pctx.AndroidStaticRule("genNativeStubSrc",
    blueprint.RuleParams{
        Command: "$ndkStubGenerator --arch $arch --api current " +
            "--api-map $apiMap --artless-denylist --library-name $libraryName " +
            "$flags $in $out",
        // ...
    }, "arch", "apiMap", "libraryName", "flags")
```

The `--artless-denylist` flag is the new `ndkstubgen` switch. For a library's
`.map.txt`, it emits a stub source. The stub defines each symbol that is **not**
safe in a JVM-less process as a function whose body calls `LOG_ALWAYS_FATAL`.

The per-library `<name>_denylist` stubs are whole-static-linked into a single
shared library, `libandroid_native_denylist.so`, built with `-Wl,-z,global`.
The native process preloads it with `RTLD_GLOBAL | RTLD_NOW`
(`frameworks/base/libs/native_activity_thread/src/library_loader.rs`). So ELF
symbol interposition makes any call to a blocked NDK API abort at runtime.
Linking itself does not fail.

The symbol-map parser learned a matching
`artless` tag for opting individual symbols back in:

```python
# build/soong/cc/symbolfile/__init__.py (line 58, 116)
Tag('artless'),
# ...
def has_artless_tags(self) -> bool:
    return 'artless' in self.tags
```

Each `ndk_library` automatically creates a companion `<name>_denylist` module
from its symbol file. The setting `bypass_artless_denylist: true` instead creates an
*empty* denylist. This declares every symbol safe. That is why bionic, `liblog`,
the OpenGL ES libraries, and `libnativewindow` (none of which touch the Android
Runtime) set it:

```go
// build/soong/cc/ndk_library.go (lines 633-645)
if proptools.Bool(stub.properties.Bypass_artless_denylist) {
    // Create an empty denylist to satisfy all_artless_denylists, which
    // unconditionally adds dependencies for all NDK libraries.
    props := &struct {
        Name                    *string
        Native_bridge_supported *bool
    }{
        Name:                    proptools.StringPtr(libName + "_denylist"),
        Native_bridge_supported: proptools.BoolPtr(true),
    }
    ctx.CreateModule(ArtlessDenylistFactory, props)
    return
}
```

The denylist stubs are compiled with `-fvisibility=default`, because the denylist
must expose every symbol it blocks. This is the inverse of the visibility regime
that the framework bindings of Section 11.6 use. In Android 17 QPR2, these stubs
also support NativeBridge guest architectures (Section 11.9.4).

### 11.8.3 Where API 37 Lands in the Layers

The 17 additions slot cleanly into the stability tiers this chapter has built up.
The diagram below groups the new symbols by their tier; nothing changes about
how the tiers relate, only what each one now contains.

```mermaid
graph TD
    NDK37["API 37 additions"]

    NDK37 --> APP["App-only NDK<br/>(third-party apps)"]
    NDK37 --> SYS["systemapi / LL-NDK<br/>(system apps + vendor)"]
    NDK37 --> ART["Artless build gate<br/>(native-only processes)"]

    APP --> APPLIST["ANativeWindow throttling<br/>AAudio playback params<br/>AImageReader defaults<br/>FrozenStateChange callbacks<br/>free_sized, sched_*attr"]
    SYS --> SYSLIST["AServiceManager_checkServiceAccess<br/>AIBinder_setMinRpcThreads"]
    ART --> ARTLIST["artless tag + --artless-denylist<br/>bypass_artless_denylist<br/>per-library denylist stub"]

    style NDK37 fill:#333,color:white
    style APP fill:#4a90d9,color:white
    style SYS fill:#8b4513,color:white
    style ART fill:#ff8c00,color:white
    style APPLIST fill:#50c878,color:white
    style SYSLIST fill:#9932cc,color:white
    style ARTLIST fill:#dc143c,color:white
```

API 37's theme is incremental surface growth (audio, imaging,
window producer throttling, C23 allocator helpers). It also adds one genuinely
new build-system concept: the artless denylist. The denylist is the toolchain
half of the native-only process story. The runtime half is the Rust crate of
Section 11.6.5.

---

## 11.9 NDK Updates in Android 17 QPR2

Android 17 QPR2 (`CP4A.261205.010`, SDK `37.2`) keeps API level 37 (`CinnamonBun`)
as the highest finalized NDK level in `build/soong/android/api_levels.go:505`.
Several new subsystems and symbols nevertheless land in this release with
`__INTRODUCED_IN(38)` or `# introduced=38` annotations. These future-level
additions build into the `"current"` (`10000`) stubs until API level 38
finalizes.

### 11.9.1 Platform OpenXR Loader (`libopenxr`)

Android 17 QPR2 adds a platform OpenXR loader at
`frameworks/native/libs/openxr/`. It exposes `libopenxr` as a new `ndk_library`
with `first_version: "38"` (`frameworks/native/libs/openxr/Android.bp:102-106`).
Public OpenXR headers install into the sysroot through `ndk_openxr_headers`
(`external/openxr-sdk/Android.bp:21-28`), with `skip_verification: true`.

The loader adapts the Khronos OpenXR loader for Android and strips non-Android
and broker paths. Its symbol map (`frameworks/native/libs/openxr/libopenxr.map.txt:1-68`)
exports OpenXR 1.0 and 1.1 entry points plus `xrInitializeLoaderKHR` and
`xrNegotiateLoaderRuntimeInterface`. A default `prebuilt_etc` manifest
(`active_runtime.json:1-9`) installs at `etc/openxr/1/active_runtime.json` and
points to `/system/lib64/libopenxr.so`.

Runtime discovery runs inside `android::GetXrRuntimeEnvironment()`
(`frameworks/native/libs/openxr/src/loader/xr_environment.cpp:52-267`). Using
the `JavaVM*` and `jobject` context saved by `xrInitializeLoaderKHR()` in
`LoaderInitData` (`loader_init_data.cpp:62-108`), it performs three steps:

1. It queries `Settings.Global.getString(..., "openxr_runtime_package")` over
   JNI and opens that package's context with `CONTEXT_IGNORE_SECURITY`.
2. It reads `openxr/<major>/active_runtime.json` from the package's
   `AAssetManager` to obtain `runtime.library_path`.
3. It creates an isolated shared linker namespace named `"openxr"` via
   `android_create_namespace()` (`ANDROID_NAMESPACE_TYPE_SHARED_ISOLATED`) over
   the package's `nativeLibraryDir` and `<sourceDir>!/lib/<ABI>`.

`RuntimeInterface::LoadRuntime()` (`runtime_interface.cpp:225-253`) then calls
`TryLoadingSingleRuntime()` (`lines 36-43`) to open the runtime with
`android_dlopen_ext()` inside that namespace. It forwards `xrInitializeLoaderKHR`
and calls `xrNegotiateLoaderRuntimeInterface`. API layer discovery in
`api_layer_interface.cpp:260-349` and `manifest_file.cpp:153-220` continues to
load `openxr/1/api_layers/{implicit,explicit}.d/*.json` via `AAssetManager`.

#### Platform OpenXR Runtime Discovery Flow

```mermaid
flowchart LR
    APP["App calls xrInitializeLoaderKHR"] --> LID["LoaderInitData<br/>(JavaVM + Context)"]
    LID --> XRE["GetXrRuntimeEnvironment<br/>(xr_environment.cpp)"]
    XRE -->|"JNI Settings.Global"| PKG["openxr_runtime_package"]
    PKG -->|"AAssetManager"| JSON["active_runtime.json"]
    XRE -->|"android_create_namespace"| NS["Isolated 'openxr' namespace"]
    JSON --> RT["RuntimeInterface::LoadRuntime<br/>(android_dlopen_ext)"]
    NS --> RT
```

On the Java framework side, `PackageManagerService`
(`frameworks/base/services/core/java/com/android/server/pm/PackageManagerService.java:4868-4881`)
registers a `ContentObserver` on `Settings.Global.OPENXR_RUNTIME_PACKAGE`
(`frameworks/base/core/java/android/provider/Settings.java:18085`) behind `openxr_loader_flag`. When the
setting changes, `PackageManagerService` calls `mAppsFilter.addDynamicForceQueryablePackage()`. This
grants client apps visibility into the configured runtime package without static manifest queries.

The module declares `android.openxr.flags.openxr_loader_flag` in
`frameworks/native/libs/openxr/openxr_flags.aconfig:4-9`. In this tree, that
flag is `ENABLED` only in `trunk_staging`
(`build/release/aconfig/trunk_staging/android.openxr.flags/openxr_loader_flag_flag_values.textproto`).
It is absent from `cp4a` release overrides, so flag-gated loader features are
not yet enabled by default in QPR2 release configurations.

### 11.9.2 Native Memory Budget Manager NDK (`memory_budget_manager.h`)

`frameworks/native/include/android/memory_budget_manager.h` introduces native
APIs for querying and enforcing per-package and per-process memory budgets.
`libandroid` exports all 14 symbols at `# introduced=38`
(`frameworks/base/native/android/libandroid.map.txt:340-353`). The companion
flags `android.app.memory_budgets_enabled` and
`com.android.server.am.memory_limiter_sets_memory_budget` are both `ENABLED`
(`READ_ONLY`) in `cp4a` (`build/release/aconfig/cp4a/`).

C wrappers in `frameworks/base/native/android/memory_budget_manager.cpp:20-85`
forward every call to the Rust `libmemorybudgetmanager` crate
(`frameworks/base/native/android/rust/src/lib.rs`). The APIs split into three
groups:

- **Direct usage and event FDs (`memory_budget_manager.h:39, 49, 85, 120`)**:
  `AMemoryBudgetManager_getPackageCurrentUsageBytes()`,
  `AMemoryBudgetManager_getProcessCurrentUsageBytes()`,
  `AMemoryBudgetManager_getPackageMemoryEventsFd()`, and
  `AMemoryBudgetManager_getProcessMemoryEventsFd()`. These read cgroup v2
  `MemCurrent`, `MemEvents`, and `MemEventsLocal` attributes via
  `libprocessgroup` (`rust/src/lib.rs:461-559`). Callers can poll the returned
  FDs with `epoll` and parse counters using `AMemoryBudgetEvent_parseEvents()`
  (`memory_budget_manager.h:265-268`). Package-level calls return `-EPERM` from
  isolated processes.
- **Looper watcher helpers (`memory_budget_manager.h:227-246`)**:
  `AMemoryBudgetWatcher_create()` and `AMemoryBudgetWatcher_destroy()`. The
  watcher attaches an `inotify` descriptor to an `ALooper`
  (`rust/src/lib.rs:843-996`), watches `AMEMORY_BUDGET_MANAGER_EVENT_PACKAGE`
  and `AMEMORY_BUDGET_MANAGER_EVENT_PROCESS`, and debounces callbacks by
  `debounce_millis`.
- **Dynamic budget control (`memory_budget_manager.h:310-399`)**:
  `AMemoryBudgetManager_setPackageBudgetBytes()`,
  `AMemoryBudgetManager_setProcessBudgetBytes()`,
  `AMemoryBudgetManager_getPackageBudgetBytes()`,
  `AMemoryBudgetManager_getProcessBudgetBytes()`,
  `AMemoryBudgetManager_clearPackageBudget()`,
  `AMemoryBudgetManager_clearProcessBudget()`, and
  `AMemoryBudgetManager_resultToString()`. Set and clear calls invoke
  `IMemoryBudgetService` (`"memory_budget"`) over Binder
  (`rust/src/lib.rs:303-363`), while getters read cgroup `MemHigh`
  (`lines 365-422`).

### 11.9.3 Bionic API 38 Symbols, C23 Allocator, and Linker Hardening

Bionic expands its future NDK surface and hardens static initialization and
dynamic linking in QPR2:

- **API 38 `libc` and `libm` entry points**: `membarrier()` is added at
  `bionic/libc/include/sys/membarrier.h:53` (`bionic/libc/libc.map.txt:641`).
  `execveat()` is added at `bionic/libc/include/unistd.h:185`
  (`libc.map.txt:333`), and `fexecve()` now routes through it. `clone3()` is
  exposed at `bionic/libc/include/sched.h:190` (`libc.map.txt:278`). On the math
  side, `bionic/libc/include/math.h:137` adds C23 `exp10f()`
  (`bionic/libm/libm.map.txt:99`).
- **Full `free_sized` and `free_aligned_sized` dispatch**: While API 37
  declared both functions (`bionic/libc/include/stdlib.h:184, 191`), QPR2
  completes runtime allocator dispatch in `bionic/libc/bionic/malloc_common.cpp:89-107`
  and `malloc_common_dynamic.cpp:177-182`. Calls route to Scudo's
  `scudo_free_sized` and `scudo_free_aligned_sized` (`bionic/libc/bionic/scudo.h:42-43`,
  `external/scudo/standalone/wrappers_c.cpp:100`), as well as `jemalloc`,
  `gwp_asan`, and sanitizer shims.
- **Linux UAPI `v7.1` headers**: `bionic/libc/kernel/uapi/linux/version.h:9-10`
  updates the sysroot kernel UAPI headers (`libc_uapi` in
  `bionic/libc/Android.bp:2378-2396`) to Linux `7.1`.
- **Linker and MTE hardening**: Static binary startup now seals `PT_GNU_RELRO`
  mappings with `mseal()` on 64-bit targets
  (`bionic/libc/bionic/libc_init_static.cpp:121-126`), ignoring `ENOSYS` on
  older kernels. Under `RELEASE_ZYGOTE_AWARE_PAGE_TABLE_SHARING`, `soinfo` adds
  `alias_sonames_` (`bionic/linker/linker_soinfo.h:332-335`) to resolve bundled
  system library names while skipping alias matches in vendor lookups. MTE
  initialization adds `no_track_malloc_stacks`
  (`bionic/libc/bionic/libc_init_mte.cpp:168-169`). The linker also drops
  `DT_TEXTREL` and pre-API-23 `DT_SONAME`/`DT_NEEDED` workarounds, while 32-bit
  ARM `libc` removes `ifunc`s, `memcpy.S`, and `kuser_helper`.

Outside Bionic and `libandroid`, `libaaudio` adds Ambisonics ACN channel-mask
APIs (`AAudioStreamBuilder_setChannelAcnMask` and `AAudioStream_getChannelAcnMask`
in `frameworks/av/media/libaaudio/src/libaaudio.map.txt:35, 88`, `# introduced=38`).
`libadbd_auth` adds `adbd_auth_send_message`
(`frameworks/native/libs/adbd_auth/libadbd_auth.map.txt:18`, `# systemapi introduced=38`).

### 11.9.4 MediaMetrics Stubs Restoration and NativeBridge Guest Denylist

Two cross-boundary stability updates complete the QPR2 NDK picture:

- **`libmediametrics` stubs restored**: `frameworks/av/media/libmediametrics/Android.bp:75-90`
  restores a versioned `stubs:` block (`symbol_file: "libmediametrics.map.txt"`,
  `versions: ["1"]`) and restricts `apex_available` to
  `["//apex_available:platform"]`. All 24 `mediametrics_*` symbols in
  `libmediametrics.map.txt:3-26` carry `# systemapi`. Updatable modules such as
  `libmediaparser-jni` inside `com.android.media`
  (`packages/modules/Media/apex/framework/Android.bp:171`) therefore link against
  platform stubs instead of bundling a private copy. This prevents Binder
  payload mismatches with `/system/bin/mediametrics` on older OS trains.
- **`libandroid_native_denylist` for translated guest services**: To enforce the
  artless NDK restrictions on NativeBridge-translated native services,
  `build/soong/cc/Android.bp:170-176` sets `native_bridge_supported: true` on
  `libandroid_native_denylist`. Each generated `<libName>_denylist` module
  likewise sets `Native_bridge_supported: true` (`build/soong/cc/ndk_library.go:633-657`),
  and `build/soong/cc/artless_denylist.go:36-41` passes `--library-name $libraryName`
  to `ndkstubgen`. `frameworks/libs/native_bridge_support/native_bridge_support.mk:63-65`
  adds `libandroid_native_denylist` to `NATIVE_BRIDGE_ORIG_GUEST_LIBS`. At runtime,
  `NamespaceFactory::load_denylist_once()`
  (`frameworks/base/libs/native_activity_thread/src/library_loader.rs:131-165`)
  checks `native_bridge_initialized()` and preloads `libandroid_native_denylist.so`
  via `NativeBridgeLoadLibraryExt()` with `RTLD_GLOBAL | RTLD_NOW` into the
  default guest namespace.

In Soong's stub tooling, `build/soong/cc/symbolfile/__init__.py:108, 155, 325`
also adds `llndk-deprecated=<api>` tag filtering so deprecated LL-NDK symbols
can be excluded from generated stubs by target API level.

---

## 11.10 Try It: Write a Native NDK App

This section walks through creating a minimal native Android application that
uses several NDK APIs. We will build a native activity that initializes a
window, logs messages, and queries sensor information.

### 11.10.1 Project Structure

```
native-demo/
    AndroidManifest.xml
    Android.bp
    src/
        main.cpp
```

### 11.10.2 The Manifest

A native activity requires a specific manifest configuration:

```xml
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.example.nativedemo">

    <application
        android:label="Native Demo"
        android:hasCode="false">

        <activity
            android:name="android.app.NativeActivity"
            android:exported="true"
            android:configChanges=
                "orientation|keyboardHidden|screenSize">

            <meta-data
                android:name="android.app.lib_name"
                android:value="native-demo" />

            <intent-filter>
                <action android:name=
                    "android.intent.action.MAIN" />
                <category android:name=
                    "android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
```

Key points:

- `android:hasCode="false"` -- no Java/Kotlin code
- `android:name="android.app.NativeActivity"` -- the platform's built-in native
  activity host
- `android.app.lib_name` -- the name of the shared library (without `lib`
  prefix and `.so` suffix)

### 11.10.3 The Build File

For an AOSP tree build using Soong:

```
cc_library_shared {
    name: "libnative-demo",
    srcs: ["src/main.cpp"],
    shared_libs: [
        "libandroid",
        "liblog",
        "libnativewindow",
    ],
    static_libs: [
        "android_native_app_glue",
    ],
    sdk_version: "current",
    stl: "c++_shared",
    cflags: [
        "-Wall",
        "-Werror",
    ],
}
```

For an external NDK build using CMake:

```cmake
cmake_minimum_required(VERSION 3.18)
project(native-demo)

add_library(native-demo SHARED src/main.cpp)

# Find the native_app_glue
find_library(log-lib log)
find_library(android-lib android)

target_link_libraries(native-demo
    android
    log
    nativewindow
)

# Enable native app glue
set(APP_GLUE_DIR ${ANDROID_NDK}/sources/android/native_app_glue)
add_library(app-glue STATIC ${APP_GLUE_DIR}/android_native_app_glue.c)
target_include_directories(app-glue PUBLIC ${APP_GLUE_DIR})
target_link_libraries(native-demo app-glue)
```

### 11.10.4 The Application Code

```cpp
// src/main.cpp -- Minimal NDK native activity

#include <android/log.h>
#include <android/native_activity.h>
#include <android/sensor.h>
#include <android_native_app_glue.h>

#include <cassert>
#include <cstring>

#define LOG_TAG "NativeDemo"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

// Application state
struct AppState {
    struct android_app* app;
    ASensorManager* sensorManager;
    const ASensor* accelerometer;
    ASensorEventQueue* sensorEventQueue;
    bool windowReady;
    bool running;
};

// Handle sensor events
static int handleSensorEvents(int /* fd */, int /* events */,
                              void* data) {
    auto* state = static_cast<AppState*>(data);
    ASensorEvent event;

    while (ASensorEventQueue_getEvents(
               state->sensorEventQueue, &event, 1) > 0) {
        if (event.type == ASENSOR_TYPE_ACCELEROMETER) {
            LOGI("Accelerometer: x=%.2f y=%.2f z=%.2f",
                 event.acceleration.x,
                 event.acceleration.y,
                 event.acceleration.z);
        }
    }
    return 1; // Continue receiving events
}

// Initialize sensors
static void initSensors(AppState* state) {
    state->sensorManager = ASensorManager_getInstance();
    if (state->sensorManager == nullptr) {
        LOGW("No sensor manager available");
        return;
    }

    state->accelerometer = ASensorManager_getDefaultSensor(
        state->sensorManager, ASENSOR_TYPE_ACCELEROMETER);
    if (state->accelerometer == nullptr) {
        LOGW("No accelerometer available");
        return;
    }

    state->sensorEventQueue =
        ASensorManager_createEventQueue(
            state->sensorManager, state->app->looper,
            LOOPER_ID_USER, handleSensorEvents, state);

    LOGI("Sensors initialized successfully");
}

// Enable accelerometer
static void enableSensors(AppState* state) {
    if (state->accelerometer != nullptr &&
        state->sensorEventQueue != nullptr) {
        ASensorEventQueue_enableSensor(
            state->sensorEventQueue, state->accelerometer);
        // Set event rate to 60 Hz
        ASensorEventQueue_setEventRate(
            state->sensorEventQueue, state->accelerometer,
            (1000L / 60) * 1000);
        LOGI("Accelerometer enabled");
    }
}

// Disable accelerometer
static void disableSensors(AppState* state) {
    if (state->accelerometer != nullptr &&
        state->sensorEventQueue != nullptr) {
        ASensorEventQueue_disableSensor(
            state->sensorEventQueue, state->accelerometer);
        LOGI("Accelerometer disabled");
    }
}

// Handle application commands
static void handleCmd(struct android_app* app, int32_t cmd) {
    auto* state = static_cast<AppState*>(app->userData);

    switch (cmd) {
        case APP_CMD_INIT_WINDOW:
            LOGI("Window initialized: %p", app->window);
            if (app->window != nullptr) {
                // Query window properties
                int32_t width = ANativeWindow_getWidth(app->window);
                int32_t height =
                    ANativeWindow_getHeight(app->window);
                int32_t format =
                    ANativeWindow_getFormat(app->window);
                LOGI("Window size: %dx%d, format: %d",
                     width, height, format);
                state->windowReady = true;
            }
            break;

        case APP_CMD_TERM_WINDOW:
            LOGI("Window terminated");
            state->windowReady = false;
            break;

        case APP_CMD_GAINED_FOCUS:
            LOGI("Gained focus -- enabling sensors");
            enableSensors(state);
            break;

        case APP_CMD_LOST_FOCUS:
            LOGI("Lost focus -- disabling sensors");
            disableSensors(state);
            break;

        case APP_CMD_RESUME:
            LOGI("Activity resumed");
            state->running = true;
            break;

        case APP_CMD_PAUSE:
            LOGI("Activity paused");
            state->running = false;
            break;

        case APP_CMD_DESTROY:
            LOGI("Activity destroyed");
            break;

        case APP_CMD_CONFIG_CHANGED:
            LOGI("Configuration changed");
            break;

        case APP_CMD_LOW_MEMORY:
            LOGW("Low memory warning");
            break;
    }
}

// Handle input events
static int32_t handleInput(struct android_app* /* app */,
                           AInputEvent* event) {
    int32_t type = AInputEvent_getType(event);

    if (type == AINPUT_EVENT_TYPE_MOTION) {
        float x = AMotionEvent_getX(event, 0);
        float y = AMotionEvent_getY(event, 0);
        int32_t action =
            AMotionEvent_getAction(event) &
            AMOTION_EVENT_ACTION_MASK;

        switch (action) {
            case AMOTION_EVENT_ACTION_DOWN:
                LOGI("Touch DOWN at (%.1f, %.1f)", x, y);
                return 1;
            case AMOTION_EVENT_ACTION_MOVE:
                // Suppress move logs to avoid spam
                return 1;
            case AMOTION_EVENT_ACTION_UP:
                LOGI("Touch UP at (%.1f, %.1f)", x, y);
                return 1;
        }
    }

    return 0; // Event not handled
}

// Main entry point -- called by native_app_glue
void android_main(struct android_app* app) {
    LOGI("=== Native Demo Starting ===");

    AppState state = {};
    state.app = app;
    state.running = true;

    app->userData = &state;
    app->onAppCmd = handleCmd;
    app->onInputEvent = handleInput;

    // Initialize sensors
    initSensors(&state);

    // Main event loop
    LOGI("Entering main loop");
    while (!app->destroyRequested) {
        int events;
        struct android_poll_source* source;

        // Block if not running (paused/stopped),
        // poll without blocking if running
        int timeout = state.running ? 0 : -1;

        while (ALooper_pollOnce(timeout, nullptr, &events,
                                reinterpret_cast<void**>(&source))
                   >= 0) {
            if (source != nullptr) {
                source->process(app, source);
            }

            if (app->destroyRequested) {
                break;
            }
        }

        // Application rendering/logic would go here
        if (state.running && state.windowReady) {
            // In a real app, you would:
            // 1. Lock the ANativeWindow buffer
            // 2. Draw to the buffer
            // 3. Unlock and post the buffer
            //
            // Or use EGL/Vulkan for GPU rendering
        }
    }

    // Cleanup
    if (state.sensorEventQueue != nullptr) {
        ASensorManager_destroyEventQueue(
            state.sensorManager, state.sensorEventQueue);
    }

    LOGI("=== Native Demo Exiting ===");
}
```

### 11.10.5 Code Walkthrough

#### Entry Point and Threading Model

The native app glue library spawns a new thread and calls `android_main()` on
it. The glue's internal `android_app_entry()` function is the entry point of
that spawned application thread: it prepares the thread's `ALooper` and then
calls `android_main()`. The main UI thread, meanwhile, runs
`ANativeActivity_onCreate` and the `ANativeActivity` lifecycle callbacks
(`onStart`, `onPause`, `onNativeWindowCreated`, and so on). These callbacks forward
commands to the application thread over a pipe via `android_app_write_cmd()`.

The `ALooper_pollOnce()` call is the heart of the event loop. It waits for
events from three sources:

- `LOOPER_ID_MAIN` (command pipe) -- lifecycle events like `APP_CMD_INIT_WINDOW`
- `LOOPER_ID_INPUT` (input queue) -- touch, key, and motion events
- `LOOPER_ID_USER` and above -- custom sources like sensor events

#### NDK APIs Used

This example uses four NDK libraries:

1. **`liblog`** -- `__android_log_print()` for logging
2. **`libandroid`** -- `ANativeWindow_*` for window access, `ASensor*` for
   sensors, `AInputEvent_*` and `AMotionEvent_*` for input, `ALooper_*` for
   the event loop
3. **`libnativewindow`** -- `ANativeWindow` (shared with `libandroid`)
4. **Native app glue** (static library) -- `android_app`, event loop glue

#### Event Flow

```mermaid
sequenceDiagram
    participant UI as UI Thread (NativeActivity)
    participant Pipe as Command Pipe
    participant App as App Thread (android_main)
    participant Looper as ALooper

    UI->>Pipe: Write APP_CMD_INIT_WINDOW
    App->>Looper: ALooper_pollOnce()
    Looper->>App: LOOPER_ID_MAIN
    App->>App: source->process()
    App->>App: handleCmd(APP_CMD_INIT_WINDOW)

    Note over App: Window is ready,<br/>start rendering

    UI->>Pipe: Write APP_CMD_GAINED_FOCUS
    App->>Looper: ALooper_pollOnce()
    Looper->>App: LOOPER_ID_MAIN
    App->>App: handleCmd(APP_CMD_GAINED_FOCUS)
    App->>App: enableSensors()

    Note over App: Sensor events start<br/>arriving on LOOPER_ID_USER
```

### 11.10.6 Building and Running

#### Building within AOSP

If the module is placed in the AOSP tree (e.g., under
`packages/apps/NativeDemo/`), build it with:

```bash
source build/envsetup.sh
lunch <target>
m libnative-demo
```

The output `.so` will be at:
```
out/target/product/<device>/system/lib64/libnative-demo.so
```

Package it into an APK using `aapt2` or the Android Gradle plugin.

#### Building with the Standalone NDK

If building outside the AOSP tree using the NDK toolchain:

```bash
# Set NDK path
export ANDROID_NDK=/path/to/android-ndk-r27

# Create build directory
mkdir build && cd build

# Configure with CMake
cmake -DCMAKE_TOOLCHAIN_FILE=$ANDROID_NDK/build/cmake/android.toolchain.cmake \
      -DANDROID_ABI=arm64-v8a \
      -DANDROID_PLATFORM=android-26 \
      ..

# Build
cmake --build .
```

#### Running on Device

```bash
# Install the APK
adb install native-demo.apk

# Launch
adb shell am start -n com.example.nativedemo/android.app.NativeActivity

# Watch logs
adb logcat -s NativeDemo:V
```

Expected output:

```
I NativeDemo: === Native Demo Starting ===
I NativeDemo: Sensors initialized successfully
I NativeDemo: Entering main loop
I NativeDemo: Window initialized: 0x7a3c4d1000
I NativeDemo: Window size: 1080x2340, format: 1
I NativeDemo: Gained focus -- enabling sensors
I NativeDemo: Accelerometer enabled
I NativeDemo: Accelerometer: x=0.18 y=0.24 z=9.77
I NativeDemo: Touch DOWN at (540.0, 1170.0)
I NativeDemo: Touch UP at (540.0, 1170.0)
```

### 11.10.7 Extension Points

From this minimal example, a real application would add:

1. **EGL/Vulkan rendering** -- replace the `ANativeWindow_lock()` path with
   `eglCreateWindowSurface()` or `vkCreateAndroidSurfaceKHR()` for GPU
   rendering.

2. **AAudio playback** -- add `libaaudio` to `shared_libs` and use
   `AAudioStreamBuilder` for low-latency audio output.

3. **Camera capture** -- add `libcamera2ndk` and use `ACameraManager` to open
   a camera and stream frames to the window.

4. **AIDL services** -- add `libbinder_ndk` and use AIDL-generated NDK stubs to
   communicate with system services.

5. **Neural Networks** -- add `libneuralnetworks` for on-device ML inference
   using the NNAPI.

### 11.10.8 Debugging NDK Applications

#### Logcat Filtering

Use tag-based filtering to focus on your application's output:

```bash
# Filter by tag
adb logcat -s NativeDemo:V

# Filter by PID
adb logcat --pid=$(adb shell pidof com.example.nativedemo)

# Show native crashes
adb logcat -s DEBUG:V
```

#### Address Sanitizer (ASan)

The NDK supports ASan for detecting memory errors. Add to your build:

```
cc_library_shared {
    name: "libnative-demo",
    // ...
    sanitize: {
        address: true,
    },
}
```

Or with CMake:

```cmake
target_compile_options(native-demo PRIVATE -fsanitize=address)
target_link_options(native-demo PRIVATE -fsanitize=address)
```

ASan detects:

- Heap buffer overflows
- Stack buffer overflows
- Use after free
- Double free
- Memory leaks (with LeakSanitizer)

#### GDB / LLDB Debugging

For debugging native crashes:

```bash
# Start the app in debug mode
adb shell am start -D -n com.example.nativedemo/android.app.NativeActivity

# Attach lldb-server
adb forward tcp:1234 tcp:1234
lldb
(lldb) platform select remote-android
(lldb) platform connect connect://localhost:1234
(lldb) process attach --name com.example.nativedemo
```

#### Simpleperf Profiling

For performance analysis of NDK code:

```bash
# Record CPU profile
adb shell simpleperf record -p $(adb shell pidof com.example.nativedemo) \
    --duration 5 -o /data/local/tmp/perf.data

# Pull and report
adb pull /data/local/tmp/perf.data
simpleperf report -i perf.data
```

### 11.10.9 Common Pitfalls

1. **Missing `sdk_version`** -- if you forget to set `sdk_version: "current"`,
   your module links against platform libraries instead of NDK stubs. This means
   it may use symbols that are not available on all devices.

2. **ABI differences across API levels** -- structures like `ANativeWindow` may
   have different sizes at different API levels. Always use accessor functions
   rather than accessing struct members directly.

3. **Thread safety** -- the native app glue uses a pipe to communicate between
   the UI thread and the app thread. Accessing `android_app` fields from both
   threads without proper synchronization causes races. Always use the mutex:
   ```c
   pthread_mutex_lock(&app->mutex);
   // access shared state
   pthread_mutex_unlock(&app->mutex);
   ```

4. **Forgetting to handle `APP_CMD_TERM_WINDOW`** -- if you hold a reference
   to `ANativeWindow` past this callback, subsequent operations on it will
   crash. Always null out your window pointer in the `TERM_WINDOW` handler.

5. **Linking non-NDK libraries** -- if your native code tries to
   `dlopen("libgui.so")` or link against a non-NDK library, the dynamic linker
   will reject it at runtime. This happens on devices that run Android 7.0+. The linker
   namespace isolation prevents access to libraries not on the NDK list.

---

## Summary

This chapter examines the Android NDK from the platform builder's
perspective. It treats the NDK not as a download from developer.android.com.
It treats the NDK as a set of build rules, header modules, stub generators, and
ABI monitors in the AOSP source tree.

The key architectural layers that we covered are:

| Layer | Stability scope | Key Soong module types |
|-------|---------------|----------------------|
| **NDK** | App developers | `ndk_library`, `ndk_headers` |
| **LL-NDK** | Apps + vendor code | `llndk:` block in `cc_library` |
| **VNDK** | Vendor code | `vndk:` block in `cc_library`, `vndk_prebuilt_shared` |
| **NDK Translation** | NativeBridge | `ndk_translation_package` |

The build system enforces stability through:

1. **Symbol maps** (`.map.txt`) that precisely define the exported API surface
2. **Stub libraries** that apps link against at build time
3. **ABI monitoring** via STG dumps and `stgdiff` that catches incompatible
   changes
4. **Header verification** that ensures every NDK header is self-contained and
   valid C
5. **Linker namespace isolation** that prevents runtime access to non-NDK
   libraries

The framework bindings for Camera, Media, and Binder demonstrate the standard
pattern to expose complex C++ services through stable C APIs. The pattern uses
opaque pointer types and version scripts throughout. The Camera and Media NDKs
add `EXPORT`-marked wrapper functions, and the Camera NDK adds
`-fvisibility=hidden`. `libbinder_ndk` relies on its version script alone.
Android 17 QPR2 extends this NDK surface with `libopenxr`, the Memory Budget
Manager APIs in `libandroid`, and Bionic API 38 syscalls and C23 helpers. It also
restores `libmediametrics` stubs and extends artless denylist enforcement to
NativeBridge guest services.

Key source files for further exploration:

| File | Purpose |
|------|---------|
| `build/soong/cc/ndk_library.go` | Stub library generation |
| `build/soong/cc/ndk_headers.go` | Header installation |
| `build/soong/cc/ndk_sysroot.go` | Sysroot assembly |
| `build/soong/cc/ndk_abi.go` | ABI monitoring |
| `build/soong/cc/llndk_library.go` | LL-NDK support |
| `build/soong/cc/vndk.go` | VNDK properties |
| `build/soong/cc/vndk_prebuilt.go` | VNDK snapshots |
| `build/soong/cc/ndk_translation_package.go` | Translation packaging |
| `build/soong/cc/artless_denylist.go` | Native-only NDK denylist stubs |
| `frameworks/av/camera/ndk/` | Camera NDK implementation |
| `frameworks/av/media/ndk/` | Media NDK implementation |
| `frameworks/av/media/libmediametrics/` | MediaMetrics stubs and service client |
| `frameworks/native/libs/binder/ndk/` | Binder NDK implementation |
| `frameworks/native/libs/openxr/` | Platform OpenXR loader (`libopenxr`) |
| `frameworks/native/include/android/memory_budget_manager.h` | Memory Budget Manager NDK |
| `system/linkerconfig/` | Linker namespace configuration |
| `prebuilts/ndk/current/sources/android/` | App glue and CPU features |
