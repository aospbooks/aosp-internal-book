# Chapter 4: Boot and Init

The journey from the power button to the Android home screen is one of the most
carefully orchestrated sequences in all of systems programming. Android's boot
process spans multiple privilege levels. It starts with firmware that runs in
bare-metal machine mode. It continues through the Linux kernel's ring-0
initialization. It ends with Java-based system services that run in userspace.

Understanding this sequence in detail is essential for any developer who works on platform bring-up,
debugs boot failures, or optimizes boot times. It is also essential for a developer
who simply wants to understand how Android comes to life.

This chapter traces the complete boot path through actual AOSP source code, from the
bootloader to the home screen. We will read the real C++ and Java files and examine
the init.rc language. We will also build a mental model of the dependency chain that
governs when each component starts.

---

## 4.1 Android Boot Sequence Overview

### 4.1.1 The Complete Boot Flow

The Android boot sequence consists of eight major stages. Each stage hands off
control to the next in a carefully defined order, with strict dependencies that
determine what can happen when.

```mermaid
flowchart TD
    A["<b>1. Power On</b><br/>ROM code / BROM<br/>executes from SoC mask ROM"]
    B["<b>2. Bootloader</b><br/>ABL / U-Boot / coreboot<br/>Verified Boot (AVB)<br/>Loads kernel + ramdisk"]
    C["<b>3. Linux Kernel</b><br/>Hardware init, driver probing<br/>Mounts initramfs<br/>Launches /init (PID 1)"]
    D["<b>4. init (First Stage)</b><br/>Mount partitions<br/>Load kernel modules<br/>SELinux setup<br/>exec → second stage"]
    E["<b>5. init (Second Stage)</b><br/>Parse init.rc<br/>Start property service<br/>Launch native daemons<br/>Start Zygote"]
    F["<b>6. Zygote</b><br/>Preload classes & resources<br/>Fork system_server<br/>Enter select loop"]
    G["<b>7. system_server</b><br/>Start 100+ system services<br/>Boot phase progression<br/>PHASE_BOOT_COMPLETED"]
    H["<b>8. Home Screen</b><br/>Launcher activity started<br/>sys.boot_completed=1<br/>User interaction begins"]

    A --> B --> C --> D --> E --> F --> G --> H

    style A fill:#2d3436,color:#fff
    style B fill:#6c5ce7,color:#fff
    style C fill:#00b894,color:#fff
    style D fill:#0984e3,color:#fff
    style E fill:#0984e3,color:#fff
    style F fill:#e17055,color:#fff
    style G fill:#d63031,color:#fff
    style H fill:#fdcb6e,color:#333
```

### 4.1.2 Stage-by-Stage Summary

**Stage 1: Power On (ROM Code)**

When the power button is pressed, the System-on-Chip (SoC) starts to run code
from its internal mask ROM. This is a small, immutable piece of code burned into the
chip during manufacturing. This ROM code initializes the most basic hardware (clock
generators, memory controllers). It then loads the primary bootloader from a fixed
storage location (typically the beginning of the eMMC/UFS boot partition) and
transfers control to it. This stage is entirely vendor-specific and not part of AOSP.

**Stage 2: Bootloader (ABL/U-Boot)**

The bootloader is the first software component that can vary between devices. On
modern Android devices this is typically Android Bootloader (ABL) for Qualcomm
platforms, or U-Boot for various other SoCs. The bootloader's primary
responsibilities are:

- Initialize DRAM and critical peripherals
- Implement Android Verified Boot (AVB) to ensure system integrity
- Select the correct boot slot (A/B partitioning)
- Load the Linux kernel, ramdisk, and DTB (Device Tree Blob)
- Set kernel command line parameters
- Transfer control to the kernel

**Stage 3: Linux Kernel**

The Linux kernel initializes hardware subsystems, probes device drivers, and mounts
the initial RAM filesystem (initramfs). Then it launches the very first userspace
process: `/init`, which runs as PID 1. The kernel's behavior during boot is controlled by
command line parameters passed from the bootloader and the Device Tree.

**Stage 4: init (First Stage)**

The init process executes in two stages. First-stage init runs from the ramdisk with
a minimal environment. Its job is to load kernel modules and mount essential
partitions (`/system`, `/vendor`, `/product`). Then it calls `exec()` on itself as
`init selinux_setup`. This is a distinct phase that loads SELinux policy before it
calls exec into second-stage init.
This two-stage design exists because first-stage init needs
to run before SELinux policy is loaded, while second-stage init runs under full
SELinux enforcement.

**Stage 5: init (Second Stage)**

Second-stage init is the primary userspace orchestrator. It parses the init.rc
configuration files that declare services and actions. It starts the property service
(Android's key-value configuration system). It starts native daemons (surfaceflinger,
servicemanager, logd). Last, it starts Zygote.

**Stage 6: Zygote**

Zygote is a specialized process that preloads the Android framework's core classes
and resources into memory, then enters a loop waiting for fork requests. Every
Android application process is created by forking from Zygote, which gives each app
a warm start with pre-initialized framework code.

**Stage 7: system_server**

The `system_server` is the first process forked from Zygote. It hosts over 100 system
services -- ActivityManagerService, PackageManagerService, WindowManagerService, and
many more. These services go through a carefully ordered boot phase progression,
with each phase unlocking additional functionality.

**Stage 8: Home Screen**

Once system_server reaches `PHASE_BOOT_COMPLETED`, the system is ready. The launcher
activity is started and the boot animation is dismissed. The property
`sys.boot_completed` is set to `1`. This signals to all components that the device is
fully operational.

---

## 4.2 Bootloader and Verified Boot

### 4.2.1 Android Bootloader Architecture

Android does not mandate a specific bootloader implementation. Instead, it defines a
set of requirements that any bootloader must satisfy:

1. **A/B Slot Management**: Support for seamless updates via dual boot slots
2. **Verified Boot**: Implementation of Android Verified Boot (AVB) protocol
3. **Fastboot Protocol**: Support for the fastboot flashing protocol
4. **Kernel Loading**: Ability to load and decompress the kernel, ramdisk, and DTB
5. **Boot Mode Selection**: Support for normal boot, recovery, fastboot, and charger modes

The most common bootloader implementations in the Android ecosystem are:

- **ABL (Android Bootloader)**: Qualcomm's UEFI-based bootloader for Snapdragon platforms
- **U-Boot**: The open-source bootloader used by many ARM SoC vendors
- **coreboot**: Used by some Chromebook-derived Android devices
- **GBL (Generic Bootloader)**: Android's standard UEFI bootloader. Android 17 QPR2 ships prebuilt `gbl.efi` binaries for `aarch64`, `x86_64`, and `riscv64` in `bootable/prebuilts/` (Section 4.14.5).

### 4.2.2 Boot Partitions

Modern Android devices use a multi-partition boot image layout. Understanding these
partitions is critical for anyone working on boot.

#### Multi-Partition Boot Image Layout

```mermaid
flowchart LR
    subgraph "Boot Partitions"
        BP["<b>boot</b><br/>Generic kernel +<br/>generic ramdisk"]
        VBP["<b>vendor_boot</b><br/>Vendor ramdisk +<br/>vendor kernel modules +<br/>vendor DTB"]
        IBP["<b>init_boot</b><br/>Generic ramdisk<br/>(Android 13+)"]
    end

    subgraph "Composed at Boot"
        K["Linux Kernel"]
        R["Combined Ramdisk<br/>generic + vendor"]
        DTB["Device Tree Blob"]
    end

    BP --> K
    BP --> R
    VBP --> R
    VBP --> DTB
    IBP --> R

    subgraph "Result"
        I["/init (PID 1)"]
    end

    K --> I
    R --> I
    DTB --> I
```

**boot partition**: Contains the Linux kernel image and, prior to Android 13, the
generic ramdisk. The boot image header (defined in
`system/tools/mkbootimg/include/bootimg/bootimg.h`) contains metadata about kernel
size, ramdisk size, page size, OS version, and header version.

**vendor_boot partition**: Introduced in Android 11 (boot image header v3). Contains
the vendor ramdisk (with device-specific init files and firmware), vendor kernel
modules, and the device tree blob. This partition allows the vendor to update its
boot components independently of the generic boot image.

**init_boot partition**: Introduced in Android 13 (boot image header v4). Moves the
generic ramdisk out of the boot partition into its own partition. This enables
updating the generic ramdisk (which contains first-stage init) independently through
GKI (Generic Kernel Image) updates.

Android 17 QPR2 adds two more boot-image layouts in Soong and Make. An
`android_esp` partition (`android_esp.img`) stages UEFI GBL binaries for
EFI-based targets (`build/soong/fsgen/filesystem_creator.go:1102-1115`). An
isolated `ota_recovery_ramdisk` target packages lightweight OTA recovery images
separate from standard `recovery` builds (`build/soong/filesystem/ota_recovery.go:26-34`).
On `x86_64` targets, `build/make/core/Makefile:1703-1734` can also prepend an
uncompressed Intel microcode CPIO archive ahead of compressed vendor and
recovery-media ramdisks (Section 4.14.5).

#### `system/tools/mkbootimg/` Packaging and GKI Tooling

Host Python tools in `system/tools/mkbootimg/` (`Android.bp:24-68`) assemble,
inspect, and certify these partition layouts:

- **`mkbootimg.py`** (`mkbootimg.py:114-198`): `write_header_v3_and_above()`
    writes v3 headers (`1580` bytes, fixed 4096-byte page size) and v4 headers
    (`1584` bytes, adding `boot_signature_size`). `write_vendor_boot_header()`
    writes `vendor_boot_img_hdr_v3` (`2112` bytes) and v4 (`2128` bytes), adding
    the `vendor_ramdisk_table` (`PLATFORM`, `RECOVERY`, `DLKM` fragments) and
    trailing `bootconfig` section (`include/bootimg/bootimg.h:299-396`).
- **`unpack_bootimg.py` and `repack_bootimg.py`**: `unpack_bootimg()`
    (`unpack_bootimg.py:38-100`) extracts the kernel, ramdisks, DTB, and
    bootconfig sections, while `repack_bootimg.py` swaps components during
    repacking.
- **`gki/certify_bootimg.py` and `gki/generate_gki_certificate.py`**:
    `add_certificate()` (`certify_bootimg.py:44-80`) uses `avbtool` to append
    `boot` and `generic_kernel` hash-footer certificates to GKI v4 boot images.

### 4.2.3 Android Verified Boot (AVB)

Android Verified Boot ensures that all code and data that is executed comes from a
trusted source. The AVB implementation lives in `external/avb/` and is one of the
most critical security components in the Android boot chain.

#### The AVB Library Structure

The core AVB library is at `external/avb/libavb/`. The master header file is
`external/avb/libavb/libavb.h`, which includes all the component headers:

| Header File | Purpose |
|---|---|
| `avb_vbmeta_image.h` | VBMeta image format and parsing |
| `avb_slot_verify.h` | Slot verification logic |
| `avb_crypto.h` | Cryptographic primitives |
| `avb_hashtree_descriptor.h` | Hashtree (dm-verity) descriptors |
| `avb_hash_descriptor.h` | Hash descriptors for boot images |
| `avb_chain_partition_descriptor.h` | Chain of trust across partitions |
| `avb_ops.h` | Bootloader operations interface |
| `avb_footer.h` | Footer appended to verified partitions |

#### VBMeta Image Structure

The VBMeta image is the cornerstone of AVB. As defined in
`external/avb/libavb/avb_vbmeta_image.h` (lines 64-116):

```
+-----------------------------------------+
| Header data - fixed size (256 bytes)    |
+-----------------------------------------+
| Authentication data - variable size     |
+-----------------------------------------+
| Auxiliary data - variable size          |
+-----------------------------------------+
```

The header is exactly `AVB_VBMETA_IMAGE_HEADER_SIZE` (256) bytes and begins with
the magic bytes `AVB0` (`AVB_MAGIC`). From the source at line 42-46:

```c
// external/avb/libavb/avb_vbmeta_image.h, lines 42-46
#define AVB_VBMETA_IMAGE_HEADER_SIZE 256
#define AVB_MAGIC "AVB0"
#define AVB_MAGIC_LEN 4
#define AVB_RELEASE_STRING_SIZE 48
```

The vbmeta flags control verification behavior. From line 59-62:

```c
// external/avb/libavb/avb_vbmeta_image.h, lines 59-62
typedef enum {
  AVB_VBMETA_IMAGE_FLAGS_HASHTREE_DISABLED = (1 << 0),
  AVB_VBMETA_IMAGE_FLAGS_VERIFICATION_DISABLED = (1 << 1)
} AvbVBMetaImageFlags;
```

`HASHTREE_DISABLED` turns off dm-verity runtime verification, while
`VERIFICATION_DISABLED` disables all verification including descriptor parsing.
Both flags can only be set when the device is unlocked.

#### The Verification Process

```mermaid
sequenceDiagram
    participant BL as Bootloader
    participant AVB as libavb
    participant Storage as Storage (eMMC/UFS)
    participant Kernel as Linux Kernel

    BL->>AVB: avb_slot_verify()
    AVB->>Storage: Read vbmeta partition
    Storage-->>AVB: VBMeta image
    AVB->>AVB: Verify VBMeta signature<br/>against embedded public key
    AVB->>AVB: Check rollback index
    AVB->>Storage: Read boot partition
    Storage-->>AVB: Boot image
    AVB->>AVB: Verify boot hash<br/>against VBMeta descriptor
    AVB->>Storage: Read chained partitions<br/>(vendor_boot, dtbo, etc.)
    Storage-->>AVB: Partition images
    AVB->>AVB: Verify each partition<br/>hash or hashtree
    AVB-->>BL: AvbSlotVerifyResult
    alt Verification OK
        BL->>Kernel: Boot with dm-verity params
    else Verification Failed (locked)
        BL->>BL: Refuse to boot / show warning
    else Verification Failed (unlocked)
        BL->>Kernel: Boot with warning
    end
```

The central function is `avb_slot_verify()`, defined in
`external/avb/libavb/avb_slot_verify.h`. The result codes (lines 48-58) tell the
bootloader exactly what happened:

```c
// external/avb/libavb/avb_slot_verify.h, lines 48-58
typedef enum {
  AVB_SLOT_VERIFY_RESULT_OK,
  AVB_SLOT_VERIFY_RESULT_ERROR_OOM,
  AVB_SLOT_VERIFY_RESULT_ERROR_IO,
  AVB_SLOT_VERIFY_RESULT_ERROR_VERIFICATION,
  AVB_SLOT_VERIFY_RESULT_ERROR_ROLLBACK_INDEX,
  AVB_SLOT_VERIFY_RESULT_ERROR_PUBLIC_KEY_REJECTED,
  AVB_SLOT_VERIFY_RESULT_ERROR_INVALID_METADATA,
  AVB_SLOT_VERIFY_RESULT_ERROR_UNSUPPORTED_VERSION,
  AVB_SLOT_VERIFY_RESULT_ERROR_INVALID_ARGUMENT
} AvbSlotVerifyResult;
```

Each result code corresponds to a specific failure mode:

- `ERROR_VERIFICATION`: Hash mismatch -- the partition content has been tampered with
- `ERROR_ROLLBACK_INDEX`: Someone tried to flash an older, potentially vulnerable
  image (rollback protection)
- `ERROR_PUBLIC_KEY_REJECTED`: The signing key is not in the device's trusted key set
- `ERROR_UNSUPPORTED_VERSION`: The vbmeta image requires a newer version of libavb

#### dm-verity and Hashtree Verification

For large partitions like `system` and `vendor`, computing a hash of the entire
partition at boot would be prohibitively slow. Instead, AVB uses **dm-verity**, a
Linux kernel device-mapper target that verifies data blocks on-the-fly as they are
read from disk.

dm-verity uses a Merkle tree (hash tree) structure:

```mermaid
flowchart TD
    R["Root Hash<br/>(stored in VBMeta)"]
    L1A["Level 1<br/>Hash A"]
    L1B["Level 1<br/>Hash B"]
    L2A["Level 2<br/>Hash A"]
    L2B["Level 2<br/>Hash B"]
    L2C["Level 2<br/>Hash C"]
    L2D["Level 2<br/>Hash D"]
    D1["Data Block 0"]
    D2["Data Block 1"]
    D3["Data Block 2"]
    D4["Data Block 3"]
    D5["Data Block 4"]
    D6["Data Block 5"]
    D7["Data Block 6"]
    D8["Data Block 7"]

    R --> L1A
    R --> L1B
    L1A --> L2A
    L1A --> L2B
    L1B --> L2C
    L1B --> L2D
    L2A --> D1
    L2A --> D2
    L2B --> D3
    L2B --> D4
    L2C --> D5
    L2C --> D6
    L2D --> D7
    L2D --> D8

    style R fill:#e74c3c,color:#fff
    style L1A fill:#3498db,color:#fff
    style L1B fill:#3498db,color:#fff
```

When a data block is read, the kernel computes its hash and walks up the tree to
verify it against the root hash. If any block has been modified, the hash mismatch
is detected and the kernel takes action based on the configured error mode.

The hashtree error modes are defined in `avb_slot_verify.h` (lines 89-96):

```c
// external/avb/libavb/avb_slot_verify.h, lines 89-96
typedef enum {
  AVB_HASHTREE_ERROR_MODE_RESTART_AND_INVALIDATE,
  AVB_HASHTREE_ERROR_MODE_RESTART,
  AVB_HASHTREE_ERROR_MODE_EIO,
  AVB_HASHTREE_ERROR_MODE_LOGGING,
  AVB_HASHTREE_ERROR_MODE_MANAGED_RESTART_AND_EIO,
  AVB_HASHTREE_ERROR_MODE_PANIC
} AvbHashtreeErrorMode;
```

Modern production devices use `MANAGED_RESTART_AND_EIO`: the device restarts by
default when dm-verity detects corruption. After a restart is reported as caused by hashtree
corruption, the mode transitions to `EIO`. In this mode the device
returns I/O errors to applications instead of rebooting again. This state machine is
tracked with the persistent value `avb.managed_verity_mode`. The device transitions
back to restart mode when a new OS is detected.

`RESTART_AND_INVALIDATE` invalidates
the current slot on corruption and requires `CONFIG_DM_VERITY_AVB` in the kernel. It
is a legacy mode kept for Android Things devices and is not recommended for other
form factors. The `LOGGING` mode is available only when verification
errors are explicitly allowed (unlocked devices) and is used purely for development
and debugging.

#### Rollback Protection

Rollback protection prevents an attacker from flashing an older version of Android
that has known vulnerabilities. The mechanism works through rollback indices:

1. Each vbmeta image contains a rollback index -- a monotonically increasing version
   number
2. The device stores the minimum accepted rollback index in tamper-evident storage
   (typically RPMB on eMMC/UFS)
3. During verification, if the vbmeta's rollback index is less than the stored
   minimum, `AVB_SLOT_VERIFY_RESULT_ERROR_ROLLBACK_INDEX` is returned
4. After a successful boot, the stored minimum is updated to match the current
   rollback index

### 4.2.4 Recovery Mode

The Android recovery system provides a minimal environment for applying system
updates (OTAs) and performing factory resets. The recovery code lives in
`bootable/recovery/`.

Recovery operates through boot modes. The `BootMode` enum is declared in
`system/core/init/util.h` (lines 43-47), shared between first-stage and second-stage
init:

```cpp
// system/core/init/util.h, lines 43-47
enum class BootMode {
    NORMAL_MODE,
    RECOVERY_MODE,
    CHARGER_MODE,
};
```

When in recovery mode, first-stage init takes a different path -- skipping the normal
first-stage mount procedure. From `first_stage_init.cpp` lines 544-545:

```cpp
// system/core/init/first_stage_init.cpp, lines 544-545
if (IsRecoveryMode()) {
    LOG(INFO) << "First stage mount skipped (recovery mode)";
```

Modern A/B devices boot the recovery ramdisk from the regular boot partition rather
than a separate recovery partition. The `ForceNormalBoot()` function (lines 116-128)
determines whether to redirect from recovery into normal boot:

```cpp
// system/core/init/first_stage_init.cpp, lines 116-128
bool ForceNormalBoot(const std::string& cmdline, const std::string& bootconfig) {
    std::string value;
    // Mechanics to override bootloder config for force normalboot
    if (ShouldOverrideForceNormalBoot(cmdline, bootconfig)) {
        // override force_normal_boot in case of Ota Recovery
        return false;
    }
    if (android::fs_mgr::GetBootconfigFromString(bootconfig, "androidboot.force_normal_boot",
                                                 &value)) {
        return value == "1";
    }
    return cmdline.find("androidboot.force_normal_boot=1") != std::string::npos;
}
```

This allows the same boot image to serve both normal and recovery boots, with the
bootconfig parameter controlling which path is taken. In Android 17 QPR2,
`ForceNormalBoot()` parses `androidboot.force_normal_boot` with
`android::fs_mgr::GetBootconfigFromString()` instead of substring matching. It
also checks `ShouldOverrideForceNormalBoot()` (`system/core/init/util.cpp:678-681`)
first, letting `androidboot.override_force_normal_boot` keep `ota_recovery`
targets in recovery mode.

Recovery and the bootloader also exchange state through the `/misc` partition
using `bootable/recovery/bootloader_message/`. Android 17 QPR2 extends
`struct misc_system_space_layout` (`bootloader_message_core.h:134-141, 185-191`)
with a 64-byte `misc_gsi_message` (`MISC_GSI_MAGIC_HEADER`, `0x6d677369`).
`ReadMiscGsiMessage()` and `WriteMiscGsiMessage()` (`bootloader_message.cpp:342-350`)
expose DSU/GSI slot metadata so `fastboot gsi` works in bootloader mode.

---

## 4.3 Init: The First Process

Init is the single most important userspace process in Android. It is PID 1 -- the
ancestor of all other processes. If init crashes, the kernel panics. Init is
responsible for:

- Mounting filesystems
- Loading SELinux policy
- Starting all native daemons
- Managing the Android property system
- Monitoring and restarting crashed services
- Processing reboot and shutdown requests

### 4.3.1 The Two-Stage Design

Android's init uses a two-stage architecture. A fundamental
chicken-and-egg problem drives this design. SELinux policy lives on the `/system`
partition, but first-stage init must run before any partitions are mounted. This is
because first-stage init is the process that mounts them. The solution is to split init into two stages that run
as separate executions of the same binary.

The entry point is `system/core/init/main.cpp`. This single main() function acts as
a dispatch point for all init's execution modes:

```cpp
// system/core/init/main.cpp, lines 53-87
int main(int argc, char** argv) {
#if __has_feature(address_sanitizer)
    __asan_set_error_report_callback(AsanReportCallback);
#elif __has_feature(hwaddress_sanitizer)
    __hwasan_set_error_report_callback(AsanReportCallback);
#endif
    // Boost prio which will be restored later
    setpriority(PRIO_PROCESS, 0, -20);
    if (!strcmp(basename(argv[0]), "ueventd")) {
        return ueventd_main(argc, argv);
    }

    if (argc > 1) {
        if (!strcmp(argv[1], "subcontext")) {
            android::base::InitLogging(argv, &android::base::KernelLogger);
            const BuiltinFunctionMap& function_map = GetBuiltinFunctionMap();

            return SubcontextMain(argc, argv, &function_map);
        }

        if (!strcmp(argv[1], "selinux_setup")) {
            return SetupSelinux(argv);
        }

        if (!strcmp(argv[1], "second_stage")) {
            return SecondStageMain(argc, argv);
        }
    }

#if defined(FIRST_STAGE_INIT) || defined(RECOVERY)
    return FirstStageMain(argc, argv);
#else
    LOG(FATAL) << "Second-stage init requires an argument to main()";
#endif
}
```

This reveals that the same `main()` serves five different roles depending on how it
is invoked:

| Invocation | Function | Purpose |
|---|---|---|
| `init` (no args) | `FirstStageMain()` | First-stage initialization (first-stage/recovery builds only) |
| `init selinux_setup` | `SetupSelinux()` | Load SELinux policy |
| `init second_stage` | `SecondStageMain()` | Main init loop |
| `init subcontext` | `SubcontextMain()` | SELinux subcontext worker |
| `ueventd` (symlink) | `ueventd_main()` | Device node manager |

Note the preprocessor guard around the fall-through case: the no-argument path to
`FirstStageMain()` exists only when `main.cpp` is compiled with `FIRST_STAGE_INIT`
or `RECOVERY` defined. The `/system/bin/init` binary (built as `init_second_stage`
in `system/core/init/Android.bp` without those defines) instead aborts with
`LOG(FATAL)` if invoked without an argument.

