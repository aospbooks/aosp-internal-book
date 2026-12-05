# Chapter 43: LFI In-Process Sandbox

Android has always isolated untrusted native code with the heaviest tool it
owns: a separate process. The software media codecs are the canonical example.
A malformed audio or video frame can drive a buffer overflow in a C decoder.
So AOSP runs the software codecs in their own hardened APEX process
(`com.android.media.swcodec`), reached over Binder. A memory-corruption
bug in `libopus` or an AAC decoder then cannot reach into the app or the media
server.

The isolation is real, but it is not free. Every decoded frame crosses a
process boundary. Buffers are shared through ashmem and Binder. A whole
process must be spawned, scheduled, and kept warm.

Android 17 adds a second, much lighter isolation primitive: **Lightweight Fault
Isolation (LFI)**. LFI confines an untrusted native library's memory accesses and
control flow to a reserved region of *its own host process's* address space.
Machine code enforces this, and a verifier has proven that this code cannot
escape the region.

The untrusted decoder runs in-process. It provably cannot read or write
outside its sandbox, jump to code outside it, or make raw
syscalls. There is no second process, no Binder hop, and no buffer copy across an
address-space boundary. Yet a memory-safety bug in the decoder stays inside the
sandbox.

The first production consumer is exactly the case that motivated swcodec in the
first place. It is a software Opus decoder that runs inside the media APEX.
LFI sandboxes it instead of (or alongside) the separate-process model. In
Android 17 QPR2, `libapexcodecs` also adds multilib builds. Memory-safe Rust
decoders for AAC, FLAC, and MP3 run in-process without an LFI box.

This chapter explains what LFI is and the threat model it serves. It describes
the verifier/runtime/binding split between the in-tree glue (`system/lfi`) and
the external toolchain (`external/lfi`). It shows how a sandboxed codec is
compiled and loaded, and the Soong LFI toolchain that builds it. It also covers
the QPR2 `libapexcodecs` expansion and the tradeoffs of in-process execution.

---

## 43.1 What LFI Is and the Threat Model

### 43.1.1 Software fault isolation, modernized

LFI is a software-fault-isolation (SFI) scheme. The idea is that you can run
untrusted machine code safely in your own address space. This works if the
*instructions themselves* constrain every memory access and every control
transfer that the code makes to a sandbox region.

Classic SFI (Google Native
Client and its predecessors) masked the high bits of every address before a
load, store, or jump. A sandboxed pointer could then never name memory outside a
power-of-two-aligned region. LFI is the modern, research-grade descendant of that
line of work. `system/lfi/README.md` points readers at the Stanford LFI paper and
the LLVM LFI documentation as background.

The key property is that safety does not depend on trusting the untrusted code.
It depends on two things the platform *does* trust:

1. A **compiler pass** that emits only sandbox-safe instruction sequences (masked
   addresses, restricted control flow, a reserved register holding the sandbox
   base), and
2. A **verifier** that re-checks the finished binary instruction by instruction
   and refuses to load anything that could escape. So even a malicious or
   miscompiled library cannot get past the gate.

Because the guarantee is re-established by the verifier at load time, the threat
model does not require trusting the toolchain that produced the binary. The
verifier is small, auditable, and the actual root of trust.

### 43.1.2 The threat model: memory safety without a second process

The asset LFI protects is the **host process** — for the first consumer, the
media swcodec process and, by extension, the buffers and credentials it holds.
The adversary is a malformed media bitstream that triggers undefined behavior
(out-of-bounds read/write, use-after-free, type confusion) inside an untrusted C
decoder. Without LFI the platform's only structural answer is to put that decoder
in a different process. Then the blast radius of a corruption bug is one
sacrificial process.

LFI offers a different containment boundary. The decoder runs in-process,
but the verified machine code guarantees three things. It can only touch its
sandbox region. It can only transfer control to verified targets inside the
sandbox. It cannot issue arbitrary syscalls, because every "syscall" becomes a
call back into a trusted runtime that decides what to allow.

What LFI is *not* is a confidentiality boundary against side channels or a
defense against logic bugs in the decoder's allowed behavior. It is a
**memory-safety** boundary: it turns "this codec has a heap overflow" from a
process-compromise primitive into a contained fault. The source reflects
this honestly. `MediaCodecInfo::getSecurityModel()` reports the LFI path
as `SECURITY_MODEL_MEMORY_SAFE`, distinct from the `SECURITY_MODEL_SANDBOXED`
(separate-process) model. It does not claim that the two are equivalent
(`frameworks/av/media/libmedia/MediaCodecInfo.cpp:199`).

The diagram contrasts the two containment strategies for the same untrusted
decoder.

#### Separate-process sandbox versus LFI in-process sandbox

```mermaid
flowchart TD
  subgraph classic["Classic: separate-process isolation"]
    APP1["App / media server process"] -->|"Binder + ashmem buffers"| SWP["com.android.media.swcodec process"]
    SWP --> DEC1["untrusted decoder<br/>(process boundary contains faults)"]
  end
  subgraph lfi["Android 17: LFI in-process isolation"]
    APP2["Host process (codec / app)"] --> RT["liblfi runtime<br/>(trusted)"]
    RT --> BOX["LFI sandbox region<br/>(verified machine code)"]
    BOX --> DEC2["untrusted decoder<br/>(masked loads/stores + control flow)"]
  end
```

## 43.2 The Verifier, Runtime, and Binding Split

LFI in Android is split across two trees that play very different roles. The
in-tree `system/lfi` repo holds the *shared glue* that every sandboxed library
needs. The `external/lfi` tree vendors the *upstream toolchain* — the verifier,
the runtime, the binding generator, and the instruction decoders. Understanding
which piece does what is the key to reading the codec integration later.

### 43.2.1 The external toolchain (`external/lfi`)

`external/lfi` is a vendored upstream dependency. The platform integrates it; it
does not modify its internals. There are seven components, each a separate upstream
project mirrored into AOSP.

**`lfi-verifier` (builds the `lfi-verifier` library and the `lfi-verify` host tool).** The verifier is the root of trust. It scans
a compiled code buffer and decides whether every instruction is sandbox-safe
before the runtime is ever allowed to execute it. Its public interface is a
handful of per-architecture entry points in
`external/lfi/lfi-verifier/src/include/lfiv.h:36-46`:

