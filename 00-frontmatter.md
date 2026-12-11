# AOSP Internals

## A Developer's Guide to the Android Open Source Project

---

**First Edition**

---

*A source-code-referenced exploration of the Android Open Source Project,
from kernel boot to application framework.*

---

## Copyright

Copyright 2026. All rights reserved.

Self-published.

No part of this book may be reproduced, stored in a retrieval system, or transmitted without the prior written
permission of the author. This applies to any form or means -- electronic, mechanical, photocopying,
recording, or otherwise. Brief quotations embedded in critical reviews and certain other noncommercial uses
permitted by copyright law are the exceptions.

This book is based on analysis of the Android Open Source Project (AOSP) source code, which is licensed under
the Apache License, Version 2.0. All AOSP source code excerpts and file path references are used for
educational and commentary purposes. The Android robot is reproduced or modified from work that Google created
and shared. Its use follows the terms described in the Creative Commons 3.0 Attribution License.

Android is a trademark of Google LLC. This book is not affiliated with,
endorsed by, or sponsored by Google LLC or the Android Open Source Project.

All source code references in this book match Android 17 QPR2
(`android17-qpr2-release`, `android-17.0.0_r2`, build `CP4A.261205.010`) as of
late 2026. This baseline targets API level 37, SDK `37.2`, and codename
`CINNAMON_BUN_2` on the AOSP `main` tree. File paths, symbol names, and code
excerpts may differ in past or future revisions of the source tree. The reader is
encouraged to verify references against their own checked-out source.

**Disclaimer**: The information in this book is provided on an "as is" basis,
without warranty. While every effort has been made to ensure accuracy through
direct source code verification, neither the author nor the publisher shall have
any liability to any person or entity with respect to any loss or damage caused
or alleged to be caused directly or indirectly by the information contained in
this book.

**Source tree baseline**: AOSP `main` / `android17-qpr2-release`
(`android-17.0.0_r2`, build `CP4A.261205.010`, API level 37 / SDK `37.2`,
codename `CINNAMON_BUN_2`), synced late 2026.

**Build identifiers referenced**: AOSP builds targeting `aosp_cf_x86_64_phone`,
`aosp_cf_arm64_phone`, `aosp_cf_x86_64_desktop`, and `aosp_riscv64` lunch targets.

---

## Preface

### The Problem This Book Solves

Android runs on over three billion active devices. Its open-source tree, the Android Open Source Project
(AOSP), spans millions of lines across hundreds of Git repositories. It covers the full stack, from the Linux
kernel fork, Bionic, and the ART runtime to the HAL and IPC framework. Above them sit the graphics and media
pipelines, window management, and the application framework.

Official Android documentation explains how to use public APIs, not how AOSP implements them. To see how they
work, you must read the source code. Examples include `startActivity()` crossing Binder into `system_server`,
or a Canvas draw call reaching SurfaceFlinger. You can also trace boot from the kernel through init and Zygote
to `SystemServer`.

Navigating AOSP directly is slow. The tree spans multiple languages and build systems, and architectural
rationales are rarely written down. Tracing window management, for example, spans `WindowManagerService`,
`ActivityTaskManagerService`, `SurfaceFlinger`, `InputDispatcher`, `View`, and the kernel DRM subsystem. Those
components coordinate over Binder, shared memory, and synchronization fences.

This book maps those paths directly against the source tree.

### What Makes This Book Different

This book follows three principles:

**Every claim references actual source code.** When the text states that `Zygote` forks a new process on
launch, it cites the file and function where that fork happens. When it describes how `SurfaceFlinger`
composites layers, it names the composition strategy classes.

File paths are relative to a standard AOSP checkout. Function, class, and method names identify exact
locations across revisions.

**It covers the full stack.** Most Android guides focus on either the application framework or the kernel and
HAL. This book spans the full stack, from kernel boot and filesystem mounts to graphics rendering and frame
composition. In between, it covers Bionic syscall wrappers, Binder transaction serialization, and Activity
Manager lifecycle scheduling. Platform issues cross layer boundaries, so understanding adjacent layers
matters.

