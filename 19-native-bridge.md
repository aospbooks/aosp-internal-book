# Chapter 19: Native Bridge and Binary Translation

Android's **Native Bridge** is the framework that allows applications with native
code compiled for one CPU architecture to run on devices with a different
architecture.  An ARM-only game, for example, can run on an x86 tablet -- or, in
the newest scenario, a RISC-V application can run on an x86_64 host.

This chapter dissects the Native Bridge interface that ART exposes.  It explores
Berberis (Google's open-source binary translator) and examines the
`native_bridge_support` proxy libraries.  It also touches on Intel's
closed-source Houdini translator and looks ahead to RISC-V.

---

## 19.1  NativeBridge Interface

### 19.1.1  Why a Native Bridge Exists

Android's app ecosystem is built on Java/Kotlin, but performance-critical code
is compiled to native shared libraries (`.so` files) through the NDK.  Those
libraries target a specific instruction set -- `armeabi-v7a`, `arm64-v8a`,
`x86`, or `x86_64`.  When a device's ISA does not match the ISA of an app's
native library, a **native bridge** can translate the foreign instructions at
run time.  As a result, the app still works.

From the ART README in `art/libnativebridge/README.md`:

> A native bridge enables apps with native components to run on systems with
> different ISA or ABI.
>
> For example, an application which has only native ARM binaries may run on an
> x86 system if there's a native bridge installed which can translate ARM to
> x86.  This is useful to bootstrap devices with an architecture that is not
> supported by the majority of native apps in the app store.

Key design points:

1. **AOSP defines the interface but does not ship a translator.** The
   `libnativebridge` library is the *host-side glue*; the actual translation
   engine is a separate `.so` loaded at runtime.
2. **The bridge is per-process.** Each Zygote-forked app process can have a
   bridge loaded (or not).
3. **The bridge is transparent to the app.** Once loaded, `System.loadLibrary()`
   and JNI calls work exactly as if the library were native.

### 19.1.2  Source Layout

```
art/libnativebridge/
    Android.bp                     # Build rules
    README.md                      # Overview
    include/
        nativebridge/
            native_bridge.h        # Public C header -- THE interface
    native_bridge.cc               # Implementation
    native_bridge_lazy.cc          # Lazy-loading shim
    libnativebridge.map.txt        # Symbol exports
    tests/                         # Unit tests
    nb-diagram.png                 # Integration diagram
```

### 19.1.3  The NativeBridgeCallbacks Structure

The central contract between ART and a bridge implementation is the
`NativeBridgeCallbacks` structure.  Any bridge implementation must export a
global symbol named `NativeBridgeItf` of this type.  ART discovers it with
`dlsym`:

```c
// art/libnativebridge/native_bridge.cc, line 125
static constexpr const char* kNativeBridgeInterfaceSymbol = "NativeBridgeItf";
```

The structure is defined in
`art/libnativebridge/include/nativebridge/native_bridge.h` (lines 278-553).
Here is the complete callback table with the version in which each field was
introduced:

```c
// art/libnativebridge/include/nativebridge/native_bridge.h
struct NativeBridgeCallbacks {
  // ---- Version 1 (Android L) ----
  uint32_t version;

  bool (*initialize)(const struct NativeBridgeRuntimeCallbacks* runtime_cbs,
                     const char* private_dir, const char* instruction_set);
  void* (*loadLibrary)(const char* libpath, int flag);
  void* (*getTrampoline)(void* handle, const char* name,
                         const char* shorty, uint32_t len);       // deprecated v7
  bool (*isSupported)(const char* libpath);
  const struct NativeBridgeRuntimeValues* (*getAppEnv)(
      const char* instruction_set);

  // ---- Version 2 (signal handling) ----
  bool (*isCompatibleWith)(uint32_t bridge_version);
  NativeBridgeSignalHandlerFn (*getSignalHandler)(int signal);

  // ---- Version 3 (namespace support) ----
  int (*unloadLibrary)(void* handle);
  const char* (*getError)();
  bool (*isPathSupported)(const char* library_path);
  bool (*unused_initAnonymousNamespace)(const char*, const char*);
  struct native_bridge_namespace_t* (*createNamespace)(...);
  bool (*linkNamespaces)(...);
  void* (*loadLibraryExt)(const char* libpath, int flag,
                          struct native_bridge_namespace_t* ns);

  // ---- Version 4 (vendor namespace) ----
  struct native_bridge_namespace_t* (*getVendorNamespace)();

  // ---- Version 5 (runtime namespaces, Android Q) ----
  struct native_bridge_namespace_t* (*getExportedNamespace)(
      const char* name);

  // ---- Version 6 (pre-zygote-fork) ----
  void (*preZygoteFork)();

  // ---- Version 7 (critical native) ----
  void* (*getTrampolineWithJNICallType)(void* handle, const char* name,
      const char* shorty, uint32_t len, enum JNICallType jni_call_type);
  void* (*getTrampolineForFunctionPointer)(const void* method,
      const char* shorty, uint32_t len, enum JNICallType jni_call_type);

  // ---- Version 8 (function pointer identification) ----
  bool (*isNativeBridgeFunctionPointer)(const void* method);

  // ---- Version 9 (generic non-JNI trampolines, Android 17 QPR2) ----
  void* (*getTrampolineGeneric)(void* handle, const char* name,
                                const char* signature);
};
```

Each successive version is an additive extension.  New function pointers are
appended at the end of the struct.  The `version` field tells the host
library which callbacks are safe to call.

### 19.1.4  Version History

| Version | Android | Key addition |
|---------|---------|--------------|
| 1 | L (5.0) | Basic loading and trampolines |
| 2 | L MR1 | Signal handler delegation |
| 3 | N (7.0) | Linker namespace support |
| 4 | O (8.0) | Vendor namespace |
| 5 | Q (10) | Exported namespace lookup |
| 6 | R (11) | `preZygoteFork` for app-zygote cleanup |
| 7 | S (12) | `@CriticalNative` JNI call type |
| 8 | T (13+) | `isNativeBridgeFunctionPointer` |
| 9 | 17 QPR2 | `getTrampolineGeneric` for generic non-JNI trampolines |

The version enum in `native_bridge.cc` (lines 167-186):

```c
enum NativeBridgeImplementationVersion {
  DEFAULT_VERSION = 1,
  SIGNAL_VERSION = 2,
  NAMESPACE_VERSION = 3,
  VENDOR_NAMESPACE_VERSION = 4,
  RUNTIME_NAMESPACE_VERSION = 5,
  PRE_ZYGOTE_FORK_VERSION = 6,
  CRITICAL_NATIVE_SUPPORT_VERSION = 7,
  IDENTIFY_NATIVELY_BRIDGED_FUNCTION_POINTERS_VERSION = 8,
  GENERIC_TRAMPOLINE_VERSION = 9,
};
```

### 19.1.5  The NativeBridgeRuntimeCallbacks -- ART Talks Back

The bridge is not a one-way street.  ART passes a
`NativeBridgeRuntimeCallbacks` structure *to* the bridge during initialization,
giving the translator the ability to query method information from ART:

```c
// art/libnativebridge/include/nativebridge/native_bridge.h, lines 556-587
struct NativeBridgeRuntimeCallbacks {
  const char* (*getMethodShorty)(JNIEnv* env, jmethodID mid);
  uint32_t (*getNativeMethodCount)(JNIEnv* env, jclass clazz);
  uint32_t (*getNativeMethods)(JNIEnv* env, jclass clazz,
                               JNINativeMethod* methods,
                               uint32_t method_count);
};
```

The **shorty** is a compact representation of a method's signature.  `V` is for
void, `I` for int, `L` for an object reference, `J` for long, and so on.
The bridge needs this information to build correct calling-convention
**trampolines** -- wrapper functions that marshal arguments between host and
guest register layouts.

### 19.1.6  State Machine

The bridge progresses through a strict state machine:

```mermaid
stateDiagram-v2
    [*] --> kNotSetup
    kNotSetup --> kOpened : LoadNativeBridge
    kNotSetup --> kClosed : empty filename or error
    kOpened --> kPreInitialized : PreInitializeNativeBridge
    kPreInitialized --> kInitialized : InitializeNativeBridge
    kPreInitialized --> kClosed : init failure
    kInitialized --> kClosed : UnloadNativeBridge
    kOpened --> kClosed : UnloadNativeBridge
```

From `native_bridge.cc` (lines 127-133):

```c
enum class NativeBridgeState {
  kNotSetup,           // Initial state.
  kOpened,             // After successful dlopen.
  kPreInitialized,     // After successful pre-initialization.
  kInitialized,        // After successful initialization.
  kClosed              // Closed or errors.
};
```

### 19.1.7  Loading Sequence -- What Happens During Boot

The complete loading sequence is:

```mermaid
sequenceDiagram
    participant ART as ART Runtime
    participant NB as libnativebridge
    participant Bridge as Bridge .so (e.g. libberberis_riscv64.so)

    ART->>NB: LoadNativeBridge("libberberis_riscv64.so", runtime_cbs)
    NB->>NB: NativeBridgeNameAcceptable() -- validate filename
    NB->>Bridge: OpenSystemLibrary() → dlopen()
    NB->>Bridge: dlsym("NativeBridgeItf")
    NB->>Bridge: isCompatibleWith(NAMESPACE_VERSION)
    NB->>NB: state = kOpened

    ART->>NB: PreInitializeNativeBridge(app_data_dir, isa)
    NB->>NB: Build code_cache path
    NB->>NB: state = kPreInitialized

    Note over ART: Zygote forks app process

    ART->>NB: InitializeNativeBridge(env, isa)
    NB->>NB: mkdir code_cache dir
    NB->>Bridge: callbacks->initialize(runtime_cbs, code_cache, isa)
    NB->>NB: SetupEnvironment() -- set os.arch
    NB->>NB: state = kInitialized
```

Let us walk through the most important function, `LoadNativeBridge`, from
`native_bridge.cc` (lines 281-345):

```c
bool LoadNativeBridge(const char* nb_library_filename,
                      const NativeBridgeRuntimeCallbacks* runtime_cbs) {
  // ...
  if (!NativeBridgeNameAcceptable(nb_library_filename)) {
    CloseNativeBridge(true);
  } else {
    void* handle = OpenSystemLibrary(nb_library_filename, RTLD_LAZY);
    if (handle != nullptr) {
      g_callbacks = reinterpret_cast<NativeBridgeCallbacks*>(
          dlsym(handle, kNativeBridgeInterfaceSymbol));
      if (g_callbacks != nullptr) {
        if (isCompatibleWith(NAMESPACE_VERSION)) {
          g_native_bridge_handle = handle;
        } else {
          // reject incompatible version
        }
      }
    }
    // ...
    g_runtime_callbacks = runtime_cbs;
    g_state = NativeBridgeState::kOpened;
  }
  return g_state == NativeBridgeState::kOpened;
}
```

Key observations:

1. The filename is validated character-by-character -- only `[a-zA-Z0-9._-]` is
   allowed, and the first character must be alphabetic (lines 210-256).
2. `OpenSystemLibrary` uses `android_dlopen_ext` to open from the system
   namespace on device, or plain `dlopen` on host (lines 93-113).
3. The compatibility check (`isCompatibleWith(NAMESPACE_VERSION)`) rejects
   outright only a bridge that reports version 0.  A v1 bridge is always
   treated as compatible (the check falls through to `return true`).  A
   v2+ bridge decides for itself, through its own `isCompatibleWith()` callback,
   whether it supports `NAMESPACE_VERSION` (3).

### 19.1.8  NeedsNativeBridge -- The ISA Check

When Zygote prepares to load a library, it first asks whether a bridge is
needed:

```c
// native_bridge.cc, line 347
bool NeedsNativeBridge(const char* instruction_set) {
  return strncmp(instruction_set, ABI_STRING,
                 strlen(ABI_STRING) + 1) != 0;
}
```

`ABI_STRING` is a compile-time constant for the host architecture (e.g.
`"x86_64"`).  If the app's ISA is `"riscv64"` and the device is `x86_64`, the
function returns `true` and ART routes the library load through the bridge.

### 19.1.9  Trampoline Dispatch

The trampoline mechanism is how JNI calls cross the ISA boundary.  When ART
resolves a native method, it calls:

```c
// native_bridge.cc, lines 531-548
void* NativeBridgeGetTrampoline2(
    void* handle, const char* name, const char* shorty,
    uint32_t len, JNICallType jni_call_type) {
  // ...
  if (isCompatibleWith(CRITICAL_NATIVE_SUPPORT_VERSION)) {
    return g_callbacks->getTrampolineWithJNICallType(
        handle, name, shorty, len, jni_call_type);
  }
  return g_callbacks->getTrampoline(handle, name, shorty, len);
}
```

The `JNICallType` enum distinguishes:

- `kJNICallTypeRegular` (1) -- standard JNI with `JNIEnv*` and `jobject` /
  `jclass` implicit parameters.
- `kJNICallTypeCriticalNative` (2) -- `@CriticalNative` methods with no JNI
  overhead, no implicit parameters.

Version 7 added `getTrampolineWithJNICallType` specifically because
`@CriticalNative` methods have a fundamentally different calling convention.
They pass no `JNIEnv*` or `jobject`, and the bridge must not inject them.

Android 17 QPR2 adds Version 9 (`GENERIC_TRAMPOLINE_VERSION`) with
`NativeBridgeGetTrampolineGeneric` (`native_bridge.cc`, lines 701-722) for
non-JNI native entry points.  Callers pass a compact generic signature such as
`v`, `i`, `l`, `f`, `d`, or optional typed pointers like `p{JavaVM}`
(`native_bridge.h`, lines 532-552).  When the loaded bridge reports version 8
or earlier, `libnativebridge` translates the signature to a shorty.  It then
falls back to `NativeBridgeGetTrampoline2` with `kJNICallTypeCriticalNative`.
Special names such as `JNI_OnLoad` and `ANativeActivity_onCreate` stay on the
null-shorty path.

### 19.1.10  Linker Namespace Integration

Starting with version 3, the native bridge mirrors Android's linker namespace
system.  Each namespace-related function in `NativeBridgeCallbacks` has an exact
counterpart in the dynamic linker:

| NativeBridge callback | Dynamic linker equivalent |
|---|---|
| `createNamespace` | `android_create_namespace` |
| `linkNamespaces` | `android_link_namespaces` |
| `loadLibraryExt` | `android_dlopen_ext` |
| `getExportedNamespace` | `android_get_exported_namespace` |

This parallel design makes sure that guest libraries see the same isolation
boundaries as host libraries.  Vendor code cannot access platform internals,
and platform libraries are separated from app libraries.

The namespace operations are all gated on version checking:

```c
// native_bridge.cc, lines 625-645
native_bridge_namespace_t* NativeBridgeCreateNamespace(...) {
  if (NativeBridgeInitialized()) {
    if (isCompatibleWith(NAMESPACE_VERSION)) {
      return g_callbacks->createNamespace(...);
    }
  }
  return nullptr;
}
```

### 19.1.11  Build Configuration

The library name is set via a system property during product configuration.
From `frameworks/libs/binary_translation/enable_riscv64_to_x86_64.mk`
(lines 24-25):

```makefile
PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.native.bridge=libberberis_riscv64.so
```

Other relevant properties:

```makefile
PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.isa.riscv64=x86_64 \
    ro.enable.native.bridge.exec=1
```

`ro.dalvik.vm.isa.riscv64=x86_64` tells the package manager which host ISA
can translate `riscv64` guest code.  `ro.enable.native.bridge.exec=1` enables
the standalone program runner for non-Android executables.

### 19.1.12  Architecture Diagram

The complete architecture of the NativeBridge layer:

```mermaid
graph TB
    subgraph "App Process"
        APP["Java / Kotlin App"]
        ART["ART Runtime"]
        NB["libnativebridge.so"]
        BRIDGE["Bridge .so<br/>(e.g. libberberis_riscv64.so)"]
        GUEST_LIB["Guest .so<br/>(e.g. libgame.so, riscv64)"]
    end

    APP -->|"System.loadLibrary()"| ART
    ART -->|"NeedsNativeBridge()?"| NB
    NB -->|"callbacks->loadLibraryExt()"| BRIDGE
    BRIDGE -->|"guest linker dlopen"| GUEST_LIB
    ART -->|"native method call"| NB
    NB -->|"callbacks->getTrampoline()"| BRIDGE
    BRIDGE -->|"trampoline → translate → execute"| GUEST_LIB

    style NB fill:#e1f5fe
    style BRIDGE fill:#fff3e0
    style GUEST_LIB fill:#fce4ec
```

---

## 19.2  Berberis: Google's Binary Translator

### 19.2.1  Overview

**Berberis** is Google's open-source reference implementation of the
NativeBridge interface.  It is a dynamic binary translator that enables Android
apps with RISC-V 64-bit native code to run on x86_64 devices or emulators.

From `frameworks/libs/binary_translation/README.md` (line 1):

> Dynamic binary translator to run Android apps with riscv64 native code on
> x86_64 devices or emulators.

The name "Berberis" comes from a genus of shrubs.  The project's public mailing
list is `berberis-discuss@googlegroups.com`.

The source tree lives at:

```
frameworks/libs/binary_translation/
```

### 19.2.2  Directory Map

In Android 17 the binary translation tree was reorganized.  Every module that
makes up the CPU-emulation core was moved under a single new top-level
`cpu_emulation/` directory (commit "cpu_emulation: consolidate modules under new
directory", `Bug: 476465845`).  Before the move the decoder, interpreter, the
two JIT tiers, the IR backend, the assembler, and the intrinsics each sat at the
top level.  Now they are siblings under `cpu_emulation/`.  This makes the
boundary between *the engine that emulates a guest CPU* and *the runtime that
hosts it* explicit.

The translator dispatcher itself was also split out of
`runtime/` into its own `cpu_emulation/translator/` module.  Section 19.8
walks the three-tier engine that lives there.

```
frameworks/libs/binary_translation/
    Android.bp              # Top-level build
    README.md               # Getting started
    OWNERS
    berberis_config.mk      # Product package lists
    enable_riscv64_to_x86_64.mk  # Product configuration

    # ---- CPU Emulation Core (Android 17 consolidation) ----
    cpu_emulation/
        decoder/            # Instruction decoder (RISC-V → IR)
            include/berberis/decoder/riscv64/
                decoder.h   # Template-based decoder
        interpreter/        # Instruction-by-instruction interpreter
            riscv64/
                interpreter-main.cc
                interpreter.h
                interpreter-demultiplexers.cc
                interpreter-V*.cc   # Vector instruction handlers
        lite_translator/    # Lightweight JIT: riscv64 → x86_64
            riscv64_to_x86_64/
                lite_translator.cc
                lite_translate_region.cc
        heavy_optimizer/    # Optimizing JIT (region-based)
            riscv64/
        translator/         # Tier dispatcher (split out of runtime/ in 17)
            include/berberis/translator/translator.h
            riscv64/
                translator.cc            # Arch-independent init
                translator_x86_64.cc     # Three-tier dispatch (host=x86_64)
                translator_arm64.cc       # Interpreter-only (host=arm64)
        backend/            # x86_64 code generation (IR → machine code)
            x86_64/
            common/
            gen_lir.py      # LIR generation script
        assembler/          # x86_64 / RISC-V assembler (optimizing jump pass)
        code_gen_lib/       # Per direction code-gen helpers (riscv64_to_x86_64, arm64_to_x86_64, ...)
        cpu_emulation_library/  # Per-host execution entry stubs (split from runtime_library in 17 QPR2)
        device_arch_info/   # Architecture information (moved under cpu_emulation in 17 QPR2)
        intrinsics/         # Optimized instruction implementations
        insn_tests/         # Per-ISA instruction conformance tests
        vixl_tests/         # Host-run tests validating ARM64 guest emulation against VIXL
    exec_region/            # Executable memory management

    # ---- Guest Environment ----
    guest_state/            # CPU register state
        riscv64/
            include/berberis/guest_state/
                guest_state_arch.h   # RISC-V register definitions
        include/berberis/guest_state/
            guest_addr.h            # GuestAddr type
            guest_state_opaque.h    # ThreadState interface
    guest_abi/              # ABI conversion (calling conventions)
        riscv64/
    guest_loader/           # ELF loading for guest binaries
        guest_loader.cc     # Main loader logic
        app_process.cc      # Guest app_process handling
    guest_os_primitives/    # Thread management, signals, mmap

    # ---- JNI Bridge ----
    jni/                    # JNI trampoline generation
        jni_trampolines.cc
        guest_jni_trampolines.cc
        gen_jni_trampolines.py
        api.json

    # ---- Native Bridge Integration ----
    native_bridge/          # NativeBridgeCallbacks implementation
        native_bridge.cc    # The NativeBridgeItf export
        native_bridge.h     # Local copy of callback struct

    # ---- API Proxies ----
    android_api/            # Host-side proxy implementations
        libEGL/   libGLESv1_CM/   libGLESv2/   libGLESv3/
        libaaudio/  libamidi/  libandroid/  libandroid_runtime/
        libbinder_ndk/  libc/  libcamera2ndk/  libjnigraphics/
        libm/  libmediandk/  libnativehelper/  libnativewindow/
        libneuralnetworks/  libvulkan/  libOpenMAXAL/
        libOpenSLES/  libwebviewchromium_plat_support/

    # ---- Supporting Infrastructure ----
    proxy_loader/           # Proxy library discovery & loading
    runtime/                # Initialization, guest entry, per-direction subdirs
    runtime_primitives/     # Translation cache, trampolines
    calling_conventions/    # ABI parameter passing rules
    kernel_api/             # Syscall emulation
    native_activity/        # ANativeActivity wrapping
    tiny_loader/            # Lightweight ELF loader
    program_runner/         # Standalone binary runner
    base/                   # Utility library
    tools/                  # Development utilities
    tests/                  # Integration tests
    test_utils/             # Test infrastructure
    prebuilt/               # Prebuilt binaries
    docs/                   # Internal documentation
    instrument/             # Instrumentation support
```

### 19.2.3  Translation Pipeline

Berberis uses a multi-tier translation strategy:

```mermaid
graph LR
    GUEST["Guest RISC-V<br/>instruction bytes"] --> DECODE["Decoder<br/>(template)"]
    DECODE --> INTERP["Interpreter<br/>(single-step)"]
    DECODE --> LITE["Lite Translator<br/>(basic JIT)"]
    DECODE --> HEAVY["Heavy Optimizer<br/>(optimizing JIT)"]

    INTERP --> EXEC["Execute on<br/>host x86_64"]
    LITE --> HOSTCODE["x86_64 machine code"]
    HEAVY --> HOSTCODE
    HOSTCODE --> EXEC

    style DECODE fill:#e8f5e9
    style INTERP fill:#fff3e0
    style LITE fill:#e3f2fd
    style HEAVY fill:#f3e5f5
```

**Tier 1 -- Interpreter:** Each guest instruction is decoded and executed
one at a time.  This is the fallback path and the simplest to maintain.  It
handles all instructions including uncommon vector operations.

**Tier 2 -- Lite Translator:** A lightweight JIT compiler that translates
short regions of RISC-V code into x86_64 machine code.  Lower overhead than
the interpreter but generates less-optimized code.

**Tier 3 -- Heavy Optimizer:** A region-based optimizing JIT that performs
register allocation, dead code elimination, and other classic compiler
optimizations.  Used for hot code paths.

### 19.2.4  The Decoder

The decoder is a C++ template class that takes an `InsnConsumer` type parameter.
The same decoder template powers both the interpreter (where the consumer
executes semantics immediately) and the translators (where the consumer emits
host instructions).

From `frameworks/libs/binary_translation/cpu_emulation/decoder/include/berberis/decoder/riscv64/decoder.h`
(lines 35-37):

```cpp
template <class InsnConsumer>
class Decoder {
 public:
  explicit Decoder(InsnConsumer* insn_consumer)
      : insn_consumer_(insn_consumer) {}
```

The decoder defines enumerations for every RISC-V opcode family.  A sampling of
the `OpOpcode` enum (lines 92-127):

```cpp
enum class OpOpcode : uint16_t {
  kAdd = 0b0000'000'000,
  kSub = 0b0100'000'000,
  kSll = 0b0000'000'001,
  kSlt = 0b0000'000'010,
  kXor = 0b0000'000'100,
  kSrl = 0b0000'000'101,
  kSra = 0b0100'000'101,
  kOr  = 0b0000'000'110,
  kAnd = 0b0000'000'111,
  kMul = 0b0000'001'000,
  kDiv = 0b0000'001'100,
  // ... Zba/Zbb/Zbs bit-manipulation extensions
  kSh1add = 0b0010'000'010,
  kSh2add = 0b0010'000'100,
  kSh3add = 0b0010'000'110,
  kBclr   = 0b0100'100'001,
  kBext   = 0b0100'100'101,
  // ...
};
```

The decoder supports:

- **RV64GCV**: Base integer, multiplication/division, atomic, compressed,
  single/double float, and vector extensions.
- **Zba/Zbb/Zbs**: Bit manipulation extensions (address generation, basic bit
  operations, single-bit operations).
- **Compressed instructions**: 16-bit encodings that the decoder transparently
  expands.

### 19.2.5  The Interpreter

The interpreter is the simplest execution backend.  In
`frameworks/libs/binary_translation/cpu_emulation/interpreter/riscv64/interpreter-main.cc`:

```cpp
void InterpretInsn(ThreadState* state) {
  GuestAddr pc = state->cpu.insn_addr;

  Interpreter interpreter(state);
  SemanticsPlayer sem_player(&interpreter);
  Decoder decoder(&sem_player);
  uint8_t insn_len = decoder.Decode(ToHostAddr<const uint16_t>(pc));
  interpreter.FinalizeInsn(insn_len);
}
```

The execution model:

1. Read `insn_addr` from the guest CPU state.
2. Wrap the `Interpreter` in a `SemanticsPlayer` that maps decoded fields to
   semantic operations.
3. Feed the `SemanticsPlayer` to the `Decoder` template.
4. The decoder calls the appropriate `SemanticsPlayer` method, which calls the
   `Interpreter` method, which reads/writes guest registers in `ThreadState`.
5. `FinalizeInsn` advances the program counter by `insn_len` bytes.

This is a classic **decode-dispatch** interpreter.  For vector instructions,
the implementation is split across multiple files:

```
interpreter-VLoadIndexedArgs.cc
interpreter-VLoadStrideArgs.cc
interpreter-VLoadUnitStrideArgs.cc
interpreter-VOpFVfArgs.cc
interpreter-VOpFVvArgs.cc
interpreter-VOpIViArgs.cc
interpreter-VOpIVvArgs.cc
interpreter-VOpIVxArgs.cc
interpreter-VOpMVvArgs.cc
interpreter-VOpMVxArgs.cc
interpreter-VStoreIndexedArgs.cc
interpreter-VStoreStrideArgs.cc
interpreter-VStoreUnitStrideArgs.cc
```

From the README:

> Supported extensions include Zb* (bit manipulation) and most of Zv (vector).
> Some less commonly used vector instructions are not yet implemented, but
> Android CTS and some Android apps run with the current set of implemented
> instructions.

### 19.2.6  Guest State

The guest CPU state is the fundamental data structure that holds a
RISC-V core's register file.  It is defined per-architecture.

From `frameworks/libs/binary_translation/guest_state/include/berberis/guest_state/guest_addr.h`:

```cpp
using GuestAddr = uintptr_t;

constexpr GuestAddr kNullGuestAddr = {};

template <typename T>
inline GuestAddr ToGuestAddr(T* addr) {
  return reinterpret_cast<GuestAddr>(addr);
}

template <typename T>
inline T* ToHostAddr(GuestAddr addr) {
  return reinterpret_cast<T*>(addr);
}
```

Since Berberis currently targets 64-bit guest on 64-bit host, `GuestAddr` is
simply `uintptr_t` -- guest and host pointers are the same size.  This
simplifies the address-space mapping considerably.

The RISC-V `CPUState` is defined in a shared header (included from
`native_bridge_support`) and wrapped with convenience accessors in
`guest_state/riscv64/include/berberis/guest_state/guest_state_arch.h`.

The register file:

```cpp
constexpr uint32_t kNumGuestRegs = std::size(CPUState{}.x);     // 32
constexpr uint32_t kNumGuestFpRegs = std::size(CPUState{}.f);   // 32
```

ABI-named register constants for RISC-V (lines 213-244):

```cpp
constexpr uint8_t RA  = 1;    // Return address
constexpr uint8_t SP  = 2;    // Stack pointer
constexpr uint8_t GP  = 3;    // Global pointer
constexpr uint8_t TP  = 4;    // Thread pointer
constexpr uint8_t T0  = 5;    // Temporary 0
constexpr uint8_t A0  = 10;   // Argument 0 / return value
constexpr uint8_t A1  = 11;   // Argument 1 / return value
constexpr uint8_t A7  = 17;   // Argument 7 (syscall number)
constexpr uint8_t S0  = 8;    // Saved 0 / frame pointer
```

Templated register access:

```cpp
template <uint8_t kIndex>
inline uint64_t GetXReg(const CPUState& state) {
  static_assert(kIndex > 0);   // x0 is hardwired to zero
  static_assert(kIndex < std::size(CPUState{}.x));
  return state.x[kIndex];
}

template <uint8_t kIndex>
inline void SetXReg(CPUState& state, uint64_t val) {
  static_assert(kIndex > 0);
  static_assert(kIndex < std::size(CPUState{}.x));
  state.x[kIndex] = val;
}
```

The `ThreadState` structure wraps `CPUState` and adds process-level metadata:

```cpp
// guest_state/riscv64/include/berberis/guest_state/guest_state_arch.h
struct ThreadState {
  CPUState cpu;
  alignas(config::kScratchAreaAlign)
      uint8_t intrinsics_scratch_area[config::kScratchAreaSize];
  GuestThread* thread;
  std::atomic<uint_least8_t> pending_signals_status;
  GuestThreadResidence residence;
  void* instrument_data;
  void* thread_state_storage;
};
```

The `residence` field tracks whether the thread is currently executing inside
generated (translated) code or outside it -- essential for signal handling and
garbage collection safepoints.

CSR (Control and Status Register) support for RISC-V:

```cpp
enum class CsrName {
  kFFlags = 0b00'00'0000'0001,   // FP exception flags
  kFrm    = 0b00'00'0000'0010,   // FP rounding mode
  kFCsr   = 0b00'00'0000'0011,   // FP control/status
  kVstart = 0b00'00'0000'1000,   // Vector start index
  kVxsat  = 0b00'00'0000'1001,   // Vector fixed-point saturation
  kVxrm   = 0b00'00'0000'1010,   // Vector fixed-point rounding mode
  kVcsr   = 0b00'00'0000'1111,   // Vector control/status
  kCycle  = 0b11'00'0000'0000,   // Cycle counter (read-only)
  kVl     = 0b11'00'0010'0000,   // Vector length (read-only)
  kVtype  = 0b11'00'0010'0001,   // Vector type (read-only)
  kVlenb  = 0b11'00'0010'0010,   // Vector length in bytes (read-only)
};
```

### 19.2.7  Guest Loader

The `GuestLoader` class manages loading guest ELF binaries.  It handles three
files: the main executable, the VDSO (virtual dynamic shared object), and the
dynamic linker.

From `frameworks/libs/binary_translation/guest_loader/include/berberis/guest_loader/guest_loader.h`:

```cpp
class GuestLoader {
 public:
  static GuestLoader* StartAppProcessInNewThread(std::string* error_msg);
  static void StartExecutable(const char* main_executable_path,
                               const char* vdso_path,
                               const char* loader_path,
                               size_t argc, const char* argv[],
                               char* envp[], std::string* error_msg);
  static GuestLoader* GetInstance();

  void* DlOpen(const char* libpath, int flags);
  void* DlOpenExt(const char* libpath, int flags,
                   const android_dlextinfo* extinfo);
  GuestAddr DlSym(void* handle, const char* name);
  android_namespace_t* CreateNamespace(...);
  android_namespace_t* GetExportedNamespace(const char* name);
  bool LinkNamespaces(...);
  // ...
};
```

The initialization sequence in `guest_loader.cc` (lines 265-341):

```mermaid
sequenceDiagram
    participant NB as NativeBridge
    participant GL as GuestLoader
    participant TL as TinyLoader
    participant VDSO as VDSO ELF
    participant LINKER as Guest Linker

    NB->>GL: CreateInstance(app_process, vdso, linker)
    GL->>TL: LoadFromFile(main_executable)
    GL->>TL: LoadFromFile(vdso)
    GL->>GL: InitializeVdso() -- hook trace, intercept, post_init
    GL->>TL: LoadFromFile(guest_linker)
    GL->>GL: InitializeLinker() -- hook callbacks
    GL->>GL: Store as singleton
    NB->>GL: StartGuestMainThread()
    GL->>GL: std::thread → StartGuestExecutableImpl()
    GL->>GL: InitKernelArgs() -- set up stack
    GL->>GL: ExecuteGuestCall() -- enter translation
```

Key points:

1. **TinyLoader** is a minimal ELF loader that maps guest binaries into the
   process address space using `mmap` with `kLibraryAlignment`.
2. The **VDSO** provides trampolines for guest-to-host callbacks like tracing
   and symbol interception.  `InitializeVdso()` patches several VDSO symbols
   to call host functions:
   - `native_bridge_trace` -- forwarded to `TraceCallback`
   - `native_bridge_intercept_symbol` -- forwarded to `InterceptGuestSymbolCallback`
   - `native_bridge_post_init` -- forwarded to `PostInitCallback`
3. The **guest linker** (`linker64`) runs as guest code and handles `dlopen`,
   `dlsym`, and namespace operations for guest libraries.  Berberis intercepts
   its key functions through `LinkerCallbacks`.

The `LinkerCallbacks` structure mirrors Android's dynamic linker API:

```cpp
struct LinkerCallbacks {
  using android_create_namespace_fn_t = android_namespace_t* (*)(...);
  using android_dlopen_ext_fn_t = void* (*)(...);
  using android_get_exported_namespace_fn_t =
      android_namespace_t* (*)(const char* name);
  using dlsym_fn_t = void* (*)(void* handle, const char* symbol,
                                const void* caller_addr);
  // ... and more
};
```

### 19.2.8  The NativeBridge Implementation in Berberis

Berberis implements the NativeBridge interface in
`frameworks/libs/binary_translation/native_bridge/native_bridge.cc`.  The
crucial export at the bottom of the file (lines 645-668):

```cpp
extern "C" {
android::NativeBridgeCallbacks NativeBridgeItf = {
    kNativeBridgeCallbackVersion,     // 8
    &native_bridge_initialize,
    &native_bridge_loadLibrary,
    &native_bridge_getTrampoline,
    &native_bridge_isSupported,
    &native_bridge_getAppEnv,
    &native_bridge_isCompatibleWith,
    &native_bridge_getSignalHandler,
    &native_bridge_unloadLibrary,
    &native_bridge_getError,
    &native_bridge_isPathSupported,
    &native_bridge_initAnonymousNamespace,
    &native_bridge_createNamespace,
    &native_bridge_linkNamespaces,
    &native_bridge_loadLibraryExt,
    &native_bridge_getVendorNamespace,
    &native_bridge_getExportedNamespace,
    &native_bridge_preZygoteFork,
    &native_bridge_getTrampolineWithJNICallType,
    &native_bridge_getTrampolineForFunctionPointer,
    &native_bridge_isNativeBridgeFunctionPointer,
};
}
```

The version is set at compile time (lines 91-93):

```cpp
const constexpr uint32_t kNativeBridgeCallbackMinVersion = 2;
const constexpr uint32_t kNativeBridgeCallbackVersion = 8;
const constexpr uint32_t kNativeBridgeCallbackMaxVersion =
    kNativeBridgeCallbackVersion;
```

In Android 17 QPR2, Berberis still exports version 8 even though
`art/libnativebridge` added version 9 (`getTrampolineGeneric`).  When callers
use `NativeBridgeGetTrampolineGeneric`, `libnativebridge` falls back to
Berberis's v7/v8 `getTrampolineWithJNICallType` path.

### 19.2.9  Dual Namespace Architecture

Berberis maintains **two parallel linker namespaces** for every logical
namespace -- one for guest libraries and one for host libraries:

```cpp
// native_bridge/native_bridge.cc, lines 77-81
struct native_bridge_namespace_t {
  android_namespace_t* guest_namespace;
  android_namespace_t* host_namespace;
};
```

This dual-namespace design is critical.  When ART asks the bridge to create a
namespace, Berberis creates both:

```cpp
native_bridge_namespace_t* BerberisNativeBridge::CreateNamespace(
    const char* name, ..., native_bridge_namespace_t* parent_ns) {
  auto* host_namespace = android_create_namespace(
      name, ..., parent_ns->host_namespace);
  auto* guest_namespace = guest_loader_->CreateNamespace(
      name, ..., parent_ns->guest_namespace);
  return CreateNativeBridgeNamespace(host_namespace, guest_namespace);
}
```

When loading a library, the system first tries the guest namespace.  If the
guest loader fails (the library does not exist for the guest ISA), Berberis
falls back to the host namespace:

```cpp
void* BerberisNativeBridge::LoadLibrary(const char* libpath, int flags,
    const native_bridge_namespace_t* ns) {
  void* handle = LoadGuestLibrary(libpath, flags, ns);
  if (handle != nullptr) return handle;

  // http://b/206676167: Do not fallback to host for libRS.so
  if (berberis::Basename(libpath) == "libRS.so") return handle;

  // ... (fill extinfo with ns->host_namespace when ns != nullptr)

  // Try falling back to host loader.
  handle = android_dlopen_ext(libpath, flags, extinfo);
  if (handle != nullptr) {
    AddHostLibrary(handle);  // Track as host handle
  }
  return handle;
}
```

The in-source rationale for this fallback (see the `CreateNamespace` comment at
`frameworks/libs/binary_translation/native_bridge/native_bridge.cc:243-253` and
bug b/308371292) is twofold.  Android SDK libraries have no good mechanism for
shipping JNI libraries.  So such a library often lives in the system search path
and is only resolvable through the host system linker namespace.  This is also
why the guest search path is preserved for the host namespace.

And apps
sometimes drop libraries of one architecture into the folder of another (x86_64
binaries under an `arm64` directory, say).  Those load fine when the architecture
happens to match the host.  One library is explicitly excluded from the
fallback: `libRS.so` never resolves to a host binary (b/206676167).

```mermaid
graph TB
    subgraph "Namespace Pair"
        direction LR
        GNS["Guest Namespace<br/>(riscv64 libraries)"]
        HNS["Host Namespace<br/>(x86_64 libraries)"]
    end

    LOAD["LoadLibrary()"]
    LOAD -->|"1. Try guest"| GNS
    GNS -->|"found"| GUEST_LIB["Guest .so"]
    GNS -->|"not found"| HNS
    HNS -->|"found"| HOST_LIB["Host .so"]

    style GNS fill:#e8f5e9
    style HNS fill:#e3f2fd
```

### 19.2.10  JNI Trampolines

The JNI trampoline system is the most intricate part of the bridge.  When ART
calls a native method in a guest library, it passes through a host-side
**trampoline** that:

1. Converts the host calling convention to the guest calling convention.
2. Translates `JNIEnv*` and `JavaVM*` pointers between host and guest
   representations.
3. Invokes the guest function through the translation engine.
4. Converts the return value back to the host convention.

From `frameworks/libs/binary_translation/jni/jni_trampolines.cc`:

```cpp
HostCode WrapGuestJNIFunction(GuestAddr pc,
                               const char* shorty,
                               const char* name,
                               bool has_jnienv_and_jobject) {
  const size_t size = strlen(shorty);
  char signature[size + 3];  // env, clazz, trailing zero
  ConvertDalvikShortyToWrapperSignature(
      signature, sizeof(signature), shorty, has_jnienv_and_jobject);
  auto guest_runner = has_jnienv_and_jobject
      ? RunGuestJNIFunction : RunGuestCall;
  return WrapGuestFunctionImpl(pc, signature, guest_runner, name);
}
```

The **shorty-to-wrapper conversion** maps Dalvik type characters to wrapper
type characters:

```cpp
char ConvertDalvikTypeCharToWrapperTypeChar(char c) {
  switch (c) {
    case 'V': return 'v';  // void
    case 'Z': return 'z';  // boolean
    case 'B': return 'b';  // byte
    case 'I': return 'i';  // int
    case 'L': return 'p';  // object → pointer
    case 'J': return 'l';  // long
    case 'F': return 'f';  // float
    case 'D': return 'd';  // double
    // ...
  }
}
```

For a JNI method `jint foo(JNIEnv*, jobject, jint, jfloat)` with shorty
`"IIF"`, the wrapper signature becomes `"ippif"` -- return int, two pointers
(env + jobject), int, float.

**JNIEnv translation** is particularly complex.  The guest `JNIEnv*` is not
the same as the host `JNIEnv*`.  This is because the function pointer table needs to
contain trampolines that convert guest calls back to host JNI calls.  Berberis
maintains per-thread bidirectional mappings:

```cpp
GuestType<JNIEnv*> ToGuestJNIEnv(JNIEnv* host_jni_env) {
  // Wrap host JNI functions (once)
  if (g_jni_env_wrapped == 0) {
    WrapJNIEnv(host_jni_env);
    g_jni_env_wrapped = 1;
  }
  // Create per-thread mapping
  std::lock_guard<std::mutex> lock(g_jni_guard_mutex);
  pid_t thread_id = GettidSyscall();
  JNIEnvMapping& mapping = g_jni_env_mappings[thread_id];
  // ... lookup or create mapping
}
```

Similarly, `JavaVM*` is wrapped:

```cpp
void WrapJavaVM(void* java_vm) {
  HostCode* vtable = *reinterpret_cast<HostCode**>(java_vm);
  WrapHostFunctionImpl(vtable[3], DoJavaVMTrampoline_DestroyJavaVM, ...);
  WrapHostFunctionImpl(vtable[4], DoJavaVMTrampoline_AttachCurrentThread, ...);
  WrapHostFunctionImpl(vtable[5], DoJavaVMTrampoline_DetachCurrentThread, ...);
  WrapHostFunctionImpl(vtable[6], DoJavaVMTrampoline_GetEnv, ...);
  WrapHostFunctionImpl(vtable[7],
      DoJavaVMTrampoline_AttachCurrentThreadAsDaemon, ...);
}
```

Each `JavaVM` vtable entry is replaced with a trampoline that converts between
guest and host representations.

### 19.2.11  JNI_OnLoad Handling

When a guest library is loaded, the bridge needs to intercept `JNI_OnLoad` to
convert the `JavaVM*` parameter:

```cpp
template <typename FnT>
void ConvertJavaVMToGuest(GuestArgumentBuffer* buf) {
  auto host_java_vm = HostArgumentsValues<FnT>(buf).template get<0>();
  auto&& guest_java_vm = GuestArgumentsReferences<FnT>(buf).template get<0>();
  guest_java_vm = ToGuestJavaVM(host_java_vm);
}

void RunGuestJNIOnLoad(GuestAddr pc, GuestArgumentBuffer* buf) {
  ConvertJavaVMToGuest<decltype(JNI_OnLoad)>(buf);
  RunGuestCall(pc, buf);
}

HostCode WrapGuestJNIOnLoad(GuestAddr pc) {
  return WrapGuestFunctionImpl(pc, "ipp", RunGuestJNIOnLoad, "JNI_OnLoad");
}
```

The wrapper is registered during JNI initialization:

```cpp
void InitializeJNI() {
  RegisterKnownGuestFunctionWrapper("JNI_OnLoad", WrapGuestJNIOnLoad);
}
```

### 19.2.12  Trampoline Request Flow

The complete flow when ART resolves a native method:

```mermaid
sequenceDiagram
    participant ART as ART Runtime
    participant NB as libnativebridge
    participant BB as Berberis NativeBridge
    participant JNI as JNI Trampolines
    participant TRANS as Translation Engine
    participant GUEST as Guest Code

    ART->>NB: NativeBridgeGetTrampoline2(handle, "nativeAdd", "III", 3, Regular)
    NB->>BB: getTrampolineWithJNICallType(...)
    BB->>BB: DlSym(handle, "nativeAdd") → guest_addr
    BB->>JNI: WrapGuestJNIFunction(guest_addr, "III", "nativeAdd", true)
    JNI->>JNI: ConvertDalvikShortyToWrapperSignature("III" → "ippii")
    JNI->>JNI: WrapGuestFunctionImpl(guest_addr, "ippii", RunGuestJNIFunction)
    JNI-->>ART: Return host function pointer (trampoline)

    Note over ART: Later, when Java calls nativeAdd()...

    ART->>JNI: Call trampoline(JNIEnv*, jobject, int, int)
    JNI->>JNI: ToGuestJNIEnv(host_env)
    JNI->>TRANS: RunGuestCall(guest_addr, argument_buffer)
    TRANS->>GUEST: Decode & execute riscv64 instructions
    GUEST-->>TRANS: Return value in a0
    TRANS-->>JNI: Return value in argument_buffer
    JNI-->>ART: Return jint result
```

### 19.2.13  Proxy Loader

A guest library can call a function that exists in a system library (like
`libEGL.so` or `libc.so`). Such a call must be redirected to a host-side
**proxy** that handles the ISA translation.

From `frameworks/libs/binary_translation/proxy_loader/proxy_loader.cc`:

```cpp
bool LoadProxyLibrary(ProxyLibraryBuilder* builder,
                      const char* library_name,
                      const char* proxy_prefix) {
  std::string proxy_name = proxy_prefix;
  proxy_name += library_name;
  void* proxy = dlopen(proxy_name.c_str(), RTLD_NOW | RTLD_LOCAL);
  // ...
  using InitProxyLibraryFunc = void (*)(ProxyLibraryBuilder*);
  InitProxyLibraryFunc init = reinterpret_cast<InitProxyLibraryFunc>(
      dlsym(proxy, "InitProxyLibrary"));
  init(builder);
}

void InterceptGuestSymbol(GuestAddr addr, const char* library_name,
                           const char* name, const char* proxy_prefix) {
  // ...
  if (res.second && !LoadProxyLibrary(&res.first->second, library_name,
                                       proxy_prefix)) {
    FATAL("Unable to load library \"%s\"", library_name);
  }
  res.first->second.InterceptSymbol(addr, name);
}
```

For each system library, there is a corresponding proxy:
`libberberis_proxy_libc.so`, `libberberis_proxy_libEGL.so`, and so on.  These
are built from the `android_api/` subdirectories.

### 19.2.14  Runtime Initialization

The Berberis runtime is initialized through `InitBerberis()`, in
`frameworks/libs/binary_translation/runtime/berberis.cc` (lines 39-57):

```cpp
// runtime/berberis.cc
bool InitBerberisUnsafe() {
  InitLargeMmap();
  InitHostEntries();
  Tracing::Init();
  InitGuestThreadManager();
  InitGuestFunctionWrapper(&IsAddressGuestExecutable);
  InitTranslator();
  InitGuestSignalHandling();
  InitGuestArch();
  return true;
}

void InitBerberis() {
  // C++11 guarantees this is called only once and is thread-safe.
  static bool initialized = InitBerberisUnsafe();
  UNUSED(initialized);
}
```

The `static bool` trick ensures thread-safe one-time initialization (C++11
guarantees).  `InitTranslator()` is the call that brings up the three-tier
engine. In the Android 17 tree it lives in the consolidated translator module
(section 19.8), not in `runtime/`.

The same file also exposes
`PreZygoteForkUnsafe()`, which forwards to the translation cache's
`PreZygoteForkUnsafe()`.  That call does not flush translated code. It
closes the cache's `memfd` file descriptor. The reason is that the Zygote's
fork does not let unrecognized open file descriptors survive into the child.

When guest code is overwritten (for example a self-modifying JIT inside the
guest, or `dlclose`), the runtime invalidates the affected compiled regions.
In Android 17 this lives in
`frameworks/libs/binary_translation/runtime/runtime_library/runtime_library.cc`
(lines 55-60):

```cpp
// runtime/runtime_library/runtime_library.cc
void InvalidateGuestRange(GuestAddr start, GuestAddr end) {
  TranslationCache* cache = TranslationCache::GetInstance();
  cache->InvalidateGuestRange(start, end);
  // ...
  FlushGuestCodeCache();
}
```

The `TranslationCache::InvalidateGuestRange` implementation is in
`frameworks/libs/binary_translation/runtime_primitives/translation_cache.cc`
(line 263).

### 19.2.15  Crash Reporting with Guest State

Berberis provides detailed crash reports that include both host and guest
thread state.  From the README's tombstone example:

```
ABI: 'x86_64'
Guest architecture: 'riscv64'
```

The tombstone includes the x86_64 host backtrace:

```
backtrace:
  #00 pc .../libc.so (syscall+24)
  #01 pc .../libberberis_riscv64.so (berberis::RunGuestSyscall+82)
  #02 pc .../libberberis_riscv64.so (berberis::Decoder<...>::DecodeSystem()+133)
  #03 pc .../libberberis_riscv64.so (berberis::Decoder<...>::DecodeBaseInstruction()+831)
  #04 pc .../libberberis_riscv64.so (berberis::InterpretInsn+100)
```

Followed by the RISC-V guest thread information:

```
Guest thread information for tid: 2896
    pc  00007442942e4e64  ra  00007442ecc88b08
    sp  00007442eced6fc0  gp  000074428dee8000
    a0  0000000000000b3b  a1  0000000000000b50
    a7  0000000000000083
```

And the guest backtrace:

```
backtrace:
  #00 pc .../riscv64/libc.so (tgkill+4)
  #01 pc .../base.apk!libberberis_jni_tests.so (add42+18)
  #02 pc .../riscv64/libnative_bridge_vdso.so
```

This dual-stack trace is invaluable for debugging. Developers can see where
the crash happened in guest code. They can also see what the translator was
doing at that point.

### 19.2.16  Building Berberis

From the README:

```bash
source build/envsetup.sh
lunch sdk_phone64_x86_64_riscv64-trunk_staging-eng
m berberis_all
```

The `sdk_phone64_x86_64_riscv64` target is an x86_64 emulator image with
RISC-V binary translation support.  To build all targets:

```bash
mmm frameworks/libs/binary_translation
```

To run a simple test:

```bash
out/host/linux-x86/bin/berberis_program_runner_riscv64 \
  out/target/product/emu64xr/testcases/\
  berberis_hello_world_static.native_bridge/x86_64/\
  berberis_hello_world_static
```

### 19.2.17  Program Runner

The `berberis_program_runner_riscv64` binary is a standalone host program that
can run guest RISC-V ELF executables without a full Android environment.  Two
variants exist:

- `berberis_program_runner_riscv64` -- manual invocation
- `berberis_program_runner_binfmt_misc_riscv64` -- registered as a binfmt_misc
  handler so the kernel automatically invokes it for RISC-V binaries

Build artifacts installed on device:

```
system/bin/berberis_program_runner_riscv64
system/bin/berberis_program_runner_binfmt_misc_riscv64
system/etc/binfmt_misc/riscv64_dyn
system/etc/binfmt_misc/riscv64_exe
system/etc/init/berberis.rc
```

---

## 19.3  native_bridge_support Libraries

### 19.3.1  Purpose

The `native_bridge_support` libraries are **guest-ISA libraries** that are
cross-compiled for the guest architecture and installed alongside the bridge.
They provide the guest-side counterparts that apps link against.

When a guest app calls `malloc()`, the call goes to the guest-ISA `libc.so`.
That guest `libc.so` is a **modified** version that routes certain operations
through the bridge to the host system.

**Source**: `frameworks/libs/native_bridge_support/`

```
frameworks/libs/native_bridge_support/
    Android.bp
    native_bridge_support.mk    # Package lists
    android_api/                # Guest-side API stubs
        libc/
        app_process/
        linker/
        vdso/
        libEGL/  libGLESv1_CM/  libGLESv2/  libGLESv3/
        ... (24 subdirectories)
    guest_state/                # Guest CPU state definitions
    guest_state_accessor/       # State accessor utilities
    tools/
```

### 19.3.2  The Package Manifest

`native_bridge_support.mk` is the central manifest that defines which libraries
are included in a native-bridge-enabled build.  It exports several variables:

```makefile
# frameworks/libs/native_bridge_support/native_bridge_support.mk

# Core infrastructure
NATIVE_BRIDGE_PRODUCT_PACKAGES := \
    libnative_bridge_vdso.native_bridge \
    native_bridge_guest_app_process.native_bridge \
    native_bridge_guest_linker.native_bridge
```

These three packages are the minimum required for any native bridge:

1. **libnative_bridge_vdso** -- The guest VDSO that provides host callbacks.
2. **native_bridge_guest_app_process** -- The guest `app_process64` binary
   (the entry point for every Android app process).
3. **native_bridge_guest_linker** -- The guest `linker64` (the dynamic linker
   that loads guest `.so` files).

### 19.3.3  Two Categories of Guest Libraries

The makefile distinguishes two categories:

**Original guest libraries** -- cross-compiled from the same AOSP source as the
host version, without modifications:

```makefile
# frameworks/libs/native_bridge_support/native_bridge_support.mk, lines 63-78
NATIVE_BRIDGE_ORIG_GUEST_LIBS := \
    libandroidicu.bootstrap \
    libandroid_native_denylist \
    libcompiler_rt \
    libcrypto \
    libcutils \
    libdl.bootstrap \
    libdl_android.bootstrap \
    libicu.bootstrap \
    liblog \
    libsqlite \
    libssl \
    libstdc++ \
    libsync \
    libutils \
    libz
```

These are pure libraries that do not make system calls requiring ISA-specific
handling.  They can be compiled directly for the guest ISA and will work without
translation issues.  In Android 17 QPR2, `native_bridge_support.mk` (line 65)
adds `libandroid_native_denylist` (`build/soong/cc/Android.bp`, lines 170-176)
to `NATIVE_BRIDGE_ORIG_GUEST_LIBS`.  For ARTless (native-only) app processes,
`native_activity_thread` preloads this `all_artless_denylists` library with
`RTLD_GLOBAL | RTLD_NOW`
(`frameworks/base/libs/native_activity_thread/src/library_loader.rs`, lines
129-159).  It uses ELF symbol interposition to replace unsupported NDK APIs
with `abort()` (`build/soong/cc/artless_denylist.go`, lines 44-45).

**Modified guest libraries** -- require host-side proxy support:

```makefile
NATIVE_BRIDGE_MODIFIED_GUEST_LIBS := \
    libaaudio \
    libamidi \
    libandroid \
    libandroid_runtime \
    libbinder_ndk \
    libc \
    libcamera2ndk \
    libEGL \
    libGLESv1_CM \
    libGLESv2 \
    libGLESv3 \
    libjnigraphics \
    libm \
    libmediandk \
    libnativehelper \
    libnativewindow \
    libneuralnetworks \
    libOpenMAXAL \
    libOpenSLES \
    libvulkan \
    libwebviewchromium_plat_support
```

These 21 libraries interact with hardware, kernel interfaces, or other
host-specific APIs.  `libc` and `libm` contain syscall wrappers.  `libEGL`,
`libGLESv2`, and `libvulkan` interact with the GPU driver.  `libaaudio`
talks to the audio HAL.  Each needs a corresponding proxy on the host side.

### 19.3.4  Build Rules

Modified guest libraries use a naming convention:

```makefile
NATIVE_BRIDGE_PRODUCT_PACKAGES += \
    $(addprefix libnative_bridge_guest_,\
        $(addsuffix .native_bridge,$(NATIVE_BRIDGE_MODIFIED_GUEST_LIBS)))
```

So `libc` becomes `libnative_bridge_guest_libc.native_bridge`, which is
built for the guest ISA and installed at `/system/lib64/riscv64/libc.so`.

Original guest libraries use a simpler pattern:

```makefile
NATIVE_BRIDGE_PRODUCT_PACKAGES += \
    $(addsuffix .native_bridge,$(NATIVE_BRIDGE_ORIG_GUEST_LIBS))
```

### 19.3.5  APEX Compatibility

The makefile includes a workaround for APEX-enabled libraries:

```makefile
# If library is APEX-enabled:
#   "libraryname.native_bridge" is not installed anywhere.
#   "libraryname.bootstrap.native_bridge" gets installed into
#   /system/lib/$GUEST_ARCH/
```

This workaround is needed. This is because APEX libraries are normally installed
inside APEX modules (`/apex/com.android.runtime/lib64/`). The native bridge support libraries,
however, need to be in the traditional `/system/lib64/riscv64/` path.  The `.bootstrap`
variant is the mechanism that makes this work.

### 19.3.6  On-Device Layout

On an x86_64 device with RISC-V bridge support, guest libraries are installed
under a subdirectory named by guest ISA:

```
/system/lib64/riscv64/
    libc.so
    libm.so
    libdl.so
    liblog.so
    libEGL.so
    libGLESv2.so
    libvulkan.so
    libnative_bridge_vdso.so
    ... (30+ libraries)

/system/bin/riscv64/
    app_process64
    linker64

/system/lib64/
    libberberis_riscv64.so              # The bridge itself
    libberberis_proxy_libc.so           # Host-side proxies
    libberberis_proxy_libEGL.so
    libberberis_proxy_libGLESv2.so
    ... (21 proxy libraries)
    libberberis_exec_region.so          # Executable memory manager
```

### 19.3.7  Library Flow

```mermaid
graph TB
    subgraph "Guest Address Space"
        GAPP["Guest App .so"]
        GLIBC["Guest libc.so<br/>(riscv64, modified)"]
        GVDSO["Guest VDSO"]
    end

    subgraph "Host Address Space"
        PROXY_C["libberberis_proxy_libc.so"]
        HOST_C["Host libc.so<br/>(x86_64)"]
        KERNEL["Linux Kernel"]
    end

    GAPP -->|"malloc()"| GLIBC
    GLIBC -->|"intercept"| GVDSO
    GVDSO -->|"trampoline"| PROXY_C
    PROXY_C -->|"native call"| HOST_C
    HOST_C -->|"syscall"| KERNEL

    style GAPP fill:#fce4ec
    style GLIBC fill:#fce4ec
    style PROXY_C fill:#e3f2fd
    style HOST_C fill:#e3f2fd
```

The proxy libraries are loaded lazily.  When the guest linker resolves a symbol
in a modified guest library, the VDSO calls `InterceptGuestSymbol`. That call
triggers `LoadProxyLibrary` to load the corresponding
`libberberis_proxy_<name>.so` and register the interception.

### 19.3.8  The Berberis Config

`berberis_config.mk` ties everything together by defining the complete product
package list:

```makefile
# frameworks/libs/binary_translation/berberis_config.mk
include frameworks/libs/native_bridge_support/native_bridge_support.mk

BERBERIS_PRODUCT_PACKAGES_RISCV64_TO_X86_64 := \
    libberberis_exec_region \
    libberberis_proxy_libEGL \
    libberberis_proxy_libGLESv1_CM \
    libberberis_proxy_libGLESv2 \
    ...
    libberberis_proxy_libwebviewchromium_plat_support \
    berberis_prebuilt_riscv64 \
    berberis_program_runner_binfmt_misc_riscv64 \
    berberis_program_runner_riscv64 \
    libberberis_riscv64
```

### 19.3.9  Synchronization Between Berberis and NBS

The build files contain explicit synchronization comments:

```makefile
# Note: keep in sync with `berberis_all_riscv64_to_x86_64_defaults` in
#       frameworks/libs/binary_translation/Android.bp.
```

This comment appears three times in `native_bridge_support.mk` (lines 31, 61,
81). It shows that the two projects are tightly coupled. A change to one must
be reflected in the other.

---

## 19.4  Houdini: Intel's Closed-Source Bridge

### 19.4.1  Background

**Houdini** is Intel's proprietary binary translator that enables ARM native
code to run on x86/x86_64 Android devices.  It was first deployed on Intel
Atom-based tablets and Chromebooks, and remains the most widely-deployed
native bridge implementation in production Android devices.

Unlike Berberis, Houdini is **not** part of AOSP.  It is distributed as a
proprietary binary by Intel and integrated by OEMs.

### 19.4.2  Same Interface, Different Implementation

Houdini implements exactly the same `NativeBridgeCallbacks` interface that
Berberis does.  It exports the same `NativeBridgeItf` symbol with the same
structure layout.  The system property that activates it follows the same
pattern:

```
ro.dalvik.vm.native.bridge=libhoudini.so
```

Where Berberis uses `libberberis_riscv64.so`, Houdini uses `libhoudini.so`.
From ART's perspective, the two are interchangeable.

### 19.4.3  Translation Direction

| Translator | Guest (source) | Host (target) |
|------------|---------------|---------------|
| Berberis | RISC-V 64-bit | x86_64 |
| Houdini | ARM / ARM64 | x86 / x86_64 |

Houdini translates ARM (32-bit) and ARM64 (64-bit) native code to run on x86
and x86_64 hosts.  This is the reverse of the typical ARM server scenario
(where x86 code runs on ARM) -- Houdini was designed for the Intel mobile
platform.

### 19.4.4  Architecture Comparison

Both translators share these architectural patterns due to the common interface:

1. **Dual linker namespace design**: Both maintain parallel guest and host
   namespaces, because the `NativeBridgeCallbacks` requires namespace operations
   (`createNamespace`, `linkNamespaces`, etc.).

2. **JNI trampoline generation**: Both must generate trampolines based on JNI
   method shorty strings, because `getTrampoline` / `getTrampolineWithJNICallType`
   requires mapping between guest and host calling conventions.

3. **Modified guest libraries**: Both ship guest-ISA versions of system
   libraries.  Houdini ships ARM/ARM64 libraries on x86 devices, while Berberis
   ships RISC-V libraries on x86_64 devices.

4. **Signal handler delegation**: Both implement `getSignalHandler` to handle
   signals (especially SIGSEGV) that originate from translated code.

5. **Pre-zygote-fork cleanup**: Both implement `preZygoteFork` to clean up
   translation state before process forking.

### 19.4.5  Known Differences

While the interfaces are identical, the implementations differ significantly:

| Aspect | Berberis | Houdini |
|--------|----------|---------|
| License | Apache 2.0 (open source) | Proprietary |
| Guest ISA | RISC-V 64 | ARM / ARM64 |
| Host ISA | x86_64 | x86 / x86_64 |
| Translation engine | Interpreter + JIT (lite + heavy) | Proprietary JIT |
| Vector support | RISC-V V extension | ARM NEON |
| Available in AOSP | Yes | No |
| Distributed as | Source code | Binary blobs |

### 19.4.6  Integration Points

Houdini integrates with the same system properties and init scripts.  A typical
integration looks like:

```
# Device configuration
PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.native.bridge=libhoudini.so

# ISA mapping
PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.isa.arm=x86 \
    ro.dalvik.vm.isa.arm64=x86_64
```

The package manager uses `ro.dalvik.vm.isa.arm` to determine that ARM code
can run on this x86 device through translation.  When an APK contains only
ARM native libraries, the system knows to extract them and route them through
the bridge.

### 19.4.7  Berberis as the Reference

The AOSP codebase makes it clear that Berberis serves as the reference
implementation for the NativeBridge interface.  The `native_bridge_support`
libraries in AOSP are designed to work with any bridge implementation that
follows the `NativeBridgeCallbacks` contract.  The `native_bridge_support.mk`
file defines the library lists without any Berberis-specific references --
Houdini could (and does) reuse the same lists.

The three explicit "keep in sync" comments in `native_bridge_support.mk`
show that the support libraries and the translator are designed as
a coordinated pair. This is true for every translator implementation.

### 19.4.8  Intel Bridge Technology (IBT)

Intel Bridge Technology is the evolution of Houdini for modern Intel platforms.
Houdini was designed for Intel Atom mobile SoCs. IBT targets Intel Core
and Xeon processors that run Android. These include Chrome OS with Android app
support and Windows Subsystem for Android:

| Generation | Product | Target Platform |
|---|---|---|
| Houdini v1-v6 | Intel Atom tablets/phones | ARM → x86 (32-bit) |
| Houdini v7+ | Chromebooks, Android-x86 | ARM/ARM64 → x86_64 |
| Intel Bridge Technology | Alder Lake+ | ARM64 → x86_64 (desktop-class) |

IBT improves on Houdini with:

- **Hybrid core awareness** — schedules translated ARM code across P-cores and
  E-cores on Intel's hybrid architectures (Alder Lake, Raptor Lake)
- **AVX/AVX2 utilization** — maps ARM NEON SIMD operations to wider Intel
  vector instructions for better throughput
- **Improved JIT compilation** — more aggressive optimization for long-running
  translated code, reducing the overhead gap from ~30% (Houdini) toward ~10-15%
- **Memory model translation** — handles ARM's weakly-ordered memory model on
  Intel's TSO (Total Store Order) model with minimal fence insertion

IBT still implements the same `NativeBridgeCallbacks` interface and is
configured via the same `ro.dalvik.vm.native.bridge` system property.

### 19.4.9  Houdini Deployment Scenarios

Houdini and its successors are deployed across several product categories:

```mermaid
graph TB
    subgraph "Houdini / IBT Deployments"
        CHROME["Chrome OS<br/>Android App Support<br/>(ARC++ / ARCVM)"]
        TABLET["Intel Atom Tablets<br/>(Legacy, 2014-2018)"]
        X86_PHONE["Android-x86 Phones<br/>(Asus ZenFone, etc.)"]
        WSA["Windows Subsystem<br/>for Android (retired)"]
        CLOUD["Cloud Android<br/>(x86 servers running<br/>ARM Android apps)"]
    end

    NB["NativeBridgeCallbacks<br/>interface"] --> CHROME
    NB --> TABLET
    NB --> X86_PHONE
    NB --> WSA
    NB --> CLOUD
```

In each deployment, the same pattern applies. Houdini/IBT is installed as
`libhoudini.so`. Guest ARM libraries are placed in `system/lib/arm/` and
`system/lib64/arm64/`. The package manager advertises ARM ABIs in the
device's ABI list as fallback targets.

---

## 19.5  DigitalisX64: Berberis-based ARM64 to x86_64 Translator

DigitalisX64 is an open-source ARM64-to-x86_64 binary translator that builds
on the Berberis engine described in section 19.2. Berberis is the
upstream reference implementation inside AOSP. DigitalisX64 packages it as a
buildable distribution for the x86_64 emulator (Goldfish). With it, ARM64-only
Android applications can run on x86_64 host environments. Its
stated description is:

> The arm64-to-x86_64 binary translation based on Berberis framework.

### 19.5.1  Source Layout

DigitalisX64 is split across a small set of repositories that are assembled
by a top-level `repo` manifest:

| Repository | Purpose |
|---|---|
| `manifest` | `repo` manifest mapping AOSP and DigitalisX64 forks |
| `digitalis` | Entry point with build/usage documentation |
| `platform_frameworks_libs_binary_translation` | Berberis fork at `frameworks/libs/binary_translation/` |
| `device_generic_goldfish` | Emulator device target wired to use DigitalisX64 as the native bridge |
| `sample_hello_digitalis` | Minimal sample exercising guest ARM64 code on the x86_64 host |
| `digitalisx64.github.io` | Project website |

### 19.5.2  Building and Running

The project pins to the `android-latest-release` AOSP branch. A typical
build flow is:

```bash
repo init -b android-latest-release \
    -u git@github.com:DigitalisX64/manifest.git
repo sync

source build/envsetup.sh
lunch sdk_phone64_x86_64_digitalis-trunk_staging-userdebug
m

emulator
```

The lunch target produces a Goldfish x86_64 system image with the Berberis
runtime preinstalled and `ro.dalvik.vm.native.bridge` configured. This lets ARM64-only
APKs installed inside the emulator route through the translator
via the standard NativeBridge dispatch path described in section 19.1.

### 19.5.3  Relationship to Berberis and Houdini

DigitalisX64 occupies a different point in the design space from Houdini
(section 19.4):

| Aspect | Houdini / IBT | DigitalisX64 |
|---|---|---|
| Source | Closed (Intel) | Open (Berberis-based) |
| Distribution | Preinstalled on licensed devices | Reproducible from public manifest |
| Maintainer | Intel | Community |
| Primary target | Hardware devices and ChromeOS | x86_64 emulator |
| Translation engine | Proprietary | Berberis (see section 19.2) |

Because the underlying engine is Berberis, the architecture review in
section 19.2 -- the decoder, interpreter, guest state, trampolines, and
dual-namespace loader -- applies unchanged. DigitalisX64 contributes the
manifest, the device tree, and the build wiring rather than a new translator
core.

Project links:

- Source: <https://github.com/DigitalisX64>
- Website: <https://digitalisx64.github.io>

---

## 19.6  Android Emulator Native Bridge

The Android Emulator (Goldfish/Ranchu) uses a distinct native bridge
configuration to support ARM apps on x86_64 emulator images. This is
separate from both Houdini (device-side) and Berberis (RISC-V). It lets
developers test ARM-only apps in the x86_64 emulator. A full ARM system image
is not required.

### 19.6.1  Board Configuration

The Goldfish board that pairs x86_64 with translated ARM declares ARM64 as its
native bridge architecture:

```makefile
# Source: device/generic/goldfish/board/emu64xa/BoardConfig.mk:16-25
# x86_64 emulator specific definitions
TARGET_CPU_ABI := x86_64
TARGET_ARCH := x86_64
TARGET_ARCH_VARIANT := x86_64
TARGET_2ND_ARCH_VARIANT := x86_64

TARGET_NATIVE_BRIDGE_ARCH := arm64
TARGET_NATIVE_BRIDGE_ARCH_VARIANT := armv8-a
TARGET_NATIVE_BRIDGE_CPU_VARIANT := generic
TARGET_NATIVE_BRIDGE_ABI := arm64-v8a
```

This produces a 64-bit-only device that natively runs x86_64 code and can
translate ARM64 code through the native bridge.  The RISC-V counterpart,
`device/generic/goldfish/board/emu64xr/BoardConfig.mk:22-25`, is the same board
shape with `TARGET_NATIVE_BRIDGE_ARCH := riscv64` and
`TARGET_NATIVE_BRIDGE_ABI := riscv64`; it backs the `sdk_phone64_x86_64_riscv64`
product through `PRODUCT_DEVICE := emu64xr`
(`device/generic/goldfish/64bitonly/product/sdk_phone64_x86_64_riscv64.mk:26`).
Neither of these boards carries `TARGET_2ND_CPU_ABI` or
`TARGET_NATIVE_BRIDGE_2ND_*`. The modern emulator images are 64-bit only, so
there is no 32-bit x86 or `armeabi-v7a` slot to fill.

### 19.6.2  ABI List Construction

The build system constructs the device's ABI list by placing native ABIs
first, then appending native bridge ABIs as fallbacks:

```makefile
# Source: build/make/core/board_config.mk:401-409
# Add NATIVE_BRIDGE_ABIs at the end to keep order of preference.
TARGET_CPU_ABI_LIST := $(TARGET_CPU_ABI_LIST_64_BIT) $(TARGET_CPU_ABI_LIST_32_BIT) \
                       $(_target_native_bridge_abi_list_64_bit) \
                       $(_target_native_bridge_abi_list_32_bit)

# For the 64-bit-only emu64xa board this collapses to:
TARGET_CPU_ABI_LIST := x86_64,arm64-v8a
#                      ^^^^^^ native  ^^^^^^^^^^ bridge
```

The **ordering matters**. The package manager prefers native x86_64 libraries
when available. It falls back to ARM through the bridge only when an APK
contains no x86_64 code. This is why most apps run at full native speed on the
emulator — only apps with ARM-only native libraries go through translation.

### 19.6.3  NDK Translation Package

The `ndk_translation_package` Soong module bundles ARM libraries for x86
devices:

```go
// Source: build/soong/cc/ndk_translation_package.go:29-60
func init() {
    android.RegisterModuleType("ndk_translation_package",
        NdkTranslationPackageFactory)
}

type ndkTranslationPackageProperties struct {
    // ARM/ARM64 libraries that should be bundled for translation
    Native_bridge_deps  proptools.Configurable[[]string]
    // x86/x86_64 libraries that should be bundled alongside
    Device_both_deps    []string
    Device_64_deps      []string
    Device_32_deps      []string
}
```

At build time, this module collects the native-bridge and native variants of
its dependencies. It zips them (under `system/...` entries, together with a
generated `Android.bp` and `product.mk`) into a distributable
`ndk_translation_package.zip`. There is no direct system-image install
rule.  A product that consumes the package then places the ARM libraries at:

```
/system/lib/arm/           # 32-bit ARM libraries
/system/lib64/arm64/       # 64-bit ARM64 libraries
```

These directories mirror the standard library layout but contain
ARM-architecture binaries that the native bridge translates at runtime.

### 19.6.4  Soong Architecture Variants

Soong's build system creates special "native bridge" variants for each
module when building for an x86 target with ARM bridge support:

```go
// Illustrative pseudocode (simplified from build/soong/android/arch.go:396-405).
// The real ArchVariation() also has an `else if target.LFI` branch and builds
// the prefix into a local before appending the arch name.
func (target Target) ArchVariation() string {
    var variation string
    if target.NativeBridge {
        variation = "native_bridge_"
    }
    return variation + target.Arch.String()
}
```

For an x86_64 device with ARM64 native bridge, each native library is
compiled twice:

| Variant | Architecture | Output Path | Purpose |
|---|---|---|---|
| `x86_64` | Native x86_64 | `/system/lib64/` | Direct execution |
| `x86` | Native x86 | `/system/lib/` | 32-bit compat |
| `native_bridge_arm64` | ARM64 | `/system/lib64/arm64/` | Bridge translation |
| `native_bridge_arm` | ARM | `/system/lib/arm/` | Bridge translation |

### 19.6.5  Graphics and Vulkan Bridge Support

Both graphics loaders link against `libnativebridge_lazy`:

```
// Source: frameworks/native/opengl/libs/Android.bp:193
"libnativebridge_lazy",   // in the libEGL shared_libs list

// Source: frameworks/native/vulkan/libvulkan/Android.bp:152
"libnativebridge_lazy",   // in the libvulkan shared_libs list
```

It is worth being precise about what this dependency buys, because it is
narrower than it looks.  The loaders use libnativebridge only to load GPU
*debug layer* libraries that were built for the guest ISA. `egl_layers.h:77`
resolves layer entry points with
`android::NativeBridgeGetTrampoline(dlhandle_, name, nullptr, 0)`.
`frameworks/native/vulkan/libvulkan/layers_extensions.cpp:129-134` does the same
for Vulkan layers.  No ordinary GL or Vulkan entry point taken by the app itself
is dispatched through libnativebridge.

An app's everyday GLES and Vulkan calls travel a different road.  The guest
process links against guest-ISA stub libraries built from
`frameworks/libs/native_bridge_support/android_api/libEGL` and
`.../libvulkan`. Calls into those stubs are intercepted and handed to host-side
proxy libraries: `libberberis_proxy_libEGL` and `libberberis_proxy_libvulkan`
(`frameworks/libs/binary_translation/berberis_config.mk:27,46`).
`proxy_loader/proxy_loader.cc:63-78` loads them on first use. They forward to
the real host GPU driver.

The trampoline machinery of section 19.2.10
bridges the two ISAs in both paths. Only the layer-loading path goes through
libnativebridge's public API.

### 19.6.6  Emulator vs. Device Bridge Comparison

```mermaid
graph TB
    subgraph Emulator["Android Emulator (x86_64)"]
        E_NATIVE["x86_64 apps<br/>Direct execution"]
        E_BRIDGE["ARM/ARM64 apps<br/>NDK translation package"]
        E_ENGINE["Translation Engine<br/>(built into emulator image)"]
    end

    subgraph Device_Intel["Intel x86 Device"]
        D_NATIVE["x86_64 apps<br/>Direct execution"]
        D_BRIDGE["ARM/ARM64 apps<br/>Houdini / IBT"]
        D_ENGINE["libhoudini.so<br/>(proprietary binary)"]
    end

    subgraph Device_RISCV["x86_64 Device / Emulator with Berberis"]
        R_NATIVE["x86_64 apps<br/>Direct execution"]
        R_BRIDGE["RISC-V apps<br/>Berberis"]
        R_ENGINE["libberberis_riscv64.so<br/>(AOSP open source)"]
    end

    E_BRIDGE --> E_ENGINE
    D_BRIDGE --> D_ENGINE
    R_BRIDGE --> R_ENGINE
```

| Aspect | Emulator Bridge | Houdini / IBT | Berberis | DigitalisX64 |
|---|---|---|---|---|
| **Host** | x86_64 (QEMU) | x86 / x86_64 (bare metal) | x86_64 (bare metal) | x86_64 (QEMU) |
| **Guest** | ARM / ARM64 | ARM / ARM64 | RISC-V 64 | ARM64 |
| **Source** | AOSP build system | Intel proprietary | AOSP open source | Berberis-based fork (open) |
| **Config file** | `BoardConfig.mk` | System property | `berberis_config.mk` | `BoardConfig.mk` (forked) + manifest |
| **Library path** | `system/lib/arm/` | `system/lib/arm/` | `system/lib64/riscv64/` | `system/lib64/arm64/` |
| **Primary use** | Developer testing | Production devices | RISC-V app ecosystem bring-up | Open ARM64 to x86_64 emulator builds |

### 19.6.7  The Translation Ecosystem

All four bridge implementations — Berberis, Houdini/IBT, the emulator's NDK
translation, and the DigitalisX64 community build — share the same
NativeBridge interface. They also share the same runtime integration points. This unified
architecture means:

1. **App developers don't need to care** which bridge is in use — their ARM
   APK runs identically across all of them
2. **The framework handles fallback transparently** — PackageManager selects
   the best ABI from the device's list, using the bridge only when necessary
3. **Testing on the emulator validates real-device behavior** — the same
   translation path is used on an x86 emulator. It is also used on an
   Intel Chromebook with Houdini and on a DigitalisX64-built emulator image
4. **A single engine powers multiple distributions** — Berberis is the
   upstream translator inside AOSP. DigitalisX64 reuses it as a
   community-maintained ARM64 → x86_64 emulator distribution (see section
   19.5)

---

## 19.7  RISC-V and the Future

### 19.7.1  RISC-V in AOSP

RISC-V is a strategic focus for AOSP's binary translation story.  While
ARM-to-x86 translation (Houdini) was the historical use case, Google's current
investment is in RISC-V-to-x86_64 translation through Berberis.

The toolchain configuration for RISC-V is in
`build/soong/cc/config/riscv64_device.go`:

```go
var (
  riscv64Cflags = []string{
    "-Werror=implicit-function-declaration",
    "-march=rv64gcv_zba_zbb_zbs_zvbb",
    "-mno-implicit-float",
  }
  riscv64Ldflags = []string{
    "-march=rv64gcv_zba_zbb_zbs_zvbb",
    "-Wl,-z,max-page-size=4096",
  }
)
```

The `-march=rv64gcv_zba_zbb_zbs_zvbb` flag specifies:

| Extension | Meaning |
|-----------|---------|
| rv64g | Base 64-bit integer + M (multiply) + A (atomic) + F (single float) + D (double float) |
| c | Compressed instructions (16-bit) |
| v | Vector extension |
| zba | Address generation (bit manipulation) |
| zbb | Basic bit manipulation |
| zbs | Single-bit operations |
| zvbb | Vector bit manipulation |

The `-mno-implicit-float` flag is a workaround:

```go
// TODO: remove when qemu V works
// (Note that we'll probably want to wait for berberis to be good enough
// that most people don't care about qemu's V performance either!)
"-mno-implicit-float",
```

This comment reveals an important strategic detail: **Berberis is positioned
as a successor to QEMU for running RISC-V Android**.  Once Berberis's vector
translation is mature enough, the `-mno-implicit-float` workaround for QEMU's
limitations can be removed.

### 19.7.2  The Toolchain

The RISC-V toolchain is registered in the Soong build system:

```go
func (t *toolchainRiscv64) ClangTriple() string {
  return "riscv64-linux-android"
}

func init() {
  registerToolchainFactory(android.Android, android.Riscv64,
      riscv64ToolchainFactory)
}
```

`riscv64-linux-android` is the Clang triple for Android RISC-V targets.  The
page size is set to 4096 bytes (`-Wl,-z,max-page-size=4096`), matching the
typical configuration for mobile devices.

### 19.7.3  Product Configuration

The RISC-V bridge is activated through product configuration.  From
`enable_riscv64_to_x86_64.mk`:

```makefile
include frameworks/libs/binary_translation/berberis_config.mk

PRODUCT_PACKAGES += $(BERBERIS_PRODUCT_PACKAGES_RISCV64_TO_X86_64)

PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.native.bridge=libberberis_riscv64.so

PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.isa.riscv64=x86_64 \
    ro.enable.native.bridge.exec=1

BUILD_BERBERIS := true
BUILD_BERBERIS_RISCV64_TO_X86_64 := true
$(call soong_config_set,berberis,translation_arch,riscv64_to_x86_64)
```

The Soong config variable `berberis.translation_arch=riscv64_to_x86_64`
controls which translation modules are built.  The `BUILD_BERBERIS` and
`BUILD_BERBERIS_RISCV64_TO_X86_64` flags are used by the legacy Make build
system.

### 19.7.4  Distribution Artifacts

The complete set of files installed on device for RISC-V bridge support
(`berberis_config.mk`, lines 57-130):

**Binaries:**
```
system/bin/berberis_program_runner_binfmt_misc_riscv64
system/bin/berberis_program_runner_riscv64
system/bin/riscv64/app_process64
system/bin/riscv64/linker64
```

**Configuration:**
```
system/etc/binfmt_misc/riscv64_dyn
system/etc/binfmt_misc/riscv64_exe
system/etc/init/berberis.rc
system/etc/ld.config.riscv64.txt
```

**Host-side libraries (x86_64):**
```
system/lib64/libberberis_riscv64.so
system/lib64/libberberis_exec_region.so
system/lib64/libberberis_proxy_lib*.so   (21 proxy libraries)
```

**Guest-side libraries (RISC-V):**
```
system/lib64/riscv64/libc.so
system/lib64/riscv64/libm.so
system/lib64/riscv64/libEGL.so
system/lib64/riscv64/libGLESv2.so
system/lib64/riscv64/libvulkan.so
... (30+ guest libraries)
```

### 19.7.5  binfmt_misc Integration

The binfmt_misc registration files allow the Linux kernel to automatically
invoke Berberis when a RISC-V ELF binary is executed:

```
system/etc/binfmt_misc/riscv64_dyn    # Dynamic executables
system/etc/binfmt_misc/riscv64_exe    # Static executables
```

The init script `berberis.rc` registers these with the kernel's binfmt_misc
filesystem during boot, enabling transparent execution of RISC-V binaries
from the shell.

### 19.7.6  Why RISC-V Translation Matters

The RISC-V focus represents a strategic investment:

1. **Ecosystem bootstrapping**: RISC-V Android hardware is emerging but lacks
   app support.  Binary translation closes the gap by allowing x86_64 devices
   (emulators, development boards) to run RISC-V apps during the transition.

2. **QEMU replacement**: The comment in `riscv64_device.go` explicitly positions
   Berberis as eventually replacing QEMU for RISC-V Android development.
   Berberis runs inside the Android process model with proper ART integration,
   while QEMU is a full-system emulator with higher overhead.

3. **Bidirectional value**: ARM-to-x86 translation benefits x86 devices,
   because those devices run ARM apps.  RISC-V translation also benefits the
   RISC-V ecosystem, because it gives a development platform before hardware is
   widely available.

### 19.7.7  Multi-Target Architecture

Berberis's architecture supports multiple guest-to-host translation pairs, and
the Android 17 tree carries scaffolding for two directions beyond the production
RISC-V-to-x86_64 path.  Per-architecture state and ABI directories exist for
both ARM (32-bit) and ARM64 guests:

```
frameworks/libs/binary_translation/guest_state/arm/
frameworks/libs/binary_translation/guest_state/arm64/
frameworks/libs/binary_translation/guest_abi/arm/
frameworks/libs/binary_translation/guest_abi/arm64/
```

There is also a RISC-V-on-ARM64-*host* path, where the host machine is ARM64
and the guest is still RISC-V.  Section 19.9 covers both ARM64 directions in
detail.  The short version: ARM64 work is scaffolding, not production.  The
ARM64-host translator only interprets, and its syscall bridge is an `-ENOSYS`
stub.  The ARM64-*guest* path, by contrast, has implemented syscall emulation
but no translator tiers yet.

```mermaid
graph TD
    subgraph "Berberis Translation Matrix"
        RV64["RISC-V 64-bit<br/>(guest)"]
        X64["x86_64<br/>(host)"]
        ARM64H["ARM64<br/>(host, experimental)"]

        RV64 -->|"Production"| X64
        RV64 -->|"Experimental"| ARM64H
    end

    style RV64 fill:#e8f5e9
    style X64 fill:#e3f2fd
    style ARM64H fill:#fff3e0
```

### 19.7.8  Extension Support Roadmap

The RISC-V ISA is modular -- new extensions can be added without changing the
base instruction set.  The current Berberis decoder already handles:

- **RV64I**: Base integer instructions
- **M**: Integer multiplication and division
- **A**: Atomic instructions (LR/SC, AMO)
- **F/D**: Single and double precision floating point
- **C**: Compressed (16-bit) instructions
- **V**: Vector extension (most instructions)
- **Zba/Zbb/Zbs**: Bit manipulation

The decoder's enum-based opcode design makes it straightforward to add new
extensions.  Each extension adds new enum values and new `Decode*` methods
in the decoder template.

---

## 19.8  The Three-Tier CPU Emulation Engine

Section 19.2.3 introduced Berberis's interpreter, lite translator, and heavy
optimizer as three execution backends.  The Android 17 reorganization made the
relationship between them explicit.  All three, plus the decoder, the IR backend,
and the dispatcher that chooses between them, now live under
`frameworks/libs/binary_translation/cpu_emulation/`.  This section walks the
dispatcher that ties the tiers together.

### 19.8.1  The Translator Module

Before Android 17 the per-region translation dispatcher lived inside the
`runtime/` library.  The 17 reorganization split it into its own module
(commit "translator_riscv64: split out from runtime", `Bug: 476465845`).  The
runtime therefore no longer depends on the full code generator.  The public entry point is
a single function in
`frameworks/libs/binary_translation/cpu_emulation/translator/include/berberis/translator/translator.h`:

```cpp
void InitTranslator();
```

The arch-independent half of the implementation is in
`frameworks/libs/binary_translation/cpu_emulation/translator/riscv64/translator.cc`
(lines 88-92).  It wires up the per-host dispatcher, the virtual call frame used
to return into the host, and the interpreter:

```cpp
void InitTranslator() {
  InitTranslatorArch();
  InitVirtualGuestCallFrameReturnAddress(ToGuestAddr(g_native_bridge_call_guest + 1));
  InitInterpreter();
}
```

`InitTranslatorArch()` has two definitions chosen at build time by the *host*
architecture: a full version in `translator_x86_64.cc` and a near-empty stub in
`translator_arm64.cc`.  That split is the seam that lets the same RISC-V front
end target either an x86_64 or an ARM64 host (section 19.9).

### 19.8.2  Translation Modes

The x86_64 dispatcher in
`frameworks/libs/binary_translation/cpu_emulation/translator/riscv64/translator_x86_64.cc`
(lines 50-60) enumerates the policies that decide which tier runs:

```cpp
enum class TranslationMode {
  kInterpretOnly,
  kLiteTranslateOrFallbackToInterpret,
  kHeavyOptimizeOrFallbackToInterpret,
  kHeavyOptimizeOrFallbackToLiteTranslator,
  kLiteTranslateThenHeavyOptimize,
  kTwoGear = kLiteTranslateThenHeavyOptimize,
  kNumModes
};

TranslationMode g_translation_mode = TranslationMode::kTwoGear;
```

The default is **two-gear** (`kLiteTranslateThenHeavyOptimize`): a region is
first lite-translated, and only the hot regions are later promoted to the heavy
optimizer.  `UpdateTranslationMode()` (lines 62-86) lets a developer override
the policy by name (`"interpret-only"`, `"two-gear"`, and so on) through a
config string.  This is very useful when a miscompilation is isolated
to a single tier.

### 19.8.3  Two-Gear Promotion

The dispatcher distinguishes two *gears* (lines 88-91):

```cpp
enum class TranslationGear {
  kFirst,
  kSecond,
};
```

The first gear runs when a region is translated for the first time.  The second
gear runs when a region that was already lite-translated is being promoted.
The decision lives in `TranslateRegion`
(`translator_x86_64.cc`, lines 156-229).  In two-gear mode the first gear calls
`TryLiteTranslateAndInstallRegion` with self-profiling enabled, threading the
region's invocation counter into the generated code:

```cpp
} else if (g_translation_mode == TranslationMode::kTwoGear &&
           kGear == TranslationGear::kFirst) {
  std::tie(success, host_code_piece, size, kind) = TryLiteTranslateAndInstallRegion(
      pc, {.enable_self_profiling = true, .counter_location = &(entry->invocation_counter)});
  if (!success) {
    // Heavy supports more insns than lite, so try to heavy optimize. If that
    // fails, then fallback to interpret.
    std::tie(success, host_code_piece, size, kind) = HeavyOptimizeRegion(pc);
    // ...
  }
}
```

The injected counter increments every time the region executes.  When it crosses
a threshold the region is re-entered at the second gear, which acquires the cache
slot with `LockForGearUpTranslation` (line 165) and runs `HeavyOptimizeRegion`.
Each tier reports back the kind of code it produced, and the result is committed
to the translation cache with `SetTranslatedAndUnlock` (line 228).  The kinds
themselves are aliases declared near the top of the same file
(`translator_x86_64.cc`, lines 45-48):

```cpp
GuestCodeEntry::Kind kInterpreted = GuestCodeEntry::Kind::kInterpreted;
GuestCodeEntry::Kind kLiteTranslated = GuestCodeEntry::Kind::kLiteTranslated;
GuestCodeEntry::Kind kHeavyOptimized = GuestCodeEntry::Kind::kHeavyOptimized;
```

Every tier can fall back to the one below it.  Lite falls back to the
interpreter for instructions it cannot translate.  Heavy falls back to lite
or to the interpreter.  The interpreter is the universal backstop, so a region
that no JIT can handle still runs correctly, just slowly.

### 19.8.4  Tier Promotion State Machine

The lifecycle of a single guest region under the default two-gear policy:

```mermaid
stateDiagram-v2
    [*] --> NotTranslated
    NotTranslated --> SpecialHandler : non-exec
    NotTranslated --> Interpreted : interpret-only
    NotTranslated --> LiteTranslated : first gear
    NotTranslated --> Interpreted : both gears fail
    SpecialHandler --> NotTranslated
    LiteTranslated --> HeavyOptimized : second gear
    LiteTranslated --> NotTranslated
    HeavyOptimized --> NotTranslated
    Interpreted --> NotTranslated
```

Every unlabeled edge back to `NotTranslated` is a call to
`InvalidateGuestRange`, which drops the region to that state from whichever
tier it had reached. The
`second gear` promotion fires once the region's execution counter crosses
the heavy-optimization threshold.

### 19.8.5  Where Each Tier Lives Now

After the consolidation, the three tiers and their shared infrastructure map to
these paths under `cpu_emulation/`:

| Tier or component | Android 17 path |
|---|---|
| Decoder | `frameworks/libs/binary_translation/cpu_emulation/decoder/` |
| Interpreter | `frameworks/libs/binary_translation/cpu_emulation/interpreter/riscv64/` |
| Lite translator | `frameworks/libs/binary_translation/cpu_emulation/lite_translator/riscv64_to_x86_64/` |
| Heavy optimizer | `frameworks/libs/binary_translation/cpu_emulation/heavy_optimizer/riscv64/` |
| IR backend | `frameworks/libs/binary_translation/cpu_emulation/backend/` |
| Assembler | `frameworks/libs/binary_translation/cpu_emulation/assembler/` |
| CPU emulation library | `frameworks/libs/binary_translation/cpu_emulation/cpu_emulation_library/` |
| Device arch info | `frameworks/libs/binary_translation/cpu_emulation/device_arch_info/` |
| Intrinsics | `frameworks/libs/binary_translation/cpu_emulation/intrinsics/` |
| Tier dispatcher | `frameworks/libs/binary_translation/cpu_emulation/translator/` |

The translation cache that the dispatcher writes to, the trampolines, and the
`runtime/` initialization remain outside `cpu_emulation/`.  They are part of the
*host* runtime, not the guest-CPU emulator.

---

## 19.9  ARM64 Scaffolding

The Android 17 tree carries two distinct ARM64 efforts, and it is important not
to conflate them.  Both are scaffolding -- enough structure to build and test
the path, but not a production translator.

### 19.9.1  Two ARM64 Directions

```mermaid
graph LR
    subgraph "ARM64 as host"
        RV_G["RISC-V guest"] --> ARM_H["ARM64 host"]
    end
    subgraph "ARM64 as guest"
        ARM_G["ARM64 guest"] --> X64_H["x86_64 host"]
    end

    style RV_G fill:#e8f5e9
    style ARM_H fill:#fff3e0
    style ARM_G fill:#fce4ec
    style X64_H fill:#e3f2fd
```

- **ARM64 as host**: the same RISC-V front end, but the generated (or
  interpreted) code runs on an ARM64 machine. This is selected by the *host*
  build architecture.
- **ARM64 as guest**: ARM64 native code is the input, translated to run on an
  x86_64 host. This mirrors what Houdini does (section 19.4) but using the
  Berberis engine.

### 19.9.2  ARM64 as Host: Interpreter Only

When Berberis is built for an ARM64 host, the translator's arch hook resolves to
the stub in
`frameworks/libs/binary_translation/cpu_emulation/translator/riscv64/translator_arm64.cc`.
Compare it with the x86_64 dispatcher from section 19.8: there are no tiers at
all.  `InitTranslatorArch()` is empty, and `TranslateRegion` records every
executable region as `kInterpreted`:

```cpp
void InitTranslatorArch() {}

void TranslateRegion(GuestAddr pc) {
  using Kind = GuestCodeEntry::Kind;
  TranslationCache* cache = TranslationCache::GetInstance();
  GuestCodeEntry* entry = cache->AddAndLockForTranslation(pc, 0);
  if (!entry) {
    return;
  }
  // ... executability check ...
  cache->SetTranslatedAndUnlock(pc, entry, insn_size, Kind::kInterpreted, {kEntryInterpret, 0});
}
```

In other words, RISC-V-on-ARM64 currently *only interprets*; there is no lite or
heavy JIT for that host yet.  In Android 17 QPR2, the per-host execution entry
points moved out of `runtime/runtime_library/` into
`frameworks/libs/binary_translation/cpu_emulation/cpu_emulation_library/cpu_emulation_library_arm64.cc`.
The assembly stub remains in `frameworks/libs/binary_translation/base/raw_syscall_arm64.S`.
`frameworks/libs/binary_translation/Android.bp` (lines 56-58) also disables
`host_linux_arm64` in `berberis_guest_agnostic_defaults`, and
`kernel_api/runtime_bridge_riscv64_to_arm64.cc` (lines 64-69) adds an `-ENOSYS`
stub for `clone3` alongside the earlier stubs.

### 19.9.3  ARM64 as Guest: State, ABI, and Syscalls

The ARM64-guest direction is further along on the data-structure side than on
the translation side.  The tree carries per-architecture guest state and ABI
modules:

```
frameworks/libs/binary_translation/guest_state/arm64/
frameworks/libs/binary_translation/guest_abi/arm64/
frameworks/libs/binary_translation/cpu_emulation/code_gen_lib/arm64_to_x86_64/
frameworks/libs/binary_translation/cpu_emulation/insn_tests/arm64/
```

There is a runtime direction directory
`frameworks/libs/binary_translation/runtime/arm64_to_x86_64/` and guest-entry
plumbing in `frameworks/libs/binary_translation/runtime/arm64/`
(`init_guest_arch.cc`, `init_kernel_args.cc`, `run_guest_call.cc`).

The syscall layer for the ARM64 guest is also real, not a placeholder.
`frameworks/libs/binary_translation/kernel_api/arm64/` carries implemented
emulation (`syscall_emulation.cc`, `syscall_emulation_arch.cc`,
`open_emulation.cc`, `epoll_emulation.cc`).  That emulation is built into the
arm/arm64-guest kernel-API library.  The unfinished syscall bridge in the tree
belongs to the *other* direction.
`frameworks/libs/binary_translation/kernel_api/runtime_bridge_riscv64_to_arm64.cc`
is compiled only for the ARM64 *host* (a RISC-V guest on an ARM64 machine,
section 19.9.2).  Every entry point in it is a stub that returns `-ENOSYS`
and traces the call:

```cpp
long RunGuestSyscall___NR_rt_sigaction(long sig_num_arg,
                                       long act_arg,
                                       long old_act_arg,
                                       long sigset_size_arg) {
  UNUSED(sig_num_arg, act_arg, old_act_arg, sigset_size_arg);
  TRACE("unimplemented syscall __NR_rt_sigaction");
  errno = ENOSYS;
  return -1;
}
```

The generated syscall-number tables for the ARM64-guest direction
(`frameworks/libs/binary_translation/kernel_api/arm64/gen_syscall_emulation_arm64_to_x86_64-inl.h`)
are included by that `syscall_emulation.cc`, so the guest-side dispatch is
wired end to end.

### 19.9.4  What This Means for the Roadmap

The takeaway: in Android 17 Berberis is a production RISC-V-to-x86_64
translator with ARM64 build-out underway on two fronts.  The ARM64-host path can
interpret RISC-V but has no JIT.  Its syscall bridge is the `-ENOSYS` stub.
The ARM64-guest path has its state, ABI, and code-generation directories, its
instruction tests, and an implemented syscall-emulation layer.  It has no
translator tiers yet.

Neither ARM64 direction is a substitute for Houdini or IBT
(section 19.4) yet.  The community DigitalisX64 distribution (section 19.5)
takes the ARM64-guest engine and packages it for the x86_64 emulator.  Today
this is the most complete ARM64 path that ships from a public source.

---

## 19.10  Android 17 QPR2 Backend and Runtime Hardening

Android 17 QPR2 (`android-17.0.0_r2`) introduces targeted improvements across
Berberis's `x86_64` code-generation backend, signal handling, thread stacks, and
syscall emulation.  Some compiler features are enabled by default, while others
stay behind runtime configuration flags during bring-up.

### 19.10.1  x86_64 Global SSA and Late Lowering

The `x86_64` optimizing backend in
`frameworks/libs/binary_translation/cpu_emulation/backend/x86_64/code_gen.cc`
(lines 41-149) reworks SSA construction and lowering inside `GenCode`.  In
earlier builds, SSA instructions were lowered early and virtual register
renaming ran only within single basic blocks.  Android 17 QPR2 moves
`LowerSSAInstructions` late in `GenCode` (line 107) and adds a full global SSA
pass (`ssa.cc`, lines 46-625).

Global SSA mode is controlled by the `kUseGlobalSSA` configuration flag.  It is
**off by default** and enabled via `"opt-ssa"` in `BERBERIS_FLAGS` or
`ro.berberis.flags` (`frameworks/libs/binary_translation/base/config_globals.cc`,
lines 169-170, 185-206).  After `RemoveCriticalEdges` (line 56), the default
mode validates local SSA with `CheckSSA(machine_ir, false)` (lines 63-67,
skipped under `kOptimizedInterRegionABI`).  This check runs before
`MoveColdBlocksToEnd` (line 70) and `RemoveLoopGuestContextAccesses` (line 77)
because `RemoveLoopGuestContextAccesses` breaks SSA invariants (lines 71-76).
After `RemoveLoopGuestContextAccesses`, `GenCode` branches on `kUseGlobalSSA`
(lines 80-105):

- **Default path (`!kUseGlobalSSA`)**: `GenCode` runs `RenameVRegs(machine_ir)`
  (line 104) before `LowerSSAInstructions`.
- **Global SSA path (`kUseGlobalSSA`)**: `GenCode` runs
  `BuildLiveInsLiveOuts(machine_ir)` (line 82), `BuildSSA(machine_ir)` (line
  85), and `CheckSSA(machine_ir, true)` (line 89, skipped if
  `kOptimizedInterRegionABI` is also set).

Rather than emitting explicit Phi instructions, `BuildSSA` models Phi functions
as **basic-block arguments**.  Each `MachineBasicBlock` holds index-aligned
`live_in`, `live_out`, and `live_in_reg_classes` vectors
(`cpu_emulation/backend/include/berberis/backend/common/machine_ir.h`, lines
393-424).  `RemoveCriticalEdges` guarantees that every merge-block predecessor has one
outgoing edge.  Slot `i` in each predecessor's `live_out` therefore maps
directly to slot `i` in the merge block's `live_in`.

`BuildSSA` (`ssa.cc`, lines 470-565) avoids precomputing a global dominator
tree.  Instead, it propagates virtual register redefinitions forward across the
CFG and detects convergence at multi-predecessor merge blocks.  When
predecessors pass distinct registers at slot `i`, `BuildSSA` records a register
class in `live_in_reg_classes` (`IsLiveInPhi` becomes true).  It then allocates
a new Phi destination register and propagates it downstream.

```cpp
// cpu_emulation/backend/x86_64/code_gen.cc, lines 80-107
if (IsConfigFlagSet(kUseGlobalSSA)) {
  BuildLiveInsLiveOuts(machine_ir);
  BuildSSA(machine_ir);
  if (!IsConfigFlagSet(kOptimizedInterRegionABI)) {
    if (CheckSSA(machine_ir, true) != kSSACheckSuccess) {
      FATAL("Incorrect IR:\n%s", machine_ir->GetDebugString().c_str());
    }
  }
} else {
  RenameVRegs(machine_ir);
}

LowerSSAInstructions(machine_ir);
```

`LowerSSAInstructions` (`ssa.cc`, lines 607-623) converts virtual 3-operand SSA
instructions into 2-operand `x86_64` machine instructions.  When
`kUseGlobalSSA` is enabled, it then calls `ConvertSSAToNonSSA` (`ssa.cc`, lines
570-603).  That pass inserts a `Copy` instruction before the terminating branch
of every single-successor predecessor whenever `live_out[i] != live_in[i]`.

Android 17 QPR2 also adds an off-by-default direct-jump linking prototype under
`kLinkDirectJumpsUnsafePrototype` (`"link-direct-jumps-unsafe-prototype"` in
`base/config_globals.cc`, lines 177-178).  It patches direct inter-region jumps
in the translation cache when explicitly enabled for experimentation.

### 19.10.2  Optimizing x86_64 Assembler Jump Pass

Unlike global SSA, the optimizing jump relaxation pass in the x86 assembler is
**enabled by default** in Android 17 QPR2.  Both `x86_64::Assembler`
(`cpu_emulation/assembler/include/berberis/assembler/x86_64.h`, lines 38-41)
and `x86_32::Assembler` (`x86_32.h`, lines 37-40) default their
`kJumpOptimizations` constructor parameter to
`x86_32_or_x86_64::JumpOptimizations::kAllJumps` (`x86_32_or_x86_64.h`, lines
59-62).

When `kAllJumps` is active, `Jcc` and `Jmp` record flexible jump entries
(`kFlexibleConditionalJump` and `kFlexibleUnconditionalJump`) initially
encoded as 8-bit short jumps (`x86_32_or_x86_64.h`, lines 943-1009).  Callers
that require fixed 32-bit displacements can still emit `JccNear` or `JmpNear`
(lines 960-1021).  When `CodeEmitter::Finalize()` invokes `ResolveJumps()`
(`x86_32_or_x86_64.h`, lines 1035-1295), the assembler runs a two-stage
relaxation algorithm:

1. **Iterative sizing stage (up to five passes)**: Phase 1 checks each
   flexible jump displacement against `int8_t` range.  Out-of-range jumps get a
   sticky `-4` marker that promotes them to 32-bit near jumps.  Phase 2
   recalculates aligned label positions and repeats if any jump grew or any
   label moved.
2. **Final expansion stage (single pass)**: If any jump grew or alignment
   padding changed, `ResolveJumps` shifts the emitted bytes once.  It widens
   marked jumps from short to near encoding and patches final relative offsets.

Keeping the promotion marks sticky prevents infinite oscillation around code
alignment directives.  The five-pass cap falls back to near jumps on
pathological inputs so compilation time stays bounded.

#### Code generation and jump relaxation flow

```mermaid
flowchart TD
    IR["MachineIR input"] --> CRIT["MergeBasicBlocks &<br/>RemoveCriticalEdges"]
    CRIT --> LOOP["RemoveLoopGuestContextAccesses"]
    LOOP --> GATE{"kUseGlobalSSA<br/>(opt-ssa flag)?"}
    GATE -->|"No (default)"| RENAME["RenameVRegs<br/>(local SSA)"]
    GATE -->|"Yes (flag-gated)"| GSSA["BuildLiveInsLiveOuts &<br/>BuildSSA (live_in / live_out)"]
    RENAME --> LOWER["LowerSSAInstructions"]
    GSSA --> LOWER
    LOWER -->|"kUseGlobalSSA"| NONSSA["ConvertSSAToNonSSA<br/>(insert predecessor Copy)"]
    LOWER -->|"default"| OPT["Local opts & AllocRegs"]
    NONSSA --> OPT
    OPT --> EMIT["MachineIR::Emit via<br/>CodeEmitter / x86_64::Assembler"]
    EMIT --> RJ["CodeEmitter::Finalize() → ResolveJumps()<br/>(JumpOptimizations::kAllJumps, default-on)"]
    RJ --> CODE["Final x86_64 machine code"]

    style GATE fill:#fff3e0
    style GSSA fill:#f3e5f5
    style RJ fill:#e3f2fd
```

### 19.10.3  Signal-Safe Syscall Transitions (`ScopedEnterTranslationRuntime`)

Berberis coordinates guest signal delivery through a per-thread pending-signals
flag (`ThreadState::pending_signals_status`).  While a thread executes
translated code or runs inside the translator, pending signals are **enabled**.
If a host signal arrives, `HandleHostSignal`
(`guest_os_primitives/guest_signal_handling.cc`, lines 127-150) queues the
signal instead of running the guest handler synchronously over non-reentrant
runtime state.

When guest code invokes a system call, `RunGuestSyscall`
(`kernel_api/riscv64/syscall_emulation.cc`, lines 178-186) temporarily disables
pending signals with `ScopedPendingSignalsDisabler`.  Disabling pending signals
is necessary for blocking host syscalls.  When a signal with `SA_RESTART`
arrives during a blocking syscall, the kernel restarts that syscall.  A queued
signal would then wait indefinitely unless `HandleHostSignal` runs it
immediately.

That rule creates a deadlock hazard for certain emulated syscalls.  Those
handlers do not jump straight into a host syscall; they call back into
non-reentrant translation runtime primitives.  Functions such as
`SetGuestSignalHandler`, `MmapForGuest`, `CloneGuestThread`, and
`InvalidateGuestRange` acquire internal runtime locks (such as the
signal-action guard mutex or `TranslationCache::mutex_`).  If a host signal
arrived while pending signals were disabled, `HandleHostSignal` would run a
guest handler synchronously on the same thread.  That re-entrant handler could
then deadlock on the held lock.

Android 17 QPR2 closes this window with `ScopedEnterTranslationRuntime`
(`kernel_api/include/berberis/kernel_api/scoped_enter_translation_runtime.h`,
lines 39-49):

```cpp
// kernel_api/include/berberis/kernel_api/scoped_enter_translation_runtime.h
class ScopedEnterTranslationRuntime {
 public:
  explicit ScopedEnterTranslationRuntime(GuestThread* thread = GetCurrentGuestThread())
      : scoped_pending_signals_enabler_(thread) {}

  ScopedEnterTranslationRuntime(const ScopedEnterTranslationRuntime&) = delete;
  ScopedEnterTranslationRuntime& operator=(const ScopedEnterTranslationRuntime&) = delete;

 private:
  ScopedPendingSignalsEnabler scoped_pending_signals_enabler_;
};
```

`ScopedEnterTranslationRuntime` wraps `ScopedPendingSignalsEnabler`
(`guest_os_primitives/include/berberis/guest_os_primitives/scoped_pending_signals.h`,
lines 27-44).  Its constructor re-enables guest pending signals before runtime
locks are acquired, so arriving signals queue safely.  Its destructor processes
any queued signals and restores the disabled state on return.  In Android 17
QPR2, it guards `rt_sigaction`, `sigaltstack`, `clone`, `clone3`, `mmap`,
`mmap2`, `munmap`, `mprotect`, and `mremap` (`kernel_api/runtime_bridge.cc`,
lines 62-254).  It also guards `riscv_flush_icache`
(`kernel_api/riscv64/syscall_emulation.cc`, line 155) and ARM32 `cacheflush`,
`fork`, `open`, and `sigaction` (`kernel_api/arm/syscall_emulation.cc`, lines
72, 122, 205, 271).

### 19.10.4  Expanded Translation Host Stack and Guard Pages

Cloned guest threads run translator and runtime code on a dedicated host stack
separate from the guest stack.  Before Android 17 QPR2,
`GetStackSizeForTranslation()` returned only 16 KB.  In unoptimized (`-O0`)
builds, large translation frames such as `CallIntrinsic` could exceed 16 KB and
overflow that stack with a host `SIGSEGV`.

Android 17 QPR2 expands `GetStackSizeForTranslation()`
(`runtime_primitives/include/berberis/runtime_primitives/host_stack.h`, lines
27-36) from 16 KB to 1 MB (`AlignUpPageSize(1u * 1024u * 1024u)`), matching
Bionic's default thread stack size (`PTHREAD_STACK_SIZE_DEFAULT`).  At the same
time, `GuestThread::CreateClone()`
(`guest_os_primitives/guest_thread.cc`, lines 93-114) surrounds the usable 1 MB
stack with two `PROT_NONE` guard pages:

```cpp
// guest_os_primitives/guest_thread.cc, lines 99-113
size_t host_stack_size = GetStackSizeForTranslation() + 2 * kPageSize;
thread->host_stack_ = MmapOrDie(host_stack_size);
// Bottom guard page.
MprotectOrDie(thread->host_stack_, kPageSize, PROT_NONE);
// Top guard page.
void* top_guard_addr =
    std::bit_cast<char*>(thread->host_stack_) + kPageSize + GetStackSizeForTranslation();
MprotectOrDie(top_guard_addr, kPageSize, PROT_NONE);
```

`GuestThread::GetHostStackTop()` (`guest_thread.cc`, lines 360-363) returns the
address immediately below the top guard page (`host_stack_ + kPageSize +
GetStackSizeForTranslation()`).  Both `GuestThread::Destroy()` (line 183) and
`GuestThread::Exit()` (line 210, via `berberis_UnmapAndExit`) unmap the full
`GetStackSizeForTranslation() + 2 * kPageSize` mapping.  Android 17 QPR2 also assigns distinct anonymous VMA names via `SetVmaAnonName`.
It labels thread structs `"guest_thread"` (`Create`, line 74) and guest stacks
`"guest_stack"` (`AllocStack`, line 267) for clearer `/proc/<pid>/maps`
diagnostics.

### 19.10.5  `clone3` and `execveat` Syscall Emulation

Modern Linux and Bionic code paths increasingly rely on `clone3` and `execveat`
(Bionic exposes `execveat` at API level 38).  Android 17 QPR2 adds guest
syscall emulation for both across Berberis's syscall tables.

**`clone3` emulation (`RunGuestSyscall___NR_clone3`)** lives in
`frameworks/libs/binary_translation/kernel_api/runtime_bridge.cc` (lines
115-203) and is wired into the generated dispatch tables for `riscv64`,
`arm64`, and `arm` (syscall 435).  The handler:

1. Validates `guest_args_size` and copies up to `sizeof(Guest_clone_args)` into
   a zero-initialized local struct (lines 119-134).
2. Enforces the Linux `copy_struct_from_user` extensibility contract: if the
   caller passes a larger struct with any non-zero trailing byte, it fails with
   `E2BIG` (lines 141-151).
3. Rejects unsupported `set_tid`, `cgroup`, or simultaneous `CLONE_PIDFD` and
   `CLONE_PARENT_SETTID` flags with `ENOSYS` (lines 154-176).
4. Combines `flags` and `exit_signal`, computes `guest_stack_top = stack +
   stack_size`, enters `ScopedEnterTranslationRuntime` (line 195), and
   delegates thread creation to `CloneGuestThread` (lines 197-202).

**`execveat` emulation (`RunGuestSyscall___NR_execveat`)** is defined in
`kernel_api/include/berberis/kernel_api/syscall_emulation_common.h` (lines
67-77) and calls `ExecveatForGuest` in `kernel_api/exec_emulation.cc` (lines
120-127).  Like `ExecveForGuest`, it mangles guest platform environment
variables via `MangleGuestEnvp` before calling host `__NR_execveat`.  This
prevents guest library paths from polluting the host loader environment.

### 19.10.6  Native Zygote (`zygote_next`) `libnativebridge` Wiring

Android 17 QPR2 wires `instruction_set` selection and `libnativebridge`
initialization into the Rust native zygote (`system/zygote/`, see Chapter 18,
section 18.12).  The FlatBuffers schema in
`system/zygote/zygote-messages/schemas/messages.fbs` adds an optional
`instruction_set: string` field to `SpawnAndroidNative` (line 29),
`SpawnSubspeciesAndroidNative` (line 49), and `SpawnAndroidManaged` (line 60).

On the framework side, `NativeZygoteProcess`
(`frameworks/base/core/java/android/os/NativeZygoteProcess.java`, lines 106-130
and 151-188) passes `instructionSet` through JNI
(`frameworks/base/core/jni/android_os_NativeZygoteProcess.cpp`, lines 152-165
and 204-235) into the FlatBuffer `Parcel`.  In
`system/zygote/species/android-native/src/lib.rs`, both `AndroidNative::gestate()`
(lines 170-178) and `AndroidNativeSubspecies::speciate()` (lines 411-423)
extract `instruction_set` and `app_data_dir` from `SpawnPayload` and pass them
to `app_process_init()`.

Inside `frameworks/base/libs/native_activity_thread/src/lib.rs` (lines 72-99),
`app_process_init()` calls `pre_initialize_native_bridge(instruction_set,
app_data_dir)` and `initialize_native_bridge(instruction_set)`.  Those helpers
(`library_loader/native_bridge.rs`, lines 66-115) check `NeedsNativeBridge()`
and drive `PreInitializeNativeBridge()` and `InitializeNativeBridge()` when
`ro.dalvik.vm.native.bridge` is active.

---

## 19.11  Try It

### Exercise 19.1: Inspect the NativeBridge State

Check whether a native bridge is configured on your device or emulator:

```bash
adb shell getprop ro.dalvik.vm.native.bridge
```

If a bridge is configured, you will see a library name (e.g.
`libberberis_riscv64.so` or `libhoudini.so`).  If the output is `0`, no bridge
is loaded.

```bash
# Check ISA mappings
adb shell getprop ro.dalvik.vm.isa.riscv64
adb shell getprop ro.dalvik.vm.isa.arm
adb shell getprop ro.dalvik.vm.isa.arm64
```

### Exercise 19.2: Examine the Bridge Library

On a Berberis-enabled emulator:

```bash
# Verify the bridge library exists
adb shell ls -la /system/lib64/libberberis_riscv64.so

# Check the NativeBridgeItf symbol
adb shell readelf -s /system/lib64/libberberis_riscv64.so | \
    grep NativeBridgeItf
```

The output should show a GLOBAL symbol named `NativeBridgeItf` of type OBJECT.

### Exercise 19.3: List Guest Libraries

```bash
# List guest RISC-V libraries
adb shell ls /system/lib64/riscv64/

# List proxy libraries
adb shell ls /system/lib64/libberberis_proxy_*
```

Compare the proxy list to the `NATIVE_BRIDGE_MODIFIED_GUEST_LIBS` in
`native_bridge_support.mk` -- every modified guest library should have a
corresponding proxy.

### Exercise 19.4: Run a Guest Binary

If `berberis_program_runner_riscv64` is installed:

```bash
# Run on device
adb shell /system/bin/berberis_program_runner_riscv64 \
    /data/nativetest64/berberis_hello_world_static.native_bridge/x86_64/\
    berberis_hello_world_static
```

Or from a host build:

```bash
# Run on host
out/host/linux-x86/bin/berberis_program_runner_riscv64 \
    out/target/product/emu64xr/testcases/\
    berberis_hello_world_static.native_bridge/x86_64/\
    berberis_hello_world_static
```

### Exercise 19.5: Trace a Bridge Load

The per-callback messages in Berberis's native bridge shim are not logcat
messages.  Each one is a `LOG_NB(...)` call.
`frameworks/libs/binary_translation/native_bridge/native_bridge.cc:50` defines
`LOG_NB` as `TRACE`.  That macro is Berberis's own tracing macro.  It is gated on
`Tracing::IsOn()`, and it writes to a file or a socket rather than to the log
buffer.

(Raising
`log.tag.nativebridge` does nothing here: `art/libnativebridge/native_bridge.cc`
sets `LOG_TAG "nativebridge"` but contains no `ALOGV` calls at all, only
warnings and errors.)  So the way to watch a load is to turn Berberis tracing
on:

```bash
# Destination is a file path, ":<port>" for localhost, or "1"/"2" for stdout/stderr.
# A relative path lands in the app's private directory; prefix "<package>=" to
# trace only one app.
adb shell setprop berberis.tracing com.example.game=berberis.trace

# Launch the app, then collect the trace from its data directory
adb shell run-as com.example.game cat berberis.trace
```

The same destination can be supplied through the `BERBERIS_TRACING` environment
variable for host runs (`base/config_globals.cc:228-231`,
`base/tracing.cc:119-141`).  In the resulting trace you should see lines like:

```
native_bridge_initialize(runtime_callbacks=0x..., private_dir='...', app_isa='riscv64')
native_bridge_loadLibraryExt(path=libgame.so)
native_bridge_getTrampolineWithJNICallType(handle=0x..., name='nativeInit', shorty='VL', ...)
```

Only a couple of messages reach logcat as well.  They use
`TRACE_AND_ALOGI` under `LOG_TAG "berberis"`.  These are the startup banner
`Initialized Berberis (riscv64)` (`native_bridge.cc:414-416`) and the notice
that a library fell back to the host platform (`native_bridge.cc:187`).  Those
you can watch with `adb logcat -s berberis:*`.

### Exercise 19.6: Read the NativeBridgeCallbacks Header

Open `art/libnativebridge/include/nativebridge/native_bridge.h` and:

1. Count the total number of function pointer fields in `NativeBridgeCallbacks`.
   Answer: 21 function pointers, from `initialize` through
   `getTrampolineGeneric` (added in v9) -- 22 fields total with `version`.

2. Identify which version introduced namespace support.
   Answer: Version 3 -- the `createNamespace`, `linkNamespaces`, and
   `loadLibraryExt` callbacks.

3. Find the `NativeBridgeRuntimeCallbacks` structure and explain what
   `getMethodShorty` does.
   Answer: It retrieves the compact type descriptor ("shorty") for a Java
   method.  The bridge uses it to generate the correct trampoline calling
   convention.

### Exercise 19.7: Build Berberis from Source

```bash
source build/envsetup.sh
lunch sdk_phone64_x86_64_riscv64-trunk_staging-eng
m berberis_all
```

After building, run the host tests:

```bash
m berberis_all berberis_run_host_tests
```

Or directly:

```bash
out/host/linux-x86/nativetest64/berberis_host_tests/berberis_host_tests
```

### Exercise 19.8: Walk Through a Trampoline

Trace the code path for a JNI native method call through the bridge:

1. Start at `NativeBridgeGetTrampoline2()` in `art/libnativebridge/native_bridge.cc`
   (line 531).
2. Follow the dispatch to `g_callbacks->getTrampolineWithJNICallType()`.
3. This calls `native_bridge_getTrampolineWithJNICallType()` in
   `frameworks/libs/binary_translation/native_bridge/native_bridge.cc`
   (line 433).
4. The function calls `DlSym` to find the guest address, then
   `WrapGuestJNIFunction` to create the trampoline.
5. Inside `jni_trampolines.cc`, the shorty is converted to a wrapper
   signature and `WrapGuestFunctionImpl` creates the host-callable function.

### Exercise 19.9: Compare the Two Headers

Open these two files side by side:

- `art/libnativebridge/include/nativebridge/native_bridge.h`
  (ART's canonical definition)
- `frameworks/libs/binary_translation/native_bridge/native_bridge.h`
  (Berberis's local copy)

The Berberis header notes at line 17:

```cpp
// ATTENTION: this is a local copy of system/core/include/nativebridge/
// native_bridge.h for v3, modded to remove interfaces used by the
// runtime to control native bridge.
// The copy makes berberis compile-time independent from native bridge
// version in system/core/libnativebridge.
```

Compare the structures.  They should be identical in layout (same function
pointer offsets) but the Berberis copy may omit some utility functions.  This
decoupling allows Berberis to compile without depending on the exact version of
`libnativebridge` in the build tree.

### Exercise 19.10: Examine the Decoder Opcodes

Open `frameworks/libs/binary_translation/cpu_emulation/decoder/include/berberis/decoder/riscv64/decoder.h`
and:

1. Find the `BranchOpcode` enum and list all branch types.
2. Find the `AmoOpcode` enum and identify which atomic operations are
   supported.
3. Look for compressed instruction handling -- the decoder transparently
   handles 16-bit compressed instructions alongside 32-bit base instructions.

### Exercise 19.11: Test Global SSA Mode on Host

Run a guest binary with global SSA enabled via `BERBERIS_FLAGS`:

```bash
BERBERIS_FLAGS=opt-ssa \
  out/host/linux-x86/bin/berberis_program_runner_riscv64 \
  out/target/product/emu64xr/testcases/\
  berberis_hello_world_static.native_bridge/x86_64/\
  berberis_hello_world_static
```

Add `verbose-translation` (`BERBERIS_FLAGS=opt-ssa,verbose-translation`) with
`BERBERIS_TRACING=2` to print the `"MachineIR in SSA"` dump from `code_gen.cc`.

---

## Summary

The NativeBridge system is one of Android's most architecturally elegant
subsystems.  By defining a clean callback interface (`NativeBridgeCallbacks`
v1-v9) in `libnativebridge`, AOSP allows any binary translator to plug in
without modifying ART.  Android 17 QPR2 adds version 9 (`getTrampolineGeneric`)
for non-JNI native entry points while keeping a `CriticalNative` fallback for
v7/v8 bridges such as Berberis.

Berberis, Google's open-source reference implementation, demonstrates the full
complexity of binary translation on Android.  It shows multi-tier translation
(interpreter, lite JIT, heavy optimizer), dual linker namespaces, and JNI
trampoline generation from method shorty strings.  It also shows guest CPU state
management, proxy library interception, and crash reporting with dual stack
traces.  In Android 17 the engine was consolidated under `cpu_emulation/`, and its
two-gear dispatcher split out of `runtime/`.  Android 17 QPR2 adds a default-on
optimizing `x86_64` jump-relaxation pass and flag-gated global SSA
(`kUseGlobalSSA` / `opt-ssa`) with late lowering.  It also adds signal-safe
syscall transitions (`ScopedEnterTranslationRuntime`), a 1 MB guarded
translation host stack, and `clone3`/`execveat` emulation.

The `native_bridge_support` libraries provide the guest-side runtime
environment.  They include 21 modified guest API libraries, original guest
libraries, a guest linker, a guest VDSO, and a guest `app_process`.  Android 17
QPR2 adds `libandroid_native_denylist` to the original guest library list.  The
matching host-side `libberberis_proxy_*` proxies are built from
`frameworks/libs/binary_translation/android_api/`.  Together with the bridge
implementation, they form a complete execution environment for foreign-ISA
applications.

The RISC-V focus positions Berberis as a strategic investment in Android's
future.  The comments in `riscv64_device.go` explicitly position it as a QEMU
successor, and the comprehensive vector extension support and CTS compatibility
demonstrate production-grade ambition.  Alongside the production
RISC-V-to-x86_64 path, the Android 17 tree carries ARM64 scaffolding in two
directions.  One is an interpreter-only RISC-V-on-ARM64 host path whose runtime
syscall bridge is an `-ENOSYS` stub.  The other is an ARM64-guest path whose
syscall emulation is implemented but which has no translator tiers yet.

### Key source files

| File | Role |
|------|------|
| `art/libnativebridge/include/nativebridge/native_bridge.h` | Canonical NativeBridgeCallbacks (v1-v9) definition |
| `art/libnativebridge/native_bridge.cc` | ART-side bridge management |
| `frameworks/libs/binary_translation/native_bridge/native_bridge.cc` | Berberis NativeBridgeItf export |
| `frameworks/libs/binary_translation/README.md` | Berberis getting started |
| `frameworks/libs/binary_translation/cpu_emulation/decoder/include/berberis/decoder/riscv64/decoder.h` | RISC-V decoder |
| `frameworks/libs/binary_translation/cpu_emulation/interpreter/riscv64/interpreter-main.cc` | Interpreter entry |
| `frameworks/libs/binary_translation/cpu_emulation/translator/riscv64/translator_x86_64.cc` | Three-tier dispatch (host=x86_64) |
| `frameworks/libs/binary_translation/cpu_emulation/translator/riscv64/translator_arm64.cc` | Interpreter-only dispatch (host=arm64) |
| `frameworks/libs/binary_translation/cpu_emulation/backend/x86_64/code_gen.cc` | x86_64 backend pipeline and late SSA lowering |
| `frameworks/libs/binary_translation/cpu_emulation/backend/x86_64/ssa.cc` | Global SSA construction, checking, and lowering |
| `frameworks/libs/binary_translation/cpu_emulation/assembler/include/berberis/assembler/x86_32_or_x86_64.h` | x86 optimizing jump-relaxation assembler pass |
| `frameworks/libs/binary_translation/guest_state/riscv64/include/berberis/guest_state/guest_state_arch.h` | RISC-V register definitions |
| `frameworks/libs/binary_translation/guest_loader/guest_loader.cc` | Guest ELF loading |
| `frameworks/libs/binary_translation/guest_os_primitives/guest_thread.cc` | Guest thread and guarded 1 MB host stack allocation |
| `frameworks/libs/binary_translation/runtime_primitives/include/berberis/runtime_primitives/host_stack.h` | Translation host stack size (`GetStackSizeForTranslation`) |
| `frameworks/libs/binary_translation/kernel_api/include/berberis/kernel_api/scoped_enter_translation_runtime.h` | Signal-safe syscall-to-runtime RAII guard |
| `frameworks/libs/binary_translation/kernel_api/runtime_bridge.cc` | Emulated `clone3`, `rt_sigaction`, and `mmap` syscall handlers |
| `frameworks/libs/binary_translation/kernel_api/exec_emulation.cc` | `execve` and `execveat` guest environment mangling |
| `frameworks/libs/binary_translation/jni/jni_trampolines.cc` | JNI trampoline generation |
| `frameworks/libs/binary_translation/proxy_loader/proxy_loader.cc` | Proxy library loading |
| `frameworks/libs/binary_translation/runtime/berberis.cc` | Runtime initialization |
| `frameworks/libs/native_bridge_support/native_bridge_support.mk` | Guest library manifest (including `libandroid_native_denylist`) |
| `frameworks/libs/binary_translation/enable_riscv64_to_x86_64.mk` | Product configuration |
| `build/soong/cc/config/riscv64_device.go` | RISC-V toolchain |
| `system/zygote/zygote-messages/schemas/messages.fbs` | FlatBuffers `instruction_set` fields for `zygote_next` |
| `system/zygote/species/android-native/src/lib.rs` | `AndroidNative` species `app_process_init` and `libnativebridge` wiring |
| `frameworks/base/libs/native_activity_thread/src/lib.rs` | Native process initialization and `libnativebridge` setup |