Note line 60: the process priority is immediately boosted to -20 (highest priority)
to ensure init gets as much CPU time as possible during boot. This priority is
restored to 0 (normal) later, at line 1306 of `init.cpp`, just before entering the
main event loop.

The first-stage init has a separate, minimal entry point at
`system/core/init/first_stage_main.cpp`:

```cpp
// system/core/init/first_stage_main.cpp, lines 19-21
int main(int argc, char** argv) {
    return android::init::FirstStageMain(argc, argv);
}
```

This exists because first-stage init is linked as a separate, smaller binary that
lives in the ramdisk. The full `main.cpp` binary lives on the `/system` partition.

### 4.3.2 First-Stage Init: Building the Foundation

First-stage init's implementation is in `system/core/init/first_stage_init.cpp`. The
`FirstStageMain()` function (it starts at line 347) is one of the most critical
pieces of code in all of Android. If it fails, the device will not boot.

#### Phase 1: Emergency Infrastructure

The very first thing init does is record a boot-clock start time, then build the
minimal filesystem infrastructure needed to communicate with the outside world:

```cpp
// system/core/init/first_stage_init.cpp, lines 347-361
int FirstStageMain(int argc, char** argv) {
    boot_clock::time_point start_time = boot_clock::now();

    std::vector<std::pair<std::string, int>> errors;
#define CHECKCALL(x) \
    if ((x) != 0) errors.emplace_back(#x " failed", errno);

    // Clear the umask.
    umask(0);

    CHECKCALL(clearenv());
    CHECKCALL(setenv("PATH", _PATH_DEFPATH, 1));
    // Get the basic filesystem setup we need put together in the initramdisk
    // on / and then we'll let the rc file figure out the rest.
    CHECKCALL(mount("tmpfs", "/dev", "tmpfs", MS_NOSUID, "mode=0755"));
```

The `CHECKCALL` macro is notable: rather than aborting on the first failure, it
collects all errors and reports them later. This is because at this point, logging
is not yet initialized. We do not even have `/dev/kmsg` yet, so we cannot report
errors until the basic filesystem mounts complete. On Android 17, panic handlers
are installed later, once devices exist and no unverified OTA is active (Phase 3).

The critical filesystem setup continues with device nodes and pseudo-filesystems
(lines 362-415):

```cpp
// system/core/init/first_stage_init.cpp, lines 362-391
CHECKCALL(mkdir("/dev/pts", 0755));
CHECKCALL(mkdir("/dev/socket", 0755));
CHECKCALL(mkdir("/dev/dm-user", 0755));
CHECKCALL(mount("devpts", "/dev/pts", "devpts", 0, NULL));
CHECKCALL(mount("proc", "/proc", "proc", 0,
    "hidepid=2,gid=" MAKE_STR(AID_READPROC)));
// ...
CHECKCALL(mount("sysfs", "/sys", "sysfs", 0, NULL));
CHECKCALL(mount("selinuxfs", "/sys/fs/selinux", "selinuxfs", 0, NULL));

CHECKCALL(mknod("/dev/kmsg", S_IFCHR | 0600, makedev(1, 11)));
// ...
CHECKCALL(mknod("/dev/random", S_IFCHR | 0666, makedev(1, 8)));
CHECKCALL(mknod("/dev/urandom", S_IFCHR | 0666, makedev(1, 9)));
CHECKCALL(mknod("/dev/ptmx", S_IFCHR | 0666, makedev(5, 2)));
CHECKCALL(mknod("/dev/null", S_IFCHR | 0666, makedev(1, 3)));
```

Note the security-conscious choices here:

- `/proc` is mounted with `hidepid=2`, which hides other processes' information from
  non-root users
- `/dev/kmsg` has mode 0600 (root only), preventing unprivileged access to kernel
  messages
- The `selinuxfs` mount at `/sys/fs/selinux` is required for loading SELinux policy
  later

Only after these mounts complete can init actually log messages:

```cpp
// system/core/init/first_stage_init.cpp, lines 422-434
SetStdioToDevNull(argv);
// Now that tmpfs is mounted on /dev and we have /dev/kmsg, we can actually
// talk to the outside world...
InitKernelLogging(argv);

if (!errors.empty()) {
    for (const auto& [error_string, error_errno] : errors) {
        LOG(ERROR) << error_string << " " << strerror(error_errno);
    }
    LOG(FATAL) << "Init encountered errors starting first stage, aborting";
}

LOG(INFO) << "init first stage started!";
```

#### Phase 2: Kernel Module Loading

Modern Android devices have modular kernels where many drivers are loaded as kernel
modules rather than being compiled into the kernel. First-stage init must load these
modules before it can mount partitions (because the storage controller driver might
itself be a module):

```cpp
// system/core/init/first_stage_init.cpp, lines 462-479
boot_clock::time_point module_start_time = boot_clock::now();
int module_count = 0;
BootMode boot_mode = GetBootMode(cmdline, bootconfig);
if (!LoadKernelModules(boot_mode, want_console, want_parallel_mode, want_parallel_test,
                       module_count)) {
    if (want_console != FirstStageConsoleParam::DISABLED) {
        LOG(ERROR) << "Failed to load kernel modules, starting console";
    } else {
        LOG(FATAL) << "Failed to load kernel modules";
    }
}
if (module_count > 0) {
    auto module_elapse_time = std::chrono::duration_cast<std::chrono::milliseconds>(
            boot_clock::now() - module_start_time);
    setenv(kEnvInitModuleDurationMs,
           std::to_string(module_elapse_time.count()).c_str(), 1);
    LOG(INFO) << "Loaded " << module_count << " kernel modules took "
              << module_elapse_time.count() << " ms";
}
```

On Android 17, parallel module loading is no longer a simple on/off boolean. The
`want_parallel_mode` is selected from the bootconfig before the call above (lines
448-460). `androidboot.load_modules_parallel` can be `"true"` (NORMAL),
`"performance"` (PERFORMANCE), or `"conservative"` (CONSERVATIVE). Each value sets how
aggressively `libmodprobe` parallelizes the dependency graph. NONE is the default.

A separate `androidboot.load_modules_parallel_test=true` enables a test
mode. The `LoadKernelModules()` function (lines 227-305) searches for module
directories under `/lib/modules/`, matching the running kernel version, and applies
the selected parallel mode:

```cpp
// system/core/init/first_stage_init.cpp, lines 296-299
bool retval = (want_parallel_mode != Modprobe::LoadParallelMode::NONE)
                      ? m.LoadModulesParallel(std::thread::hardware_concurrency(),
                                              want_parallel_mode, want_parallel_test)
                      : m.LoadListedModules(!want_console);
```

The module directory search is also page-size aware on Android 17. It skips
directories with a `_16k` or `_64k` suffix unless the suffix matches the running
kernel's page size. So a single `/lib/modules` tree can ship 4K, 16K, and 64K module
sets side by side (`GetPageSizeSuffix()`, lines 174-195).

For standalone shell and init.rc module loading, Android 17 QPR2 moves `modprobe`
out of `toolbox` into `system/core/modprobe/`. `system/core/modprobe/Android.bp`
(lines 21-77) links `libmodprobe` into dedicated static executables
(`modprobe_ramdisk`, `modprobe.vendor_ramdisk`, and `modprobe.recovery`)
alongside `modprobe` and `modprobe_vendor`.

The module load list varies by boot mode. Charger mode loads fewer modules since the
device only needs to display a charging animation:

```cpp
// system/core/init/first_stage_init.cpp, lines 199-224
std::string GetModuleLoadList(BootMode boot_mode, const std::string& dir_path) {
    std::string module_load_file;
    switch (boot_mode) {
        case BootMode::NORMAL_MODE:
            module_load_file = "modules.load";
            break;
        case BootMode::RECOVERY_MODE:
            module_load_file = "modules.load.recovery";
            break;
        case BootMode::CHARGER_MODE:
            module_load_file = "modules.load.charger";
            break;
    }
    // ...
}
```

#### Phase 3: Mounting Partitions

With kernel modules loaded (including storage drivers), first-stage init can now
mount the essential partitions. On Android 17 a hibernation-resume hook runs first.
`MaybeResumeFromHibernation()` (line 481) checks for `androidboot.hibernation_resume_device`
in the bootconfig. If it is present, it is written to `/sys/power/resume`.
This lets the kernel restore a hibernation image instead of cold-booting. Then the first-stage mount runs:

```cpp
// system/core/init/first_stage_init.cpp, lines 547-562
if (!fsm) {
    fsm = CreateFirstStageMount(cmdline);
}
if (!fsm) {
    LOG(FATAL) << "FirstStageMount not available";
}

if (!created_devices && !fsm->DoCreateDevices()) {
    LOG(FATAL) << "Failed to create devices required for first stage mount";
} else if (REBOOT_BOOTLOADER_ON_PANIC && !IsUnverifiedOtaInProgress()) {
    InstallRebootSignalHandlers();
}

if (!fsm->DoFirstStageMount()) {
    LOG(FATAL) << "Failed to mount required partitions early ...";
}
```

Note where the reboot-on-panic handlers are installed on Android 17. This happens
only after the required block devices exist and only when `IsUnverifiedOtaInProgress()`
(`system/core/init/ota_utils.cpp:26-32`) is false. That helper checks whether
`/metadata/ota/state` contains `"Unverified"`. Suppressing bootloader-panic
handlers during an unverified OTA lets the device reboot normally and exhaust
the bootloader slot retry counter.

Android 17 QPR2 adds a companion check, `AttemptingToBootNewSlot()`
(`system/core/init/ota_utils.cpp:34-44`). It compares `/metadata/ota/snapshot-boot`
against the current slot suffix from `fs_mgr_get_slot_suffix()`. In second-stage
init, `reboot_into_recovery()` (`system/core/init/builtins.cpp:168-178`) checks
this helper and triggers `reboot,unverified_ota` instead of a recovery data-wipe
prompt (Section 4.14.6).

This is where dm-verity is configured. Android 17 splits the first-stage mount across
three files. The `FirstStageMount` base class in `system/core/init/first_stage_mount.cpp`
holds the device-independent logic (reading the fstab, creating device-mapper nodes,
mounting partitions). The Android-specific behavior lives in the
`FirstStageMountAndroid` subclass in `system/core/init/first_stage_mount_android.cpp`.
This behavior includes logical/super partitions (including multi-block `super`
backing devices via `InitDmLinearBackingDevices()`, lines 125-141), DSU,
snapuserd, overlays, and verity.

The factory
`FirstStageMount::Create()` (in `first_stage_mount_android.cpp`, line 47) builds the
right subclass; Microdroid uses a separate `first_stage_mount_microdroid.cpp`. This
refactor isolates Android-only mount code from the lightweight Microdroid VM path.

#### Phase 4: Handoff to SELinux Setup

After partitions are mounted, first-stage init prepares for the SELinux transition
and `exec()`s itself as the "selinux_setup" phase:

```cpp
// system/core/init/first_stage_init.cpp, lines 580-602
const char* path = "/system/bin/init";
const char* args[] = {path, "selinux_setup", nullptr};
auto fd = open("/dev/kmsg", O_WRONLY | O_CLOEXEC);
dup2(fd, STDOUT_FILENO);
dup2(fd, STDERR_FILENO);
close(fd);
// (HWASan builds also re-export HWASAN_OPTIONS here.)
execv(path, const_cast<char**>(args));

// execv() only returns if an error happened, in which case we
// panic and never fall through this conditional.
PLOG(FATAL) << "execv(\"" << path << "\") failed";
```

Note the critical detail: the `execv()` call replaces the first-stage init binary
(from the ramdisk) with the full init binary from `/system/bin/init`. This is now
possible because `/system` has been mounted. Before the exec, the ramdisk
filesystem is freed to reclaim memory (line 572). The first-stage start time is also
exported to the environment (via `kEnvFirstStageStartedAt`). The second stage can then
record stage boot times for bootstat:

```cpp
// system/core/init/first_stage_init.cpp, lines 571-573
if (old_root_dir && old_root_info.st_dev != new_root_info.st_dev) {
    FreeRamdisk(old_root_dir.get(), old_root_info.st_dev);
}
```

### 4.3.3 SELinux Setup: The Security Transition

The SELinux setup phase is implemented in `system/core/init/selinux.cpp`. The file
begins with an excellent comment block (lines 18-50) that explains the entire
SELinux policy loading strategy. The two key concepts are:

1. **Monolithic policy**: Legacy devices use a single `/sepolicy` file
2. **Split policy**: Treble devices combine policy from `/system`, `/vendor`,
   `/product`, and `/odm` partitions

The `SetupSelinux()` function (lines 782-838) orchestrates the process:

```cpp
// system/core/init/selinux.cpp, lines 782-838 (abridged)
int SetupSelinux(char** argv) {
    SetStdioToDevNull(argv);
    InitKernelLogging(argv);
    // ...
    SelinuxSetupKernelLogging();

    bool use_overlays = EarlySetupOverlays();

    if (IsMicrodroid()) {
        LoadSelinuxPolicyMicrodroid();
    } else {
        LoadSelinuxPolicyAndroid();
    }

    SelinuxSetEnforcement();
    // ...
    if (selinux_android_restorecon("/system/bin/init", 0) == -1) {
        PLOG(FATAL) << "restorecon failed of /system/bin/init failed";
    }
    // ...
    const char* path = "/system/bin/init";
    const char* args[] = {path, "second_stage", nullptr};
    execv(path, const_cast<char**>(args));
```

The `LoadSelinuxPolicyAndroid()` function (lines 687-710) demonstrates the careful
five-step process needed when snapuserd (Virtual A/B snapshot daemon) is running:

```cpp
// system/core/init/selinux.cpp, lines 677-710 (comment + function)
// We use a five-step process to address this:
//  (1) Read the policy into a string, with snapuserd running.
//  (2) Rewrite the snapshot device-mapper tables, to generate new dm-user
//      devices and to flush I/O.
//  (3) Kill snapuserd, which no longer has any dm-user devices to attach to.
//  (4) Load the sepolicy and issue critical restorecons in /dev, carefully
//      avoiding anything that would read from /system.
//  (5) Re-launch snapuserd and attach it to the dm-user devices from step (2).
void LoadSelinuxPolicyAndroid() {
    MountMissingSystemPartitions();

    LOG(INFO) << "Opening SELinux policy";
    std::string policy;
    ReadPolicy(&policy);

    auto snapuserd_helper = SnapuserdSelinuxHelper::CreateIfNeeded();
    if (snapuserd_helper) {
        snapuserd_helper->StartTransition();
    }

    LoadSelinuxPolicy(policy);

    if (snapuserd_helper) {
        snapuserd_helper->FinishTransition();
        snapuserd_helper = nullptr;
    }
}
```

After loading SELinux policy and setting enforcement mode, `SetupSelinux()` performs
a `restorecon` on `/system/bin/init` itself. This lets the next `exec()` transition
init from the kernel domain to the proper `init` SELinux domain. On debuggable
builds with `adb remount` overlays active, `SetupSelinux()`
(`system/core/init/selinux.cpp:795, 827`) hands control to `overlay_remounter`
before launching second-stage init (Section 4.14.7). Otherwise, it execs
second-stage init directly.

### 4.3.4 The Complete First-Stage Flow

```mermaid
flowchart TD
    Start["Kernel launches /init (PID 1)"]
    FS["Mount tmpfs, proc, sysfs, selinuxfs<br/>Create /dev/kmsg, /dev/null, etc."]
    Log["Initialize kernel logging<br/>Report any earlier errors"]
    Mod["Load kernel modules from<br/>/lib/modules/"]
    Mount["Mount /system, /vendor, /product<br/>via FirstStageMount + dm-verity"]
    Free["Free ramdisk memory"]
    Exec1["exec /system/bin/init selinux_setup"]
    SELoad["Load SELinux policy<br/>(split or monolithic)"]
    SEEnforce["Set SELinux enforcement mode"]
    Restorecon["restorecon /system/bin/init"]
    Exec2["exec /system/bin/init second_stage"]

    Start --> FS --> Log --> Mod --> Mount --> Free --> Exec1
    Exec1 --> SELoad --> SEEnforce --> Restorecon --> Exec2

    style Start fill:#2d3436,color:#fff
    style Exec1 fill:#e17055,color:#fff
    style Exec2 fill:#e17055,color:#fff
```

### 4.3.5 Second-Stage Init: The Main Event

Second-stage init is where the real orchestration begins. The `SecondStageMain()`
function in `system/core/init/init.cpp` (starting at line 1083) is the heart of
Android's userspace startup.

#### Initial Setup

```cpp
// system/core/init/init.cpp, lines 1083-1098
int SecondStageMain(int argc, char** argv) {
    if (REBOOT_BOOTLOADER_ON_PANIC && !IsUnverifiedOtaInProgress()) {
        InstallRebootSignalHandlers();
    }

    boot_clock::time_point start_time = boot_clock::now();

    trigger_shutdown = [](const std::string& command) {
        shutdown_state.TriggerShutdown(command);
    };

    SetStdioToDevNull(argv);
    InitKernelLogging(argv);
    LOG(INFO) << "init second stage started!";
```

The second-stage init then performs a rapid series of setup steps:

1. **Property initialization** (line 1143): `PropertyInit()` sets up the property
   system, which is Android's global key-value configuration store

2. **SELinux context restoration** (lines 1157-1158): Restores security labels on
   `/dev` nodes created during first-stage

3. **Epoll event loop setup** (lines 1160-1171): Creates the event loop that will
   drive init's main loop, registers signal handlers for SIGCHLD (child death) and
   SIGTERM

4. **Property service startup** (line 1172): `StartPropertyService()` launches the
   property service thread that handles property set requests from other processes

5. **Boot scripts loading** (line 1220): `LoadBootScripts()` parses all the init.rc
   files

```cpp
// system/core/init/init.cpp, lines 1143-1220
PropertyInit();

// Umount second stage resources after property service has read the .prop files.
UmountSecondStageRes();
// ...
MountExtraFilesystems();

// Now set up SELinux for second stage.
SelabelInitialize();
SelinuxRestoreContext();

Epoll epoll;
if (auto result = epoll.Open(); !result.has_value()) {
    PLOG(FATAL) << result.error();
}
// ...
InstallSignalFdHandler(&epoll);
InstallInitNotifier(&epoll);
StartPropertyService(&property_fd);
// ...
ActionManager& am = ActionManager::GetInstance();
ServiceList& sm = ServiceList::GetInstance();

LoadBootScripts(am, sm);
```

#### Loading Boot Scripts

The `LoadBootScripts()` function is where init.rc files are parsed:

```cpp
// system/core/init/init.cpp, lines 347-371
static void LoadBootScripts(ActionManager& action_manager, ServiceList& service_list) {
    Parser parser = CreateParser(action_manager, service_list);

    std::string bootscript = GetProperty("ro.boot.init_rc", "");
    if (bootscript.empty()) {
        parser.ParseConfig("/system/etc/init/hw/init.rc");
        if (!parser.ParseConfig("/system/etc/init")) {
            late_import_paths.emplace_back("/system/etc/init");
        }
        parser.ParseConfig("/system_ext/etc/init");
        if (!parser.ParseConfig("/vendor/etc/init")) {
            late_import_paths.emplace_back("/vendor/etc/init");
        }
        if (!parser.ParseConfig("/odm/etc/init")) {
            late_import_paths.emplace_back("/odm/etc/init");
        }
        if (!parser.ParseConfig("/product/etc/init")) {
            late_import_paths.emplace_back("/product/etc/init");
        }
    } else {
        parser.ParseConfig(bootscript);
    }
}
```

Init.rc files are loaded from six locations in a specific order:

1. `/system/etc/init/hw/init.rc` -- the master init.rc file
2. `/system/etc/init/` -- system partition services
3. `/system_ext/etc/init/` -- system extension services
4. `/vendor/etc/init/` -- vendor services
5. `/odm/etc/init/` -- ODM (Original Design Manufacturer) services
6. `/product/etc/init/` -- product-specific services

The parser recognizes three section types (from `CreateParser()`, lines 283-292):

```cpp
// system/core/init/init.cpp, lines 283-292
Parser CreateParser(ActionManager& action_manager, ServiceList& service_list) {
    Parser parser;

    parser.AddSectionParser("service",
                            std::make_unique<ServiceParser>(&service_list, GetSubcontext()));
    parser.AddSectionParser("on",
                            std::make_unique<ActionParser>(&action_manager, GetSubcontext()));
    parser.AddSectionParser("import", std::make_unique<ImportParser>(&parser));

    return parser;
}
```

#### Action Queue and Trigger Sequence

After all scripts are loaded, init queues the trigger sequence that drives the
entire boot:

```cpp
// system/core/init/init.cpp, lines 1250-1303
am.QueueBuiltinAction(SetupCgroupsAction, "SetupCgroups");
am.QueueEventTrigger("early-init");
am.QueueBuiltinAction(ConnectEarlyStageSnapuserdAction, "ConnectEarlyStageSnapuserd");

// Queue an action that waits for coldboot done so we know ueventd has set up
// all of /dev...
am.QueueBuiltinAction(wait_for_coldboot_done_action, "wait_for_coldboot_done");
// ...
// ... so that we can start queuing up actions that require stuff from /dev.
am.QueueBuiltinAction(SetMmapRndBitsAction, "SetMmapRndBits");
// ...

// Trigger events that need to occur just before 'init'. This is a good
// place to wait for services started during early-init that must finish
// prior to 'init' starting.
am.QueueEventTrigger("post-early-init");

// Trigger all the boot actions to get us started.
am.QueueEventTrigger("init");

// Don't mount filesystems or start core system services in charger mode.
// (bootmode was computed earlier: BootMode bootmode = GetBootMode(); -- line 1192)
if (bootmode == BootMode::CHARGER_MODE) {
    am.QueueEventTrigger("charger");
} else {
    am.QueueEventTrigger("late-init");
}

// Run all property triggers based on current state of the properties.
am.QueueBuiltinAction(queue_property_triggers_action, "queue_property_triggers");
```

This establishes the trigger ordering: `early-init` -> `post-early-init` ->
`init` -> `late-init`, which is the backbone of the init.rc trigger chain.
Android 17 QPR2 adds `post-early-init` (`system/core/init/init.cpp:1275`,
documented in `system/core/init/README.md:527-529`) to allow background
services started during `early-init` to run concurrently.

Services such as `kcmdlinemodprobe` or Cuttlefish's `modprobe_zram` and
`modprobe_vkms` (`device/google/cuttlefish/shared/config/init.vendor.rc:7-17`)
can start asynchronously in `early-init`. An `on post-early-init` block then
synchronizes on their completion with `wait_for_prop` before `init` begins.
Security-critical daemons also anchor to early boot and shutdown. `prng_seeder`
(`system/security/prng_seeder/prng_seeder.rc:5-12`) starts `on early-init` to
condition `/dev/hw_random` entropy (Chapter 40). Meanwhile, vendor `watchdogd`
(`system/core/watchdogd/watchdogd.cpp:28-67`) stays active as shutdown-critical
until reboot completes (`system/core/init/reboot.cpp:880-892`).

#### The Main Event Loop

Init then enters its infinite event loop:

```cpp
// system/core/init/init.cpp, lines 1305-1357
// Restore prio before main loop
setpriority(PRIO_PROCESS, 0, 0);
while (true) {
    const boot_clock::time_point far_future = boot_clock::time_point::max();
    boot_clock::time_point next_action_time = far_future;

    auto shutdown_command = shutdown_state.CheckShutdown();
    if (shutdown_command) {
        LOG(INFO) << "Got shutdown_command '" << *shutdown_command
                  << "' Calling HandlePowerctlMessage()";
        HandlePowerctlMessage(*shutdown_command);
    }

    if (!(prop_waiter_state.MightBeWaiting() || Service::is_exec_service_running())) {
        am.ExecuteOneCommand();
        if (am.HasMoreCommands()) {
            next_action_time = boot_clock::now();
        }
    }

    if (!IsShuttingDown()) {
        auto next_process_action_time = HandleProcessActions();
        if (next_process_action_time) {
            next_action_time = std::min(next_action_time, *next_process_action_time);
        }
    }

    std::optional<std::chrono::milliseconds> epoll_timeout;
    if (next_action_time != far_future) {
        epoll_timeout = std::chrono::ceil<std::chrono::milliseconds>(
                std::max(next_action_time - boot_clock::now(), 0ns));
    }
    auto epoll_result = epoll.Wait(epoll_timeout);
    if (!epoll_result.ok()) {
        LOG(ERROR) << epoll_result.error();
    }
    if (!IsShuttingDown()) {
        HandleControlMessages();
        SetUsbController(false);
    }
}
```