**It is structured for working engineers.** Each chapter serves both as a guide and as a reference. Chapters
open with an architectural overview, walk through key source paths, and end with exercises using AOSP tools.
Cross-references link related subsystems, and Mermaid diagrams map component interactions.

### Who This Book Is For

This book is written for software engineers who need to understand Android
at the platform level:

- **Platform engineers** working on Android system services, the framework,
  or hardware enablement. This book provides the architectural context that
  makes code review and debugging faster.

- **ROM developers** building custom Android distributions. The chapters on
  build systems, boot sequences, and system configuration provide the
  foundation for effective customization.

- **System-on-chip (SoC) engineers** porting Android to new hardware. The
  chapters on kernel integration, HAL architecture, and hardware abstraction
  explain the interfaces your code must implement.

- **Security researchers** analyzing the Android platform. The chapters on
  the security model, TEE integration, virtualization, and the permission
  framework map the attack surface with source-level precision.

- **Application developers** who want to understand what happens beneath the
  APIs they call. When your app hits a performance cliff or a mysterious
  framework behavior, understanding the platform internals is often the
  fastest path to a solution.

- **Students and researchers** studying operating systems, mobile computing,
  or large-scale software engineering. AOSP is a uniquely rich case study
  in all of these areas.

You should be comfortable reading Java, Kotlin, C, and C++ code. Familiarity
with Linux fundamentals (processes, file descriptors, system calls, shared
memory) is assumed. Prior experience with Android application development is
helpful but not strictly required.

### A Note on Scope

Android is large, and sixty-six chapters cannot cover every file exhaustively. This book prioritizes the
subsystems, architectural patterns, and critical code paths that matter most for platform work, rather than
full API reference coverage.

For especially large subsystems such as window management, the text covers core mechanisms and primary flows
so you can explore further in the tree.

The AOSP source changes constantly. This edition targets `main` /
`android17-qpr2-release` (`android-17.0.0_r2`, build `CP4A.261205.010`, API
level 37 / SDK `37.2`, codename `CINNAMON_BUN_2`) as of late 2026, noting
version-specific behavior where it matters. Because architectural patterns
change more slowly than implementation details, the structural explanations
apply across nearby AOSP releases.

### Acknowledgments

This book builds on the work of the thousands of engineers who created and open-sourced the Android Open
Source Project.

Thanks also go to the Android community (ROM developers, XDA contributors, Stack Overflow answerers, and
bloggers) who documented platform behavior over the years.

---

## About This Book

### Structure

This book is organized into sixty-six chapters spanning the complete AOSP
stack, from the build system to specialized device form factors. The chapters
are grouped into fifteen thematic parts (I through XV), followed by six
appendices. Each chapter stands on its own.

**Part I: Getting Started**

| Chapter | Title | Focus |
|---------|-------|-------|
| 1 | Introduction | What AOSP is, how it is structured, and how to read this book |
| 2 | Source Code and Build System | Repo, Soong, Blueprint, Kati, Ninja, Make -- turning source into images |
| 3 | Feature Flags and aconfig | Build- and runtime-gated features, the aconfig flag system, trunk-stable development |

**Part II: Kernel & Boot**

| Chapter | Title | Focus |
|---------|-------|-------|
| 4 | Boot and Init | From power-on through bootloader, kernel, init, Zygote, to system_server |
| 5 | Kernel | Android's Linux kernel fork: binder driver, ashmem/memfd, DMA-BUF heaps, GKI, eBPF telemetry |
| 6 | System Properties | The property service, property contexts, persistent and read-only properties |

**Part III: Native Foundation**

| Chapter | Title | Focus |
|---------|-------|-------|
| 7 | Bionic and the Dynamic Linker | Android's C library: syscall wrappers, dynamic linker, malloc, pthreads |
| 8 | Memory Management | Low-memory killer, ZRAM, mmd/pmgd, memory budgets, memory tagging, OOM handling |
| 9 | Binder IPC | IPC framework: driver, libbinder, AIDL code generation, transactions |
| 10 | HAL | Hardware Abstraction Layer: HIDL, AIDL HALs, passthrough vs. binderized |
| 11 | NDK | Native Development Kit: stable APIs, the CDD contract, JNI bridge |