```c
// external/lfi/lfi-verifier/src/include/lfiv.h:37-46
bool
lfiv_verify_arm64(char *code, size_t size, uintptr_t addr, struct LFIVOptions *opts);

bool
lfiv_verify_x64(char *code, size_t size, uintptr_t addr, struct LFIVOptions *opts);

bool
lfiv_verify_riscv64(char *code, size_t size, uintptr_t addr, struct LFIVOptions *opts);
```

The `LFIVOptions` struct (`lfiv.h:12-26`) selects the sandbox model. There are two
box types (`lfiv.h:7-10`): `LFI_BOX_FULL`, which constrains both loads and stores
(and control flow), and `LFI_BOX_STORES`, a weaker stores-only mode. It can also
reserve a **context register** (`ctxreg`, `lfiv.h:19-22`). This is `x25` on arm64
and `r15` on x64. The sandbox is forbidden to modify it and may only use it for
64-bit loads/stores from the address it holds.

The sandbox base lives in a
separate reserved register — `x27` on arm64 (`REG_BASE`,
`external/lfi/lfi-verifier/src/arm64/verify.c:80`). The verifier links against
the instruction decoders below to understand the bytes it is checking.

**`lfi-runtime` (builds `liblfi`).** The runtime owns the sandbox at execution
time. Per `external/lfi/lfi-runtime/README.md:5-10`, it has three
sub-components. A `core` layer reserves virtual address space, maps sandbox
memory, and transfers control into and out of the sandbox. A `linux` layer
handles host calls, and an `sbox` C++ library adds a lightweight tainting API.
The core object model is three structs documented in
`external/lfi/lfi-runtime/core/include/lfi_core.h:16-28`:

- `LFIEngine` — "tracks a large pool of virtual memory and manages the allocation
  of sandboxes from this pool."
- `LFIBox` — "a region of the virtual address space reserved for a sandbox. There
  is one LFIBox object per sandbox."
- `LFIContext` — "a sandbox execution context, tracking the sandbox's registers,
  thread pointer, stack, and a reference to the corresponding LFIBox," with one
  context per sandbox thread.

`LFIOptions` (`lfi_core.h:30-59`) carries the box size, a `stores_only` toggle
that must agree with the verifier, and a deliberately scary `no_verify` flag.
The comment on that flag marks it "(unsafe)". Verification is on by default, and
the explicit opt-out turns it off.

**`lfi-bind` (a Go tool).** Sandboxed libraries are not called directly; the host
calls into them through generated trampolines. `external/lfi/lfi-bind/README.md`
describes the tool: "it generates routines to initialize the library sandbox, and
trampolines for calling functions from the library."

The workflow (README lines 20-31) has four steps. First, compile the library
with the LFI compiler to a `.a`. Second, relink it as a static-PIE against
`boxrt` to produce a `.lfi` sandbox image. Third, run `lfi-bind` over that image
to emit an init file and a trampolines file. Fourth, compile those into the
host.

The generated header also defines the `LFI_CALL(fn, ...)` macro
(`external/lfi/lfi-bind/embed/lib.h.in:216-229`). It wraps `LFI_CALL_0` through
`LFI_CALL_8` (`lib.h.in:168-212`) to zero-pad unused arguments up to eight total.
During initialization on Android, the generated init code copies the host
`__stack_chk_guard` value into the sandbox symbol when present
(`external/lfi/lfi-bind/embed/lib_init.c.in:343-350`). You will see `LFI_CALL`
all over the Opus integration.

**`rlbox` and `rlbox-lfi`.** RLBox is a general-purpose sandboxing API. The host
writes `tainted<T>` types, so the compiler forces it to validate any value that
crosses back out of the sandbox.

`external/lfi/rlbox-lfi/README.md` describes the
LFI plug-in as "integration with [the] RLBox sandboxing API to leverage the
sandboxing from the LFI compiler." In AOSP this is a header-only library
(`rlbox_lfi_headers`). It is the higher-level alternative to hand-written
trampolines and is available, but the first codec consumer does not use it yet.
The Soong `lfi.use_rlbox` property is wired but rejected as "not supported yet"
(`build/soong/cc/lfi.go:90-91`).

**`disarm` and `fadec`.** These are the instruction decoders the verifier depends
on: `disarm` is a fast, zero-dependency AArch64 decoder/encoder, and `fadec` is
the equivalent for x86-32/64. The verifier uses them to classify each instruction
it inspects; they carry no LFI policy of their own.

### 43.2.2 The in-tree glue (`system/lfi`)

`system/lfi` is the small amount of Android-specific code that every sandboxed
library links against. Per `system/lfi/README.md`, it is "code needed to compile
LFI in Android that is shared across the various sandboxed libraries," and it has
three pieces:

- **`boxrt`** — "a set of runtime stub functions that get linked with the
  sandboxed library." This is the code that runs *inside* the sandbox to bootstrap
  it. Its minimal form (`system/lfi/boxrt/boxrt_minimal.c`) implements `abort`,
  `lfi_brk`, and `lfi_pause` as raw `svc` syscalls. In Android 17 QPR2, it also
  defines `__stack_chk_guard` (`boxrt_minimal.c:24`) and `__stack_chk_fail`
  (`boxrt_minimal.c:47-51`), routing both `abort` and stack-protector failures
  through `lfi_crash` (`:27-39`) to `LFI_SYS_exit` (`93`). It also provides the
  `_lfi_malloc`/`_lfi_realloc`/`_lfi_calloc`/`_lfi_free` family plus `_lfi_ret`.
- **`allocator`** — "a thread-safe minimal allocator that utilizes spinlocks"
  (`system/lfi/allocator/alloc.c`). Android 17 QPR2 reworks it into `minialloc`,
  an implicit-free-list, first-fit allocator (`alloc.c:16-246`). Each block tracks
  a `prev` pointer and a `size | used` bit in `info` (`:70-73`), with forward and
  backward coalescing in `mini_free` (`:174-206`). An `atomic_flag` spinlock with
  `cpu_relax()` (`yield` on arm64, `:87-104`) guards `mini_sbrk` calls backed by
  `lfi_brk` (`-DBRK=lfi_brk` in `system/lfi/allocator/Android.bp:28`).