Each iteration of this loop:

1. Checks for pending shutdown commands
2. Executes one queued action (if not waiting for a property or exec service)
3. Handles process timeouts and restarts
4. Waits on epoll for signals, property changes, or timeout

This single-threaded, event-driven design is intentional: it ensures that actions
execute in a deterministic order and prevents race conditions that could occur with
multi-threaded execution.

### 4.3.6 The Android Property System

The property system is Android's global key-value store, implemented in
`system/core/init/property_service.cpp`. Properties are the primary mechanism
for configuration and inter-process communication during boot.

Properties follow naming conventions that determine their behavior:

| Prefix | Behavior |
|---|---|
| `ro.*` | Read-only; can only be set once (typically during boot) |
| `persist.*` | Persisted to disk; survives reboots |
| `sys.*` | System properties; general-purpose |
| `init.svc.*` | Automatically set by init to track service states |
| `ctl.*` | Control properties; trigger init actions (start/stop/restart services) |
| `next_boot.*` | Persisted, applied on next boot |

The property service enforces SELinux MAC (Mandatory Access Control) on all property
operations. From `property_service.cpp`, the `CheckPermissions()` function (declared
around line 502) validates that the calling process has SELinux permission to set a
given property:

```cpp
// system/core/init/property_service.cpp, lines 502-503
uint32_t CheckPermissions(const std::string& name, const std::string& value,
                          const std::string& source_context, const ucred& cr,
                          std::string* error) {
```

Control properties (`ctl.*`) get special handling. When a process sets `ctl.start`
to a service name, the property service forwards this as a control message to init's
main loop. Init then starts the service. From lines 439-465, the
`SendControlMessage()` function handles this:

```cpp
// system/core/init/property_service.cpp, lines 439-466
static uint32_t SendControlMessage(const std::string& msg, const std::string& name,
                                   pid_t pid, SocketConnection* socket,
                                   std::string* error) {
    auto lock = std::lock_guard{accept_messages_lock};
    if (!accept_messages) {
        if (msg == "stop") return PROP_SUCCESS;
        *error = "Received control message after shutdown, ignoring";
        return PROP_ERROR_HANDLE_CONTROL_MESSAGE;
    }
    // ...
    bool queue_success = QueueControlMessage(msg, name, pid, fd);
```

The `PropertyChanged()` function in `init.cpp` (lines 373-396) shows how property
changes flow through the system:

```cpp
// system/core/init/init.cpp, lines 373-396
void PropertyChanged(const std::string& name, const std::string& value) {
    if (name == "sys.powerctl") {
        trigger_shutdown(value);
    } else if (name == "sys.shutdown.requested") {
        HandleShutdownRequestedMessage(value);
    }

    if (property_triggers_enabled) {
        ActionManager::GetInstance().QueuePropertyChange(name, value);
        WakeMainInitThread();
    }

    prop_waiter_state.CheckAndResetWait(name, value);
}
```

The `sys.powerctl` property is handled with the highest urgency -- it bypasses the
normal event queue to trigger immediate shutdown/reboot.

### 4.3.7 The init.rc Language

The init.rc language is a domain-specific language for declaring the services and
actions that init manages. The master file is at `system/core/rootdir/init.rc`.

#### File Structure and Imports

The init.rc file begins with import statements that bring in additional configuration
files:

```
# system/core/rootdir/init.rc, lines 7-13
import /init.environ.rc
import /system/etc/init/hw/init.usb.rc
import /init.${ro.hardware}.rc
import /vendor/etc/init/hw/init.${ro.hardware}.rc
import /system/etc/init/hw/init.usb.configfs.rc
import /system/etc/init/hw/init.${ro.zygote}.rc
```

Note the use of property expansion: `${ro.hardware}` is replaced with the device's
hardware name. `${ro.zygote}` determines which Zygote configuration is used
(32-bit, 64-bit, or both).

#### Actions and Triggers

Actions are blocks of commands that execute when a trigger condition is met:

```
on <trigger>
    <command>
    <command>
    ...
```

The `early-init` trigger runs first and sets up basic kernel parameters:

```
# system/core/rootdir/init.rc, lines 15-40
on early-init
    # ... (bootchart setup elided)

    # Disable sysrq from keyboard
    write /proc/sys/kernel/sysrq 0

    # Android doesn't need kernel module autoloading, and it causes SELinux
    # denials.  So disable it by setting modprobe to the empty string.
    write /proc/sys/kernel/modprobe \n

    # Set the security context of /adb_keys if present.
    restorecon /adb_keys

    # Set the security context of /postinstall if present.
    restorecon /postinstall

    # memory.pressure_level used by lmkd
    chown root system /dev/memcg/memory.pressure_level
    chmod 0040 /dev/memcg/memory.pressure_level
    # app mem cgroups, used by activity manager, lmkd and zygote
    mkdir /dev/memcg/apps/ 0755 system system
    # cgroup for system_server and surfaceflinger
    mkdir /dev/memcg/system 0550 system system
```

The `late-init` trigger is the main boot orchestrator, chaining together the
filesystem mount and service start sequence:

```
# system/core/rootdir/init.rc, lines 484-515
on late-init
    trigger early-fs

    # Mount fstab in init.{$device}.rc by mount_all command. Optional parameter
    # '--early' can be specified to skip entries with 'latemount'.
    # /system and /vendor must be mounted by the end of the fs stage,
    # while /data is optional.
    trigger fs
    trigger post-fs

    # Mount fstab in init.{$device}.rc by mount_all with '--late' parameter
    # to only mount entries with 'latemount'. This is needed if '--early' is
    # specified in the previous mount_all command on the fs stage.
    trigger late-fs

    # Now we can mount /data. File encryption requires keymaster to decrypt
    # /data, which in turn can only be loaded when system properties are present.
    trigger post-fs-data

    # Should be before netd, but after apex, properties and logging is available.
    trigger load-bpf-programs

    # Now we can start zygote.
    trigger zygote-start

    # Remove a file to wake up anything waiting for firmware.
    trigger firmware_mounts_complete
```

On Android 17 there is a single `trigger load-bpf-programs` here. Earlier releases
also queued a separate `bpf-progs-loaded` trigger (and a `wait_for_prop
bpf.progs_loaded 1`); that extra trigger was removed, so do not expect it in the
current `init.rc`.

The trigger chain diagram:

```mermaid
flowchart TD
    LI["late-init"]
    EFS["early-fs"]
    FS["fs<br/>(mount_all --early)"]
    PFS["post-fs"]
    LFS["late-fs<br/>(mount_all --late)"]
    PFSD["post-fs-data<br/>(mount /data)"]
    BPF["load-bpf-programs"]
    ZS["zygote-start"]
    BOOT["boot"]

    LI --> EFS --> FS --> PFS --> LFS --> PFSD --> BPF --> ZS --> BOOT

    style LI fill:#2d3436,color:#fff
    style PFSD fill:#e17055,color:#fff
    style ZS fill:#d63031,color:#fff
    style BOOT fill:#00b894,color:#fff
```

The `post-fs-data` trigger is particularly important because it prepares the `/data`
partition:

```
# system/core/rootdir/init.rc, lines 629-646
on post-fs-data

    # Start checkpoint before we touch data
    exec - system system -- /system/bin/vdc checkpoint prepareCheckpoint

    # We chown/chmod /data again so because mount is run as root + defaults
    chown system system /data
    chmod 0771 /data
    # We restorecon /data in case the userdata partition has been reset.
    restorecon /data

    # Make sure we have the device encryption key.
    installkey /data

    # Start bootcharting as soon as possible after the data partition is
    # mounted to collect more data.
    mkdir /data/bootchart 0755 shell shell encryption=Require
    bootchart start
```

Android 17 QPR2 also installs `system/core/rootdir/init.zapts.rc` (lines 1-3,
required by `init.rc` in `system/core/rootdir/Android.bp:27, 174-178`). During
`post-fs-data`, it snapshots `persist.device_config.memory_management_native_boot.zapts.ptshare`
into `ro.zapts.ptshare` (defaulting to `false`) before Zygote starts.

The `zygote-start` trigger is where the critical Java runtime begins:

```
# system/core/rootdir/init.rc, lines 1058-1064
on zygote-start
    wait_for_prop odsign.verification.done 1
    start statsd
    start zygote

on zygote-start && property:ro.zygote=zygote64_32
    start zygote_secondary
```

Note the `wait_for_prop` command: Zygote startup is gated on `odsign.verification.done`,
which indicates that on-device signing verification has completed. This ensures that
the ART artifacts that Zygote will load have been verified.

#### Property Triggers

Actions can also be triggered by property changes:

```
on property:sys.boot_completed=1 && property:ro.config.batteryless=true
    write /proc/sys/vm/dirty_expire_centisecs 200
    write /proc/sys/vm/dirty_writeback_centisecs 200
```

Property triggers are evaluated whenever any property changes. If the condition
matches, the associated commands execute. Compound triggers (using `&&`) require
all conditions to be true simultaneously.

#### Service Definitions

Services are persistent processes that init manages. Here is the primary Zygote
service definition from `system/core/rootdir/init.zygote64.rc`:

```
# system/core/rootdir/init.zygote64.rc, lines 1-23
service zygote /system/bin/app_process64 -Xzygote /system/bin --zygote --start-system-server --socket-name=zygote
    class main
    priority -20
    user root
    group root readproc reserved_disk
    socket zygote stream 660 root system
    socket usap_pool_primary stream 660 root system
    onrestart exec_background - system system -- /system/bin/vdc volume abort_fuse
    onrestart write /sys/power/state on
    onrestart write /sys/power/wake_lock zygote_kwl
    onrestart restart audioserver
    onrestart restart cameraserver
    onrestart restart media
    onrestart restart --only-if-running media.tuner
    onrestart restart netd
    onrestart restart wificond
    task_profiles ProcessCapacityHigh MaxPerformance
    critical window=${zygote.critical_window.minute:-off} target=zygote-fatal

    # Set LD_PTSHARE=1 to tell the linker to use Zygote Aware Page Table Sharing (ZAPTS)
    setenv LD_PTSHARE ${ro.zapts.ptshare:-0}
```

Let us break down each directive:

| Directive | Meaning |
|---|---|
| `service zygote` | Declares a service named "zygote" |
| `/system/bin/app_process64` | The executable path |
| `-Xzygote` | Passed to the Dalvik/ART VM |
| `--zygote` | Tells app_process to start in Zygote mode |
| `--start-system-server` | Fork system_server after initialization |
| `class main` | Belongs to the "main" service class |
| `priority -20` | Run at highest scheduling priority |
| `user root` / `group root` | Run as root (Zygote needs root to fork and set UIDs) |
| `socket zygote stream 660` | Create a UNIX socket at `/dev/socket/zygote` |
| `socket usap_pool_primary` | Socket for the USAP (Unspecialized App Process) pool |
| `onrestart restart audioserver` | When Zygote restarts, also restart these services |
| `critical window=...` | If Zygote crashes too frequently, reboot the device |
| `setenv LD_PTSHARE ...` | Passes the `ro.zapts.ptshare` snapshot to the dynamic linker for ZAPTS |

In Android 17 QPR2, `Service::RunService()` (`system/core/init/service.cpp:533-541`)
expands `${...}` system properties inside `setenv` directives. `init.zygote64.rc`
(line 23) uses this to pass `ro.zapts.ptshare` as `LD_PTSHARE` to Zygote.
Zygote-Aware Page Table Sharing (ZAPTS) stays gated behind the
`RELEASE_ZYGOTE_AWARE_PAGE_TABLE_SHARING` build flag (enabled in `trunk_staging`,
off by default in `cp4a`).

The `critical` directive is a safety net. If Zygote crashes repeatedly within the
specified window, init aborts and reboots the device into the target named by the
`target=` option. Here the target is `zygote-fatal`, and it defaults to `bootloader`
when no target is given. This prevents a crash loop (`Service::Reap()` in
`system/core/init/service.cpp` and `SetFatalRebootTarget()` in
`system/core/init/reboot_utils.cpp`).

For devices that support both 64-bit and 32-bit apps, the file
`init.zygote64_32.rc` is used:

```
# system/core/rootdir/init.zygote64_32.rc, lines 1-14
import /system/etc/init/hw/init.zygote64.rc

service zygote_secondary /system/bin/app_process32 -Xzygote /system/bin --zygote --socket-name=zygote_secondary --enable-lazy-preload
    class main
    priority -20
    user root
    group root readproc reserved_disk
    socket zygote_secondary stream 660 root system
    socket usap_pool_secondary stream 660 root system
    onrestart restart zygote
    task_profiles ProcessCapacityHigh MaxPerformance
    # The stdio implementation for arm32/x86 stores fds in a short.
    # This is part of the ABI, so 32Ki is the max for nofile for ilp32.
    rlimit nofile 32768 32768
```

The secondary Zygote uses `--enable-lazy-preload`, meaning it defers class
preloading until the first app fork request. This saves boot time because 32-bit
apps are relatively rare on modern devices.

### 4.3.8 init.rc Parsing Flow

```mermaid
flowchart TD
    PS["Parse /system/etc/init/hw/init.rc"]
    PI["Process 'import' directives<br/>(init.environ.rc, init.usb.rc,<br/>init.{hw}.rc, init.{zygote}.rc)"]
    PSP["Parse /system/etc/init/*.rc"]
    PV["Parse /vendor/etc/init/*.rc"]
    PO["Parse /odm/etc/init/*.rc"]
    PP["Parse /product/etc/init/*.rc"]
    PSE["Parse /system_ext/etc/init/*.rc"]
    BQ["Build Action Queue<br/>(sorted by trigger order)"]
    EI["Queue: early-init trigger"]
    PEI["Queue: post-early-init trigger"]
    IN["Queue: init trigger"]
    LI["Queue: late-init trigger"]
    ML["Enter main loop:<br/>ExecuteOneCommand() per iteration"]

    PS --> PI --> PSP --> PSE --> PV --> PO --> PP --> BQ
    BQ --> EI --> PEI --> IN --> LI --> ML

    style PS fill:#0984e3,color:#fff
    style BQ fill:#e17055,color:#fff
    style ML fill:#00b894,color:#fff
```

### 4.3.9 Summary of init.rc Built-in Commands

The following table lists the most commonly used init.rc commands:

| Command | Example | Description |
|---|---|---|
| `mkdir` | `mkdir /data/system 0775 system system` | Create directory with permissions |
| `write` | `write /proc/sys/kernel/sysrq 0` | Write a string to a file |
| `chmod` | `chmod 0660 /dev/kmsg` | Change file permissions |
| `chown` | `chown system system /data` | Change file ownership |
| `mount` | `mount ext4 /dev/block/sda1 /system` | Mount a filesystem |
| `mount_all` | `mount_all /vendor/etc/fstab.device` | Mount all entries from fstab |
| `start` | `start servicemanager` | Start a service |
| `stop` | `stop console` | Stop a service |
| `restart` | `restart zygote` | Restart a service |
| `setprop` | `setprop ro.build.type userdebug` | Set a system property |
| `trigger` | `trigger late-init` | Fire a trigger event |
| `exec` | `exec -- /system/bin/vdc ...` | Fork+exec and wait for completion |
| `exec_start` | `exec_start apexd-bootstrap` | Start a service and wait |
| `wait` | `wait /dev/block/sda1 5` | Wait for a file to appear (timeout) |
| `wait_for_prop` | `wait_for_prop odsign.verification.done 1` | Wait for property value |
| `symlink` | `symlink ../tun /dev/net/tun` | Create a symbolic link |
| `restorecon` | `restorecon /dev` | Restore SELinux context |
| `installkey` | `installkey /data` | Install encryption key |
| `class_start` | `class_start core` | Start all services in a class |
| `class_stop` | `class_stop late_start` | Stop all services in a class |
| `enable` | `enable some_service` | Enable a disabled service |
| `setrlimit` | `setrlimit nice 40 40` | Set resource limits |

Note that `import` does not appear in this table. Although it looks like a
command, it is a *section keyword* rather than a builtin. It is absent from
`GetBuiltinFunctionMap()` in `system/core/init/builtins.cpp`. Instead it is
registered as a section parser in `system/core/init/init.cpp`:

```cpp
parser.AddSectionParser("import", std::make_unique<ImportParser>(&parser));
```

`ImportParser` runs at parse time rather than as an action command. So `import`
may only appear at the top level of an rc file, never inside an `on` block or a
service definition.

---

## 4.4 Zygote: The App Incubator

Zygote is the process that gives Android its remarkably fast application startup
times. Rather than loading the entire Android framework from scratch for each new
app, Zygote preloads the framework once and then forks itself. The child process
inherits all preloaded code and data via Linux's copy-on-write memory sharing,
making app startup almost instantaneous from the framework's perspective.

### 4.4.1 From init to Zygote: The Native Bridge

When init starts the Zygote service, it executes `app_process64` (or
`app_process32`), which is the native entry point defined in
`frameworks/base/cmds/app_process/app_main.cpp`.

The `main()` function at line 173 begins by creating the `AppRuntime`, a subclass of
`AndroidRuntime` that customizes behavior for the app_process context:

```cpp
// frameworks/base/cmds/app_process/app_main.cpp, lines 173-189
int main(int argc, char* const argv[])
{
    // ...
    AppRuntime runtime(argv[0], computeArgBlockSize(argc, argv));
    // Process command line arguments
    // ignore argv[0]
    argc--;
    argv++;
```

After parsing command-line arguments, the critical decision point occurs at lines
257-282 where the `--zygote` flag determines the execution path:

```cpp
// frameworks/base/cmds/app_process/app_main.cpp, lines 257-282
bool zygote = false;
bool startSystemServer = false;
bool application = false;
String8 niceName;
String8 className;

++i;  // Skip unused "parent dir" argument.
while (i < argc) {
    const char* arg = argv[i++];
    if (strcmp(arg, "--zygote") == 0) {
        zygote = true;
        niceName = ZYGOTE_NICE_NAME;
    } else if (strcmp(arg, "--start-system-server") == 0) {
        startSystemServer = true;
    } else if (strcmp(arg, "--application") == 0) {
        application = true;
    } else if (strncmp(arg, "--nice-name=", 12) == 0) {
        niceName = (arg + 12);
    } else if (strncmp(arg, "--", 2) != 0) {
        className = arg;
        break;
    } else {
        --i;
        break;
    }
}
```

In Zygote mode, the Dalvik cache is created, ABI information is gathered, and then
the Android runtime is started with `ZygoteInit` as the entry class:

```cpp
// frameworks/base/cmds/app_process/app_main.cpp, lines 305-343
if (!className.empty()) {
    // Not in zygote mode...
} else {
    // We're in zygote mode.
    maybeCreateDalvikCache();

    if (startSystemServer) {
        args.add(String8("start-system-server"));
    }

    char prop[PROP_VALUE_MAX];
    if (property_get(ABI_LIST_PROPERTY, prop, NULL) == 0) {
        LOG_ALWAYS_FATAL("app_process: Unable to determine ABI list...");
        return 11;
    }

    String8 abiFlag("--abi-list=");
    abiFlag.append(prop);
    args.add(abiFlag);
    // ...
}

if (zygote) {
    runtime.start("com.android.internal.os.ZygoteInit", args, zygote);
} else if (!className.empty()) {
    runtime.start("com.android.internal.os.RuntimeInit", args, zygote);
}
```

The `runtime.start()` call starts the ART virtual machine, loads the specified Java
class, and calls its `main()` method. This is the transition from native C++ code
to Java code.

The `AppRuntime` class provides callback methods for lifecycle events. The
`onZygoteInit()` callback (lines 92-97) starts the Binder thread pool when a process
is forked from Zygote:

```cpp
// frameworks/base/cmds/app_process/app_main.cpp, lines 92-97
virtual void onZygoteInit()
{
    sp<ProcessState> proc = ProcessState::self();
    ALOGV("App process: starting thread pool.\n");
    proc->startThreadPool();
}
```

This is critical. Zygote itself does NOT start a Binder thread pool (because it does
not need one). But every child process forked from Zygote starts one immediately upon
specialization. This is what enables IPC for application processes.

### 4.4.2 ZygoteInit.java: The Java-Side Entry Point

`ZygoteInit.main()` in
`frameworks/base/core/java/com/android/internal/os/ZygoteInit.java` (line 791) is
the Java entry point:

```java
// frameworks/base/core/java/com/android/internal/os/ZygoteInit.java, lines 791-834 (abridged)
@UnsupportedAppUsage
public static void main(String[] argv) {
    ZygoteServer zygoteServer = null;

    // Mark zygote start. This ensures that thread creation will throw
    // an error.
    ZygoteHooks.startZygoteNoThreadCreation();

    // Zygote goes into its own process group.
    try {
        Os.setpgid(0, 0);
    } catch (ErrnoException ex) {
        throw new RuntimeException("Failed to setpgid(0,0)", ex);
    }

    Runnable caller;
    try {
        // ...
        boolean startSystemServer = false;
        String zygoteSocketName = "zygote";
        String abiList = null;
        boolean enableLazyPreload = false;
        for (int i = 1; i < argv.length; i++) {
            if ("start-system-server".equals(argv[i])) {
                startSystemServer = true;
            } else if ("--enable-lazy-preload".equals(argv[i])) {
                enableLazyPreload = true;
            } else if (argv[i].startsWith(ABI_LIST_ARG)) {
                abiList = argv[i].substring(ABI_LIST_ARG.length());
            } else if (argv[i].startsWith(SOCKET_NAME_ARG)) {
                zygoteSocketName = argv[i].substring(SOCKET_NAME_ARG.length());
            }
        }
```

The `ZygoteHooks.startZygoteNoThreadCreation()` call is a safety measure: it marks
the current state such that any attempt to create a new thread will throw an
exception. This is because fork() in a multi-threaded process is dangerous. Only
the calling thread is replicated in the child. Mutexes and other synchronization
primitives are then in an undefined state.

### 4.4.3 Class and Resource Preloading

The `preload()` method (lines 124-171) is where Zygote pays the one-time cost of
loading the Android framework:

```java
// frameworks/base/core/java/com/android/internal/os/ZygoteInit.java, lines 124-171 (abridged)
static void preload(TimingsTraceLog bootTimingsTraceLog) {
    Log.d(TAG, "begin preload");
    bootTimingsTraceLog.traceBegin("BeginPreload");
    beginPreload();
    bootTimingsTraceLog.traceEnd(); // BeginPreload
    bootTimingsTraceLog.traceBegin("PreloadClasses");
    preloadClasses();
    bootTimingsTraceLog.traceEnd(); // PreloadClasses
    bootTimingsTraceLog.traceBegin("CacheNonBootClasspathClassLoaders");
    cacheNonBootClasspathClassLoaders();
    bootTimingsTraceLog.traceEnd(); // CacheNonBootClasspathClassLoaders
    bootTimingsTraceLog.traceBegin("PreloadResources");
    Resources.preloadResources();
    bootTimingsTraceLog.traceEnd(); // PreloadResources
    Trace.traceBegin(Trace.TRACE_TAG_DALVIK, "PreloadAppProcessHALs");
    nativePreloadAppProcessHALs();
    Trace.traceEnd(Trace.TRACE_TAG_DALVIK);
    Trace.traceBegin(Trace.TRACE_TAG_DALVIK, "PreloadGraphicsDriver");
    maybePreloadGraphicsDriver();
    Trace.traceEnd(Trace.TRACE_TAG_DALVIK);
    preloadTextResources();
    preloadCompatConfig();
    // Optional HttpEngine.preload() when preloadHttpengineInZygote() is enabled.
    WebViewFactory.prepareWebViewInZygote();
    endPreload();
    warmUpJcaProviders();
    Log.d(TAG, "end preload");

    sPreloadComplete = true;
}
```

The preloading sequence:

1. **`preloadClasses()`**: Loads ~19,000 classes from `/system/etc/preloaded-classes`
   (the path is defined at line 108 as `PRELOADED_CLASSES`). Each line in the file is
   a fully qualified class name that is loaded via `Class.forName()`.

2. **`cacheNonBootClasspathClassLoaders()`**: Pre-creates class loaders for legacy
   libraries that are not on the boot classpath but are needed by old apps:
   - `android.hidl.base-V1.0-java.jar`
   - `android.hidl.manager-V1.0-java.jar`
   - `android.test.base.jar`
   - `org.apache.http.legacy.jar`

3. **`Resources.preloadResources()`**: Loads the system's default resources
   (drawables, layouts, themes) into memory.

4. **`nativePreloadAppProcessHALs()`**: Preloads HAL (Hardware Abstraction Layer)
   libraries needed by app processes.