**Part IV: Native Services & Media**

| Chapter | Title | Focus |
|---------|-------|-------|
| 12 | Native Services | SurfaceFlinger, InputDispatcher, SensorService, and beyond |
| 13 | Graphics and Render Pipeline | From Canvas/RenderNode through HWUI to GPU, Graphics APEX, and SurfaceFlinger |
| 14 | Animation System | Property animation, RenderThread animation, transition framework |
| 15 | Audio System | AudioFlinger, AudioPolicyService, AAudio, effects pipeline |
| 16 | Media and Video Pipeline | MediaCodec, MediaExtractor, codec2, DRM framework, video decode/encode |
| 17 | Sensors | SensorService, sensor HAL, sensor fusion, batching and wake-up sensors |

**Part V: Runtime**

| Chapter | Title | Focus |
|---------|-------|-------|
| 18 | ART Runtime | Dex compilation, JIT, AOT, garbage collection, class loading, profiling |
| 19 | Native Bridge and Binary Translation | NativeBridge interface, Berberis, instruction translation, guest ABI |

**Part VI: Framework Core**

| Chapter | Title | Focus |
|---------|-------|-------|
| 20 | system_server | Process architecture, service lifecycle, Watchdog, SystemServiceManager |
| 21 | Intent System Deep Dive | Intent resolution, IntentFilter matching, PendingIntent, broadcast dispatch |
| 22 | Activity and Window Management Overview | AMS, ATMS, task management, lifecycle state machines |
| 23 | Window System | WindowManagerService: layout, focus, transitions, and input integration |
| 24 | Display System | DisplayManagerService, logical displays, refresh rate management |
| 25 | View System and Input Dispatch | The View hierarchy, measure/layout/draw, input event delivery |

**Part VII: Framework Services**

| Chapter | Title | Focus |
|---------|-------|-------|
| 26 | PackageManagerService | APK parsing, installation flows, permissions, split APKs, verification |
| 27 | Content Providers | ContentResolver, provider lifecycle, URI permissions, cursors |
| 28 | Notification System | NotificationManagerService, channels, ranking, the shade pipeline |
| 29 | Power Management | PowerManagerService, wakelocks, Doze, suspend/resume, thermal |
| 30 | Background Task Scheduling | JobScheduler, WorkManager, AlarmManager, app standby buckets |
| 31 | Multi-User and Profiles | UserManagerService, user lifecycle, work profiles, headless system user |
| 32 | Account and Sync Framework | AccountManager, authenticators, SyncManager, sync adapters |
| 33 | Location Services | LocationManagerService, fused location, geofencing, GNSS HAL |
| 34 | Storage and Filesystem | Scoped storage, StorageManager, vold, FUSE, sdcardfs successors |

**Part VIII: Connectivity**

| Chapter | Title | Focus |
|---------|-------|-------|
| 35 | Networking and Connectivity | ConnectivityService, NetworkStack, IpClient, generic ranging |
| 36 | Telephony and RIL | TelephonyRegistry, the RIL, IMS, satellite/NTN support |
| 37 | Bluetooth | The Bluetooth stack (Gabeldorsche), profiles, channel sounding |
| 38 | NFC | NfcService, the NFC HAL, secure element, tap-to-X gesture exchange |
| 39 | USB, ADB, and MTP | UsbService, USB roles and accessories, ADB, MTP transport |

**Part IX: Security**

| Chapter | Title | Focus |
|---------|-------|-------|
| 40 | Security | SELinux policies, Keymint, Gatekeeper, verified boot, TEE, permissions |
| 41 | Credential Manager and Passkeys | CredentialManager, FIDO2/passkeys, credential providers |
| 42 | DRM and Content Protection | MediaDrm, Widevine, the DRM HAL, secure decode paths |
| 43 | LFI In-Process Sandbox | Lightweight Fault Isolation: in-process sandboxing of untrusted code |

**Part X: UI Framework**