- **`relocator`** — "a minimal loader that does relocations for `-static-pie`
  that is necessary for lfi-bind" (`system/lfi/relocator/relocate.c` plus the
  architecture entry stub `system/lfi/relocator/start.S`). The sandbox
  image is a static-PIE. So something must apply its `R_*_RELATIVE` relocations on
  load, before any sandbox code runs. The relocator does exactly that and then
  jumps to the sandbox's `runtime_main`. On arm64, `start.S:24,53-63` also emits a
  `bti c` landing pad and the GNU BTI/PAC property note.

Both `libboxrt_minimal` (`system/lfi/boxrt/Android.bp:28-32`) and `liballocator`
(`system/lfi/allocator/Android.bp:31-35`) grant visibility to
`//external/aac/xhe-aac:__subpackages__` alongside
`//external/libopus:__subpackages__` to support stack-protected C/C++ AAC builds.
These three pieces combine into the runtime image baked into the sandbox library.
The verifier (a trusted host component) and `boxrt`/`allocator`/`relocator`
(untrusted sandbox-side code) are on opposite sides of the trust boundary.
They ship in adjacent repos, but they are still on opposite sides. The in-sandbox
glue is itself verified before it runs.

This division of labor is summarized below.

#### Trust boundary across the LFI components

```mermaid
flowchart LR
  subgraph trusted["Trusted host side"]
    VER["lfi-verifier library<br/>(external/lfi/lfi-verifier)"]
    RUN["liblfi runtime<br/>(external/lfi/lfi-runtime)"]
    TRAMP["generated trampolines<br/>(lfi-bind LFI_CALL)"]
  end
  subgraph untrusted["Untrusted, inside the sandbox"]
    BOXRT["boxrt stubs<br/>(system/lfi/boxrt)"]
    ALLOC["spinlock allocator<br/>(system/lfi/allocator)"]
    RELOC["static-PIE relocator<br/>(system/lfi/relocator)"]
    LIB["the untrusted library<br/>(e.g. libopus)"]
  end
  DEC["disarm / fadec decoders"] --> VER
  VER -->|"checks before load"| LIB
  TRAMP -->|"enter / exit"| RUN
  RUN -->|"maps + runs"| LIB
```

## 43.3 Building a Sandboxed Codec with the Soong LFI Toolchain

Compiling a library to safe machine code is the verifier's precondition, and that
is a build-system job. Android 17 teaches Soong about an LFI cross-toolchain and a
per-module opt-in.

### 43.3.1 The LFI toolchain in Soong

Soong models LFI as a distinct toolchain selected alongside the OS and
architecture. `build/soong/cc/config/toolchain.go` keys its toolchain-factory map
on `[os][arch][lfi]`. `registerLFIToolchainFactory` registers the `lfi=true`
slot. The `Toolchain` interface exposes an `Lfi() bool` method, so the rest of
Soong can ask whether a variant is built for LFI.

The arm64 LFI toolchain itself lives in
`build/soong/cc/config/arm64_lfi_device.go`. It is a thin specialization of the
ordinary arm64 device toolchain with an LFI-specific clang target triple and a
forced baseline architecture:

```go
// build/soong/cc/config/arm64_lfi_device.go:37-45
func (t *toolchainLFIArm64) ClangTriple() string {
	return "aarch64_lfi-unknown-linux-android30"
}

func (t *toolchainLFIArm64) Cflags(ctx ToolchainFlagsContext) FlagsWithDeps {
	return FlagsWithDeps{
		Flags: []string{"${config.Arm64Cflags}", "-mno-outline-atomics"},
	}
}
```

The `aarch64_lfi-...` triple is what drives clang's LFI assembly-rewriting pass.
The reserved context register and masked memory accesses come from the compiler,
not from Soong flags. The factory also forces `armv8-a`/`cortex-a53` with
`branchprot`, because, as the comment notes, "that's all the lfi compiler supports
for now" (`arm64_lfi_device.go:75-89`). Only arm64 device is registered
(`arm64_lfi_device.go:91-93`); there is no host or x86 LFI toolchain in 17.

### 43.3.2 How a module opts in

A `cc` module enables LFI through two cooperating properties parsed in
`build/soong/cc/lfi.go`:

- `lfi_supported: true` declares that a module *may* be built in an LFI variant.
- `lfi: { enabled: true }` (on a binary) actually turns it on. The
  `LFIProperties` struct (`build/soong/cc/lfi.go:39-45`) also carries
  `stores_only` and `use_rlbox`, both currently rejected as unsupported
  (`lfi.go:87-92`).

`lfi.begin` (`build/soong/cc/lfi.go:77-97`) gates LFI to arm64 device, non-SDK
variants only, and enforces the contract that `lfi.enabled` requires
`lfi_supported: true`:

```go
// build/soong/cc/lfi.go:77-85
func (lfi *Lfi) begin(ctx BaseModuleContext) {
	lfiEnabled := Bool(lfi.Properties.Lfi.Enabled)
	if ctx.Host() || ctx.Arch().ArchType != android.Arm64 || ctx.isSdkVariant() {
		lfiEnabled = false
	}

	if lfiEnabled && !ctx.Module().(*Module).IsLFISupported() {
		ctx.PropertyErrorf("lfi.enabled", "lfi_supported: true must be set if LFI is enabled for the module.")
	}
```

When LFI is enabled on a binary, it then propagates down its static-dependency graph.
A `lfiTransitionMutator` (`build/soong/cc/lfi.go:149-255`) creates an
`lfi_stores_and_loads` (or `lfi_stores_only`) variant of every static dependency
of an LFI binary. So the whole transitive closure is recompiled with the LFI
toolchain. That is why the C library and math library need LFI builds of their
own. `libc_lfi` (`bionic/libc/Android.bp`) and `libm_lfi`
(`bionic/libm/Android.bp`) are arm64-only, `stl: "none"`,
`lfi_supported: true` static libraries restricted to the swcodec APEX
(`libc_lfi` also sets `nocrt: true`). A sandboxed
library has no normal libc — it links these LFI-built variants instead.

### 43.3.3 `system_lfi_defaults`