5. **`maybePreloadGraphicsDriver()`**: Makes an OpenGL/Vulkan call to force-load the
   graphics driver into memory.

6. **`preloadTextResources()` and `preloadCompatConfig()`**: Initializes
   hyphenation tables (`Hyphenator.init()`, line 210) and loads system app
   compatibility rules (`CompatibilityRules.loadSystemRules()`, line 215). When
   `preloadHttpengineInZygote()` is enabled, `HttpEngine.preload()` runs next.

7. **`warmUpJcaProviders()`**: Pre-initializes Java Cryptography Architecture
   providers to avoid cold-start delays for crypto operations.

The `preloadClasses()` method (lines 270-378) is the most time-consuming step. It
temporarily drops root privileges while loading classes (to prevent static
initializers from gaining unintended access), then restores them afterward:

```java
// frameworks/base/core/java/com/android/internal/os/ZygoteInit.java, lines 291-301
boolean droppedPriviliges = false;
if (reuid == ROOT_UID && regid == ROOT_GID) {
    try {
        Os.setregid(ROOT_GID, UNPRIVILEGED_GID);
        Os.setreuid(ROOT_UID, UNPRIVILEGED_UID);
    } catch (ErrnoException ex) {
        throw new RuntimeException("Failed to drop root", ex);
    }
    droppedPriviliges = true;
}
```

### 4.4.4 Forking system_server

After preloading, Zygote forks its first and most important child process:
`system_server`. The `forkSystemServer()` method (lines 662-776) sets up the fork:

```java
// frameworks/base/core/java/com/android/internal/os/ZygoteInit.java, lines 691-702
/* Hardcoded command line to start the system server */
String[] args = {
        "--setuid=1000",
        "--setgid=1000",
        "--setgroups=1001,1002,1003,1004,1005,1006,1007,1008,1009,1010,1018,1021,1023,"
                + "1024,1032,1065,3001,3002,3003,3005,3006,3007,3009,3010,3011,3012",
        "--capabilities=" + capabilities + "," + capabilities,
        "--nice-name=system_server",
        "--runtime-args",
        "--target-sdk-version=" + VMRuntime.SDK_VERSION_CUR_DEVELOPMENT,
        "com.android.server.SystemServer",
};
```

Key details:

- **UID 1000**: The `system` user, not root. system_server drops root privileges.
- **Groups**: A specific set of supplementary groups giving access to network,
  Bluetooth, logging, and other capabilities.
- **Capabilities**: Linux capabilities (not to be confused with Android permissions)
  including `CAP_KILL`, `CAP_NET_ADMIN`, `CAP_SYS_NICE`, etc.
- **Entry class**: `com.android.server.SystemServer`

The actual fork happens at line 750:

```java
// frameworks/base/core/java/com/android/internal/os/ZygoteInit.java, lines 749-756
/* Request to fork the system server process */
pid = Zygote.forkSystemServer(
        parsedArgs.mUid, parsedArgs.mGid,
        parsedArgs.mGids,
        parsedArgs.mRuntimeFlags,
        null,
        parsedArgs.mPermittedCapabilities,
        parsedArgs.mEffectiveCapabilities);
```

In the child process (pid == 0), the server socket is closed (the child does not
accept fork requests) and the system server initialization begins:

```java
// frameworks/base/core/java/com/android/internal/os/ZygoteInit.java, lines 761-773
/* For child process */
if (pid == 0) {
    if (hasSecondZygote(abiList)) {
        waitForSecondaryZygote(socketName);
    }
    zygoteServer.closeServerSocket();
    return handleSystemServerProcess(parsedArgs);
}
```

### 4.4.5 The Zygote Select Loop

After forking system_server, Zygote enters its select loop to wait for fork requests
from `system_server` (via the `zygote` socket):

```java
// frameworks/base/core/java/com/android/internal/os/ZygoteInit.java, lines 878-893
if (startSystemServer) {
    Runnable r = forkSystemServer(abiList, zygoteSocketName, zygoteServer);
    if (r != null) {
        r.run();
        return;
    }
}

Log.i(TAG, "Accepting command socket connections");

// The select loop returns early in the child process after a fork and
// loops forever in the zygote.
caller = zygoteServer.runSelectLoop(abiList);
```

The select loop runs forever in the Zygote process. When ActivityManagerService needs
to start a new application, it sends a command to the Zygote socket. The command
specifies the UID, GID, capabilities, SELinux context, and other parameters. Zygote forks, applies
these parameters, and the child process becomes the new application.

### 4.4.6 USAP: Unspecialized App Processes

Modern Android includes the USAP (Unspecialized App Process) pool, an optimization
where Zygote pre-forks a pool of unspecialized processes. When a new app needs to
start, instead of fork+specialize (which takes time), an already-forked USAP is
simply specialized. This reduces app startup latency.

The USAP socket is created alongside the main Zygote socket (as seen in the
`init.zygote64.rc` service definition):

```
socket usap_pool_primary stream 660 root system
```

### 4.4.7 The Complete Zygote Flow

```mermaid
flowchart TD
    IS["init starts<br/>app_process64 --zygote"]
    NI["app_main.cpp: Create AppRuntime<br/>Start ART VM"]
    JE["ZygoteInit.main()<br/>Disable thread creation"]

    subgraph "Preloading"
        PC["preloadClasses()<br/>~19,000 classes from<br/>/system/etc/preloaded-classes"]
        PR["preloadResources()<br/>System drawables, layouts"]
        PH["preloadAppProcessHALs()"]
        PG["preloadGraphicsDriver()"]
        PL["preloadTextResources()<br/>preloadCompatConfig()"]
        PW["prepareWebViewInZygote()"]
        PJ["warmUpJcaProviders()"]
    end

    GC["gcAndFinalize()<br/>Clean up before forking"]
    NS["initNativeState()<br/>stopZygoteNoThreadCreation()<br/>Re-enable thread creation"]
    SS["Create ZygoteServer<br/>Listen on /dev/socket/zygote"]

    FS["forkSystemServer()<br/>fork() → system_server (PID ~500)"]

    subgraph "Parent (Zygote)"
        SL["runSelectLoop()<br/>Wait for fork requests<br/>Forever..."]
        FK["On request: fork() → specialize → app"]
    end

    subgraph "Child (system_server)"
        CS["Close Zygote socket"]
        HSP["handleSystemServerProcess()"]
        SSM["SystemServer.main()"]
    end

    IS --> NI --> JE
    JE --> PC --> PR --> PH --> PG --> PL --> PW --> PJ
    PJ --> GC --> NS --> SS --> FS
    FS -->|"pid == 0"| CS --> HSP --> SSM
    FS -->|"pid > 0"| SL --> FK

    style IS fill:#2d3436,color:#fff
    style FS fill:#d63031,color:#fff
    style SL fill:#00b894,color:#fff
    style SSM fill:#e17055,color:#fff
```

---

## 4.5 system_server Startup

The `system_server` process is the central hub of the Android framework. It hosts
over 100 system services that collectively provide the APIs and functionality that
applications depend on. The entry point is `SystemServer.java` at
`frameworks/base/services/java/com/android/server/SystemServer.java`.

### 4.5.1 SystemServer Entry Point

The `main()` method at line 734 is strikingly simple:

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 734-736
public static void main(String[] args) {
    new SystemServer().run();
}
```

The constructor (lines 738-751) records startup information:

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 738-751
public SystemServer() {
    // Check for factory test mode.
    mFactoryTestMode = FactoryTest.getMode();

    // Record process start information.
    mStartCount = SystemProperties.getInt(SYSPROP_START_COUNT, 0) + 1;
    mRuntimeStartElapsedTime = SystemClock.elapsedRealtime();
    mRuntimeStartUptime = SystemClock.uptimeMillis();

    // Remember if it's runtime restart or reboot.
    mRuntimeRestart = mStartCount > 1;
}
```

The `mStartCount` tracks how many times system_server has started since the last
reboot. A count greater than 1 indicates a runtime restart (system_server crashed
and was restarted by Zygote, which itself was restarted by init).

### 4.5.2 The run() Method: Bootstrap