| Chapter | Title | Focus |
|---------|-------|-------|
| 44 | Widgets, RemoteViews, and RemoteCompose | Cross-process UI: RemoteViews, AppWidgetService, RemoteCompose renderer |
| 45 | WebView | The WebView module, Chromium integration, the renderer process model |
| 46 | Accessibility | AccessibilityManagerService, accessibility services, the event pipeline |
| 47 | Internationalization | ICU, locales, resource qualifiers, bidirectional text, fonts |

**Part XI: System Apps**

| Chapter | Title | Focus |
|---------|-------|-------|
| 48 | SystemUI | Status bar, notification shade, quick settings, keyguard, plugin system |
| 49 | Launcher3 | Home screen architecture, workspace, all-apps, drag-and-drop, widgets |
| 50 | Settings App | Settings app architecture, preference framework, search indexing |

**Part XII: AI & Devices**

| Chapter | Title | Focus |
|---------|-------|-------|
| 51 | AI, AppFunctions, and Computer Control | AppFunctions, Computer Control, OnDeviceIntelligence, AiSeal, NNAPI retirement |
| 52 | CompanionDeviceManager and Virtual Devices | VDM architecture, virtual displays, virtual input, CDM policies |
| 53 | NPU Manager | The neural-processing-unit manager, accelerator scheduling, ML offload |

**Part XIII: Infrastructure**

| Chapter | Title | Focus |
|---------|-------|-------|
| 54 | Mainline Modules | APEX packaging, module boundaries, train updates, module policy |
| 55 | OTA Updates | update_engine, A/B and virtual A/B, snapshot/COW, payload generation |
| 56 | Virtualization Framework | pKVM, crosvm, protected VMs, Microdroid, the virtualization HAL |
| 57 | Testing Frameworks and Infrastructure | CTS, VTS, Ravenwood, Atest, TradeFed, libpts, host-side vs. device-side |
| 58 | Debugging and Profiling Tools | gdb, lldb, Perfetto, systrace, logcat, bugreport, tombstones |

**Part XIV: Device Support**

| Chapter | Title | Focus |
|---------|-------|-------|
| 59 | Architecture Support | ARM64, x86_64, RISC-V: build targets, kernel configs, ABI specifics |
| 60 | Emulator Architecture | Cuttlefish, Goldfish, QEMU/crosvm integration, virtio devices, snapshots |
| 61 | Device Policy and Android Enterprise | DevicePolicyManager, managed profiles, provisioning, enterprise APIs |
| 62 | Device Form Factors | Automotive + SDV (libsdvgatewayclient, HAR), Android TV, Wear, and emerging Android XR |
| 63 | Print Services | PrintManagerService, print spooler, print service plugins |
| 64 | Camera2 Pipeline Deep Dive | Camera2/CameraX, the camera HAL3 pipeline, capture sessions, requests |

**Part XV: Practical**

| Chapter | Title | Focus |
|---------|-------|-------|
| 65 | Custom ROM Guide | Practical guide: forking, device trees, vendor blobs, OTA, signing |
| 66 | Running Windows Games on Android | Translation layers, Wine/Proton, graphics translation, input mapping |

**Appendices**

| Appendix | Title | Focus |
|----------|-------|-------|
| A | Key Files Reference | A consolidated map of the most important source paths across the book |
| B | Glossary | Key terms and acronyms used throughout the book |
| C | Why AOSP Doesn't Adopt Kotlin for Public Framework APIs | The reasoning behind keeping the public API surface in Java |
| D | Android 17 Updates | A summary of the important platform changes from Android 16 to Android 17 |
| E | Android 17 r2 Updates | Platform changes from `android-17.0.0_r1` to `android-17.0.0_r2` (QPR2, SDK 37.2) |
| F | Android 18 Updates | Platform changes for Android 18 (currently based on Beta 1; to be updated on final release) |

### Chapter Anatomy

Every chapter in this book follows a consistent structure:

1. **Overview**: A concise summary of the subsystem's purpose, its place in
   the Android architecture, and the key source directories involved.

2. **Architecture**: A Mermaid diagram showing the major components and their
   relationships, followed by a narrative description of the design.