`system/lfi/Android.bp` splits architecture gating into `lfi_arch_defaults` and
collects the common sandbox settings into `system_lfi_defaults`:

```
// system/lfi/Android.bp:32-65
cc_defaults {
    name: "lfi_arch_defaults",
    lfi_supported: true,
    arch: {
        arm: { enabled: false },
        arm64: { enabled: true },
        x86: { enabled: false },
        x86_64: { enabled: false },
    },
}

cc_defaults {
    name: "system_lfi_defaults",
    defaults: ["lfi_arch_defaults"],
    stl: "none",
    system_shared_libs: [],
    nocrt: true,
    min_sdk_version: "apex_inherit",
    apex_available: [
        "com.android.media.swcodec",
    ],
    static_libs: [
        "libc_lfi",
        "libm_lfi",
    ],
}
```

Everything here follows from the sandbox model. `stl: "none"` and
`system_shared_libs: []` are there because the sandbox has no normal C++ or system
libraries. `nocrt: true` is there because `boxrt`/`relocator` supply startup, not
the ordinary CRT. `libc_lfi`/`libm_lfi` are the only libraries, and the defaults
are arm64-only. `apex_available` is restricted to `com.android.media.swcodec`,
which both documents and enforces that the first production scope is exactly the
software codec APEX.

The end-to-end build pipeline for the Opus sandbox is the chain of all of the
above.

#### Build-time pipeline: from libopus source to a verified sandbox library

```mermaid
flowchart TD
  SRC["libopus source"] --> CC["LFI clang toolchain<br/>(aarch64_lfi triple, rewriting pass)"]
  CC --> LFILIB["libopus.a (LFI-built) + libc_lfi / libm_lfi"]
  LFILIB --> PIE["relink as static-PIE with boxrt + relocator"]
  PIE --> VER["lfi-verifier (LFI_BOX_FULL)"]
  PIE --> BIND["lfi-bind: generate init + trampolines"]
  VER -->|"verify stamp gates the bind step"| BIND
  BIND --> OUT["libopus_lfi sandbox image<br/>(in com.android.media.swcodec)"]
  VER -->|"unsafe instruction"| FAIL["build/load rejected"]
```

## 43.4 Loading and Running a Sandboxed Codec

The runtime consumer is the media codec stack. The boundary across which a
sandboxed codec is exposed is `libapexcodecs`. The switch that selects the
in-process LFI path is the `in_process_sw_codec_lfi` aconfig flag. The actual
sandboxed decoder is `C2ApexOpusDec`.

### 43.4.1 `libapexcodecs`: the C ABI boundary

`libapexcodecs` is a stable C ABI that lets the updatable media (swcodec) APEX
expose Codec2 software components to the framework. Its header
(`frameworks/av/media/module/libapexcodecs/include/apex/ApexCodecs.h`) defines an
opaque C surface — `ApexCodec_ComponentStore`, `ApexCodec_Component`, and
`ApexCodec_Component_create/start/flush/reset/process` — and the framework loads
the implementation lazily by `dlopen`ing
`libcom.android.media.swcodec.apexcodecs.so`
(`frameworks/av/media/codec2/hal/client/ApexCodecsLazy.cpp:104`).

Crucially for LFI, the header also exposes a pair of memory-mapping hooks.
`ApexCodec_GetMapFn` and `ApexCodec_GetUnmapFn`
(`ApexCodecs.h:275-297`) return `mmap`/`munmap`-shaped function pointers, and the
header explains exactly why they exist:

> This is used by the framework to handle memory buffers when codecs are running
> under sandboxing mechanisms such as LFI (Lightweight Fault Isolation). In such
> cases, the mapping needs to have an address in the specific sandboxed region for
> the sandboxed library to access the pointer.

A sandboxed decoder can only touch addresses inside its box, so the framework
cannot hand it a buffer mapped at an arbitrary host address. These hooks let the
sandbox supply the mapping so the buffer lands inside the box.

### 43.4.2 The `in_process_sw_codec_lfi` flag

The whole path is gated by a single aconfig flag
(`frameworks/av/media/aconfig/codec_fwk.aconfig:145-150`):

```
flag {
  name: "in_process_sw_codec_lfi"
  namespace: "codec_fwk"
  description: "Feature flag for supporting in-process software codec using LFI"
  bug: "435023366"
}
```

It is read in two places. First, it controls how a codec advertises its security
model. `MediaCodecInfo::getSecurityModel()` reports an ApexCodecs-owned component
as memory-safe only when the flag is on
(`frameworks/av/media/libmedia/MediaCodecInfo.cpp:199-206`):

```cpp
// frameworks/av/media/libmedia/MediaCodecInfo.cpp:199-206
int MediaCodecInfo::getSecurityModel() const {
    if (android::media::codec::provider_->in_process_sw_codec_lfi()) {
        if (mOwner == "codec2::__ApexCodecs__") {
            return SECURITY_MODEL_MEMORY_SAFE;
        }
    }
    return SECURITY_MODEL_SANDBOXED;
}
```

Second, it registers the sandbox-aware buffer-mapping routines. In Android 17
QPR2, `ApexHandler::run()` checks `in_process_sw_codec_lfi()` and registers
`ApexCodec_GetMapFn` and `ApexCodec_GetUnmapFn` with
`C2LinearBufferMapperRegistry`
(`frameworks/av/media/codec2/vndk/include/C2LinearBufferMapperRegistry.h:46-47`)
to get a `mMappingTag` (`frameworks/av/media/codec2/hal/client/client.cpp:1570-1579`).
It unregisters that tag when the handler stops (`client.cpp:1643-1645`). Both
`allocOutputBuffer` (`client.cpp:1942-1947`) and `fillMemory` (`:2061-2066`) then
pass `mMappingTag` into `_C2BlockFactory` so buffers map inside the box:

```cpp
// frameworks/av/media/codec2/hal/client/client.cpp:1570-1579, 1942-1947
if (android::media::codec::provider_->in_process_sw_codec_lfi()) {
    if (__builtin_available(android 37, *)) {
        ApexCodec_MapFn mapFn = ApexCodec_GetMapFn(mApexStore, mComponentName.c_str());
        ApexCodec_UnmapFn unmapFn = ApexCodec_GetUnmapFn(
                mApexStore, mComponentName.c_str());
        tag = C2LinearBufferMapperRegistry::GetInstance()
                .RegisterMappingRoutines(mapFn, unmapFn);
    }
}
mMappingTag = tag;
// ...
if (__builtin_available(android 37, *)) {
    linearView->emplace(_C2BlockFactory::MapLinearWithMapper(
            *linearBlock, mMappingTag).get());
}
```