The private `run()` method (lines 860-1097) contains the complete system_server
initialization sequence. It begins with critical setup:

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 860-1009 (abridged)
private void run() {
    // ...
    t.traceBegin("InitBeforeStartServices");

    // Record the process start information in sys props.
    SystemProperties.set(SYSPROP_START_COUNT, String.valueOf(mStartCount));
    // ...

    // Here we go!
    Slog.i(TAG, "Entered the Android system server!");
    // ...

    // Mmmmmm... more memory!
    VMRuntime.getRuntime().clearGrowthLimit();

    // Ensure binder calls into the system always run at foreground priority.
    BinderInternal.disableBackgroundScheduling(true);

    // Increase the number of binder threads in system_server
    BinderInternal.setMaxThreads(sMaxBinderThreads);

    // Prepare the main looper thread (this thread).
    android.os.Process.setThreadPriority(
            android.os.Process.THREAD_PRIORITY_FOREGROUND);
    Looper.prepareMainLooper();
    // ...

    // Initialize native services.
    System.loadLibrary("android_servers");
    // ...

    // Initialize the system context.
    createSystemContext();
    // ...

    // Create the system service manager.
    mSystemServiceManager = new SystemServiceManager(mSystemContext);
```

Key setup steps:

- **`clearGrowthLimit()`**: Removes the heap growth limit, giving system_server
  access to all available heap memory
- **`setMaxThreads(31)`**: Sets the maximum Binder thread count to 31 (the constant
  `sMaxBinderThreads` at line 518), much higher than the default for regular apps
- **`Looper.prepareMainLooper()`**: Sets up the message loop for the main thread
- **`System.loadLibrary("android_servers")`**: Loads the native companion library
  containing JNI implementations for system services
- **`createSystemContext()`**: Creates the system-level `Context` used by services

### 4.5.3 The Four Service Start Phases

After initialization, `run()` starts services in four distinct phases (lines
1049-1052):

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 1043-1056
// Start services.
try {
    t.traceBegin("StartServices");
    // ...
    startBootstrapServices(t);
    startCoreServices(t);
    startOtherServices(t);
    startApexServices(t);
    // ...
    CriticalEventLog.getInstance().logSystemServerStarted();
} catch (Throwable ex) {
    Slog.e("System", "************ Failure starting system services", ex);
    throw ex;
}
```

After all services are started, system_server enters its main loop:

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 1095-1097
// Loop forever.
Looper.loop();
throw new RuntimeException("Main thread loop unexpectedly exited");
```

### 4.5.4 Bootstrap Services

The `startBootstrapServices()` method (lines 1191-1464) starts the services that
have complex mutual dependencies and must be initialized together. These are the
absolute foundation of the system:

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 1185-1191
/**
 * Starts the small tangle of critical services that are needed to get the
 * system off the ground.  These services have complex mutual dependencies
 * which is why we initialize them all in one place here.
 */
private void startBootstrapServices(@NonNull TimingsTraceAndSlog t) {
```

The bootstrap service start order (extracted from the actual source):

| Order | Service | Source Line | Purpose |
|---|---|---|---|
| 1 | ArtModuleServiceInitializer | 1194 | ART runtime integration |
| 2 | Watchdog | 1207 | Deadlock detection |
| 3 | ProtoLogConfigurationService | 1214 | ProtoLog framework |
| 4 | PlatformCompat | 1228 | App compatibility framework |
| 5 | FileIntegrityService | 1236 | File system integrity |
| 6 | Installer | 1246 | Package installation support |
| 7 | DeviceIdentifiersPolicyService | 1252 | Device ID access policy |
| 8 | UriGrantsManagerService | 1257 | Content URI permissions |
| 9 | PowerStatsService | 1261 | Power measurement |
| 10 | PowerAttributionService | 1266 | On-device Wattson power attribution (`wattsonOnDevice`) |
| 11 | IStatsService | 1272 | Statistics collection (native) |
| 12 | MemtrackProxyService | 1276 | Memory tracking |
| 13 | AccessCheckingService | 1282 | Permission and AppOp management |
| 14 | ActivityTaskManagerService + ActivityManagerService | 1294-1299 | Activity lifecycle, process management |
| 15 | DataLoaderManagerService | 1304 | Incremental data loading |
| 16 | IncrementalService | 1310 | Incremental APK installation |
| 17 | PowerManagerService | 1319 | Power state management |
| 18 | ThermalManagerService | 1323 | Thermal monitoring |
| 19 | RecoverySystemService | 1333 | OTA and recovery |
| 20 | LightsService | 1338 | LED and backlight control |
| 21 | DisplayManagerService | 1353 | Display management |
| 22 | PHASE_WAIT_FOR_DEFAULT_DISPLAY | 1358 | *First boot phase checkpoint* |
| 23 | DomainVerificationService | 1369 | App link verification |
| 24 | PackageManagerService | 1375 | Package management |
| 25 | DexUseManagerLocal | 1389 | DEX file usage tracking |
| 26 | UserManagerService | 1409 | Multi-user management |
| 27 | OverlayManagerService | 1438 | Runtime resource overlays |
| 28 | SensorPrivacyService | 1449 | Sensor access control |
| 29 | SensorService | 1461 | Hardware sensor management |

Note the `PHASE_WAIT_FOR_DEFAULT_DISPLAY` at step 22 (line 1358):

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 1356-1359
// We need the default display before we can initialize the package manager.
t.traceBegin("WaitForDisplay");
mSystemServiceManager.startBootPhase(t, SystemService.PHASE_WAIT_FOR_DEFAULT_DISPLAY);
t.traceEnd();
```

This boot phase is a synchronization point: `PackageManagerService` needs display
metrics to properly handle resource selection, so it cannot start until the display
is available.

### 4.5.5 Core Services

The `startCoreServices()` method (lines 1470-1556) starts essential services that
do not have the complex interdependencies of bootstrap services:

| Order | Service | Purpose |
|---|---|---|
| 1 | SystemConfigService | System configuration |
| 2 | BatteryService | Battery level tracking |
| 3 | UsageStatsService | App usage statistics |
| 4 | WebViewUpdateService | WebView component updates |
| 5 | CachedDeviceStateService | Device state caching |
| 6 | BinderCallsStatsService | Binder call profiling |
| 7 | LooperStatsService | Handler message profiling |
| 8 | RollbackManagerService | APK rollback management |
| 9 | NativeTombstoneManagerService | Native crash tracking |
| 10 | BugreportManagerService | Bug report capture |
| 11 | GpuService | GPU driver management |
| 12 | RemoteProvisioningService | Remote key provisioning |

### 4.5.6 Other Services

The `startOtherServices()` method (lines 1562 onward) starts the remaining
~70+ system services. This is the longest method in all of SystemServer, starting
services like:

- WindowManagerService
- InputManagerService
- NetworkManagementService
- ConnectivityService
- NotificationManagerService
- LocationManagerService
- AudioService
- And many more

This method also starts APEX-delivered services and legacy Wear OS, TV, and
Automotive services based on device feature flags.

### 4.5.7 Boot Phase Progression

System services progress through well-defined boot phases. Each phase represents a
milestone in system readiness. Services can register to be notified when a phase is
reached, allowing them to perform additional initialization that depends on other
services being available.

#### System Service Boot Phase Progression

```mermaid
flowchart LR
    P1["<b>PHASE_WAIT_FOR_<br/>DEFAULT_DISPLAY</b><br/>(100)<br/>Display available"]
    P2["<b>PHASE_LOCK_<br/>SETTINGS_READY</b><br/>(480)<br/>Lock screen ready"]
    P3["<b>PHASE_SYSTEM_<br/>SERVICES_READY</b><br/>(500)<br/>Core services ready"]
    P4["<b>PHASE_DEVICE_<br/>SPECIFIC_SERVICES_READY</b><br/>(520)<br/>Device services ready"]
    P5["<b>PHASE_ACTIVITY_<br/>MANAGER_READY</b><br/>(550)<br/>AMS ready"]
    P6["<b>PHASE_THIRD_PARTY_<br/>APPS_CAN_START</b><br/>(600)<br/>Apps can launch"]
    P7["<b>PHASE_BOOT_<br/>COMPLETED</b><br/>(1000)<br/>Boot done"]

    P1 --> P2 --> P3 --> P4 --> P5 --> P6 --> P7

    style P1 fill:#0984e3,color:#fff
    style P3 fill:#e17055,color:#fff
    style P6 fill:#00b894,color:#fff
    style P7 fill:#d63031,color:#fff
```

| Phase | Value | Description |
|---|---|---|
| `PHASE_WAIT_FOR_DEFAULT_DISPLAY` | 100 | Default display is available |
| `PHASE_LOCK_SETTINGS_READY` | 480 | Lock screen settings are available |
| `PHASE_SYSTEM_SERVICES_READY` | 500 | Core system services are ready for use |
| `PHASE_DEVICE_SPECIFIC_SERVICES_READY` | 520 | Device-specific services are ready |
| `PHASE_ACTIVITY_MANAGER_READY` | 550 | ActivityManagerService is ready to launch activities |
| `PHASE_THIRD_PARTY_APPS_CAN_START` | 600 | Third-party applications may be started |
| `PHASE_BOOT_COMPLETED` | 1000 | Boot is complete, all services running |

`ActivityManagerService.finishBooting()` drives the final phase: it calls
`startBootPhase(t, SystemService.PHASE_BOOT_COMPLETED)`
(`frameworks/base/services/core/java/com/android/server/am/ActivityManagerService.java`,
line 6404) and afterwards sets the system properties `sys.boot_completed=1` and
`dev.bootcomplete=1` (lines 6428-6429). This is the signal to all system components
that the device is fully operational. Note that this phase does not cause the boot
animation dismissal or the launcher start. Both happen earlier in the boot sequence
(see the next section).

### 4.5.8 The Boot Animation Lifecycle

The boot animation process (`bootanim`) is declared as an init service, but not
in `init.rc`. Its definition lives in
`frameworks/base/cmds/bootanimation/bootanim.rc`:

```
service bootanim /system/bin/bootanimation
    class core animation
    user graphics
    group graphics audio
    disabled
    oneshot
    ioprio rt 0
    task_profiles MaxPerformance
```

The `disabled` keyword means `class_start core` will not launch it -- something
has to start it explicitly. That something is SurfaceFlinger. When the display
is ready, SurfaceFlinger clears the exit and progress properties. Then it requests
the service through init's control property
(`frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp`, lines 1259-1261):

```cpp
property_set("service.bootanim.exit", "0");
property_set("service.bootanim.progress", "0");
property_set("ctl.start", "bootanim");
```

Once running, `bootanimation` loops and shows either a default Android logo or
a custom manufacturer animation. It continues until
`WindowManagerService.performEnableScreen()`
sets the `service.bootanim.exit` property to `1`
(`frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java`,
line 4421). This happens once all system-decor windows are drawn. It happens before
`PHASE_BOOT_COMPLETED` is reached, not as part of it.

### 4.5.9 Full system_server Boot Timeline

```mermaid
sequenceDiagram
    participant Z as Zygote
    participant SS as system_server
    participant SM as SystemServiceManager
    participant AMS as ActivityManagerService
    participant WMS as WindowManagerService
    participant PMS as PackageManagerService

    Z->>SS: fork() + specialize
    SS->>SS: SystemServer.run()
    SS->>SS: Load native library<br/>Create system context
    SS->>SM: Create SystemServiceManager

    rect rgb(200, 220, 255)
        Note over SS,PMS: startBootstrapServices()
        SS->>SM: Start Watchdog
        SS->>SM: Start ActivityManagerService
        SS->>SM: Start PowerManagerService
        SS->>SM: Start DisplayManagerService
        SM-->>SS: PHASE_WAIT_FOR_DEFAULT_DISPLAY (100)
        SS->>SM: Start PackageManagerService
        SS->>SM: Start UserManagerService
        SS->>SM: Start SensorService
    end

    rect rgb(200, 255, 220)
        Note over SS,PMS: startCoreServices()
        SS->>SM: Start BatteryService
        SS->>SM: Start UsageStatsService
        SS->>SM: Start BugreportManagerService
    end

    rect rgb(255, 220, 200)
        Note over SS,PMS: startOtherServices()
        SS->>SM: Start WindowManagerService
        SS->>SM: Start InputManagerService
        SS->>SM: Start NetworkManagementService
        SS->>SM: Start ConnectivityService
        SS->>SM: Start NotificationManagerService
        SM-->>SS: PHASE_SYSTEM_SERVICES_READY (500)
        SM-->>SS: PHASE_ACTIVITY_MANAGER_READY (550)
        SM-->>SS: PHASE_THIRD_PARTY_APPS_CAN_START (600)
    end

    rect rgb(255, 255, 200)
        Note over SS,AMS: startApexServices()
        SS->>SM: Start APEX-delivered services
    end

    AMS->>AMS: Start Home/Launcher activity
    WMS->>AMS: Boot animation stopped (service.bootanim.exit=1)
    SM-->>SS: PHASE_BOOT_COMPLETED (1000)
    AMS->>AMS: sys.boot_completed=1

    SS->>SS: Looper.loop() [forever]
```

---

## 4.6 Deep Dive: The init.rc Language

This section provides a comprehensive reference for the init.rc language, which
every Android platform developer needs to understand.

### 4.6.1 Sections

Init.rc files consist of three types of sections:

**Actions** begin with the `on` keyword:

```
on <trigger> [&& <trigger>]*
    <command>
    <command>
    ...
```

**Services** begin with the `service` keyword:

```
service <name> <pathname> [ <argument> ]*
    <option>
    <option>
    ...
```

**Imports** bring in additional rc files:

```
import <path>
```

Imports are processed after all sections in the current file are parsed. Property
expansion (`${property.name}`) works in import paths, allowing hardware-specific
configuration: `import /init.${ro.hardware}.rc`.

### 4.6.2 Trigger Types

Init supports several trigger types:

**Boot triggers** fire once during the boot sequence:

| Trigger | When it fires |
|---|---|
| `early-init` | Very early in boot, before most setup |
| `post-early-init` | After `early-init` and coldboot; waits for parallel early services before `init` |
| `init` | After basic device setup |
| `late-init` | Main boot orchestrator trigger |
| `early-fs` | Before filesystem mounts |
| `fs` | Filesystem mount phase |
| `post-fs` | After /system and /vendor are mounted |
| `late-fs` | Late filesystem mount phase |
| `post-fs-data` | After /data is mounted |
| `zygote-start` | Time to start Zygote |
| `boot` | System is ready for services |
| `charger` | Device is in charger-only mode |

**Property triggers** fire when a property matches a value:

```
on property:ro.debuggable=1
    start adbd

on property:sys.boot_completed=1
    bootchart stop
```

**Compound triggers** combine boot and property triggers:

```
on boot && property:ro.config.low_ram=true
    write /proc/sys/vm/dirty_expire_centisecs 200
    write /proc/sys/vm/dirty_background_ratio 5
```

All conditions in a compound trigger must be true for the action to execute. A
compound trigger can contain a property trigger. In that case, the action fires when
the property changes to the specified value AND all other conditions are met.

### 4.6.3 The init Trigger: System Configuration

The `init` trigger (at line 112 of `system/core/rootdir/init.rc`) performs foundational
system configuration. Here is the full action with annotations:

```
# system/core/rootdir/init.rc, lines 112-184 (selected)
on init
    sysclktz 0

    # Mix device-specific information into the entropy pool
    copy /proc/cmdline /dev/urandom
    copy /proc/bootconfig /dev/urandom

    symlink /proc/self/fd/0 /dev/stdin
    symlink /proc/self/fd/1 /dev/stdout
    symlink /proc/self/fd/2 /dev/stderr

    # cpuctl hierarchy for devices using utilclamp
    mkdir /dev/cpuctl/foreground
    mkdir /dev/cpuctl/background
    mkdir /dev/cpuctl/top-app
    mkdir /dev/cpuctl/rt
    mkdir /dev/cpuctl/system
    mkdir /dev/cpuctl/system-background
    mkdir /dev/cpuctl/dex2oat
```

This action sets the system clock timezone and seeds the entropy pool with boot
information. The seed improves the quality of random numbers early in boot. The action
also creates standard I/O symlinks. It sets up CPU control group hierarchies that
are used for process scheduling.

The CPU control groups (foreground, background, top-app, etc.) are critical for
Android's process scheduling. ActivityManagerService later assigns processes to these
groups based on their importance, ensuring that foreground apps get more CPU time
than background processes.

### 4.6.4 Service Options Reference

The most commonly used service options available in init.rc:

| Option | Example | Description |
|---|---|---|
| `class <name>` | `class main` | Service class for group start/stop |
| `user <name>` | `user system` | Run as this user |
| `group <name> [<name>]*` | `group system inet` | Primary and supplementary groups |
| `capabilities <cap>+` | `capabilities NET_ADMIN NET_RAW` | Linux capabilities to retain |
| `socket <name> <type> <perm> [user [group]]` | `socket zygote stream 660 root system` | Create a UNIX domain socket |
| `file <path> <type>` | `file /dev/kmsg w` | Open a file descriptor |
| `onrestart <command>` | `onrestart restart audioserver` | Command to run on restart |
| `oneshot` | | Do not restart when process exits |
| `disabled` | | Do not auto-start with class |
| `critical [window=<min>] [target=<target>]` | `critical window=10 target=zygote-fatal` | Reboot if crashes too often |
| `priority <int>` | `priority -20` | Scheduling priority (-20 to 19) |
| `oom_score_adjust <int>` | `oom_score_adjust -1000` | OOM killer score adjustment |
| `namespace <ns>` | `namespace mnt` | Run in a mount namespace |
| `seclabel <label>` | `seclabel u:r:healthd:s0` | SELinux security label |
| `writepid <file>+` | `writepid /dev/cpuset/system/tasks` | Write PID to these files |
| `task_profiles <profile>+` | `task_profiles ProcessCapacityHigh` | Apply cgroup/task profiles |
| `interface <name> <instance>` | `interface aidl android.hardware.power.IPower/default` | Register an interface |
| `stdio_to_kmsg` | | Redirect stdout/stderr to kmsg |
| `enter_namespace <ns> <path>` | `enter_namespace net /proc/1/ns/net` | Enter an existing namespace |
| `gentle_kill` | | Send SIGTERM before SIGKILL on stop |
| `shutdown <behavior>` | `shutdown critical` | Behavior during system shutdown |
| `restart_period <seconds>` | `restart_period 5` | Minimum time between restarts |
| `timeout_period <seconds>` | `timeout_period 10` | Kill service after N seconds |
| `updatable` | | Service can be overridden by APEX |
| `sigstop` | | Send SIGSTOP after fork (for debugger attach) |

The full keyword map in `ServiceParser::GetParserMap()`
(`system/core/init/service_parser.cpp`) registers additional options not shown
above. They are `console`, `ioprio`, `keycodes`, `memcg.limit_in_bytes`,
`memcg.limit_percent`, `memcg.limit_property`, `memcg.soft_limit_in_bytes`,
`memcg.swappiness`, `override`, `reboot_on_failure`, `rlimit`, `setenv`, and
`shared_kallsyms`.

### 4.6.5 Service Classes

Services are grouped into classes, allowing init to start or stop groups of services
at once. The standard classes are:

| Class | Purpose | Started by |
|---|---|---|
| `core` | Core services needed before zygote | `on boot` / `class_start core` |
| `main` | Main services | `on nonencrypted` / `class_start main` |
| `late_start` | Services that start after boot | `on nonencrypted` / `class_start late_start` |
| `hal` | Hardware abstraction layer services | `on boot` / `class_start hal` |
| `early_hal` | HAL services needed early (e.g. before FBE unlock) | `on late-fs` / `class_start early_hal` |

(Zygote is in `class main`, but `class_start main` does not normally *start* it.
`on zygote-start` fires earlier and already started it explicitly with
`start zygote` / `start zygote_secondary`. So the later `class_start main` is a
no-op for it.)

When `class_start main` is executed, all services with `class main` that are not
`disabled` will be started. Similarly, `class_stop main` stops all services in that
class.

### 4.6.6 Ueventd: Device Node Management

As mentioned in section 4.3.1, when init is invoked with the name `ueventd`, it
becomes the device node manager. Ueventd listens for kernel uevents and creates
device nodes in `/dev/` with appropriate permissions.

Ueventd's configuration is in `ueventd.rc` files. These define ownership and
permissions for device nodes:

```
# system/core/rootdir/ueventd.rc, selected rules
/dev/null                 0666   root       root
/dev/zero                 0666   root       root
/dev/full                 0666   root       root
/dev/random               0666   root       root
/dev/urandom              0666   root       root
/dev/ashmem*              0666   root       root
/dev/binder               0666   root       root
/dev/hwbinder             0666   root       root
/dev/vndbinder            0666   root       root
/dev/udmabuf              0444   root       root
```

In Android 17 QPR2, `system/core/rootdir/ueventd.rc` (line 67) tightens
`/dev/udmabuf` to read-only (`0444`), dropping write permissions to match
`/dev/dma_heap/*` (lines 59-61).

Android 17 QPR2 also adds the `priority_subsystems` coldboot directive.
`ParsePrioritySubsystemsLine()` (`system/core/init/ueventd_parser.cpp:168-182`)
parses the directive, and `ColdBoot::RegenerateUevents()`
(`system/core/init/coldboot.cpp:47-73`) partitions matching subsystem uevents
to the front of `uevent_queue_`. `system/core/rootdir/ueventd.rc` (line 33)
configures `priority_subsystems drm` so display nodes appear earlier during
coldboot. This feature is guarded by `com.android.init.flags.ueventd_priority_subsystems`
(`system/core/init/init.aconfig:12-18`, fixed read-only; enabled in
`trunk_staging`, off by default in `cp4a`).

A separate Rust library, `system/libueventd-rs/`, provides safe abstractions for
enumerating and watching devices via kernel uevents (netlink), sysfs, and `/dev`.
It has an inotify- and netlink-backed event stream: inotify watches `/dev` device
nodes, while the kernel-uevent and net-interface paths use netlink/rtnetlink. In
Android 17 QPR2, `Watcher` also signals initial scan completion and fixes `Remove`
event handling. It is a general-purpose device library used by auxiliary services
such as `frameworks/native/services/serialservice/` and
`frameworks/native/services/usbauthservice/`. It is not (yet) wired into init and
does not create `/dev` nodes. The C++ `ueventd` (`system/core/init/ueventd.cpp`,
`devices.cpp`) remains the live device-node manager.

### 4.6.7 init.rc Processing Order

Understanding the processing order of init.rc files is critical for debugging boot
issues. The complete order is:

1. `/system/etc/init/hw/init.rc` is parsed first
2. At the end of that file's parse, its `import` statements are processed
   recursively. `ImportParser::EndFile()` in `system/core/init/import_parser.cpp`
   fires at each file's EOF, so an imported file's own imports resolve the same way.
3. Files in `/system/etc/init/` are parsed (alphabetical order)
4. Files in `/system_ext/etc/init/` are parsed
5. Files in `/vendor/etc/init/` are parsed
6. Files in `/odm/etc/init/` are parsed
7. Files in `/product/etc/init/` are parsed

The only genuinely deferred work is `late_import_paths`. These are directories that
could not be read at first parse (e.g. `/vendor/etc/init` before its partition is
mounted). They are recorded and parsed again later during `mount_all`.

Within each directory, `.rc` files are processed in alphabetical order. This means
that naming your rc file with a numeric prefix (e.g., `01-myservice.rc`) can
influence processing order, though relying on this is discouraged.

---

## 4.7 Deep Dive: Property Service Internals

The property service is one of the most heavily used IPC mechanisms during boot. This
section examines its implementation in detail.

### 4.7.1 Property Storage

Android properties are stored in shared memory regions mapped at
`/dev/__properties__/`. The property area is organized as a trie (prefix tree) for
efficient lookup. Each property area file is memory-mapped into every process that
reads properties, making reads extremely fast (no IPC needed).

The property storage is initialized in `PropertyInit()`, which is called from
`SecondStageMain()` in `init.cpp` (line 1143). The property info area
(`/dev/__properties__/property_info`) describes the trie structure and is parsed by
`property_info_area` (defined in `property_service.cpp` line 116):

```cpp
// system/core/init/property_service.cpp, line 116
[[clang::no_destroy]] static PropertyInfoAreaFile property_info_area;
```

### 4.7.2 Property Set Flow

When a process calls `SystemProperties.set()` (Java) or `__system_property_set()`
(native), the request flows through a UNIX domain socket. The socket leads to the
property service thread, which runs inside the init process. The flow is:

```mermaid
sequenceDiagram
    participant App as App Process
    participant PS as Property Service (init thread)
    participant SE as SELinux
    participant SM as Shared Memory (/dev/__properties__)
    participant ML as Init Main Loop

    App->>PS: Connect to /dev/socket/property_service<br/>Send: name + value
    PS->>SE: selinux_check_access()<br/>Can this process set this property?
    alt Permission Denied
        SE-->>PS: Denied
        PS-->>App: PROP_ERROR_PERMISSION_DENIED
    else Permission Granted
        SE-->>PS: OK
        PS->>PS: Validate property name and value
        alt Control Property (ctl.*)
            PS->>ML: QueueControlMessage()
            PS->>ML: WakeMainInitThread()
        else Regular Property
            PS->>SM: __system_property_update() or<br/>__system_property_add()
            PS->>ML: NotifyPropertyChange()
            alt Persistent Property
                PS->>PS: WritePersistentProperty()
            end
        end
        PS-->>App: PROP_SUCCESS
    end
```

### 4.7.3 SELinux Property Access Control

Every property set operation is checked against SELinux policy. The
`CheckMacPerms()` function (lines 162-176 of `property_service.cpp`) performs this
check:

```cpp
// system/core/init/property_service.cpp, lines 162-176
static bool CheckMacPerms(const std::string& name, const char* target_context,
                          const char* source_context, const ucred& cr) {
    if (!target_context || !source_context) {
        return false;
    }

    PropertyAuditData audit_data;
    audit_data.name = name.c_str();
    audit_data.cr = &cr;

    auto lock = std::lock_guard{selinux_check_access_lock};
    return selinux_check_access(source_context, target_context,
                                "property_service", "set",
                                &audit_data) == 0;
}
```

The property info area maps property names to SELinux contexts. For example,
`ro.build.*` properties might map to `build_prop`, while `persist.sys.*` might map
to `system_prop`. Each context has separate SELinux rules controlling which domains
can read or write properties with that context.

The audit callback (lines 123-134) provides detailed logging for SELinux denials:

```cpp
// system/core/init/property_service.cpp, lines 123-134
static int PropertyAuditCallback(void* data, security_class_t /*cls*/,
                                  char* buf, size_t len) {
    auto* d = reinterpret_cast<PropertyAuditData*>(data);

    if (!d || !d->name || !d->cr) {
        LOG(ERROR) << "AuditCallback invoked with null data arguments!";
        return 0;
    }

    snprintf(buf, len, "property=%s pid=%d uid=%d gid=%d",
             d->name, d->cr->pid, d->cr->uid, d->cr->gid);
    return 0;
}
```

### 4.7.4 The Property Service Thread

The property service runs in its own thread, separate from init's main loop. This
design is important. Property set requests can arrive at any time from any process,
and handling them in the main loop would delay action execution. The
`SocketConnection` class (starting at line 223) handles the wire protocol for
property requests:

```cpp
// system/core/init/property_service.cpp, lines 223-226
class SocketConnection {
  public:
    SocketConnection() = default;
    SocketConnection(int socket, const ucred& cred) : socket_(socket), cred_(cred) {}
```

Each connection receives the caller's credentials (`ucred`) through the UNIX socket,
which provides the PID, UID, and GID of the calling process. These credentials,
combined with the SELinux context, determine whether the property set is allowed.

### 4.7.5 Persistent Properties

Properties with the `persist.` prefix are stored persistently on disk under
`/data/property/`. They survive reboots. The write is handled asynchronously to
avoid blocking property set calls on disk I/O:

```cpp
// system/core/init/property_service.cpp, lines 416-425
bool need_persist = StartsWith(name, "persist.") || StartsWith(name, "next_boot.");
if (socket && persistent_properties_loaded && need_persist) {
    if (persist_write_thread) {
        persist_write_thread->Write(name, value, std::move(*socket));
        return {};
    }
    WritePersistentProperty(name, value);
}
```

Properties with the `next_boot.` prefix are also persisted, but they are applied
on the next boot rather than immediately.

### 4.7.6 Property Change Notification

When a property changes, all interested parties are notified. The
`NotifyPropertyChange()` function (lines 178-185) bridges the property service thread
and init's main loop:

```cpp
// system/core/init/property_service.cpp, lines 178-185
void NotifyPropertyChange(const std::string& name, const std::string& value) {
    auto lock = std::lock_guard{accept_messages_lock};
    if (accept_messages) {
        PropertyChanged(name, value);
    }
}
```

This calls `PropertyChanged()` in `init.cpp`, which queues property triggers and
wakes the main thread. The wake-up mechanism uses an eventfd, as shown in
`InstallInitNotifier()` (`init.cpp` lines 150-164):

```cpp
// system/core/init/init.cpp, lines 150-164
static void InstallInitNotifier(Epoll* epoll) {
    wake_main_thread_fd = eventfd(0, EFD_CLOEXEC);
    if (wake_main_thread_fd == -1) {
        PLOG(FATAL) << "Failed to create eventfd for waking init";
    }
    auto clear_eventfd = [] {
        uint64_t counter;
        TEMP_FAILURE_RETRY(read(wake_main_thread_fd, &counter, sizeof(counter)));
    };

    if (auto result = epoll->RegisterHandler(wake_main_thread_fd, clear_eventfd);
        !result.has_value()) {
        LOG(FATAL) << result.error();
    }
}
```

### 4.7.7 Kernel Boot Property Mapping

During `PropertyInit()`, `ExportKernelBootProps()`
(`system/core/init/property_service.cpp:1340-1365`) copies selected `ro.boot.*`
properties (imported from the kernel command line, bootconfig, and device tree)
into standard `ro.*` system properties:

```cpp
// system/core/init/property_service.cpp, lines 1347-1360
        { "ro.boot.serialno",   "ro.serialno",   UNSET, },
        { "ro.boot.mode",       "ro.bootmode",   "unknown", },
        { "ro.boot.baseband",   "ro.baseband",   "unknown", },
        { "ro.boot.bootloader", "ro.bootloader", "unknown", },
        { "ro.boot.hardware",   "ro.hardware",   "unknown", },
        { "ro.boot.revision",   "ro.revision",   "0", },
        { "ro.boot.product.model", "ro.product.model", UNSET, },
        { "ro.boot.product.name", "ro.product.name", UNSET, },
#ifdef OVERRIDE_FORCE_NORMAL_BOOT
        { "ro.boot.force_normal_boot", "ro.force_normal_boot", "0",},
#endif
```

Android 17 QPR2 adds two mappings here. Lines 1354-1355 map
`ro.boot.product.model` and `ro.boot.product.name` to `ro.product.model` and
`ro.product.name`, allowing bootloaders to inject product identity dynamically
via bootconfig. Lines 1356-1358 map `ro.boot.force_normal_boot` to
`ro.force_normal_boot` when `OVERRIDE_FORCE_NORMAL_BOOT` is defined for
`ota_recovery` init builds.

---

## 4.8 Deep Dive: system_server Service Categories

The system_server starts well over 100 services. Understanding the categories and
key services is essential for platform developers.

### 4.8.1 startOtherServices: The Bulk of the Framework

The `startOtherServices()` method in `SystemServer.java` (starting at line 1562) is
the longest method in the class. It starts the "grab bag" of services that constitute
the Android framework. Here is a detailed breakdown of the key services started in
this method:

**Input and Display Services (lines ~1707-1765):**

```java
// frameworks/base/services/java/com/android/server/SystemServer.java
t.traceBegin("StartInputManagerService");
inputManager = mSystemServiceManager.startService(
        InputManagerService.Lifecycle.class).getService();
t.traceEnd();

t.traceBegin("StartWindowManagerService");
mSystemServiceManager.startBootPhase(t, SystemService.PHASE_WAIT_FOR_SENSOR_SERVICE);
wm = WindowManagerService.main(context, inputManager, !mFirstBoot,
        new PhoneWindowManager(), mActivityManagerService.mActivityTaskManager);
ServiceManager.addService(Context.WINDOW_SERVICE, wm, /* allowIsolated= */ false,
        DUMP_FLAG_PRIORITY_CRITICAL | DUMP_FLAG_PRIORITY_HIGH | DUMP_FLAG_PROTO);
t.traceEnd();
```

Note the `PHASE_WAIT_FOR_SENSOR_SERVICE` boot phase gate -- WindowManagerService
needs the sensor service (for rotation detection) before it can fully initialize.

**Storage and Content Services:**

```java
t.traceBegin("StartStorageManagerService");
mSystemServiceManager.startService(StorageManagerService.Lifecycle.class);
storageManager = IStorageManager.Stub.asInterface(
        ServiceManager.getService("mount"));
t.traceEnd();
```

StorageManagerService must start before NotificationManagerService because
notifications about USB connections and storage events depend on it.

**Connectivity Services:**

The networking stack is particularly complex, with multiple interdependent services:

```java
t.traceBegin("StartBluetoothService");
mSystemServiceManager.startServiceFromJar(BLUETOOTH_SERVICE_CLASS,
    BLUETOOTH_APEX_SERVICE_JAR_PATH);
t.traceEnd();

t.traceBegin("IpConnectivityMetrics");
mSystemServiceManager.startService(IpConnectivityMetrics.class);
t.traceEnd();
```

Bluetooth is loaded from an APEX jar (`/apex/com.android.bt/javalib/service-bluetooth.jar`),
demonstrating how modular system services have become.

### 4.8.2 APEX-Delivered Services

Modern Android delivers many system services through APEX packages. Most of them
are started explicitly from `startOtherServices()` with
`mSystemServiceManager.startServiceFromJar(<class>, <apex jar path>)`, which loads
the service class from a JAR inside the APEX mount:

| APEX Module | Service Class | Purpose |
|---|---|---|
| `com.android.os.statsd` | `StatsCompanion` | Statistics collection |
| `com.android.scheduling` | `RebootReadinessManagerService` | Safe reboot scheduling |
| `com.android.wifi` | `WifiService`, `WifiScanningService` | WiFi management |
| `com.android.tethering` | `ConnectivityServiceInitializer` | Network connectivity |
| `com.android.uwb` | `UwbService` | Ultra-wideband |
| `com.android.bt` | `BluetoothService` | Bluetooth |
| `com.android.devicelock` | `DeviceLockService` | Device lock/unlock |
| `com.android.profiling` | `ProfilingService` | System profiling |

These services are loaded from JAR files inside their respective APEX mounts under
`/apex/`. For example:

```java
// frameworks/base/services/java/com/android/server/SystemServer.java
private static final String WIFI_APEX_SERVICE_JAR_PATH =
        "/apex/com.android.wifi/javalib/service-wifi.jar";
private static final String WIFI_SERVICE_CLASS =
        "com.android.server.wifi.WifiService";
```

The separate `startApexServices()` method runs last. No other service may
start after it. It covers only services that an APEX declares via an
`<apex-system-service>` tag in its manifest. It discovers them through
`ApexManager.getInstance().getApexSystemServices()` and starts each one -- from
its declared JAR path when one is given. In the current tree only a couple of
modules use this mechanism, such as `com.android.scheduling`
(`RebootReadinessManagerService`) and `com.android.virt`
(`VirtualizationSystemService`).

### 4.8.3 Safe Mode Detection

Before starting the bulk of other services, WindowManagerService checks for safe
mode (line 1925):

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, line 1925
final boolean safeMode = wm.detectSafeMode();
if (safeMode) {
    Settings.Global.putInt(context.getContentResolver(),
            Settings.Global.AIRPLANE_MODE_ON, 1);
}
```

Safe mode is triggered when the user holds certain buttons during boot. In safe
mode, third-party apps are disabled, and airplane mode is automatically enabled.

### 4.8.4 Service Start Timing Constraints

The system_server uses a `SystemServerInitThreadPool` to parallelize initialization
where possible. For example, the secondary Zygote preload and HIDL service
initialization run in background threads:

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 1807-1812
SystemServerInitThreadPool.submit(() -> {
    TimingsTraceAndSlog traceLog = TimingsTraceAndSlog.newAsyncLog();
    traceLog.traceBegin(START_HIDL_SERVICES);
    startHidlServices();
    traceLog.traceEnd();
}, START_HIDL_SERVICES);
```

However, parallelization is constrained by the Watchdog: if a thread holds a lock
for too long, the Watchdog will kill system_server. The Watchdog is started very
early among the bootstrap services to ensure it can detect deadlocks from the
earliest possible point.

### 4.8.5 The Final Handoff

When all services are started and boot phases are complete, system_server enters its
main Looper (line 1096):

```java
// frameworks/base/services/java/com/android/server/SystemServer.java, lines 1095-1097
// Loop forever.
Looper.loop();
throw new RuntimeException("Main thread loop unexpectedly exited");
```

The `Looper.loop()` call never returns under normal operation. The main thread
processes messages from various system services, including ActivityManagerService's
handler messages, WindowManagerService display updates, and more. If the main loop
exits, the RuntimeException causes system_server to crash. This triggers Zygote
to restart, which triggers init to restart Zygote. The entire Java framework
reboots.

---

## 4.9 Boot Time Measurement and Optimization

Understanding boot performance is essential for platform developers. Android provides
built-in tools for measuring and optimizing boot time.

### 4.9.1 Boot Time Properties

Init records timing information in system properties:

| Property | Description |
|---|---|
| `ro.boottime.init` | Timestamp when first-stage init started |
| `ro.boottime.init.first_stage` | Duration of first-stage init |
| `ro.boottime.init.selinux` | Duration of SELinux setup |
| `ro.boottime.init.modules` | Duration of kernel module loading |
| `ro.boottime.init.cold_boot_wait` | Time init waited for ueventd |

The first four are set in `RecordStageBoottimes()` (`init.cpp` lines 905-932).
`ro.boottime.init.cold_boot_wait` is set separately in
`PropWaiterState::CheckAndResetWait()` (`init.cpp` line 203). This happens when the
cold-boot-done property arrives from ueventd:

```cpp
// system/core/init/init.cpp, lines 905-932
static void RecordStageBoottimes(const boot_clock::time_point& second_stage_start_time) {
    int64_t first_stage_start_time_ns = -1;
    if (auto first_stage_start_time_str = getenv(kEnvFirstStageStartedAt);
        first_stage_start_time_str) {
        SetProperty("ro.boottime.init", first_stage_start_time_str);
        android::base::ParseInt(first_stage_start_time_str, &first_stage_start_time_ns);
    }
    // ...
    SetProperty("ro.boottime.init.first_stage",
                std::to_string(selinux_start_time_ns - first_stage_start_time_ns));
    SetProperty("ro.boottime.init.selinux",
                std::to_string(second_stage_start_time.time_since_epoch().count() -
                               selinux_start_time_ns));
    if (auto init_module_time_str = getenv(kEnvInitModuleDurationMs);
        init_module_time_str) {
        SetProperty("ro.boottime.init.modules", init_module_time_str);
        unsetenv(kEnvInitModuleDurationMs);
    }
}
```

### 4.9.2 Bootchart

Android supports bootchart, a tool that records CPU, disk I/O, and process activity
during boot. On Android 17, bootchart starts in two places. To capture from the very
beginning of second-stage init, the `on early-init` block starts it on a tmpfs
directory:

```
# system/core/rootdir/init.rc, lines 16-18
# Allow bootchart to capture from the beginning of second-stage init.
mkdir /dev/bootchart 0755 root root
bootchart start
```

It is restarted later from `on post-fs-data`, once `/data` is mounted, so the trace
can be persisted across the reboot:

```
# system/core/rootdir/init.rc, lines 645-646
mkdir /data/bootchart 0755 shell shell encryption=Require
bootchart start
```

Android 17 also added early bootcharting. It can be enabled directly from the kernel
command line / bootconfig (`ro.boot.bootchart.enabled`), so the chart can begin even
before the `bootchart start` command runs. `on early-init && property:ro.boot.bootchart.enabled=""`
(`init.rc` line 109) removes the directory when the feature is off.

To capture a bootchart:

```bash
# Enable bootchart (requires userdebug/eng build)
adb shell touch /data/bootchart/enabled

# Reboot the device
adb reboot

# After boot, pull the data
adb shell tar -czf /data/local/tmp/bootchart.tgz /data/bootchart/
adb pull /data/local/tmp/bootchart.tgz
```

### 4.9.3 systrace/Perfetto Boot Tracing

Android's tracing infrastructure (Perfetto) can capture boot traces. system_server
uses `TimingsTraceAndSlog` throughout its initialization to record precise timing
for each service start:

```java
// Example from SystemServer.java
t.traceBegin("StartActivityManager");
// ... start AMS ...
t.traceEnd();
```

These traces can be captured with:

```bash
# Capture a boot trace
adb shell atrace --async_start -b 32768 -c am wm dalvik
adb reboot
# After boot:
adb shell atrace --async_dump -o /data/local/tmp/boot_trace
adb pull /data/local/tmp/boot_trace
```

### 4.9.4 Boot Monitor

For debuggable builds, init supports a boot timeout monitor that triggers a kernel
panic if boot does not complete within a specified time. In Android 17 QPR2,
`InstallSecondStageBootDebugHook()` (`init.cpp` lines 1073-1081, called at line
1178) gates startup on `ro.debuggable` and `GetBootMode() == BootMode::NORMAL_MODE`.
`StartSecondStageBootMonitor()` (lines 1059-1071) reads `ro.board.boot_timeout`
first and lets `ro.boot.boot_timeout` take precedence. It then spawns a detached
thread running `SecondStageBootMonitor()` (lines 1036-1055):

```cpp
// system/core/init/init.cpp, lines 1036-1081
static void SecondStageBootMonitor(int timeout_sec) {
    auto cur_time = boot_clock::now().time_since_epoch();
    int cur_sec = std::chrono::duration_cast<std::chrono::seconds>(cur_time).count();
    int extra_sec = timeout_sec <= cur_sec ? 0 : timeout_sec - cur_sec;
    auto boot_timeout = std::chrono::seconds(extra_sec);

    LOG(INFO) << "Started BootMonitorThread, expiring in " << timeout_sec
              << " seconds from boot-up";

    if (!WaitForProperty("sys.boot_completed", "1", boot_timeout)) {
        LOG(ERROR) << "BootMonitorThread: boot didn't complete in " << timeout_sec
                   << " seconds. Trigger a panic!";
        std::this_thread::sleep_for(200ms);
        // trigger a kernel panic
        WriteStringToFile("c", PROC_SYSRQ);
    }
}

static void StartSecondStageBootMonitor() {
    int timeout_sec = GetIntProperty("ro.board.boot_timeout", 0);
    timeout_sec = GetIntProperty("ro.boot.boot_timeout", timeout_sec);
    if (timeout_sec <= 0)
        return;

    std::thread monitor_thread(&SecondStageBootMonitor, timeout_sec);
    monitor_thread.detach();
}

static void InstallSecondStageBootDebugHook() {
    if (!GetBoolProperty("ro.debuggable", false))
        return;
    if (GetBootMode() != BootMode::NORMAL_MODE)
        return;
    StartSecondStageBootMonitor();
}
```

Checking `GetBootMode() != BootMode::NORMAL_MODE` skips both recovery and charger
modes, where `sys.boot_completed` is never set.

This safety net is invaluable during development. If a code change causes an
infinite boot loop, the device will eventually panic. What happens after the
sysrq-triggered kernel panic is up to the kernel and bootloader configuration (for
example, a ramdump capture or a reboot). This gives the developer a chance to flash a
fixed image. (`REBOOT_BOOTLOADER_ON_PANIC` is a separate mechanism: it installs
signal handlers so that when *init itself* crashes, `InitFatalReboot()` reboots the
device into the bootloader.)

### 4.9.5 Common Boot Optimization Techniques

1. **Parallel kernel module loading**: Set `androidboot.load_modules_parallel` in
   bootconfig to enable parallel module loading during first-stage init. On Android 17
   this accepts `true` (NORMAL), `performance`, or `conservative` to tune how
   aggressively `libmodprobe` walks the dependency graph in parallel

2. **Lazy Zygote preloading**: The secondary (32-bit) Zygote uses
   `--enable-lazy-preload` to defer class preloading until first use

3. **SystemServerInitThreadPool**: system_server parallelizes service initialization
   using a thread pool for independent services

4. **Mount-before-data APEX activation**: When `CanMountApexBeforeData()`
   (`system/core/init/apex_init_util.cpp:163-192`) returns true, apexd activates
   APEXes before `/data` is mounted. To avoid apexd stalling on the
   `/dev/block/by-name/userdata` symlink, first-stage init pre-initializes the
   `userdata` block device. In Android 17 QPR2, `com.android.apex.flags.mount_before_data`
   was removed, so `FirstStageMountAndroid::GetExtraBlockDevices()`
   (`system/core/init/first_stage_mount_android.cpp:116-123`) now inserts
   `"userdata"` unconditionally whenever `data_on_userdata_` is true:

    ```cpp
    // system/core/init/first_stage_mount_android.cpp, lines 116-123
    void FirstStageMountAndroid::GetExtraBlockDevices(std::set<std::string>* devices) {
        // Even before /data is mounted, apexd needs to access the block device backing /data.
        // Let's initialize "userdata" so that apexd can avoid waiting for the symlink
        // (/dev/block/by-name/userdata).
        if (data_on_userdata_) {
            devices->insert("userdata");
        }
    }
    ```

    `CanMountApexBeforeData()` checks `apexd.config.use_fiemap` and confirms the
    device is not running a GSI. On first boot, it requires
    `apexd.config.compressed_apex` to be `false` (line 188); on later boots, it
    checks for `/metadata/apex/config/mount_before_data`. When true,
    `NeedsTwoMountNamespaces()` (`system/core/init/mount_namespace.cpp:84-100`)
    keeps a single mount namespace.

5. **Parallel `early-init` and prioritized coldboot**: Android 17 QPR2 lets
   `early-init` launch background services and synchronize on them in
   `on post-early-init` (`system/core/init/init.cpp:1275`). Ueventd also adds
   `priority_subsystems` (`system/core/rootdir/ueventd.rc:33`) to bring up
   display (`drm`) nodes earlier during coldboot when
   `com.android.init.flags.ueventd_priority_subsystems` is enabled.

6. **Bootchart analysis**: Use bootchart to identify the longest-running boot steps
   and optimize them

### 4.9.6 `bootstat`: Boot Stage Timestamps, Reason Normalization, and Metrics

While `init` records stage timings into volatile `ro.boottime.*` properties,
`bootstat` (`system/core/bootstat/`) persists boot events, normalizes the boot
reason, and reports boot telemetry to `statsd`.

#### Init Triggers and `/data/misc/bootstat/` Storage

`bootstat.rc` (`system/core/bootstat/bootstat.rc:6-73`) wires `bootstat` into
four init milestones:

1. **Mirror bootloader reason (`on post-fs`)**: Copies `ro.boot.bootreason` to
   `sys.boot.reason`.
2. **Prepare persistent store (`on post-fs-data`)**: Creates
   `/data/misc/bootstat` (`0700 system log`) and fixes ownership on legacy files.
3. **Normalize boot reason (`on property:ro.persistent_properties.ready=true`)**:
   Sets `sys.bootstat.first_boot_completed` to `0` and runs
   `/system/bin/bootstat --set_system_boot_reason` once per hard reboot.
4. **Record completion metrics (`on property:sys.boot_completed=1`)**: When
   `sys.bootstat.first_boot_completed` is `0`, launches
   `bootstat --record_boot_complete --record_boot_reason --record_time_since_factory_reset -l`
   and flips the guard property to `1` so userspace reboots do not double-count.

On debuggable builds, `bootstat-debug.rc:6-7` mirrors
`persist.test.boot.reason` into `ro.boot.bootreason` for testing. Inside `boot_event_record_store.cpp:36-75`, `BootEventRecordStore` creates an
empty file per event under `/data/misc/bootstat/`. It encodes the integer value
or timestamp in `st_mtime` via `utime()` to avoid small-file I/O overhead.

#### Boot Stage Timestamps and Metrics (`bootstat.cpp`)

`RecordBootComplete()` (`system/core/bootstat/bootstat.cpp:1393-1450`) collects
uptime from `GetUptime()` and picks `boot_complete`, `ota_boot_complete`, or
`factory_reset_boot_complete` by comparing `ro.build.date.utc` against the stored
`build_date`. `RecordInitBootTimeProp()` (`lines 1236-1253`) converts
`ro.boottime.init` and `ro.boottime.event.*` nanosecond timestamps (`early-init`
through `boot`) to milliseconds and saves each stage alongside `first_stage`,
`selinux`, and `cold_boot_wait`.

`RecordBootloaderTimings()` (`lines 1303-1310`) parses `ro.boot.boottime` stage
durations into `boottime.bootloader.*` records. `GetAbsoluteBootTime()` adds
bootloader time (excluding `splash` and `SW` UI wait) to kernel uptime. Finally,
`LogBootInfoToStatsd()` (`lines 1330-1345`) writes `BOOT_SEQUENCE_REPORTED`, and
`LogBootEvents()` (`lines 185-210`) maps stored records via
`kBootEventToAtomInfo` (`lines 68-181`) to `statsd` boot-time atoms.

#### Boot Reason Normalization (`sys.boot.reason`)

Bootloaders report inconsistent strings in `ro.boot.bootreason`.
`SetSystemBootReason()` (`bootstat.cpp:1347-1376`) invokes
`BootReasonStrToReason()` (`lines 1018-1204`) to normalize them against
`knownReasons` (`watchdog`, `kernel_panic`, `recovery`, `bootloader`, `cold`,
`hard`, `warm`, `shutdown`, `reboot`) and vendor alias rules. If the reason
remains blunt, `bootstat` inspects pstore console logs (`readPstoreConsole()`)
for panic or shutdown markers and checks `last_reboot_reason_file`.
`BootReasonAddToHistory()` (`lines 964-1015`) then writes the canonical value to
`sys.boot.reason` and shifts timestamped history into
`persist.sys.boot.reason.history`.

---

## 4.10 Debugging Boot Issues

### 4.10.1 Accessing Boot Logs

If the device is not booting, use these methods to access boot logs:

**Kernel log (dmesg)**:
```bash
adb shell dmesg > dmesg.log
```

**Last boot log (if device booted at least once)**:
```bash
adb shell cat /sys/fs/pstore/console-ramoops-0
```

**Init log**:
```bash
adb shell logcat -b all -d | grep "init: "
```

**Service status**:
```bash
adb shell getprop | grep "init.svc."
```

### 4.10.2 Common Boot Failures

**"Failed to mount required partitions early"**

This occurs in first-stage init when `DoFirstStageMount()` fails. Common causes:

- Corrupted fstab
- dm-verity failure (corrupted system image)
- Missing block device (storage driver not loaded)

**"SELinux: Could not load policy"**

SELinux policy failed to load during the selinux_setup phase. Common causes:

- Mismatched system/vendor SELinux policy versions
- Corrupted precompiled_sepolicy
- Missing policy files

**"Zygote: Unable to determine ABI list"**

The `ro.product.cpu.abilist64` (or `ro.product.cpu.abilist32`, depending on the
`app_process` bitness) property is not set -- the fatal message actually comes from
`app_process` (`frameworks/base/cmds/app_process/app_main.cpp`), not from zygote
proper. This typically indicates a problem with property loading or a missing
`build.prop` file.

**Service crashes in a loop**

If a service with the `critical` flag crashes repeatedly, init will reboot the
device. Check logcat for crash traces and use `adb shell getprop init.svc.<name>`
to monitor service state.

### 4.10.3 First-Stage Console

For debugging first-stage init failures, you can enable a console. Add
`androidboot.first_stage_console=1` to the kernel command line or bootconfig. This
drops into a shell before first-stage mount. The shell lets you inspect the early boot
environment.

The console support is in `first_stage_init.cpp` (lines 447-497):

```cpp
// system/core/init/first_stage_init.cpp, line 447
auto want_console = ALLOW_FIRST_STAGE_CONSOLE ?
    FirstStageConsole(cmdline, bootconfig) : 0;
```

### 4.10.4 Using adb to Debug init.rc

Check which triggers have fired and which services are running:

```bash
# List all services and their states
adb shell getprop | grep init.svc

# Check if a specific trigger has fired (via property)
adb shell getprop sys.boot_completed

# Follow init's own log messages in the kernel log
adb shell dmesg | grep init:

# After logd is up, init messages also appear in logcat
adb logcat -s init
```

Note that init has no signal-triggered state dump. It installs handlers only for
SIGCHLD (and SIGTERM in containers), so sending SIGQUIT to PID 1 is a no-op. The
observable service state lives entirely in the `init.svc.<name>` properties and
in init's log lines.

---

## 4.11 Deep Dive: Signal Handling in init

Since init is PID 1, it has unique responsibilities with respect to signal handling.
If PID 1 exits, the kernel panics. Therefore, init must be extremely careful about
how it handles signals.

### 4.11.1 SIGCHLD: Child Process Death

When any child process dies, init receives SIGCHLD. This is how init knows to
restart services. The signal handling setup is in `InstallSignalFdHandler()`
(`init.cpp` lines 820-844):

```cpp
// system/core/init/init.cpp, lines 820-844
static void InstallSignalFdHandler(Epoll* epoll) {
    // Applying SA_NOCLDSTOP to a defaulted SIGCHLD handler prevents the
    // signalfd from receiving SIGCHLD when a child process stops or
    // continues (b/77867680#comment9).
    const struct sigaction act {
        .sa_flags = SA_NOCLDSTOP, .sa_handler = SIG_DFL
    };
    sigaction(SIGCHLD, &act, nullptr);

    // Register a handler to unblock signals in the child processes.
    const int result = pthread_atfork(nullptr, nullptr, &UnblockSignals);
    if (result != 0) {
        LOG(FATAL) << "Failed to register a fork handler: " << strerror(result);
    }

    Result<void> cs_result = RegisterSignalFd(epoll, SIGCHLD, Service::GetSigchldFd());
    if (!cs_result.ok()) {
        PLOG(FATAL) << cs_result.error();
    }

    if (!IsRebootCapable()) {
        Result<int> cs_result = CreateAndRegisterSignalFd(epoll, SIGTERM);
        if (!cs_result.ok()) {
            PLOG(FATAL) << cs_result.error();
        }
        sigterm_fd = cs_result.value();
    }
}
```

Key design decisions:

1. **SA_NOCLDSTOP**: Only receive SIGCHLD when children terminate, not when they
   stop/continue. This prevents spurious wake-ups when processes are debugged with
   SIGSTOP.

2. **pthread_atfork**: Registers `UnblockSignals()` as a post-fork handler. This
   ensures that child processes created by `fork()` from init have normal signal
   handling, rather than inheriting init's blocked signal mask.

3. **signalfd**: Traditional signal handlers are inherently racy, so init uses
   `signalfd` instead. It converts signals into file descriptor events.
   Init can multiplex these events with `epoll()`. This integrates signal handling
   cleanly into init's event loop.

### 4.11.2 SIGTERM: Container Shutdown

When init lacks the `CAP_SYS_BOOT` capability, the SIGTERM signalfd is registered.
This is the case when `IsRebootCapable()` returns false, as in containerized Android.
SIGTERM is then used to request graceful shutdown. From lines 753-761:

```cpp
// system/core/init/init.cpp, lines 753-761
static void HandleSigtermSignal(const signalfd_siginfo& siginfo) {
    if (siginfo.ssi_pid != 0) {
        // Drop any userspace SIGTERM requests.
        LOG(DEBUG) << "Ignoring SIGTERM from pid " << siginfo.ssi_pid;
        return;
    }

    HandlePowerctlMessage("shutdown,container");
}
```

Note the security check: only SIGTERM from PID 0 (the kernel) is honored. Any
userspace process sending SIGTERM to init is silently ignored.

### 4.11.3 Signal Handling in Child Processes

When init forks a child (to start a service), the child must unblock signals that
init blocked. The `UnblockSignals()` function (lines 785-797) handles this:

```cpp
// system/core/init/init.cpp, lines 785-797
static void UnblockSignals() {
    const struct sigaction act {
        .sa_handler = SIG_DFL
    };
    sigaction(SIGCHLD, &act, nullptr);

    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGCHLD);
    sigaddset(&mask, SIGTERM);