3. **Source Analysis**: The core of each chapter. Detailed walk-throughs of
   critical code paths, with file paths and line references. This section
   answers the question: "How does this actually work in the code?"

4. **Key Data Structures and Interfaces**: The central types, classes,
   interfaces, and protocols that define the subsystem's contracts.

5. **Runtime Behavior**: How the subsystem behaves during normal operation,
   startup, error conditions, and edge cases. Sequence diagrams illustrate
   important flows.

6. **Configuration and Tuning**: System properties, build flags, and
   configuration files that control behavior.

7. **Cross-References**: Links to related chapters using `§N.M` notation.

8. **Try It**: Hands-on exercises that the reader can perform on a running
   AOSP build or within the source tree.

9. **Summary**: Key takeaways in bullet-point form.

---

## How to Read This Book

### Bottom-Up Architecture

This book is organized bottom-up: lower layers of the Android stack appear
in earlier chapters. Understanding `startActivity()` requires understanding
Binder, which depends on the kernel driver, shared memory, and how Android's
Linux fork differs from upstream.

The dependency chain looks like this:

Layer dependencies across the book's foundational chapters:

```mermaid
graph TD
    A["Ch 2: Source and Build System"] --> B["Ch 4: Boot and Init"]
    B --> C["Ch 5: Kernel"]
    C --> D["Ch 10: HAL"]
    C --> E["Ch 7: Bionic and Linker"]
    C --> F["Ch 9: Binder IPC"]
    F --> G["Ch 11: NDK"]
    F --> H["Ch 12: Native Services"]
    H --> I["Ch 13: Graphics Pipeline"]
    H --> J["Ch 15: Audio System"]
    H --> K["Ch 16: Media Pipeline"]
    F --> L["Ch 20: system_server"]
    L --> M["Ch 22: Activity/Window Mgmt"]
    L --> N["Ch 23: Window System"]
    L --> O["Ch 26: Package Manager"]
    L --> P["Ch 18: ART Runtime"]
    I --> Q["Ch 14: Animation System"]
    N --> R["Ch 24: Display System"]
```

Still, **each chapter is self-contained**. If you already know Binder and want to
study the window system, start directly at Chapter 23. Cross-references
(`§N.M`) point to prerequisite material where needed.

### Suggested Reading Paths

Choose a reading path based on your role:

**For the platform engineer new to AOSP:**
Start with Chapters 1-9 in order. These build the foundational understanding
of how Android is built, booted, and structured. Then proceed to Chapter 20
(system_server) and Chapter 22 (Activity/Window Management) for the framework
layer. From there, follow your interests.

**For the graphics/display specialist:**
Read Chapter 9 (Binder) for IPC context. Then read Chapters 13 (Graphics Pipeline),
14 (Animation), 12 (Native Services, with a focus on SurfaceFlinger), 23 (Window
System), and 24 (Display System).

**For the security researcher:**
Read Chapter 5 (Kernel) for the kernel attack surface and Chapter 7 (Bionic) for
the libc implementation. Read Chapter 9 (Binder) for the IPC attack surface.
Read Chapter 40 (Security/TEE) for the security model and Chapter 56
(Virtualization) for the isolation architecture.

**For the ROM developer:**
Start with Chapter 2 (Build System), Chapter 4 (Boot), and Chapter 10 (HAL).
Then skip to Chapter 65 (Custom ROM Guide) for the practical walk-through.
Return to earlier chapters as needed for deeper understanding.

**For the curious application developer:**
Read Chapter 9 (Binder) to understand what happens when you make a system
call. Read Chapter 22 (Activity/Window Management) to understand lifecycle
management. Read Chapter 13 (Graphics Pipeline) to understand rendering performance.
Read Chapter 18 (ART Runtime) to understand how your code executes.

### Working with the Source Tree

This book assumes you have an AOSP source tree checked out and built. All
file paths in the book are given relative to the root of the AOSP source tree.

For example, when the book references:

```
frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java
```

This refers to that file under whichever directory you ran `repo init` and
`repo sync` in (often called `<AOSP_ROOT>`).