### 43.4.3 `C2ApexOpusDec`: a codec inside the box

`C2ApexOpusDec` (`frameworks/av/media/module/libapexcodecs/C2ApexOpusDec.cpp`) is
the first decoder wired to run inside an LFI sandbox. In
`ApexCodecsStoreImpl.cpp:114-122`, its registration requires `__aarch64__`,
`android::media::swcodec::flags::opus_inproc_software_decoder()`
(`frameworks/av/media/aconfig/swcodec_flags.aconfig:86-92`), and a 64-bit-only
device (`ro.product.cpu.abilist32` empty). The `libopus` functions it calls are
not linked directly; they are reached through the `lfi-bind`-generated
`libopus_lfi_bin_box` shim (`#include "libopus_lfi_bin_box.h"`,
`C2ApexOpusDec.cpp:38`). Four things happen at the integration seam.

**The sandbox is initialized once.** A `SandboxInitializer` singleton calls the
generated box-init exactly once, guarded by a mutex
(`C2ApexOpusDec.cpp:95-104`), and the decoder constructor calls
`SandboxInitializer::Get().ensure()` (`:208`):

```cpp
// frameworks/av/media/module/libapexcodecs/C2ApexOpusDec.cpp:95-104
bool ensure() {
    std::unique_lock lk(mMutex);
    if (mInit) {
        LOG(INFO) << "ensure: sandbox is already initialized";
        return true;
    }
    mInit = libopus_lfi_bin_box_init();
    LOG(INFO) << "ensure: sandbox is" << (mInit ? "" : " not") << " initialized.";
    return mInit;
}
```

**Memory comes from inside the box.** Allocations that the decoder will touch use
the sandbox heap, not the host heap. `LfiAlloc` is a RAII wrapper around the
generated `libopus_lfi_bin_box_malloc`/`_free` (`C2ApexOpusDec.cpp:72-86`). The
mapping hooks that the framework asked for in §43.4.2 forward to the box's own
`mmap`/`munmap` (`C2ApexOpusDec.cpp:244-251`):

```cpp
// frameworks/av/media/module/libapexcodecs/C2ApexOpusDec.cpp:244-251
void *C2ApexOpusDec::Map(void *addr, size_t size, int prot, int flags, int fd, off_t offset) {
    return ::libopus_lfi_bin_box_mmap(addr, size, prot, flags, fd, offset);
}

int C2ApexOpusDec::Unmap(void *addr, size_t size) {
    return ::libopus_lfi_bin_box_munmap(addr, size);
}
```

**Host signals are blocked during sandbox calls.** In Android 17 QPR2,
`C2ApexOpusDec::SignalBlocker` (`C2ApexOpusDec.cpp:116-145`) masks all signals
via `pthread_sigmask(SIG_BLOCK, ...)` and checks `gettid()` across `flush()`
(`:277-281`), `reset()` (`:294-298`), and `process()` (`:320-324`). This stops an
asynchronous host signal from running on a sandbox stack mid-call.

**Every codec call crosses the trampoline.** The actual decode work invokes
`libopus` only through the `LFI_CALL` macro. This macro routes the call through the
generated trampoline into the sandbox and back. Examples are the call that
creates the decoder (`C2ApexOpusDec.cpp:412-418`) and the call that decodes a
frame (`:530-536`):

```cpp
// frameworks/av/media/module/libapexcodecs/C2ApexOpusDec.cpp:412-418, 530-536
mDecoder = LFI_CALL(opus_multistream_decoder_create, /* ...args... */);
// ...
int numSamples = LFI_CALL(opus_multistream_decode, /* ...args... */);
```

The decoder is reached only through `LFI_CALL`, and it only ever touches
box-allocated, box-mapped memory. So a corruption bug in `opus_multistream_decode`
can scribble over the sandbox heap but cannot reach the host process's memory.
It also cannot make a syscall. This is because the verifier guarantees that the only way out is
back through the runtime's host-call handler.

The end-to-end runtime flow is below.

#### Runtime: decoding a frame through the LFI sandbox

```mermaid
sequenceDiagram
    participant FW as Framework_codec2_client
    participant AC as libapexcodecs_C_ABI
    participant OD as C2ApexOpusDec
    participant RT as liblfi_runtime
    participant SBX as libopus_lfi_sandbox
    FW->>AC: ApexCodec_Component_create for __ApexCodecs__
    AC->>OD: construct decoder
    OD->>RT: libopus_lfi_bin_box_init, runs once
    FW->>AC: map input buffer via ApexCodec_GetMapFn
    AC->>OD: Map callback into the sandbox
    OD->>SBX: buffer mapped inside sandbox region
    FW->>AC: ApexCodec_Component_process for a frame
    AC->>OD: process
    OD->>RT: LFI_CALL opus_multistream_decode
    RT->>SBX: enter sandbox, verified code only
    SBX-->>RT: decoded PCM, faults contained in sandbox
    RT-->>OD: return value
    OD-->>FW: output buffer
```

## 43.5 Multilib ApexCodecs and Rust In-Process Decoders

Android 17 QPR2 broadens the in-process codec lineup in `libapexcodecs`, but it
does not put every new decoder inside an LFI box. Instead, it pairs LFI for C
(`libopus_lfi`) with memory-safe Rust decoders for AAC, FLAC, and MP3, and
enables multilib `com.android.media.swcodec` builds under `RELEASE_APEX_CODECS`.

### 43.5.1 Multilib `com.android.media.swcodec` under `RELEASE_APEX_CODECS`

The release build flag `RELEASE_APEX_CODECS` controls both the APEX multilib
mode and which codecs compile into `libcom.android.media.swcodec.apexcodecs.so`.
Its declaration defaults to `false`
(`build/release/flag_declarations/RELEASE_APEX_CODECS.textproto:1-6`), while
`cp2a` and `trunk_staging` set it to `true`
(`build/release/flag_values/cp2a/RELEASE_APEX_CODECS.textproto:1-4`).