    if (sigprocmask(SIG_UNBLOCK, &mask, nullptr) == -1) {
        PLOG(FATAL) << "failed to unblock signals for PID " << getpid();
    }
}
```

This restores the default SIGCHLD handler and unblocks both SIGCHLD and SIGTERM in
the child process. Without this, services started by init would inherit init's
blocked signal mask and would not be able to detect when their own children exit.

---

## 4.12 Deep Dive: The Shutdown Sequence

The shutdown sequence is the reverse of the boot sequence, and it is just as
carefully orchestrated.

### 4.12.1 Triggering Shutdown

Shutdown is triggered by setting the `sys.powerctl` property:

```bash
# Reboot the device
setprop sys.powerctl reboot

# Shutdown the device
setprop sys.powerctl shutdown

# Reboot to bootloader
setprop sys.powerctl reboot,bootloader

# Reboot to recovery
setprop sys.powerctl reboot,recovery
```

The `PropertyChanged()` function in `init.cpp` (line 380) intercepts `sys.powerctl`
immediately, bypassing the normal event queue:

```cpp
// system/core/init/init.cpp, lines 373-388
void PropertyChanged(const std::string& name, const std::string& value) {
    if (name == "sys.powerctl") {
        trigger_shutdown(value);
    } else if (name == "sys.shutdown.requested") {
        HandleShutdownRequestedMessage(value);
    }
    // ...
}
```

### 4.12.2 The Shutdown State Machine

The `ShutdownState` class (`init.cpp` lines 249-276) manages the shutdown process:

```cpp
// system/core/init/init.cpp, lines 249-276
static class ShutdownState {
  public:
    void TriggerShutdown(const std::string& command) {
        auto lock = std::lock_guard{shutdown_command_lock_};
        shutdown_command_ = command;
        do_shutdown_ = true;
        WakeMainInitThread();
    }

    std::optional<std::string> CheckShutdown() {
        auto lock = std::lock_guard{shutdown_command_lock_};
        if (do_shutdown_ && !IsShuttingDown()) {
            do_shutdown_ = false;
            return shutdown_command_;
        }
        return {};
    }
  private:
    std::mutex shutdown_command_lock_;
    std::string shutdown_command_;
    bool do_shutdown_ = false;
} shutdown_state;
```

The design is thread-safe: `TriggerShutdown()` can be called from the property
service thread, while `CheckShutdown()` is called from the main init thread. The
lock ensures that the shutdown command is safely transferred between threads.

### 4.12.3 Shutdown Process Order

When shutdown is triggered, init executes the following sequence:

```mermaid
flowchart TD
    T["sys.powerctl set"]
    SC["TriggerShutdown()"]
    HPC["HandlePowerctlMessage()"]
    SS["Fire 'shutdown' trigger in init.rc"]
    SK["Send SIGTERM to all services<br/>(except critical ones)"]
    WT["Wait for services to exit<br/>(with timeout)"]
    KL["Send SIGKILL to remaining services"]
    UM["Unmount filesystems"]
    SY["sync() - flush buffers to disk"]
    RB["reboot() system call"]

    T --> SC --> HPC --> SS --> SK --> WT --> KL --> UM --> SY --> RB

    style T fill:#e74c3c,color:#fff
    style RB fill:#2d3436,color:#fff
```

Services marked with `shutdown critical` are the last to be stopped, ensuring that
critical operations (like filesystem writes) can complete before the device powers
off.

---

## 4.13 Advanced Topics

### 4.13.1 Mount Namespaces

Init supports mount namespaces to provide different filesystem views to different
processes. The `SetupMountNamespaces()` function (called from `SecondStageMain()` at
line 1210) creates separate mount namespaces:

```cpp
// system/core/init/init.cpp, lines 1210-1212
if (!SetupMountNamespaces()) {
    PLOG(FATAL) << "SetupMountNamespaces failed";
}
```

Mount namespaces are used for:

- **APEX management**: APEXes are mounted differently in the default namespace vs.
  the bootstrap namespace
- **Vendor isolation**: Vendor processes may have a different view of `/apex` than
  system processes
- **linkerconfig**: Different processes may have different linker configurations based
  on their namespace

### 4.13.2 Subcontext

Init supports "subcontext" execution, where certain init commands run in a separate
process with a different SELinux context. This is used for vendor init scripts that
need to run with vendor-specific SELinux permissions.

From `main.cpp` (lines 66-70):

```cpp
// system/core/init/main.cpp, lines 66-70
if (!strcmp(argv[1], "subcontext")) {
    android::base::InitLogging(argv, &android::base::KernelLogger);
    const BuiltinFunctionMap& function_map = GetBuiltinFunctionMap();
    return SubcontextMain(argc, argv, &function_map);
}
```

The subcontext process communicates with init's main process via a socket,
receiving commands to execute and returning results. This design allows vendor
init scripts to run commands that require vendor SELinux permissions without
granting those permissions to init itself.

### 4.13.3 APEX Init Scripts

APEXes can include their own init.rc scripts. When an APEX is activated, init
parses its scripts and integrates them into the action and service lists. The
`CreateApexConfigParser()` function (init.cpp lines 320-345) creates a parser
specifically for APEX scripts:

```cpp
// system/core/init/init.cpp, lines 320-345
Parser CreateApexConfigParser(ActionManager& action_manager, ServiceList& service_list) {
    Parser parser;
    auto subcontext = GetSubcontext();
    // ... read /apex/apex-info-list.xml and restrict each subcontext to the
    // APEXes that belong to its partition (PartitionMatchesSubcontext) ...
    parser.AddSectionParser("service",
        std::make_unique<ServiceParser>(&service_list, subcontext));
    parser.AddSectionParser("on",
        std::make_unique<ActionParser>(&action_manager, subcontext));
    return parser;
}
```

APEX init scripts can define new services and actions, but they are restricted to
operations that their SELinux policy allows. On Android 17 the parser also reads
`/apex/apex-info-list.xml`. For each subcontext, it narrows the set of APEXes whose
scripts it will accept to those whose partition matches that subcontext.

### 4.13.4 Control Messages: start/stop/restart

Control messages are the mechanism by which system services start and stop init-
managed services at runtime. The control message map is defined in init.cpp
(lines 528-542):

```cpp
// system/core/init/init.cpp, lines 528-542
static const std::map<std::string, ControlMessageFunction, std::less<>>&
    GetControlMessageMap() {
    [[clang::no_destroy]]
    static const std::map<std::string, ControlMessageFunction, std::less<>>
        control_message_functions = {
        {"sigstop_on",   [](auto* service) { service->set_sigstop(true);
                                              return Result<void>{}; }},
        {"sigstop_off",  [](auto* service) { service->set_sigstop(false);
                                              return Result<void>{}; }},
        {"oneshot_on",   [](auto* service) { service->set_oneshot(true);
                                              return Result<void>{}; }},
        {"oneshot_off",  [](auto* service) { service->set_oneshot(false);
                                              return Result<void>{}; }},
        {"start",        DoControlStart},
        {"stop",         DoControlStop},
        {"restart",      DoControlRestart},
    };
    return control_message_functions;
}
```

Beyond the standard start/stop/restart, control messages also support:

- `sigstop_on`/`sigstop_off`: Enable/disable sending SIGSTOP to a service after
  fork, useful for attaching a debugger before the service runs any code
- `oneshot_on`/`oneshot_off`: Dynamically change whether a service restarts after
  exit
- `interface_start`/`interface_stop`/`interface_restart`: Control services by their
  registered interface name rather than their service name

APEX control messages (`apex_load`/`apex_unload`) are handled separately and allow
loading and unloading APEX init scripts at runtime.

### 4.13.5 The Epoll-Based Event Loop Architecture

Init's main loop is built on Linux's `epoll` facility, providing an efficient event
multiplexing mechanism. The architecture deserves detailed examination because it is
the backbone of init's entire operation.

The epoll instance is created in `SecondStageMain()`:

```cpp
// system/core/init/init.cpp, lines 1160-1163
Epoll epoll;
if (auto result = epoll.Open(); !result.has_value()) {
    PLOG(FATAL) << result.error();
}
```

Three types of file descriptors are registered with epoll:

1. **Signal file descriptors**: SIGCHLD (child death) and SIGTERM (shutdown request)
   are converted to file descriptor events via `signalfd()`. This avoids the
   inherent races of traditional signal handlers.

2. **The wake eventfd**: An eventfd, created with `EFD_CLOEXEC` alone, used to wake
   the main loop when property changes or control messages arrive from other
   threads. Its counter semantics are what matter here. Init does not care how
   many times `WakeMainInitThread()` was called, only that the epoll wakes. The
   handler's `read()` is safe because epoll has already reported the
   descriptor readable.

3. **Mount event handler**: Watches for filesystem mount/unmount events and updates
   properties accordingly.

The epoll has a "first callback" mechanism that ensures child reaping always happens
before any other event processing:

```cpp
// system/core/init/init.cpp, line 1168
epoll.SetFirstCallback(ReapAnyOutstandingChildren);
```

This prevents a race condition. In this race, a service monitors another service's
exit (through `init.svc.*` properties) and requests a restart before init has reaped
the zombie process.

The main loop's structure (lines 1306-1357) follows a classic event-driven pattern:

1. Check for pending shutdown
2. Execute one queued action (from init.rc triggers)
3. Handle process restarts and timeouts
4. Calculate the sleep timeout based on pending work
5. Wait on epoll (with timeout)
6. Handle control messages

The single-action-per-iteration design (line 1322, `am.ExecuteOneCommand()`) is
deliberate: it prevents any single burst of actions from starving signal handling or
property processing. If more actions are pending, the next action time is set to
"now", which causes epoll to return immediately.

When there is no pending work, init calls `mallopt(M_PURGE_ALL, 0)` (line 1347) to
release memory back to the kernel. This is a small but important optimization.
During steady-state operation (after boot), init is mostly idle. Releasing its
heap pages reduces memory pressure on the system.

### 4.13.6 The GSI (Generic System Image) Check

Init checks whether the device is running a GSI during second-stage startup
(`init.cpp` lines 1227-1240):

```cpp
// system/core/init/init.cpp, lines 1227-1240
auto is_running = android::gsi::IsGsiRunning() ? "1" : "0";
SetProperty(gsi::kGsiBootedProp, is_running);
auto is_installed = android::gsi::IsGsiInstalled() ? "1" : "0";
SetProperty(gsi::kGsiInstalledProp, is_installed);
if (android::gsi::IsGsiRunning()) {
    std::string dsu_slot;
    if (android::gsi::GetActiveDsu(&dsu_slot)) {
        SetProperty(gsi::kDsuSlotProp, dsu_slot);
    }
    SetProperty(kApexdUseFiemapProp, "false");
}
```

These properties let init.rc scripts and system services adapt behavior when
running on a GSI. A GSI is commonly used for VTS (Vendor Test Suite) testing.

---

## 4.14 Android 17 Boot and Init Changes

Android 17 and Android 17 QPR2 (`android-17.0.0_r2`, SDK `37.2`) rework
multiple layers of the boot stack. Android 17 split Android-specific
first-stage mount logic from Microdroid, added the UBLK OTA snapshot backend,
introduced the ACPI BERT collector, and expanded boot instrumentation. Android
17 QPR2 adds Generic Bootloader (GBL) EFI prebuilts, x86_64 early Intel
microcode loading, and an isolated `ota_recovery_ramdisk` target. It also
extracts standalone `modprobe` and hardens init and `ueventd` during early boot.
This section walks through each change.

### 4.14.1 First-Stage Mount Refactor and Mount-Before-Data

Earlier releases had a single `FirstStageMount` implementation. It mixed
Android-specific concerns (logical "super" partitions, DSU, the Virtual A/B snapuserd
daemon, overlays, dm-verity) with the generic mount logic. Android 17 split this into
a class hierarchy so that the lightweight Microdroid VM environment no longer has to
carry the Android-only code.

The base class `FirstStageMount` lives in `system/core/init/first_stage_mount.h` and
`first_stage_mount.cpp`. It holds the device-independent steps -- reading the fstab,
creating the required block devices, and mounting partitions -- and exposes virtual
hooks that subclasses fill in:

#### First-Stage Mount Class Hierarchy

```mermaid
classDiagram
    class FirstStageMount {
        +Create(cmdline) FirstStageMount
        +DoCreateDevices() bool
        +DoFirstStageMount() bool
        #MountOverlays()
        #UseDsuIfPresent()
        #SaveRamdiskPathToSnapuserd()
        #GetExtraBlockDevices(devices)
    }
    class FirstStageMountAndroid {
        +DoCreateDevices() bool
        #MountOverlays()
        #UseDsuIfPresent()
        #GetExtraBlockDevices(devices)
    }
    FirstStageMount <|-- FirstStageMountAndroid
    note for FirstStageMount "Microdroid build links a different Create() that returns the plain base class"