Keep a checked-out source tree available while reading so you can inspect the
surrounding code beyond the excerpts printed here. Chapter 2 (Source
Code and Build System) explains how to check out and build an
AOSP source tree. Appendix A (Key Files Reference) maps the most important
source paths to help you navigate the tree efficiently.

### Cross-References

Chapters and sections are numbered hierarchically. When you see a reference
like `§9.3`, it means Chapter 9, Section 3. References like `§22.3` point
to Chapter 22, Section 3. These cross-references are used extensively to
connect related concepts across the book without duplicating material.

When a concept is first introduced, it is explained in full. Subsequent
references to the same concept use cross-reference notation to point back
to the original explanation.

### "Try It" Exercises

Most chapters end with a "Try It" section containing hands-on exercises against
the source code and a running system:

- **Source exploration**: Using `grep`, `cs` (codesearch), or an IDE to find
  specific patterns in the codebase.
- **Build exercises**: Modifying build files, adding log statements, and
  rebuilding specific components.
- **Runtime observation**: Using `adb shell`, `dumpsys`, `logcat`, and
  tracing tools to observe system behavior on a running device or emulator.
- **Debugging exercises**: Attaching debuggers, setting breakpoints, and
  stepping through critical code paths.
- **Modification challenges**: Making specific changes to AOSP subsystems
  and observing the results.

The exercises assume access to either a physical device running an AOSP build
or a Cuttlefish virtual device. Cuttlefish is recommended for most exercises,
as it provides full AOSP functionality without requiring physical hardware.
See Chapter 2 (Source Code and Build System) for checkout and build
instructions. See Chapter 60 (Emulator Architecture) for Cuttlefish setup.

---

## Conventions Used in This Book

### Code and File Paths

**Inline code** is used for class names (`WindowManagerService`), method names
(`startActivity()`), variable names (`mGlobalLock`), file names
(`AndroidManifest.xml`), shell commands (`adb shell dumpsys window`), and
system properties (`ro.build.type`).

**Code blocks** are used for source code excerpts, shell sessions, and
configuration files. Every code block extracted from AOSP includes a header
comment indicating the source file:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityTaskManagerService.java

@Override
public final int startActivity(IApplicationThread caller, String callingPackage,
        String callingFeatureId, Intent intent, String resolvedType,
        IBinder resultTo, String resultWho, int requestCode,
        int startFlags, ProfilerInfo profilerInfo, Bundle bOptions) {
    return startActivityAsUser(caller, callingPackage, callingFeatureId,
            intent, resolvedType, resultTo, resultWho, requestCode,
            startFlags, profilerInfo, bOptions,
            UserHandle.getCallingUserId());
}
```

When a code excerpt has been simplified for clarity -- for example, by
removing error checking or logging statements -- the header includes the
notation `(simplified)`:

```java
// frameworks/base/core/java/android/app/ActivityThread.java (simplified)

private void handleBindApplication(AppBindData data) {
    Application app = data.info.makeApplicationInner(data.restrictedBackupMode, null);
    mInitialApplication = app;
    mInstrumentation.callApplicationOnCreate(app);
}
```

**File paths** always use the full path relative to the source tree root.
They are formatted as inline code when referenced in running text:

> The window layout logic is implemented in
> `frameworks/base/services/core/java/com/android/server/wm/DisplayPolicy.java`.

> See `frameworks/base/services/core/java/com/android/server/wm/DisplayPolicy.java`
> for the `layoutWindowLw()` frame computation logic.

References follow the source tree baseline in the copyright section. They cite
file paths with class, method, or flag names instead of line numbers, which
shift with every commit.

### Diagrams

This book uses Mermaid diagrams extensively to visualize architecture,
data flow, and runtime behavior. Three diagram types are used:

**Block diagrams** (`graph TD` or `graph LR`) for architectural overviews
showing component relationships:

```mermaid
graph TD
    App[Application Process] -->|Binder Transaction| SS[system_server]
    SS -->|Binder Transaction| SF[SurfaceFlinger]
    SF -->|DRM/KMS| K[Kernel]
    K -->|VSYNC| SF