When `RELEASE_APEX_CODECS` is `true`, `com.android.media.swcodec-defaults` sets
`compile_multilib` to `"both"` (`frameworks/av/apex/Android.bp:198-201`). The
`mediaswcodec` binary and its HIDL libraries stay under `multilib.first`
(`frameworks/av/apex/Android.bp:182-193`), while
`libcom.android.media.swcodec.apexcodecs` ships for both 32-bit and 64-bit
clients (`frameworks/av/apex/Android.bp:194-197`).

In `frameworks/av/media/module/libapexcodecs/Android.bp:74-136`,
`RELEASE_APEX_CODECS` compiles `C2ApexAacDec.cpp`, `C2ApexFlacDec.cpp`, and
`C2ApexMp3Dec.cpp` for all enabled ABIs. Meanwhile, `C2ApexOpusDec.cpp`,
`liblfi`, and `libopus_lfi` remain inside `arch.arm64`
(`frameworks/av/media/module/libapexcodecs/Android.bp:119-136`).

### 43.5.2 AAC via `libaac_ffi` (`C2ApexAacDec`)

`system/lfi` grants `libboxrt_minimal` and `liballocator` visibility to
`external/aac/xhe-aac` (`libFraunhoferXHEAACEnc`, the xHE-AAC encoder in
`external/aac/xhe-aac/Android.bp:34-35`). However, `libapexcodecs` does not
sandbox the C/C++ AAC decoder (`libFraunhoferAAC`,
`external/aac/cpp/Android.bp:1-2`) in LFI. Instead, `C2ApexAacDec` links the
Rust `libaac_ffi` static library (`external/aac/rust/Android.bp:34-60`) directly
into the host APEX library.

`C2ApexAacDec` calls `aacDecoder_Decode`, `aacDecoder_Close`, and related FFI
functions directly without `LFI_CALL` trampolines
(`frameworks/av/media/module/libapexcodecs/C2ApexAacDec.cpp:421,685`). Because
Rust enforces memory safety without a sandbox region, `C2ApexAacDec::Map` and
`Unmap` forward directly to `::mmap` and `::munmap` (`C2ApexAacDec.cpp:451-458`).
`ApexCodecsStoreImpl.cpp:124` registers `C2ApexAacDec` whenever
`ENABLE_APEX_CODECS` is compiled and API level is at least 37.

### 43.5.3 Symphonia Rust FLAC and MP3 decoders

Android 17 QPR2 also adds two Symphonia-based Rust decoders to
`libapexcodecs`:

- **`C2ApexFlacDec`** (`c2.android.inproc.flac.decoder`,
  `frameworks/av/media/module/libapexcodecs/C2ApexFlacDec.cpp:39`) wraps
  `FLACDecoderSymphonia`
  (`frameworks/av/media/module/codecs/flac/symphonia/FLACDecoderSymphonia.h:50-76`).
  That C++ shim calls `symphonia_flac_decoder_create` and
  `symphonia_flac_decoder_decode` in `libflacdec_symphonia`
  (`frameworks/av/media/module/codecs/flac/symphonia/src/lib.rs`).
- **`C2ApexMp3Dec`** (`c2.android.inproc.mp3.decoder`,
  `frameworks/av/media/module/libapexcodecs/C2ApexMp3Dec.cpp:33`) wraps
  `Mp3DecoderSymphonia`
  (`frameworks/av/media/module/codecs/mp3dec/symphonia/Mp3DecoderSymphonia.h:39-55`).
  That shim calls `symphonia_mp3_parse_header`, `symphonia_mp3_decoder_create`,
  and `symphonia_mp3_decoder_decode` in `libmp3dec_symphonia`
  (`frameworks/av/media/module/codecs/mp3dec/symphonia/src/lib.rs:65-291`).

Like `C2ApexAacDec`, both decoders implement `Map` and `Unmap` as plain
`::mmap` and `::munmap` (`C2ApexFlacDec.cpp:135-141`,
`C2ApexMp3Dec.cpp:115-121`). `ApexCodecsStoreImpl.cpp:125-130` registers them
behind `android.media.swcodec.flags.flac_inproc_software_decoder` and
`mp3_inproc_software_decoder`
(`frameworks/av/media/aconfig/swcodec_flags.aconfig:28-34,69-75`), both enabled
in `cp4a` and `trunk_staging`.

| Component | MIME / Codec | Isolation Mechanism | Gating in `ApexCodecsStoreImpl.cpp` | Mapping Hooks |
|------|------|------|------|------|
| `C2ApexOpusDec` | Opus (`libopus_lfi`) | LFI sandbox (`LFI_CALL`) | `ENABLE_APEX_CODECS`, `__aarch64__`, `opus_inproc_software_decoder`, empty `abilist32`, API >= 37 | `libopus_lfi_bin_box_mmap` / `_munmap` |
| `C2ApexAacDec` | AAC (`libaac_ffi`) | Rust memory safety | `RELEASE_APEX_CODECS` (`ENABLE_APEX_CODECS`), API >= 37 | `::mmap` / `::munmap` |
| `C2ApexFlacDec` | FLAC (`libflacdec_symphonia`) | Rust memory safety | `ENABLE_APEX_CODECS`, `flac_inproc_software_decoder`, API >= 37 | `::mmap` / `::munmap` |
| `C2ApexMp3Dec` | MP3 (`libmp3dec_symphonia`) | Rust memory safety | `ENABLE_APEX_CODECS`, `mp3_inproc_software_decoder`, API >= 37 | `::mmap` / `::munmap` |

#### In-process codec paths in libapexcodecs

```mermaid
flowchart LR
  STORE["ApexCodecsStoreImpl<br/>(API level >= 37)"] -->|"__aarch64__, abilist32 empty,<br/>opus_inproc_software_decoder"| OPUS["C2ApexOpusDec<br/>(LFI sandbox + LFI_CALL)"]
  STORE -->|"ENABLE_APEX_CODECS"| AAC["C2ApexAacDec<br/>(Rust libaac_ffi)"]
  STORE -->|"flac_inproc_software_decoder"| FLAC["C2ApexFlacDec<br/>(Rust Symphonia FLAC)"]
  STORE -->|"mp3_inproc_software_decoder"| MP3["C2ApexMp3Dec<br/>(Rust Symphonia MP3)"]
  OPUS --> BOXMAP["box_mmap / box_munmap<br/>(sandbox region)"]
  AAC --> HOSTMAP["::mmap / ::munmap<br/>(host address space)"]
  FLAC --> HOSTMAP
  MP3 --> HOSTMAP
```