```

The factory `FirstStageMount::Create()` has two build-mutually-exclusive definitions.
The Android build links `system/core/init/first_stage_mount_android.cpp` (line 47).
It reads the default fstab, decides whether `/data` is backed by the `userdata`
partition, filters the fstab to first-stage entries, and returns a
`FirstStageMountAndroid`. The Microdroid build instead links
`system/core/init/first_stage_mount_microdroid.cpp`, whose `Create()` returns a plain
base `FirstStageMount` over a microdroid-specific fstab. The net effect is that
`first_stage_init.cpp` calls the same `CreateFirstStageMount()` ->
`DoCreateDevices()` -> `DoFirstStageMount()` sequence as before. But the heavy
Android-only logic is now isolated in the subclass rather than compiled into the
Microdroid VM image.

Android 17 QPR2 extends `FirstStageMountAndroid` with
`InitDmLinearBackingDevices()` (`first_stage_mount_android.cpp:125-141`) so
logical partitions can span multiple `super` block devices. It also renames
`BlockDevInitializer` to `FirstStageDeviceInitializer`
(`system/core/init/first_stage_device_initializer.h`) and replaces
`use_snapuserd_` with `snapshots_active_` (`first_stage_mount_android.cpp:190`).

This refactor also supports the **mount-before-data** optimization. In Android
17 QPR2, `com.android.apex.flags.mount_before_data` was removed, so
`FirstStageMountAndroid::GetExtraBlockDevices()` (`first_stage_mount_android.cpp:116-123`)
always initializes `"userdata"` when `data_on_userdata_` is true. Runtime
activation depends on `CanMountApexBeforeData()`
(`system/core/init/apex_init_util.cpp:163-192`). It checks
`apexd.config.use_fiemap`, skips GSI boots, and checks
`/metadata/apex/config/mount_before_data` (or requires
`apexd.config.compressed_apex` to be `false` on first boot, line 188). When
active, `NeedsTwoMountNamespaces()`
(`system/core/init/mount_namespace.cpp:84-100`, line 93) keeps a single mount
namespace.

First-stage init also gained a hibernation-resume hook. `MaybeResumeFromHibernation()`
in `system/core/init/first_stage_init.cpp` (line 481, called from `FirstStageMain()`)
reads `androidboot.hibernation_resume_device` from the bootconfig and, when present,
writes it to `/sys/power/resume`. This lets the kernel restore a hibernation image
instead of doing a full cold boot.

### 4.14.2 UBLK: The New OTA Snapshot Backend

Virtual A/B OTAs apply the update to the inactive partitions as copy-on-write (COW)
snapshots, served at runtime by a userspace daemon. Historically that daemon attached
to `dm-user` block devices. Android 17 introduces **UBLK** (userspace block device) as
an alternative backend: the COW snapshots can be served through the kernel's
`ublk` driver instead of `dm-user`.

In Android 17 QPR2, `com.android.libsnapshot.vabc_with_ublk_support` was
removed. `IsUblkEnabled()` (`system/fs/fs_mgr/libsnapshot/capabilities.cpp:39-52`)
now gates UBLK solely on `ro.virtual_ab.ublk.enabled` (with
`snapuserd.test.ublk.force_mode` test overrides) plus Linux kernel 6.6 or newer
(`KernelSupportsUblk()`, lines 27-37).

The choice is also plumbed through the update payload. `system/update_engine/update_metadata.proto`
adds a `disable_ublk` field (field 8 of the dynamic-partition metadata):

```proto
// system/update_engine/update_metadata.proto, lines 393-395
// Whether to disable UBLK for OTA. This will force dm-user as OTA backend
// choice even if device was configured for UBLK based snapshots.
optional bool disable_ublk = 8;
```

So a device may be *configured* for UBLK-based snapshots, and the OTA payload can
still force the dm-user path with `disable_ublk`. After a successful update,
update_engine reports whether UBLK was actually used. The cleanup action reads
`report.ublk_used()` and folds it into the OTA metrics
(`system/update_engine/aosp/cleanup_previous_update_action.cc`, line 500). On
the init side, the snapuserd transition (described in section 4.3.3) re-attaches the
snapshot daemon after policy load during SELinux setup. The UBLK work changes which
kernel mechanism backs those snapshot devices. It does not change the five-step
transition itself.

### 4.14.3 ACPI BERT Collector: Firmware Crash Reporting on Desktop/x86

Android's desktop and x86 form factors run on platforms with a UEFI/ACPI firmware.
When that firmware detects a fatal error during boot, it records a **BERT** (Boot
Error Record Table) per the ACPI APEI specification. Android 17 adds a small init
service, `bert_collector`. It picks up this table on the next boot and files it into
DropBox, so it survives as a crash report. The code lives in the new repository
`system/acpi/bert_collector` (adapted from the ChromiumOS crash reporter).

The collector is a one-shot daemon started late in boot, declared in
`system/acpi/bert_collector/bert_collector.rc`:

```
# system/acpi/bert_collector/bert_collector.rc
service bert_collector /system/bin/bert_collector
    user system
    group system
    class late_start
    oneshot
```

The BERT table is only created when the firmware hit a critical error. So the
service does nothing on a healthy boot. It checks for the table, finds nothing, and
exits. The flow is:

#### BERT Collector Data Flow

```mermaid
flowchart TD
    FW["UEFI/ACPI firmware<br/>detects fatal boot error"]
    SYS["Kernel exposes table at<br/>/sys/firmware/acpi/tables/BERT<br/>+ data/BERT"]
    SVC["init starts bert_collector<br/>(class late_start, oneshot)"]
    CHK{"BERT table present?"}
    EXIT["Exit (healthy boot)"]
    READ["Read + validate table<br/>(signature BERT, length checks)"]
    HDR["Build report header<br/>(fingerprint, device, kernel)"]
    ENC["Base64-encode table + data"]
    DROP["DropBoxManager.addText<br/>tag DesktopFirmwareCrash"]

    FW --> SYS --> SVC --> CHK
    CHK -- no --> EXIT
    CHK -- yes --> READ --> HDR --> ENC --> DROP

    style FW fill:#6c5ce7,color:#fff
    style DROP fill:#d63031,color:#fff
    style EXIT fill:#00b894,color:#fff
```

The implementation in `system/acpi/bert_collector/bert_collector.cpp` reads two files
the kernel exports under `/sys/firmware/acpi/tables`: the fixed-size `BERT` table and
the variable-length `data/BERT` region (paths defined in
`system/acpi/bert_collector/bert_collector.h`). It validates the table
(`BertCheckTable()` confirms the `BERT` signature, the expected struct length, and a
sane region length). In Android 17 QPR2, `decode_error_types()` and `match_error_type()`
(`bert_collector.cpp:77-143`) decode ACPI CPER error-type GUIDs such as `memory`,
`pcie`, `firmware`, and `iommu`. They append the decoded list as a
`BertErrorTypes` header line (lines 258-259).

It assembles a text report whose header carries `ro.build.fingerprint`,
`ro.product.device`, `ro.revision`, and `/proc/version`. Then it Base64-encodes
the raw table and data into the report body. Finally `DumpReport()` hands the
report to `DropBoxManager` under the tag `DesktopFirmwareCrash`:

```cpp
// system/acpi/bert_collector/bert_collector.cpp, lines 272-284 (DumpReport)
bool DumpReport(const std::string &report, const android::String16 tag) {
  android::sp<android::os::DropBoxManager> dropbox(
      new android::os::DropBoxManager());
  android::binder::Status status = dropbox->addText(tag, report);
  // ... log and return status.isOk()
}
```

The collector files the record into DropBox, so the firmware crash is collected
through the same pipeline as tombstones and ANRs. Bug reports and telemetry can then
surface it. The crash is not lost on the next boot. The collector is gated to platforms that have
ACPI firmware; it is a no-op on phones and other devices that do not expose
`/sys/firmware/acpi/tables/BERT`.

### 4.14.4 Boot Instrumentation: Event Timestamps and Feature Flags

Android 17 introduced init feature flags in `system/core/init/init.aconfig` under the
package `com.android.init.flags`. In Android 17 QPR2, the earlier
`ignore_bionic_signal_profiler_before_exec` flag and its profiling-signal
workaround were removed, leaving two fixed read-only flags:

| Flag | Status (`android-17.0.0_r2`) | Effect |
|---|---|---|
| `enable_init_event_timestamp` | Enabled (`cp2a`, `cp4a`, `trunk_staging`) | Records the timestamp of each `on <event>` trigger so boot-time analysis tools can attribute time to specific init phases (`init.cpp:1217`) |
| `ueventd_priority_subsystems` | Enabled in `trunk_staging`; off by default in `cp4a` | Enables the `priority_subsystems` directive in `ueventd.rc` (`ueventd_parser.cpp:170`) |

The `enable_init_event_timestamp` flag pairs with the bootchart changes from section
4.9.2. Early bootcharting can start from the kernel command line via
`ro.boot.bootchart.enabled`. Together, early bootcharting and per-event timestamps give
Android 17 a much finer breakdown of where second-stage init spends its time. This
needs no userdebug build to enable a separate trace.

Both flags are read-only at build time (`is_fixed_read_only: true`), so they are
fixed for a given system image rather than toggled at runtime.

### 4.14.5 Generic Bootloader Prebuilts, ESP Staging, and x86_64 Early Microcode

Android 17 QPR2 expands UEFI and x86_64 boot infrastructure across three
repositories: `bootable/prebuilts`, `bootable/libbootloader`, and
`external/intel-linux-microcode-data-files`.

**GBL EFI prebuilts and `android_esp.img` staging.** The new
`bootable/prebuilts` project ships prebuilt Generic Bootloader (GBL) EFI
binaries for `aarch64`, `x86_64`, and `riscv64` (`gbl_aarch64/gbl.efi`,
`gbl_x86_64/gbl.efi`, `gbl_riscv64/gbl.efi`). `bootable/prebuilts/Android.bp`
defines three `prebuilt_etc_host` modules (`bootloader_gbl_aarch64`,
`bootloader_gbl_x86_64`, `bootloader_gbl_riscv64`, lines 1-20). It also
defines two `prebuilt_esp_file` modules (`gbl_efi_esp` and
`gbl_efi_esp_prebuilt_info`, lines 22-56) that stage
`EFI/BOOT/BOOT{AA64,X64,RISCV64}.EFI` and `EFI/BOOT/prebuilt-info.txt`.

Soong registers `prebuilt_esp_file` in `build/soong/etc/prebuilt_etc.go`
(lines 98 and 847-857) and generates `android_esp.img` in
`build/soong/fsgen/filesystem_creator.go` (lines 1102-1115). Because the
bootloader lives inside `android_esp` and performs AVB itself, Soong leaves
partition-level AVB disabled on `android_esp.img` (lines 1111-1113).

**GBL image signing (`bootable/libbootloader`).**
`bootable/libbootloader/gbl/signtool/gblsigntool.py` (synced from
`gbl-mainline`) provides `info`, `sign`, `sign_archive`, `verify`, and `remove`
commands (lines 436-504) for signing GBL PE/EFI binaries with AVB footers.
Android 17 QPR2 updates `gblsigntool.py` with dynamic 4 KB block-aligned AVB
footer search (`find_avb_footer()`, lines 82-109). It also tightens DOS header
checks (`DOSHeader`, lines 126-140) and fixes certificate-table removal
(`erase_existing_win_certificates()`, lines 226-242).

**x86_64 early Intel microcode loading.** The new
`external/intel-linux-microcode-data-files` repository provides Intel CPU
microcode blobs under `intel-ucode/` and `intel-ucode-with-caveats/`. This
integration is opt-in and restricted to `x86_64` builds: it activates only when
`MICROCODE_UPDATE_ENABLED` is `true` and `BOARD_MICROCODE_BLOBS` lists target
blobs (`build/make/core/Makefile:1703-1710`).

When enabled, `Makefile` (lines 1712-1734) concatenates `BOARD_MICROCODE_BLOBS`
into `kernel/x86/microcode/GenuineIntel.bin` inside an uncompressed
`microcode.cpio` archive. It then prepends `microcode.cpio` ahead of the
compressed `vendor_ramdisk.img` (line 1730) and ahead of the recovery-media
ramdisk (lines 3240-3293). The Linux kernel reads the uncompressed prefix first
and applies CPU microcode updates before decompressing the Android ramdisk.

#### UEFI GBL ESP Staging and x86_64 Early Microcode Ramdisk Flow

```mermaid
flowchart LR
    subgraph GBL_ESP["UEFI GBL and ESP Staging"]
        PRE["bootable/prebuilts<br/>gbl.efi + prebuilt-info.txt"]
        PEF["Soong prebuilt_esp_file<br/>gbl_efi_esp"]
        ESP["android_esp.img<br/>EFI/BOOT/BOOT*.EFI"]
        SIGN["gblsigntool.py<br/>(PE + AVB footer signing)"]
        PRE --> PEF --> ESP
        SIGN -.->|"signs/verifies GBL EFI"| PRE
    end

    subgraph X86_UCODE["x86_64 Early Microcode (opt-in)"]
        UCODE["intel-linux-microcode-data-files<br/>(BOARD_MICROCODE_BLOBS)"]
        CPIO["microcode.cpio (uncompressed)<br/>kernel/x86/microcode/GenuineIntel.bin"]
        RAM["vendor_ramdisk / recovery_media<br/>(prepended ahead of compressed ramdisk)"]
        UCODE --> CPIO --> RAM
    end