```

**Sequence diagrams** (`sequenceDiagram`) for runtime interactions showing
the order of operations across components:

```mermaid
sequenceDiagram
    participant App
    participant ATMS as ActivityTaskManagerService
    participant AS as ActivityStarter
    participant ATS as ActivityTaskSupervisor
    participant AMS as ActivityManagerService
    participant Zygote

    App->>ATMS: startActivity()
    ATMS->>ATMS: startActivityAsUser()
    ATMS->>AS: obtainStarter().execute()
    AS->>ATS: resolveIntent()
    ATS->>ATMS: startProcessAsync()
    ATMS->>AMS: startProcess()
    AMS->>Zygote: fork new process
    Zygote-->>AMS: process started
    ATMS-->>App: result
```

**State diagrams** (`stateDiagram-v2`) for lifecycle and state machine
descriptions:

```mermaid
stateDiagram-v2
    [*] --> INITIALIZING
    INITIALIZING --> RESUMED : launch
    RESUMED --> PAUSED : pause
    PAUSED --> STOPPED : stop
    STOPPED --> RESUMED : restart
    STOPPED --> DESTROYED : destroy
    DESTROYED --> [*]
```

Diagrams provide visual overviews alongside the prose. You can follow the text
without rendering them, though most modern Markdown viewers and documentation
tools render Mermaid natively.

### Cross-Reference Notation

Cross-references use the `§` symbol followed by chapter and section numbers:

| Notation | Meaning |
|----------|---------|
| `§9` | Chapter 9 (Binder) |
| `§9.3` | Chapter 9, Section 3 |
| `§22.3` | Chapter 22, Section 3 |
| `§A` | Appendix A |

Cross-references appear in parentheses when used as supplementary pointers:

> The transaction is serialized into a `Parcel` (§9.3) and dispatched
> through the kernel driver (§9.5).

Or as direct references when the cross-referenced material is essential:

> Before proceeding, ensure you understand the Binder transaction model
> described in §9.3.

### Terminology

Certain terms are used with specific meanings throughout this book:

| Term | Meaning |
|------|---------|
| **AOSP** | Android Open Source Project -- the open-source codebase |
| **Framework** | The Java/Kotlin layer in `frameworks/base/` |
| **System services** | Java services running in the `system_server` process |
| **Native services** | C++ services running in their own processes (e.g., SurfaceFlinger) |
| **HAL** | Hardware Abstraction Layer -- the interface between framework and hardware |
| **Binder** | Android's IPC mechanism, including driver, userspace library, and AIDL tooling |
| **ART** | Android Runtime -- the virtual machine that executes application code |
| **AIDL** | Android Interface Definition Language -- used for Binder interface definitions |
| **HIDL** | HAL Interface Definition Language -- legacy HAL interface definitions |
| **SoC** | System on Chip -- the processor and integrated components |
| **CDD** | Compatibility Definition Document -- requirements for Android compatibility |
| **CTS** | Compatibility Test Suite -- tests verifying CDD compliance |
| **VTS** | Vendor Test Suite -- tests verifying HAL compliance |
| **GKI** | Generic Kernel Image -- Google's effort to unify Android kernels |
| **Mainline** | Project Mainline -- updatable system components via APEX/APK modules |
| **pKVM** | Protected Kernel-based Virtual Machine -- Android's hypervisor |
| **TEE** | Trusted Execution Environment -- isolated secure processing |
| **DRM/KMS** | Direct Rendering Manager / Kernel Mode Setting -- Linux display subsystem |

### Abbreviations in Code Discussion

When discussing code, the following abbreviations are used for frequently
referenced components:

| Abbreviation | Full Name |
|--------------|-----------|
| **AMS** | `ActivityManagerService` |
| **ATMS** | `ActivityTaskManagerService` |
| **WMS** | `WindowManagerService` |
| **PMS** | `PackageManagerService` |
| **SF** | `SurfaceFlinger` |
| **HWUI** | Hardware UI rendering library |
| **BQ** | `BufferQueue` |
| **DMS** | `DisplayManagerService` |
| **IMS** | `InputManagerService` |
| **NBS** | `native_bridge_support` (the `frameworks/libs/native_bridge_support` project) |

### Admonitions

Throughout the text, certain passages are highlighted for special attention:

> **Note**: Supplementary information that adds context or clarifies a
> subtle point. Not essential for understanding the main text, but useful
> for deeper comprehension.

> **Important**: Information that is critical for correct understanding.
> Misunderstanding this point may lead to confusion in later sections.

> **Warning**: Pitfalls, common mistakes, or behaviors that are
> counterintuitive. Pay special attention to these.

> **Historical Note**: Context about why something is designed the way it is,
> often involving legacy decisions or backward-compatibility constraints. Understanding
> history helps explain designs that might otherwise seem arbitrary.

> **Performance**: Information relevant to system performance, including
> critical paths, latency-sensitive code, and optimization strategies.

### Shell Sessions

Shell commands are shown with a `$` prompt for user commands and `#` for
root commands. Output is shown without a prompt:

```bash
$ adb shell dumpsys window displays
Display: mDisplayId=0
  init=1080x2400 420dpi mMinSizeOfResizeableTaskDp=220 cur=1080x2400 app=1080x2244 rng=1080x1017-2400x2337
```

Multi-line commands use backslash continuation:

```bash
$ source build/envsetup.sh && \
    lunch aosp_cf_x86_64_phone-trunk_staging-userdebug && \
    m -j$(nproc)
```

### Build and Runtime Targets

Unless otherwise noted, build examples target the Cuttlefish x86_64
virtual device:

```bash
$ lunch aosp_cf_x86_64_phone-trunk_staging-userdebug
```

When architecture-specific behavior is discussed (particularly in Chapters
19, 59, and 60), the relevant target is stated explicitly. The three primary
architecture targets referenced are:

- `aosp_cf_x86_64_phone-trunk_staging-userdebug` -- x86_64, primary development target
- `aosp_cf_arm64_phone-trunk_staging-userdebug` -- ARM64, primary production architecture
- `aosp_riscv64-trunk_staging-userdebug` -- RISC-V 64-bit, emerging architecture

### Source Navigation Tips

A few habits make navigating the AOSP tree faster:

**Know the major directories.** The most important top-level directories are:

| Directory | Contents |
|-----------|----------|
| `frameworks/base/` | Core framework: services, core libraries, UI toolkit |
| `frameworks/native/` | Native framework: Binder, SurfaceFlinger, sensor service |
| `frameworks/libs/` | Framework libraries: binary translation, native bridge support |
| `system/core/` | Core system: init, property service, libcutils, libutils, debuggerd |
| `art/` | Android Runtime: compiler, garbage collector, interpreter |
| `bionic/` | C library, dynamic linker, math library |
| `packages/` | System applications: Settings, Launcher3, Contacts; Mainline modules under `packages/modules/` |
| `hardware/interfaces/` | AIDL/HIDL HAL interface definitions |
| `build/` | Build system: Soong, Make, Kati integration |
| `kernel/` | Kernel prebuilts, configs, and tests (kernel sources live in a separate manifest) |
| `external/` | Third-party libraries and tools |

**Use Android Code Search.** The online tool at `cs.android.com` provides
full-text search, cross-references, and call hierarchy analysis across the
AOSP source. It is often faster than local `grep` for initial exploration.

**Follow the Binder interfaces.** When tracing a feature across process
boundaries, find the AIDL interface definition first. It shows you the exact
contract between client and server, making it straightforward to find both
sides of the implementation.

**Read the service registration.** Most system services register themselves
in `SystemServer.java`. The registration order reveals dependencies and
can help you find services you did not know existed.

---

## A Note Before We Begin

AOSP changes continuously: methods get refactored, classes move, and
subsystems are added or retired. Any static book captures a snapshot of the
source.

What lasts across releases is the architecture: component boundaries, IPC
contracts, lifecycle rules, and design trade-offs. Once you understand how
those pieces fit together, you can locate the relevant code in any AOSP
version.