## 43.6 Security Tradeoffs

LFI changes the shape of the isolation problem rather than strictly improving it,
and the tradeoffs are worth being precise about.

**What you gain.** The decoder runs in-process, so there is no Binder round trip
and no cross-process buffer plumbing for every frame. This gives lower latency
and less overhead than the separate-process model.

The memory-safety guarantee does not
depend on trusting the decoder or even the compiler. This is because the verifier
re-checks the finished binary and rejects anything unsafe. The trusted computing
base for the guarantee is the small verifier plus the runtime, not the large
untrusted library. And the boundary is fine-grained: each sandboxed library gets
its own `LFIBox`.

**What you give up relative to a separate process.** A process boundary is a
coarse but very well-understood barrier: separate address space, separate
credentials, kernel-enforced, and effective against more than memory-safety bugs.
LFI's guarantee is narrower — it is memory safety and control-flow confinement,
enforced by verified code in the *same* address space. It does not by itself stop
side-channel leakage, and its correctness rests on the verifier being right about
every instruction form. That is precisely why the platform models the LFI codec as
`SECURITY_MODEL_MEMORY_SAFE` and not as the same thing as
`SECURITY_MODEL_SANDBOXED` (`frameworks/av/media/libmedia/MediaCodecInfo.cpp:199`).
They are different guarantees, and the platform shows them to callers as
different models.

**Why the scope is deliberately small in 17.** Several signals in the source say
"new and constrained". LFI is arm64-device-only in Soong
(`build/soong/cc/lfi.go:79`). `system_lfi_defaults` is `apex_available` only to
`com.android.media.swcodec` (`system/lfi/Android.bp:58-60`). The buffer-mapping
path is behind `in_process_sw_codec_lfi`
(`frameworks/av/media/aconfig/codec_fwk.aconfig:146`), and `C2ApexOpusDec`
requires `opus_inproc_software_decoder` on 64-bit-only arm64 devices
(`ApexCodecsStoreImpl.cpp:114-122`). The weaker stores-only and RLBox modes are
parsed but rejected as "not supported yet" (`build/soong/cc/lfi.go:88-91`).

In Android 17 QPR2, `libopus_lfi` remains the only shipping LFI consumer. AAC,
FLAC, and MP3 expand in-process decoding through memory-safe Rust crates across a
multilib APEX. This is a conservative strategy: use LFI only where an untrusted C
library cannot easily move to Rust or a separate process.

The honest summary is that LFI is not a replacement for process isolation. It is a
second, lighter tool. It gives memory safety for untrusted native code where a
whole extra process would be too expensive. A small verified TCB carries the
guarantee.

## 43.7 Try It

These commands inspect the LFI integration on an Android 17 source tree and a
running device. Run the tree commands from an `android17-qpr2-release` checkout.

- See the in-tree glue, `minialloc`, and stack-protector stubs:

  ```bash
  ls system/lfi system/lfi/boxrt system/lfi/allocator system/lfi/relocator
  grep -n "__stack_chk" system/lfi/boxrt/boxrt_minimal.c
  sed -n '16,74p' system/lfi/allocator/alloc.c
  ```

- Read the `cc_defaults` every sandboxed library inherits:

  ```bash
  sed -n '32,65p' system/lfi/Android.bp
  ```

- Find the LFI toolchain wiring in Soong and the per-module opt-in:

  ```bash
  grep -rn "Lfi()\|registerLFIToolchainFactory" build/soong/cc/config/
  sed -n '37,45p' build/soong/cc/config/arm64_lfi_device.go
  sed -n '39,97p' build/soong/cc/lfi.go
  ```

- Locate the feature flag and its read sites:

  ```bash
  grep -n -A4 "in_process_sw_codec_lfi" frameworks/av/media/aconfig/codec_fwk.aconfig
  grep -rn "in_process_sw_codec_lfi\|C2LinearBufferMapperRegistry" \
      frameworks/av/media/libmedia frameworks/av/media/codec2/hal/client
  ```

- Read the sandbox seam in the Opus decoder:

  ```bash
  grep -n "libopus_lfi_bin_box\|LFI_CALL\|SandboxInitializer\|SignalBlocker" \
      frameworks/av/media/module/libapexcodecs/C2ApexOpusDec.cpp
  ```

- Inspect the multilib APEX configuration and Symphonia Rust decoder registration:

  ```bash
  grep -n -C3 "RELEASE_APEX_CODECS" frameworks/av/apex/Android.bp \
      frameworks/av/media/module/libapexcodecs/Android.bp
  sed -n '111,136p' frameworks/av/media/module/libapexcodecs/ApexCodecsStoreImpl.cpp
  ```

- Inspect the external verifier and runtime contracts:

  ```bash
  sed -n '1,54p' external/lfi/lfi-verifier/src/include/lfiv.h
  sed -n '16,59p' external/lfi/lfi-runtime/core/include/lfi_core.h
  ```

- On an Android 17 device, check the aconfig flag states. Remember that aconfig
  flags use their fully-qualified package name:

  ```bash
  adb shell device_config get codec_fwk android.media.codec.in_process_sw_codec_lfi
  adb shell printflags | grep -E "in_process_sw_codec_lfi|inproc_software_decoder"
  ```

## Summary

- **LFI is software fault isolation for untrusted native code.** It confines a
  library's memory accesses and control flow to a reserved region of its host
  process via verified machine code. This gives a memory-safety boundary without a
  separate process. Android 17 adds it as a second, lighter isolation primitive
  alongside the classic separate-process sandbox.
- **The threat model is memory safety, not full process isolation.** The asset is
  the host process; the adversary is a malformed bitstream corrupting an untrusted
  C decoder. The platform reflects the distinction by reporting the LFI codec as
  `SECURITY_MODEL_MEMORY_SAFE`, separate from the separate-process
  `SECURITY_MODEL_SANDBOXED`.