```

### 4.14.6 Lightweight `ota_recovery_ramdisk`, Standalone `modprobe`, and QPR2 Init Hardening

Android 17 QPR2 isolates OTA recovery into a minimal ramdisk target, extracts
`modprobe` from `toolbox`, and adds early-boot OTA rollback and scheduling
improvements across `system/core`.

**Lightweight `ota_recovery_ramdisk` boot target.** Devices (including desktop
targets using `ota_recovery_container.img` in
`build/soong/filesystem/desktop_image.go:38`) can now build a minimal OTA
recovery image separate from `recovery: true`. Soong registers specialized
modules such as `ota_recovery_ramdisk_image` and `ota_recovery_container` in
`build/soong/filesystem/ota_recovery.go` (lines 26-34). Four core modules form
the runtime inside this ramdisk:

- **`libinit.ota_recovery` and `init_second_stage.ota_recovery`
  (`system/core/init/Android.bp:348-394`)**: Built with
  `ota_recovery_ramdisk: true` and `-DRECOVERY -DOVERRIDE_FORCE_NORMAL_BOOT`.
  Both targets exclude `libxml2`, `apex-info-list`, `libbinder`, and `libutils`
  to shrink the image.
- **Force-normal-boot override**: `ForceNormalBoot()`
  (`first_stage_init.cpp:119-122`) calls `ShouldOverrideForceNormalBoot()`
  (`util.cpp:678-681`), which returns true when
  `androidboot.override_force_normal_boot` is set to `1`. When
  `OVERRIDE_FORCE_NORMAL_BOOT` is compiled in, `ExportKernelBootProps()`
  (`property_service.cpp:1356-1358`) also maps `ro.boot.force_normal_boot` to
  `ro.force_normal_boot`.
- **`cgroups.ota_recovery.json`
  (`system/core/libprocessgroup/profiles/Android.bp:32-37`)**: Mounts only two
  controllers -- `cpu` (v1 at `/dev/cpuctl`) and `cpuset` (v2 at
  `/sys/fs/cgroup`, `cgroups.ota_recovery.json:1-23`).
- **Sideload and dynamic linker**: `update_engine_sideload_ota_recovery`
  (`system/update_engine/Android.bp:799-805`) and `linker.ota_recovery`
  (`bionic/linker/Android.bp:459-467`) provide OTA sideloading and dynamic
  linking inside the isolated ramdisk.

**Standalone `modprobe` out of `toolbox`.** `modprobe` moves from `toolbox`
into `system/core/modprobe/`. `system/core/modprobe/Android.bp` (lines 21-77)
defines `modprobe` and `modprobe_vendor` plus three static executables
(`modprobe.recovery`, `modprobe_ramdisk`, and `modprobe.vendor_ramdisk`) with
`static_executable: true`, `system_shared_libs: []`, and `bootstrap: true`.

**Avoiding premature recovery data wipes during OTA.** During an unverified
slot switch, transient `/data` mount errors should not trap a device at a
recovery factory-reset prompt. `AttemptingToBootNewSlot()`
(`system/core/init/ota_utils.cpp:34-44`) reads `/metadata/ota/snapshot-boot`
and checks whether it differs from `fs_mgr_get_slot_suffix()`. In
`reboot_into_recovery()` (`system/core/init/builtins.cpp:168-178`), if
`AttemptingToBootNewSlot()` is true, init skips writing the recovery BCB and
triggers `reboot,unverified_ota` (appending any `--reason=` suffixes):

```cpp
// system/core/init/builtins.cpp, lines 168-178
static Result<void> reboot_into_recovery(const std::vector<std::string>& options) {
    if (AttemptingToBootNewSlot()) {
        LOG(ERROR) << "Encountered boot failure in unverified update, skipping recovery";

        std::string reboot_reason = "reboot,unverified_ota";
        if (std::string reason = GetRebootReasonFromOptions(options); !reason.empty()) {
            reboot_reason += "," + reason;
        }
        trigger_shutdown(reboot_reason);
        return {};
    }
```

This lets the bootloader decrement its slot retry counter and roll back to the
previous working slot instead of prompting for a data wipe. Separately, panic
signal handlers in `first_stage_init.cpp:556`, `selinux.cpp:786`, and
`init.cpp:1084` guard on `!IsUnverifiedOtaInProgress()` (`ota_utils.cpp:26-32`).

**Summary of remaining QPR2 init and recovery changes.**

| Change | Source Location | Scope / Status |
|---|---|---|
| `post-early-init` trigger | `system/core/init/init.cpp:1275` | Default-on; lets `early-init` services (`kcmdlinemodprobe`, `modprobe_zram`) run concurrently |
| `ueventd` `priority_subsystems drm` | `system/core/rootdir/ueventd.rc:33`, `coldboot.cpp:47-73` | Flag-gated by `ueventd_priority_subsystems` (`trunk_staging` only; off in `cp4a`) |
| Dynamic `ro.boot.product.{name,model}` | `system/core/init/property_service.cpp:1354-1355` | Default-on when bootconfig provides those properties |
| `init.zapts.rc` + `setenv` expansion | `system/core/rootdir/init.zapts.rc:1-3`, `init.zygote64.rc:23`, `service.cpp:533-541` | Snapshots `ro.zapts.ptshare` (defaults `false`); ZAPTS build flag is `trunk_staging`-only |
| `/dev/udmabuf` `0444` permissions | `system/core/rootdir/ueventd.rc:67` | Default-on; removes write access to match `/dev/dma_heap/*` |
| `/misc` `MiscGsiMessage` | `bootable/recovery/bootloader_message/bootloader_message.cpp:342-350` | Default-on; 64-byte `misc_gsi_message` for `fastboot gsi` in bootloader mode |

### 4.14.7 `overlay_remounter` and Early-Boot Native Helpers

**`system/core/overlay_remounter/` (`adb remount` SELinux isolation).** On
debuggable builds, `system/core/init/Android.bp:315-318` installs the static
`/system/xbin/overlay_remounter` binary (`system/core/overlay_remounter/Android.bp:17-34`).
When `adb remount` mounts read-only partitions with overlayfs during first-stage
init, init remains in the `kernel` SELinux domain. That domain lacks permission
to manipulate overlayfs mounts once policy loads.

In `SetupSelinux()` (`system/core/init/selinux.cpp:713-774, 827`),
`EarlySetupOverlays()` checks `/proc/mounts` for `overlay` entries and remounts
`kSecondStageRes` without `MS_NOEXEC`. After loading SELinux policy, `SetupOverlays()` copies
`/system/xbin/overlay_remounter` into that tmpfs directory and calls
`selinux_android_restorecon()`. It then opens and unlinks the file before
calling `fexecve()` to transition into the `overlay_remounter` domain.

`overlay_remounter.cpp:24-78` loops over `/proc/mounts` and calls
`umount_retry()` (up to 5 attempts with 1-second sleeps) on each `overlay`
mount. It remounts each overlay with `MS_RDONLY | MS_NOATIME` (filtering `ro`,
`seclabel`, and `noatime` options), then runs `execv()` on
`/system/bin/init second_stage`.

**What remains in `system/core/toolbox/` vs. `toybox`.** QPR2 moved `modprobe` to `system/core/modprobe/`. After that move,
`system/core/toolbox/` keeps only Android-specific applets that upstream
`toybox` cannot provide. Those applets talk directly to Android's property
service, `init` control socket, or kernel input labels.
`system/core/toolbox/Android.bp:37-63` and `tools.h:1-6` compile five symlinks
around `toolbox.c:28-59`: `getevent`, `getprop`, `setprop`, `start`, and `stop`
(built for platform, vendor, recovery, and static `toolbox_ramdisk`).

**`system/core/watchdogd/` and `prng_seeder` integration.**
`system/core/watchdogd/watchdogd.cpp:28-67` opens `/dev/watchdog`, configures
`WDIOC_SETTIMEOUT` (`interval + margin`, falling back to `WDIOC_GETTIMEOUT`),
and writes one byte every `interval` seconds. Vendor `init.rc` scripts start it, and
`system/core/init/service_parser.cpp:644-648` rewrites legacy
`/sbin/watchdogd` paths to `/system/bin/watchdogd`. During shutdown,
`reboot.cpp:880-892` starts or marks `watchdogd` shutdown-critical so the
hardware timer stays petted until reboot finishes. Separately, `system/security/prng_seeder/prng_seeder.rc:5-12`
starts `prng_seeder` `on early-init` to read `/dev/hw_random`
(`system/core/rootdir/ueventd.rc:50`) and serve conditioned NIST SP 800-90A CTR
DRBG bytes over its `init`-managed Unix socket (Chapter 40).

---

## 4.15 The Complete Boot Sequence in One Diagram

The following diagram summarizes the entire boot sequence covered in this chapter,
showing the flow between all major components:

```mermaid
flowchart TD
    subgraph HW["1. Hardware / Firmware"]
        direction LR
        PO["Power On"] --> BROM["Boot ROM"] --> BL["Bootloader<br/>(ABL/U-Boot/GBL)"] --> AVB["Android Verified Boot<br/>vbmeta → boot → vendor_boot"]
    end

    subgraph KERN["2. Linux Kernel"]
        direction LR
        KI["Kernel Init"] --> DP["Driver Probing"] --> RM["Mount initramfs"] --> PI["Launch /init (PID 1)"]
    end

    subgraph FS1["3. First Stage Init"]
        direction LR
        FS["Mount tmpfs,<br/>proc, sysfs"] --> KM["Load Kernel<br/>Modules"] --> FSM["Mount /system, /vendor<br/>(with dm-verity)"] --> FRR["Free ramdisk"] --> SEL["exec →<br/>selinux_setup"]
    end

    subgraph SE["4. SELinux Setup"]
        direction LR
        SLP["Load SELinux Policy<br/>(split or monolithic)"] --> ENF["Set Enforcement<br/>Mode"] --> RC["restorecon<br/>/system/bin/init"] --> EX2["exec →<br/>second_stage"]
    end

    subgraph FS2["5. Second Stage Init"]
        direction LR
        PI2["Property Init"] --> PS["Start Property<br/>Service"] --> EP["Create Epoll<br/>Loop"] --> LBS["Load Boot Scripts<br/>(init.rc + all dirs)"] --> TQ["Queue Triggers:<br/>early-init → ... → late-init"]
    end

    subgraph TC["6. Trigger Chain"]
        direction LR
        EI["early-init"] --> PEI["post-early-init"] --> IN["init"] --> LI["late-init"] --> EFS["early-fs → fs<br/>→ post-fs"] --> LFS["late-fs"] --> PFD["post-fs-data<br/>(mount /data)"] --> ZS["zygote-start"]
    end

    subgraph ZYG["7. Zygote"]
        direction LR
        AP["app_process64<br/>--zygote"] --> ART["Start ART VM"] --> PRE["Preload ~19K classes<br/>+ resources + drivers"] --> FSS["Fork<br/>system_server"] --> SSL["Enter select loop<br/>(wait for fork requests)"]
    end

    subgraph SS["8. system_server"]
        direction LR
        SM["SystemServer.main()"] --> BS["startBootstrapServices()<br/>AMS, PMS, Power, Display"]
        BS --> P100["PHASE 100:<br/>Default Display"]
        BS --> CS["startCoreServices()<br/>Battery, Usage, WebView"]
        CS --> OS["startOtherServices()<br/>70+ framework services"]
        OS --> P500["PHASE 500:<br/>System Services Ready"]
        OS --> P600["PHASE 600:<br/>Apps Can Start"]
        OS --> AS["startApexServices()<br/>APEX-declared services"]
        AS --> P1K["PHASE 1000:<br/>Boot Completed"]
    end

    subgraph HS["9. Home Screen"]
        direction LR
        BC["sys.boot_completed=1"] --> BA["Dismiss boot<br/>animation"] --> HL["Launch Home /<br/>Launcher"] --> UI["User Interaction"]
    end

    HW --> KERN --> FS1 --> SE --> FS2 --> TC --> ZYG --> SS --> HS

    style PO fill:#2d3436,color:#fff
    style AVB fill:#6c5ce7,color:#fff
    style PI fill:#00b894,color:#fff
    style SEL fill:#fdcb6e,color:#333
    style EX2 fill:#fdcb6e,color:#333
    style ZS fill:#e17055,color:#fff
    style FSS fill:#d63031,color:#fff
    style P1K fill:#d63031,color:#fff
    style UI fill:#00b894,color:#fff
```

---

## 4.16 Reference: Architecture, Glossary, and Further Reading

### 4.16.1 Architectural Insights

The boot sequence reveals several fundamental design principles of Android:

**Separation of concerns through exec chains**: First-stage init, SELinux setup,
and second-stage init are all the same binary (`/system/bin/init`). They execute as
separate process images via `exec()`. Each stage has a focused responsibility and
a well-defined interface to the next stage (via command-line arguments and
environment variables).

**Event-driven, single-threaded main loop**: Init's main loop is deliberately
single-threaded for determinism. Properties, signals, and timers are all multiplexed
through epoll. The only multi-threaded aspect is the property service thread, which
communicates with the main loop through an eventfd.

**Fork-based process creation**: Zygote's fork model is the key optimization that
makes Android's app startup times possible. Zygote pays the cost of framework loading
once and shares it across all apps via copy-on-write. So Android avoids
the 2-5 second startup penalty that would occur if each app loaded the framework
independently.

**Boot phase progression**: system_server's phased boot allows services to perform
staged initialization. A service can do basic setup during its constructor. Then it
can wait for `PHASE_SYSTEM_SERVICES_READY` before it accesses other services. It can
wait for `PHASE_BOOT_COMPLETED` before it assumes the system is fully operational. This
eliminates timing-dependent bugs that would occur if services tried to use other
services that had not yet started.

**Property triggers as a coordination mechanism**: The property system serves as a
lightweight publish-subscribe mechanism during boot. Services announce their state
by setting properties (e.g., `init.svc.zygote=running`), and init.rc triggers
respond to those state changes to orchestrate the boot sequence. The
`wait_for_prop` command provides synchronous waiting when strict ordering is
required.

**Defense in depth**: The boot sequence implements multiple layers of security:

- AVB ensures only verified code runs
- dm-verity provides runtime integrity checking
- SELinux confines every process to its security domain
- The property system enforces MAC on all configuration changes
- Services run with minimal privileges (user/group/capabilities)

The source files referenced in this chapter are the authoritative documentation for
Android's boot process. When the code changes, this documentation changes with it.
So reading the actual source is always more reliable than any external
documentation, including this book.

### 4.16.2 Glossary of Terms

| Term | Definition |
|---|---|
| **ABL** | Android Bootloader; Qualcomm's UEFI-based bootloader |
| **APEX** | Android Pony EXpress; updatable system component package |
| **AVB** | Android Verified Boot; chain-of-trust verification system |
| **BPF** | Berkeley Packet Filter; kernel-level packet filtering |
| **DTB** | Device Tree Blob; hardware description for the kernel |
| **dm-verity** | Device-mapper verity; runtime filesystem integrity verification |
| **epoll** | Linux I/O event notification facility |
| **ESP** | EFI System Partition (`android_esp.img`); FAT partition staging UEFI bootloaders such as GBL |
| **fstab** | Filesystem table; describes mount points and options |
| **GBL** | Generic Bootloader; Android's standard UEFI bootloader (`bootable/prebuilts/`) |
| **GKI** | Generic Kernel Image; standardized Android kernel |
| **GSI** | Generic System Image; standardized system partition for testing |
| **init.rc** | Init configuration language files |
| **PID 1** | The first userspace process; init in Android |
| **RPMB** | Replay Protected Memory Block; secure storage on eMMC/UFS |
| **SELinux** | Security-Enhanced Linux; mandatory access control |
| **SoC** | System on Chip; integrated circuit with CPU, GPU, etc. |
| **USAP** | Unspecialized App Process; pre-forked Zygote child |
| **VBMeta** | Verified Boot Metadata; signed partition verification data |
| **ZAPTS** | Zygote-Aware Page Table Sharing; shares library page tables across Zygote children |
| **Zygote** | Process that pre-loads framework and forks all app processes |
| **system_server** | Central framework process hosting 100+ system services |

### 4.16.3 Further Reading

To continue exploring the topics covered in this chapter:

- **Chapter 22** will cover Android's process management and how
  ActivityManagerService manages the lifecycle of application processes that Zygote
  creates
- **Chapter 9** will examine the Binder IPC mechanism that system_server services
  use to communicate with applications
- The Android source code at `system/core/init/README.md` contains additional
  documentation on the init.rc language
- The `external/avb/README.md` file provides detailed documentation on the AVB
  protocol and tools

---

## 4.17 Try It: Add a Custom Init Service

Now you know the complete boot sequence. This exercise adds a custom native
daemon that starts during boot.

### 4.17.1 Step 1: Write the Native Daemon

Create a simple daemon that logs a message to the kernel log every few seconds.

Create the file `device/generic/car/mybootdaemon/mybootdaemon.cpp`:

```cpp
// device/generic/car/mybootdaemon/mybootdaemon.cpp
#include <android-base/logging.h>
#include <unistd.h>

int main(int /* argc */, char** argv) {
    // Initialize logging to the kernel log (kmsg).
    android::base::InitLogging(argv, &android::base::KernelLogger);

    LOG(INFO) << "mybootdaemon: Starting up!";

    // A real daemon would do useful work here.
    // This example simply logs heartbeat messages.
    int counter = 0;
    while (true) {
        LOG(INFO) << "mybootdaemon: heartbeat #" << counter++;
        sleep(10);
    }

    // Unreachable, but good practice.
    return 0;
}
```

### 4.17.2 Step 2: Create the Build File

Create `device/generic/car/mybootdaemon/Android.bp`:

```json
cc_binary {
    name: "mybootdaemon",
    srcs: ["mybootdaemon.cpp"],
    shared_libs: [
        "libbase",
        "liblog",
    ],
    init_rc: ["mybootdaemon.rc"],

    // Install to /system/bin
    vendor: false,
}
```

The `init_rc` field tells the build system to install our init.rc file alongside the
binary. The build system will place it at `/system/etc/init/mybootdaemon.rc`, which
is one of the directories that init parses during `LoadBootScripts()`.

### 4.17.3 Step 3: Create the init.rc File

Create `device/generic/car/mybootdaemon/mybootdaemon.rc`:

```
service mybootdaemon /system/bin/mybootdaemon
    class late_start
    user system
    group system log
    disabled
    oneshot

on property:sys.boot_completed=1
    start mybootdaemon
```

Let us examine each directive:

- **`service mybootdaemon`**: Declares the service name
- **`/system/bin/mybootdaemon`**: The executable path
- **`class late_start`**: Belongs to the `late_start` class, which starts after
  `zygote-start`
- **`user system`**: Run as the `system` user (UID 1000), not root
- **`group system log`**: Supplementary groups for system access and logging
- **`disabled`**: The service does not start automatically with its class -- it must
  be explicitly started
- **`oneshot`**: The service runs once and is not restarted if it exits

The `on property:sys.boot_completed=1` trigger starts our daemon after the system
has fully booted. This is the safest time to start custom daemons because all
system services are available.

### 4.17.4 Step 4: Add the SELinux Policy

For a real device, you must create SELinux policy for your daemon. Without it,
SELinux will deny all operations and your daemon will fail to function.

Create `device/generic/car/sepolicy/private/mybootdaemon.te`:

```
# Define the mybootdaemon domain
type mybootdaemon, domain;
type mybootdaemon_exec, exec_type, file_type, system_file_type;

# Allow init to transition to our domain when starting the service
init_daemon_domain(mybootdaemon)

# Allow basic logging
allow mybootdaemon kmsg_device:chr_file { open write };

# Allow reading system properties
get_prop(mybootdaemon, default_prop)
```

And add the file context in `device/generic/car/sepolicy/private/file_contexts`:

```
/system/bin/mybootdaemon      u:object_r:mybootdaemon_exec:s0
```

### 4.17.5 Step 5: Build and Test

Add the module to your device makefile (e.g., `device/generic/car/device.mk`):

```makefile
PRODUCT_PACKAGES += mybootdaemon
```

Build the system image:

```bash
source build/envsetup.sh
lunch <your_target>
m mybootdaemon
```

For a full system image build:

```bash
m
```

### 4.17.6 Step 6: Verify

After flashing the image or booting the emulator:

```bash
# Check that the service is defined
adb shell getprop init.svc.mybootdaemon
# Expected: "running" (after boot completes)

# Check that the daemon process is alive (it registers no binder
# service, so it will not appear in `service list`)
adb shell ps -A | grep mybootdaemon

# View the daemon's log output
adb shell dmesg | grep mybootdaemon
# Expected output:
# mybootdaemon: Starting up!
# mybootdaemon: heartbeat #0
# mybootdaemon: heartbeat #1

# Manually stop and start the service
adb shell setprop ctl.stop mybootdaemon
adb shell getprop init.svc.mybootdaemon
# Expected: "stopped"

adb shell setprop ctl.start mybootdaemon
adb shell getprop init.svc.mybootdaemon
# Expected: "running"
```

### 4.17.7 Common Pitfalls

**Problem: Service fails to start with "permission denied"**

This is almost always a SELinux issue. Check the audit log:

```bash
adb shell dmesg | grep "avc: denied"
```

Use `audit2allow` to generate the necessary policy rules.

**Problem: Service starts but immediately exits**

Check if init is killing the service. Look for the `SVC_RESTARTING` flag:

```bash
adb shell getprop init.svc.mybootdaemon
```

If it shows "restarting", your service is crashing. Check logcat and dmesg for
crash information. If your service is `oneshot` and exits normally, the status will
be "stopped" -- this is expected behavior.

**Problem: Service starts before a dependency is ready**

Use property triggers to gate startup. For example, to wait for the network stack:

```
on property:sys.boot_completed=1 && property:init.svc.netd=running
    start mybootdaemon
```

**Problem: Service runs as wrong SELinux context**

Verify the file context:

```bash
adb shell ls -Z /system/bin/mybootdaemon
# Expected: u:object_r:mybootdaemon_exec:s0
```

And verify the process context:

```bash
adb shell ps -eZ | grep mybootdaemon
# Expected: u:r:mybootdaemon:s0
```

### 4.17.8 Understanding Service States

Init tracks each service through a set of state flags. Understanding these states
is critical for debugging service startup issues:

| State | Property Value | Meaning |
|---|---|---|
| `stopped` | `init.svc.<name>=stopped` | Service is not running |
| `running` | `init.svc.<name>=running` | Service is running |
| `stopping` | `init.svc.<name>=stopping` | Service is being stopped |
| `restarting` | `init.svc.<name>=restarting` | Service will restart after a delay |

There is no `starting` value. The fork happens synchronously inside
`Service::Start()`. So the property moves directly from `stopped` (or
`restarting`) to `running`. A failed fork leaves it at its previous value.

The state machine:

```mermaid
stateDiagram-v2
    [*] --> stopped
    stopped --> running : start, fork ok
    running --> stopping : stop / SIGTERM
    running --> restarting : exited, not oneshot
    running --> stopped : exited, oneshot
    stopping --> stopped : exited
    restarting --> running : delay elapsed
    stopped --> [*]
```

The restart delay (default: 5 seconds) prevents a crashing service from consuming
all CPU by restarting in a tight loop. This delay can be customized per-service
with the `restart_period` option.

The `HandleProcessActions()` function (`init.cpp` lines 398-425) drives the restart
logic:

```cpp
// system/core/init/init.cpp, lines 398-425
static std::optional<boot_clock::time_point> HandleProcessActions() {
    std::optional<boot_clock::time_point> next_process_action_time;
    for (const auto& s : ServiceList::GetInstance()) {
        if ((s->flags() & SVC_RUNNING) && s->timeout_period()) {
            auto timeout_time = s->time_started() + *s->timeout_period();
            if (boot_clock::now() > timeout_time) {
                s->Timeout();
            } else {
                if (!next_process_action_time ||
                    timeout_time < *next_process_action_time) {
                    next_process_action_time = timeout_time;
                }
            }
        }

        if (!(s->flags() & SVC_RESTARTING)) continue;

        auto restart_time = s->time_started() + s->restart_period();
        if (boot_clock::now() > restart_time) {
            if (auto result = s->Start(); !result.ok()) {
                LOG(ERROR) << "Could not restart process '" << s->name()
                           << "': " << result.error();
            }
        } else {
            if (!next_process_action_time ||
                restart_time < *next_process_action_time) {
                next_process_action_time = restart_time;
            }
        }
    }
    return next_process_action_time;
}
```

This function iterates over all services, checking for two conditions:

1. **Timeout**: If a running service has a `timeout_period` and has exceeded it, the
   service is killed
2. **Restart**: If a service is in the `SVC_RESTARTING` state and the restart delay
   has elapsed, the service is restarted

The function returns the next time it needs to run, which is used to set the epoll
timeout in the main loop.

### 4.17.9 Advanced: Making a Persistent Daemon

To create a daemon that is automatically restarted by init if it crashes, modify
the rc file:

```
service mybootdaemon /system/bin/mybootdaemon
    class late_start
    user system
    group system log

on property:sys.boot_completed=1
    enable mybootdaemon
    class_start late_start
```

Without the `oneshot` directive, init will automatically restart the service if it
exits. The `enable` command is used instead of `start` to allow the service to start
with its class.

For critical services that should trigger a device reboot if they crash too many
times:

```
service mybootdaemon /system/bin/mybootdaemon
    class late_start
    user system
    group system log
    critical
```

The `critical` directive tells init to reboot the device if the service crashes more
than four times in four minutes. This is the same mechanism used for Zygote itself.

---

## Summary

This chapter traced the complete Android boot sequence from power-on to home screen:

1. **Bootloader** loads and verifies the kernel using AVB (`external/avb/libavb/`)
2. **Linux kernel** launches `/init` as PID 1
3. **First-stage init** (`system/core/init/first_stage_init.cpp`) mounts partitions
   and loads kernel modules
4. **SELinux setup** (`system/core/init/selinux.cpp`) loads security policy and
   transitions to the proper security domain
5. **Second-stage init** (`system/core/init/init.cpp`) parses init.rc files, starts
   the property service, and launches all native daemons
6. **Zygote** (`frameworks/base/cmds/app_process/app_main.cpp` and
   `frameworks/base/core/java/com/android/internal/os/ZygoteInit.java`) preloads the
   Android framework and forks `system_server`
7. **system_server** (`frameworks/base/services/java/com/android/server/SystemServer.java`)
   starts 100+ system services in four phases, progressing through boot phase
   milestones until `PHASE_BOOT_COMPLETED`

Key architectural insights:

- **Two-stage init** solves the SELinux chicken-and-egg problem: first-stage runs
  before policy is loaded, second-stage runs under full enforcement
- **The init.rc trigger chain** (`early-init` -> `post-early-init` -> `init` ->
  `late-init` -> `early-fs` -> `fs` -> `post-fs` -> `post-fs-data` ->
  `zygote-start` -> `boot`) enforces the dependency order for the entire boot
  sequence
- **Zygote's fork model** enables fast app startup through copy-on-write memory
  sharing of preloaded framework code
- **Boot phase progression** in system_server allows services to perform staged
  initialization based on what other services are available
- **The property system** serves as both a configuration store and an IPC mechanism,
  with property triggers driving much of the boot orchestration

### Key Source File Reference

The following table provides a comprehensive reference to every source file discussed
in this chapter:

| File Path | Purpose | Section |
|---|---|---|
| `system/core/init/first_stage_main.cpp` | First-stage init entry point | 4.3.1 |
| `system/core/init/first_stage_init.cpp` | First-stage init implementation | 4.3.2 |
| `system/core/init/main.cpp` | Init dispatch (all modes) | 4.3.1 |
| `system/core/init/init.cpp` | Second-stage init + main loop | 4.3.5 |
| `system/core/init/selinux.cpp` | SELinux policy loading | 4.3.3 |
| `system/core/init/property_service.cpp` | Property service implementation | 4.3.6, 4.7 |
| `system/core/rootdir/init.rc` | Master init.rc configuration | 4.3.7 |
| `system/core/rootdir/init.zygote64.rc` | 64-bit Zygote service definition | 4.3.7 |
| `system/core/rootdir/init.zygote64_32.rc` | Dual Zygote (64+32) definition | 4.3.7 |
| `frameworks/base/cmds/app_process/app_main.cpp` | Zygote native entry point | 4.4.1 |
| `frameworks/base/core/java/com/android/internal/os/ZygoteInit.java` | Zygote Java entry point | 4.4.2-4.4.5 |
| `frameworks/base/services/java/com/android/server/SystemServer.java` | system_server entry point | 4.5 |
| `external/avb/libavb/avb_vbmeta_image.h` | VBMeta image format | 4.2.3 |
| `external/avb/libavb/avb_slot_verify.h` | Slot verification API | 4.2.3 |
| `external/avb/libavb/avb_hashtree_descriptor.h` | dm-verity hashtree format | 4.2.3 |
| `bootable/prebuilts/Android.bp` | Prebuilt GBL EFI binaries and ESP staging | 4.2.1, 4.14.5 |
| `bootable/libbootloader/gbl/signtool/gblsigntool.py` | GBL PE/EFI AVB signing tool | 4.14.5 |
| `bootable/recovery/bootloader_message/bootloader_message.cpp` | `/misc` BCB and `MiscGsiMessage` helpers | 4.2.4, 4.14.6 |
| `build/make/core/Makefile` | x86_64 early Intel microcode CPIO prepending | 4.2.2, 4.14.5 |
| `build/soong/filesystem/ota_recovery.go` | Soong `ota_recovery_ramdisk` and container modules | 4.2.2, 4.14.6 |
| `system/core/modprobe/Android.bp` | Standalone `modprobe` and static ramdisk binaries | 4.3.2, 4.14.6 |
| `system/core/init/ota_utils.cpp` | `IsUnverifiedOtaInProgress()` and `AttemptingToBootNewSlot()` | 4.3.2, 4.14.6 |
| `system/core/init/coldboot.cpp` | Ueventd coldboot `priority_subsystems` queue ordering | 4.6.6, 4.14.6 |
| `system/core/init/apex_init_util.cpp` | `CanMountApexBeforeData()` runtime check | 4.9.5, 4.14.1 |
| `system/core/rootdir/ueventd.rc` | `priority_subsystems drm` and `/dev/udmabuf` `0444` | 4.6.6, 4.14.6 |
| `system/core/rootdir/init.zapts.rc` | ZAPTS `ro.zapts.ptshare` property snapshotting | 4.3.7, 4.14.6 |
| `system/core/libprocessgroup/profiles/cgroups.ota_recovery.json` | Minimal cgroups config for `ota_recovery_ramdisk` | 4.14.6 |
| `system/fs/fs_mgr/libsnapshot/capabilities.cpp` | UBLK `IsUblkEnabled()` capability gating | 4.14.2 |
| `system/acpi/bert_collector/bert_collector.cpp` | ACPI BERT firmware crash collector and CPER decoder | 4.14.3 |
| `system/core/bootstat/bootstat.cpp` | Boot stage timing, `sys.boot.reason` normalization, and statsd reporting | 4.9.6 |
| `system/core/bootstat/bootstat.rc` | Bootstat init triggers and `/data/misc/bootstat/` setup | 4.9.6 |
| `system/core/bootstat/boot_event_record_store.cpp` | `st_mtime`-backed boot event persistence store | 4.9.6 |
| `system/core/overlay_remounter/overlay_remounter.cpp` | SELinux-isolated overlayfs remount helper (`umount_retry`) | 4.3.3, 4.14.7 |
| `system/core/watchdogd/watchdogd.cpp` | Hardware `/dev/watchdog` petting daemon | 4.3.5, 4.14.7 |
| `system/core/toolbox/tools.h` | Remaining Android-specific applets (`getevent`, `getprop`, `setprop`, `start`, `stop`) | 4.14.7 |
| `system/tools/mkbootimg/mkbootimg.py` | Boot/vendor_boot v3/v4 packing (`unpack_bootimg.py`, `gki/certify_bootimg.py`) | 4.2.2 |
| `system/security/prng_seeder/prng_seeder.rc` | Early-init hardware RNG conditioning service (cross-ref Chapter 40) | 4.3.5, 4.14.7 |