- **Verifier, runtime, and binding split across two trees.** `external/lfi`
  vendors the toolchain: `lfi-verifier`, `lfi-runtime` (`core`, `linux`, and
  `sbox`), `lfi-bind` (zero-padded `LFI_CALL` macros and `__stack_chk_guard`
  init), `rlbox`/`rlbox-lfi`, and `disarm`/`fadec`. `system/lfi` adds `boxrt`
  (`__stack_chk_fail`/`__stack_chk_guard` via `lfi_crash`), the reworked
  `minialloc` spinlock allocator, and a static-PIE `relocator`.
- **Soong has an LFI cross-toolchain.** An `aarch64_lfi` clang triple drives the
  rewriting pass. Modules opt in with `lfi_supported`/`lfi: { enabled }`. A
  transition mutator recompiles the whole static-dependency closure (hence
  `libc_lfi`/`libm_lfi`). `system_lfi_defaults` packages the common settings,
  scoped to the swcodec APEX and arm64.
- **`C2ApexOpusDec` runs inside the LFI box.** `ApexHandler::run()` registers
  `ApexCodec_GetMapFn`/`GetUnmapFn` with `C2LinearBufferMapperRegistry`.
  `C2ApexOpusDec` initializes the sandbox once, blocks host signals with
  `SignalBlocker`, allocates and maps inside the box, and enters `libopus` only
  through `LFI_CALL` trampolines.
- **QPR2 widens `libapexcodecs` with multilib builds and Rust decoders.** Under
  `RELEASE_APEX_CODECS`, `com.android.media.swcodec` compiles `apexcodecs` for
  both 32-bit and 64-bit clients. `C2ApexAacDec` (`libaac_ffi`),
  `C2ApexFlacDec` (`libflacdec_symphonia`), and `C2ApexMp3Dec`
  (`libmp3dec_symphonia`) run in-process without LFI, using Rust memory safety
  and plain `::mmap`/`::munmap`.
- **The tradeoff is a narrower guarantee for much lower cost.** LFI buys
  in-process memory safety with a small verified TCB, but it is not a substitute
  for a separate process. In 17 QPR2, LFI stays scoped to `C2ApexOpusDec` on
  64-bit-only arm64 devices behind feature flags.

### Key Source Files Reference

| File | Purpose |
|------|---------|
| `system/lfi/README.md` | Describes the in-tree glue: `boxrt`, `allocator`, `relocator` |
| `system/lfi/Android.bp` | `lfi_arch_defaults` and `system_lfi_defaults` (arm64, nocrt, swcodec-only) |
| `system/lfi/boxrt/boxrt_minimal.c` | In-sandbox runtime stubs (`abort`, `__stack_chk_fail`, `lfi_brk`, `_lfi_ret`) |
| `system/lfi/allocator/alloc.c` | Reworked `minialloc` spinlock allocator with coalescing |
| `system/lfi/relocator/relocate.c` | Static-PIE relocation loader for the sandbox image |
| `external/lfi/lfi-verifier/src/include/lfiv.h` | Verifier API: `lfiv_verify_arm64/x64/riscv64`, box types |
| `external/lfi/lfi-runtime/core/include/lfi_core.h` | Runtime model: `LFIEngine`, `LFIBox`, `LFIContext`, `LFIOptions` |
| `external/lfi/lfi-bind/README.md` | Trampoline/init generator; sandboxed-library workflow |
| `external/lfi/lfi-bind/embed/lib.h.in` | `LFI_CALL` and `LFI_CALL_0`..`LFI_CALL_8` zero-padding macros |
| `external/lfi/rlbox-lfi/README.md` | RLBox API integrated with the LFI backend |
| `build/soong/cc/lfi.go` | `lfi_supported`/`lfi.enabled` properties, transition mutator |
| `build/soong/cc/config/arm64_lfi_device.go` | arm64 LFI toolchain (`aarch64_lfi` clang triple) |
| `build/soong/cc/config/toolchain.go` | Toolchain `Lfi()` selection and factory registration |
| `bionic/libc/Android.bp` / `bionic/libm/Android.bp` | `libc_lfi` / `libm_lfi` LFI-built C/math libraries |
| `frameworks/av/apex/Android.bp` | Multilib `com.android.media.swcodec` gated by `RELEASE_APEX_CODECS` |
| `frameworks/av/media/aconfig/codec_fwk.aconfig` | `in_process_sw_codec_lfi` feature flag |
| `frameworks/av/media/aconfig/swcodec_flags.aconfig` | `opus_`, `flac_`, and `mp3_inproc_software_decoder` flags |
| `frameworks/av/media/module/libapexcodecs/include/apex/ApexCodecs.h` | C ABI boundary; `ApexCodec_GetMapFn`/`GetUnmapFn` for LFI |
| `frameworks/av/media/module/libapexcodecs/ApexCodecsStoreImpl.cpp` | Registers `C2ApexOpusDec`, `C2ApexAacDec`, `C2ApexFlacDec`, `C2ApexMp3Dec` |
| `frameworks/av/media/module/libapexcodecs/C2ApexOpusDec.cpp` | Sandboxed Opus decoder: init, `SignalBlocker`, alloc, map, `LFI_CALL` |
| `frameworks/av/media/module/libapexcodecs/C2ApexAacDec.cpp` | Rust `libaac_ffi` in-process AAC decoder |
| `frameworks/av/media/module/libapexcodecs/C2ApexFlacDec.cpp` | Symphonia Rust FLAC in-process decoder |
| `frameworks/av/media/module/libapexcodecs/C2ApexMp3Dec.cpp` | Symphonia Rust MP3 in-process decoder |
| `frameworks/av/media/libmedia/MediaCodecInfo.cpp` | `getSecurityModel()` -> `SECURITY_MODEL_MEMORY_SAFE` |
| `frameworks/av/media/codec2/hal/client/client.cpp` | Registers `ApexCodec` mappers via `C2LinearBufferMapperRegistry` |
| `frameworks/av/media/codec2/vndk/include/C2LinearBufferMapperRegistry.h` | Tag-based global registry for custom linear buffer mappers |
