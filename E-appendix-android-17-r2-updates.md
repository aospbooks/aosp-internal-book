# Appendix E: Android 17 r2 Updates

This appendix summarizes the important platform changes between Android 17 r1 and Android 17 r2. Android 17 r1
maps to `android-17.0.0_r1` (build `CP2A.260605.016`, SDK `37.0`). Android 17 r2 maps to `android-17.0.0_r2`
(build `CP4A.261205.010`, SDK `37.2` / `CINNAMON_BUN_2`, security patch `2026-12-05`). The baseline data comes
from the `android-17.0.0_r1` to `android-17.0.0_r2` AOSP changelog at
[aosp.changelog.to](https://mikeng.github.io/aosp.changelog.to/android-17.0.0_r1-to-android-17.0.0_r2.html).
JBQ's changelog script, maintained by Mike Ng and Al Sutton, generated that list.

Every claim is cross-checked against the local pinned snapshot diff in
`manifest-snapshots/_compare/android17-release-to-android17-qpr2-release/` and the `android-17.0.0_r2` source
tree. The focus is new projects, new code modules, architecture changes, and project removals. The appendix
covers `external/*` dependencies only by how they are integrated, omitting routine bugfixes and translation
imports. Where a feature stays flag-gated or scaffolded in r2, this appendix notes that status.

## E.1 How to read this appendix

Like Appendix D, this appendix is organized by subsystem (`E.2` through `E.15`). Within each subsystem,
changes are grouped by category.

**New projects** are new top-level repositories in the r2 manifest. **New modules** are new code modules,
APEXes, system services, or HAL packages inside existing repositories. **Architecture changes** are structural
reworks. **Notable integrations** cover external dependencies, toolchain flags, and cross-module wiring.
**Removed projects** are repositories dropped from the manifest.

Every claim cites verified AOSP paths at `android-17.0.0_r2`. **E.16 Key Source Files Reference** collects the
standout files per subsystem.

| Metric / Milestone | `android-17.0.0_r1` | `android-17.0.0_r2` |
| --- | --- | --- |
| Build ID & release config | `CP2A.260605.016` (`cp2a`) | `CP4A.261205.010` (`cp4a`, inheriting `cp3a` & `mainline_2026_09`) |
| Platform SDK & codename | `37.0` (`CINNAMON_BUN`) | `37.2` (`CINNAMON_BUN_2`), SDK Extension `24`, security patch `2026-12-05` |
| Manifest projects | 1,087 | 1,089 (30 added, 28 removed across r1 to r2) |
| Changelog scope | — | 671 changed projects (253,915 listed commits; 333 non-`external`/non-`prebuilts` projects with 56,522 commits) |
| Manifest snapshot diff | `android17-release` (`1,084` pinned) | `android17-qpr2-release` (`1,086` pinned): `776` moved (`179,565` new commits, `1,325` dropped commits, `0` unavailable), `30` added, `28` removed, `168` unchanged, `112` unclassifiable (shallow/ignored) |
| Key new platform projects | — | `packages/modules/Files`, `packages/modules/Graphics`, `packages/apps/SystemUIAuxiliary`, `tools/libpts`, `bootable/prebuilts`, `prebuilts/metalava`, `prebuilts/{clang/host,go,rust-toolchain}/linux-arm64`, `kernel/prebuilts/common-modules/trusty/6.18/arm64` |
| Removed projects (28) | — | `device/google/trout`, `packages/apps/LegacyCamera`, `external/{mdnsresponder,openscreen}`, `external/{armnn,android-nn-driver,ComputeLibrary,renderscript-intrinsics-replacement-toolkit}`, 15 `external/google-fonts/*` repos (consolidated into `external/gf-fonts`), `external/rust/crates/vhost-device-vsock`, `external/{automotive-design-compose-protos,chromium-crossbench,chromium-web-tests,python/pycparser}` |

## E.2 Kernel & Boot

Android 17 r2 ships Generic Bootloader (GBL) EFI prebuilts and early x86_64 CPU microcode loading. It moves
`aoad` and parts of `storaged` to Rust. It also isolates a lightweight `ota_recovery_ramdisk` boot target.
`bpfloader.rs` adds eBPF kernel telemetry and on-device Wattson power modeling.

### New projects

**`bootable/prebuilts` (`platform/bootable/prebuilts`)** provides prebuilt Generic Bootloader (GBL) EFI
binaries for `aarch64`, `x86_64`, and `riscv64` (`gbl_aarch64/gbl.efi`, `gbl_x86_64/gbl.efi`,
`gbl_riscv64/gbl.efi`). `bootable/prebuilts/Android.bp` defines host prebuilt modules
(`bootloader_gbl_aarch64`, `bootloader_gbl_x86_64`, `bootloader_gbl_riscv64`). It also defines
`prebuilt_esp_file` modules (`gbl_efi_esp` and `gbl_efi_esp_prebuilt_info`). These stage
`EFI/BOOT/BOOT{AA64,X64,RISCV64}.EFI` and `prebuilt-info.txt` into the EFI System Partition image
(`android_esp.img`) added to Soong.

### New modules

- **Standalone `modprobe` ramdisk targets (`system/core/modprobe/Android.bp`)**: `modprobe` moves out of
  `toolbox` into its own directory. It builds dedicated static executables (`modprobe.recovery`,
  `modprobe_ramdisk`, `modprobe.vendor_ramdisk`) as well as `modprobe` and `modprobe_vendor`.
- **Lightweight `ota_recovery_ramdisk` boot targets (`system/core`, `system/update_engine`, `bionic`)**:
  Devices can now package an OTA recovery ramdisk separate from the standard `recovery: true` image.

    - `init_second_stage.ota_recovery` and `libinit.ota_recovery` (`system/core/init/Android.bp`): Compiled
      with `-DRECOVERY -DOVERRIDE_FORCE_NORMAL_BOOT`. Both targets exclude `libxml2`, `libbinder`, and
      `libutils`.
    - `cgroups.ota_recovery.json` (`system/core/libprocessgroup/profiles/Android.bp`): Configures minimal
      `cpu` (v1) and `cpuset` (v2) controllers for the OTA recovery ramdisk.
    - `update_engine_sideload_ota_recovery` (`system/update_engine/Android.bp`): Links `libfs_mgr` and
      `libsnapshot_nobinder`.
    - `linker.ota_recovery` (`bionic/linker/Android.bp`): Dynamic linker binary for `ota_recovery_ramdisk`.
- **`reconstruct_target_image` host tool
  (`system/fs/fs_mgr/libsnapshot/libsnapshot_cow/reconstruct_target_image.cpp`)**: Reconstructs a target
  partition image on the host from a base image and a `.cow` snapshot file. It handles `ZERO`, `REPLACE`, and
  `COPY` ops to validate Virtual A/B patches offline.
- **On-device Wattson and kernel telemetry eBPF modules (`system/bpfprogs`)**: `system/bpfprogs/Android.bp`
  adds `wattson.bpf` (arm64-only, targeting `vmlinux_h_6_1` under `/system/etc/bpf/wattson/`) and
  `wakeupsourcesIter.bpf` (under `/system/etc/bpf/wakeupsources/`). The `kernel_telemetry_bpfs` phony group
  bundles five programs under `/system/etc/bpf/kernelstats/`: `cmaAllocation.bpf`, `compaction.bpf`,
  `directReclaim.bpf`, `dmabufStats.bpf`, and `kswapdLatency.bpf`.

### Architecture changes

**USB AOA daemon (`aoad`) Rust migration and sandboxing (`system/usb`, `system/core`,
`hardware/interfaces`).** The userspace Android Open Accessory daemon (`aoad`) replaces its C++ `main.cpp`
entry point with a Rust binary (`system/usb/aoa/daemon/main.rs`). It uses `libaoa_svc_rs` and a `cxx` FFI
bridge (`system/usb/aoa/daemon/ffi.rs`) over `libaoad_core`. `system/usb/aoa/daemon/Android.bp` builds the
Rust `aoad` binary and `aoad_fuzzer` (`rust_fuzz`) by default and deletes `main.cpp` and `aoad_fuzzer.cpp`.
For least privilege, `system/core/libcutils/include/private/android_filesystem_config.h` reserves `AID_AOAD`
(`1103`). `system/usb/aoa/daemon/aoad.rc` switches from `system` to `user aoad` and `group aoad usb uhid`. The
default USB gadget AIDL service adds `aoad` to its group list. The daemon stays disabled unless
`ro.usb.userspace.aoa.enabled=true` is set.

**`storaged` incremental Rust migration (`system/core/storaged`).** `storaged` adds `libstoraged_rust`
(`system/core/storaged/Android.bp`). The crate provides Rust implementations of `DiskStats`, `StreamStats`,
`UidIoStats`/`TaskIoStats`, and Health HAL wrappers (`system/core/storaged/rust/src/lib.rs`). The internal
`storaged_aidl_interface` enables the Rust backend (`Android.bp`) and splits `UidInfo.aidl` into
`IoStats.aidl` and `TaskInfo.aidl` parcelables. `libstoraged_rust` is library-only in r2. The `storaged`
binary (`Android.bp`) stays in C++ and calls the Rust FFI shims.

**Multi-block-device `super` partitions (`system/fs/fs_mgr`, `system/update_engine`, `system/core`).** `liblp`
relaxes single-device constraints in `SuperLayoutBuilder` (`system/fs/fs_mgr/liblp/super_layout_builder.cpp`).
It adds `MetadataBuilder::AddBlockDevice` so logical partitions can span multiple `super` block devices. Both
`update_engine` (for OTA updates) and `fastboot` (`SuperFlashHelper` / `OptimizedFlashSuperTask`) now handle
per-device extents on multi-block `super` layouts.

**Pull-based OTA, remote bisection, and VABC/UBLK cleanup (`system/fs/fs_mgr`, `system/update_engine`).**
`create_snapshot` adds `--target_merkle_tree`, `--dump_replace_blocks`, `--extract_replace_blocks`,
`--replace_block_list`, and `--replace_blocks_data`
(`system/fs/fs_mgr/libsnapshot/libsnapshot_cow/create_cow.cpp`, `PULL_OTA_DESIGN.md`). With these flags, a
host diffs a local source image against only a remote build's verity Merkle tree protobuf. It then fetches
just the changed 4 KB `REPLACE` blocks instead of multi-gigabyte target images. Snapshot code also completes
its UBLK and VABC cleanup.

- `com.android.libsnapshot.vabc_with_ublk_support` is removed. `IsUblkEnabled()`
  (`system/fs/fs_mgr/libsnapshot/capabilities.cpp`) now gates UBLK solely on `ro.virtual_ab.ublk.enabled`
  (with `snapuserd.test.ublk.force_mode` test overrides) and kernel version 6.6 or newer.
- `MapUpdateSnapshot`, the `SnapshotDriver` enum, legacy `using_snapuserd` state, and default `gz` compression
  in `snapuserd` tests are removed (`fs_mgr` and `update_engine`).
- `update_engine` removes legacy ChromeOS/Omaha update paths (`brillo_update_payload`, Omaha error codes, and
  `HardwareInterface` ping/verified-boot hooks). It adds a `PriorityThreadPool` to parallelize delta payload
  generation.

**Init, `ueventd`, and OTA rollback checks (`system/core`).** Several boot-path changes land in `system/core`.

- **Priority coldboot subsystems**: `ueventd` adds a `priority_subsystems` directive
  (`system/core/init/init.aconfig`, flag `ueventd_priority_subsystems`, fixed read-only). It moves matching
  subsystem uevents to the front of the coldboot queue. `system/core/rootdir/ueventd.rc` enables
  `priority_subsystems drm` by default to bring up display earlier.
- **Parallel early-init synchronization**: `init` queues a built-in `post-early-init` trigger between
  `early-init` and `init` (`system/core/init/init.cpp`). Background services such as `kcmdlinemodprobe` can
  then run concurrently during `early-init`.
- **Dynamic bootconfig identity and recovery boot override**: `property_service.cpp` maps
  `ro.boot.product.name` and `ro.boot.product.model` to `ro.product.name` and `ro.product.model`.
  `first_stage_init.cpp` calls `ShouldOverrideForceNormalBoot()` for `ota_recovery` builds
  (`OVERRIDE_FORCE_NORMAL_BOOT`). `aconfigd` adds `update_bootloader()` (`enable_bootloader_sync` in
  `cp3a`/`cp4a`, Section E.7) to sync `kcmdline.*` bootloader properties when `kcmdline.loaded=1`.
- **Avoid premature recovery data-wipe during OTA**: `AttemptingToBootNewSlot()`
  (`system/core/init/ota_utils.cpp`) checks `/metadata/ota/snapshot-boot` against the current slot suffix.
  `reboot_into_recovery()` (`system/core/init/builtins.cpp`) triggers `reboot,unverified_ota` instead of a
  factory data wipe prompt, letting transient `/data` mount failures exhaust the bootloader rollback counter
  first.
- **ZAPTS property snapshotting**: `system/core/rootdir/init.zapts.rc` snapshots
  `persist.device_config.memory_management_native_boot.zapts.ptshare` into `ro.zapts.ptshare` during
  `post-fs-data`. Initial `LD_PREPEND_BUNDLES` wiring in `init.zygote64.rc` was later reverted once bundled
  libraries moved directly into `/system/lib{64}` via linker soname aliases.
- **Memfd seal and udmabuf checks**: `is_memfd_fd()` (`system/core/libcutils/ashmem-dev.cpp`) rejects memfds
  that lack both `F_SEAL_GROW` and `F_SEAL_SHRINK`. `/dev/udmabuf` (`system/core/rootdir/ueventd.rc`) drops
  write permissions (`0444`) to match `/dev/dma_heap/*`.

**On-device Wattson eBPF power modeling and kernel telemetry (`system/bpf`, `system/bpfprogs`).**
`bpfloader.rs` adds two flag-gated observability pipelines and a wakeup-source iterator.

- **Wattson on-device estimation**: This pipeline is gated by `android.bpfprogs.flags.wattson_on_device`
  (`system/bpfprogs/progs.aconfig`) and overridable via `persist.bpf.wattson.disable`
  (`system/bpf/loader/bpfloader.rs`). `wattson_lut_generator.py` compiles SoC power curves into Rust tables at
  build time, and `bpfloader` injects the matching `ro.soc.model` LUT into `.rodata`. `wattson.c` attaches
  `btf_cpu_frequency`, `btf_cpu_idle`, `btf_devfreq_frequency`, and `btf_sched_switch` BTF tracepoints
  (`KVER_6_1`) to attribute per-process energy live.
- **Generic `/sys/fs/bpf/kernelstats/` loader**: Gated by `android.bpfprogs.flags.load_kernel_telemetry_bpf`
  (`progs.aconfig`, `bpfloader.rs`), `bpfloader` discovers and pins `.bpf` programs under
  `/system/etc/bpf/kernelstats/`. Those programs use shared log2 histogram helpers in
  `system/bpfprogs/include/bpf_telemetry.h`. `bpfloader` also supports `BPF_MAP_TYPE_ARRAY_OF_MAPS` with
  `BPF_MAP_TYPE_RINGBUF` inner maps and `BPF_MAP_TYPE_PERF_EVENT_ARRAY`.
- **Wakeup-source BPF iterator**: `WAKEUPSOURCES_ITERATOR_FILE` (`bpfloader.rs`, `KVER_6_12`, gated by
  `android.bpfprogs.flags.use_bpf_wakeup_sources`) loads `wakeupsourcesIter.bpf` for
  `system/hardware/interfaces` `suspend`.

#### On-device Wattson and kernel telemetry eBPF loading flow

```mermaid
flowchart TD
    BOOT["bpfloader-rs startup"] --> WFLAG{"wattson_on_device &<br/>!persist.bpf.wattson.disable"}
    WFLAG -->|true| SOC["Read ro.soc.model &<br/>patch .rodata LUT"]
    SOC --> WAT["Load wattson.bpf<br/>(sched_switch, cpu_freq, cpu_idle, devfreq)"]
    BOOT --> KFLAG{"load_kernel_telemetry_bpf"}
    KFLAG -->|true| KDIR["Scan /system/etc/bpf/kernelstats/*.bpf"]
    KDIR --> KPROGS["Pin cmaAllocation, compaction,<br/>directReclaim, dmabufStats, kswapdLatency"]
    BOOT --> SFLAG{"use_bpf_wakeup_sources"}
    SFLAG -->|true| WSI["Pin wakeupsourcesIter.bpf<br/>for system/suspend"]
```

**Memory management cleanups (`system/memory/lmkd`, `system/memory/libdmabufheap`).** `lmkd` removes all
remaining support for the legacy in-kernel `/sys/module/lowmemorykiller` driver and adds the killed PID to
`LMK_KILL_OCCURRED` packets. It also guards `VMPRESS_LEVEL_CRITICAL` full-PSI-stall kills on
`wmark <= WMARK_HIGH` (`system/memory/lmkd/lmkd.cpp`) to avoid kills when memory is not actually low.
`libdmabufheap` adds `BufferAllocator::Alloc` and `AllocSystem` overloads with `buf_name`
(`system/memory/libdmabufheap/include/BufferAllocator/BufferAllocator.h`) so callers can name buffers without
a separate `DmabufSetName` ioctl.

### Notable integrations

- **Intel x86_64 early microcode loading (`external/intel-linux-microcode-data-files` + `build/make`)**:
  `platform/external/intel-linux-microcode-data-files` is a new external repository with Intel microcode
  binaries (`intel-ucode/`, `intel-ucode-with-caveats/`). `build/make/core/Makefile` integrates them for
  `x86_64` targets when `MICROCODE_UPDATE_ENABLED` is `true` and `BOARD_MICROCODE_BLOBS` lists the target CPU
  blobs. The build packs those blobs into `kernel/x86/microcode/GenuineIntel.bin` inside an uncompressed
  `microcode.cpio` archive. It prepends that archive ahead of the compressed vendor and recovery ramdisks so
  the kernel loads microcode at earliest boot.
- **GKI 6.18 LTS and kernel test updates (`kernel/configs`, `kernel/tests`)**:
  `kernel/configs/kernel-lifetimes.xml` records LTS release `6.18.21` (EOL `2027-10-01`) under
  `android17-6.18`, and `kernel/configs` build rules are sandboxed. `kernel/tests` updates `net-test` for
  Linux 6.18+ by disabling `xfrm_*_test.py` on 32-on-64 6.18+ and adding `vts_kernel_net_test_32` and
  `CRYPTO_MD5`. It also adds KMI symbol CRC verification and 16 KB build-mixing support to `flash_device.sh`,
  and wires `manifest_diff` reporting into kernel bisection tools.
- **Bootloader & recovery tooling (`bootable/libbootloader`, `bootable/recovery`)**:
  `bootable/libbootloader/gbl/signtool/gblsigntool.py` updates its sync from `gbl-mainline` with dynamic AVB
  footer search and PE/DOS header fixes. `bootable/recovery` adds `MiscGsiMessage` support for `/misc` and
  reverts a `kcmdlinectrl` `zapts` change.

## E.3 Native Foundation

Android 17 r2 expands the `202704` AIDL HAL surface with KeyMint V6 post-quantum ML-KEM, Graphics Composer3
V6, direct-channel DRM decryption, and a Rust Bluetooth HAL. It drops NNAPI from the compatibility matrix.
Bionic adds ZAPTS alias sonames and seals static RELRO mappings with `mseal()`. Berberis switches its `x86_64`
backend to global SSA and adds `clone3` and `execveat` emulation. `libcore` also adds a build flag and API
imports targeting OpenJDK 25.

### New modules

- **New AIDL HAL contracts in `hardware/interfaces`**:

    - **Direct data-plane DRM decryption (`drm/aidl`)**: Adds `IDecrypt` (`setSharedBufferBase()`,
      `decrypt()`) and `IDecryptFactory` (`getDecryptChannel()`, `initialize()`, `terminate()`,
      `openSession()`, `closeSession()`) plus `OpenDecryptChannelArgs`
      (`hardware/interfaces/drm/aidl/android/hardware/drm/IDecrypt.aidl`, `IDecryptFactory.aidl`). This
      key-bound channel lets video and audio frames bypass the CDM process. Declared in
      `compatibility_matrix.202704.xml`.
    - **KeyMint V6 post-quantum ML-KEM (`security/keymint/aidl`)**: Unfreezes and bumps KeyMint to V6. Adds
      `MlKemVariant` (`ML_KEM_768 = 1`, `ML_KEM_1024 = 2` in `MlKemVariant.aidl`), `Algorithm::ML_KEM`,
      `KeyPurpose::DECAPSULATE`, `Tag::ML_KEM_VARIANT`, and `ErrorCode::UNSUPPORTED_ML_KEM_VARIANT`.
    - **Host-centric Wi-Fi Aware NAN in Supplicant HAL (`wifi/supplicant/aidl`)**: Adds `ISupplicantNanIface`
      (`ISupplicantNanIface.aidl`), `ISupplicantNanIfaceEventCallback`, and NAN discovery, datapath, pairing,
      and ranging parcelables. Gated at runtime via `wifi.aware.use_supplicant`.
    - **Bluetooth HAL Rust crate and Channel Sounding algorithm library (`bluetooth/`)**: Introduces
      `libbluetooth_hal_rust` (`hardware/interfaces/bluetooth/bluetooth_hal/rust/src/lib.rs`), an asynchronous
      Rust Bluetooth HAL with `OffloadHciProxy`, `RouterActor`, H4 packetizer/rescuer, `timerfd`, and
      RootCanal transport. It is gated by `com.android.bluetooth.bluetooth_hal.flags.bluetooth_hal_rust`
      (`hardware/interfaces/bluetooth/bluetooth_hal/flags/bluetooth_hal.aconfig`). Separately,
      `libbluetooth_ranging_algorithm` (`hardware/interfaces/bluetooth/ranging/aidl/algorithm/Android.bp`) is
      a standalone open-source C++ static library for MUSIC and ZP-IFFT distance estimation in Bluetooth 6.0
      Channel Sounding.
    - **Pure-Rust default AIDL V2 NFC HAL (`nfc/aidl/default`)**: Replaces the default NFC HAL with the Rust
      `android.hardware.nfc-service` binary (`hardware/interfaces/nfc/aidl/default/Android.bp`,
      `src/main.rs`). It serves `INfcAsyncServer` over `libbinder_tokio_rs` and Casimir PDL packet codecs.
    - **System framework `@VintfStability` telemetry and upload contracts
      (`frameworks/hardware/interfaces`)**: Adds `IDebugFileUploadService`
      (`debugfileupload/aidl/android/frameworks/debugfileupload/IDebugFileUploadService.aidl`) for
      `ProfcollectForwardingService` (`RELEASE_ALLOW_PROFCOLLECT_IN_USER` in `cp4a`). `IStats` also adds
      `IVendorPullAtomCallback` (`stats/aidl/android/frameworks/stats/IVendorPullAtomCallback.aidl`,
      `IStats.aidl`) behind `vendor_pulled_atoms_enabled` (`trunk_staging`).
    - **TV MediaQuality display pipeline, GNSS DGNSS, and context-aware vibrator (`tv/mediaquality`, `gnss`,
      `vibrator`)**: `IMediaQuality` adds `DisplayPipelineFeature` (`PIXEL_SHIFT`, `DUAL_LINE_GATE`,
      `VIEWING_ANGLE_COMPENSATION`, `DIRECT_DRIVE_MODE`, `SUPER_FRAME` in `DisplayPipelineFeature.aidl`),
      `isDisplayPipelineFeatureSupported`, and panel-mute APIs under
      `android.media.tv.flags.media_quality_fw_d`. `android.hardware.gnss.gnss_assistance` adds
      `DgnssCorrection.aidl`. `IVibratorManager` bumps to V5 with `CAP_CONTEXT_AWARE_VIBRATION` and
      `setVibrationMetadata(VibrationMetadata)` (`IVibratorManager.aidl`), flagged by
      `android.os.vibrator.context_aware_vibration`.
- **`libmeminfo_page_size` and `cachestat` (`system/memory/libmeminfo`)**: Extracts `kernel_page_size()` into
  a standalone `sdk_version: "current"` static library (`include/meminfo/kernel_page_size.h`) for SDK test and
  Rust callers (such as `libBionicStandardTests` and `libuserfaultfdtest`). It also adds `cachestat`
  (`tools/cachestat.rs`), a Rust CLI wrapper around the Linux `cachestat(2)` syscall.
- **Bump allocator (`system/librustutils`)**: Adds a no-`bumpalo` bump allocator (`Bump`, `OwnRef`, `VecRef`,
  and `Send`-safe `BumpMmap` in `system/librustutils/rustutils/src/bump/mod.rs`).
- **NDK Binder frozen-state callbacks (`frameworks/native/libs/binder/ndk`)**: Adds
  `AIBinder_FrozenStateChangeCallback_new()` and `_delete()` (`include_ndk/android/binder_ibinder.h`,
  `ibinder.cpp`, `libbinder_ndk.map.txt`) at API level 37. Callers register and remove callbacks with
  `AIBinder_addFrozenStateChangeCallback()` and `_removeFrozenStateChangeCallback()` (`binder_ibinder.h`).

### Architecture changes

**HAL versioning, audio system/vendor split, and FCM 202704 updates (`hardware/interfaces`,
`system/hardware/interfaces`).** Four main HAL shifts land across `hardware/interfaces` and
`system/hardware/interfaces`, starting with `compatibility_matrices/compatibility_matrix.202704.xml`.

- **Version bumps**: `android.hardware.security.keymint` updates to `1-6`. `confirmationui`, `gatekeeper`, and
  `android.system.keystore2` V7 (`system/hardware/interfaces/keystore2/aidl/Android.bp`) update to import
  KeyMint V6. `android.hardware.graphics.composer3` updates to `4-6` and adds `vsyncId` to `DisplayCommand`
  (`hardware/interfaces/graphics/composer/aidl/android/hardware/graphics/composer3/DisplayCommand.aidl`) for
  end-to-end FrameTimeline tracing. `android.hardware.vibrator` updates to `1-5`, and
  `android.hardware.wifi.supplicant` updates to `5-6`.
- **NNAPI HAL deprecation**: `android.hardware.neuralnetworks` (`IDevice`) is removed from
  `compatibility_matrix.202704.xml`.
- **Audio AIDL system/vendor split**: `hardware/interfaces/audio/aidl/Android.bp` and
  `system/hardware/interfaces/media/Android.bp` split audio AIDL defaults into `system` and `vendor` variants
  so system components can unfreeze without vendor diamond dependency conflicts. They also introduce
  `audio_hal.fcm_version` `SYSTEM` for pre-202704 behavior. Default AIDL audio effects implementations also
  move into `hardware/interfaces/audio/aidl/default/`.
- **BPF-backed `SystemSuspend` wakelock stats**:
  `system/hardware/interfaces/suspend/aidl/default/WakeLockEntryList.cpp` reads `/sys/fs/bpf/wakeupsources/`
  via the BPF iterator instead of scanning hundreds of sysfs nodes or caching entries. This path is gated by
  `android.bpfprogs.flags.use_bpf_wakeup_sources` and kernel file presence.

**Bionic dynamic linker alias sonames, RELRO sealing, and API 38 syscalls (`bionic`).** Bionic adds ZAPTS
alias sonames, seals static RELRO mappings, exposes API 38 syscalls, and drops legacy ABI code.

- **Linker soname aliases for ZAPTS**: Zygote-Aware Page Table Sharing
  (`RELEASE_ZYGOTE_AWARE_PAGE_TABLE_SHARING`) symlinks multiple logical shared libraries to a composite bundle
  in `/system/lib{64}`. To resolve `DT_NEEDED` mismatches, `soinfo` adds `alias_sonames_`
  (`bionic/linker/linker_soinfo.h`) and `VersionTracker::init_verneed` calls `has_alias_soname()`. Global and
  namespace lookups skip alias matching so vendor processes cannot hijack bundled system libraries. The
  earlier `LD_PREPEND_BUNDLES` subdirectory mechanism was reverted.
- **Static RELRO sealing and MTE tuning**: Static binary initialization now calls `mseal()` on `PT_GNU_RELRO`
  mappings on 64-bit targets (`bionic/libc/bionic/libc_init_static.cpp`), ignoring `ENOSYS` on older kernels.
  MTE configuration (`bionic/libc/bionic/libc_init_mte.cpp`) adds `no_track_malloc_stacks` so `SYNC` and
  `ASYNC` MTE can run without Scudo allocation stack-trace overhead. `android_mallopt` also adds Scudo
  error-info retrieval.
- **New API level 38 syscalls and kernel headers**: `bionic` exposes `membarrier(int, unsigned int, int)`
  (`libc/include/sys/membarrier.h`) and `execveat(int, const char*, ...)` (`libc/include/unistd.h`), both
  guarded by `__INTRODUCED_IN(38)`. It adds C23 `exp10f` and `free_sized`/`free_aligned_sized`, and updates
  UAPI headers to `android-mainline-7.1` (`v7.1`).
- **Legacy cleanup**: The dynamic linker removes text relocation (`DT_TEXTREL`) support and pre-API-23
  `DT_SONAME`/`DT_NEEDED` workarounds. 32-bit `arm` libc removes `ifunc`s, `memcpy.S`, and `kuser_helper`
  usage. `linker.ota_recovery` is added for OTA recovery ramdisks.

**Berberis JIT, signal-safe syscall emulation, and native bridge (`frameworks/libs/binary_translation`,
`native_bridge_support`).** Berberis reworks its `x86_64` optimizing backend and guards syscall transitions
against signal deadlocks.

- **Global SSA and optimizing assembler**: `cpu_emulation/backend/x86_64/ssa.cc` moves `BuildSSA`/`LowerSSA`
  late in `GenCode` and adds global SSA generation (`kUseGlobalSSA`) with basic-block arguments
  (`live_in`/`live_out`). `cpu_emulation/assembler/include/berberis/assembler/x86_32_or_x86_64.h` adds an
  optimizing assembler pass, enabled by default for jump optimizations.
- **Signal-safe runtime transitions and stack guards**: `ScopedEnterTranslationRuntime`
  (`kernel_api/include/berberis/kernel_api/scoped_enter_translation_runtime.h`) wraps emulated syscalls that
  touch non-reentrant runtime state (`rt_sigaction`, `mmap`, `clone3`, etc.). It re-enables guest pending
  signals so arriving signals queue instead of deadlocking inside `HandleHostSignal`.
  `GetStackSizeForTranslation()` (`runtime_primitives/include/berberis/runtime_primitives/host_stack.h`)
  expands the translation host stack from 16 KB to 1 MB with top and bottom `PROT_NONE` guard pages.
- **New syscall emulation and guest denylist**: Berberis adds `clone3` and `execveat` syscall emulation
  (`kernel_api/runtime_bridge.cc`, `exec_emulation.cc`). `native_bridge_support/native_bridge_support.mk` adds
  `libandroid_native_denylist` to `NATIVE_BRIDGE_ORIG_GUEST_LIBS` to enforce NDK API restrictions on
  translated guest services.

**AIDL, VINTF, and FMQ toolchain updates (`system/tools/aidl`, `system/libvintf`, `system/libfmq`).**
`system/tools/aidl/build/aidl_gen_rule.go` generates a synthetic module-level C++ header (`<module>.h` or
`aidl/<module>.h`) defining `AIDL_VERSION_<MODULE_NAME>` for stable C++ and NDK `aidl_interface` modules.
`generate_rust.cpp` fixes tag and variant offset alignment in Rust unions, and NDK/C++ interface hashes move
to `std::string_view`. A prototype `generate_parcel_schema` feature for debuggable builds landed and was
reverted before r2. `system/libvintf` caches `VintfObject::GetAidlAccessorName()` lookups
(`include/vintf/VintfObject.h`), cutting manifest accessor queries by roughly 50x on cache hits.
`system/libfmq` exposes `available_to_write` and `available_to_read` in Rust bindings and opens Rust
visibility to `frameworks/base` and `frameworks/native`.

**Complete removal of ION runtime support (`system/memory/libdmabufheap`, `system/memory/libion`).** Android
17 ends all runtime ION support and requires `/dev/dma_heap/*` for buffer allocation. In
`system/memory/libion/ion.c`, all 13 public `ion_*` symbols are failing ABI stubs. Eleven symbols return `-1`,
while `ion_is_legacy()` and `ion_is_using_modular_heaps()` return `0`. In
`system/memory/libdmabufheap/BufferAllocator.cpp` (`BufferAllocator.h`), `CheckIonSupport()` always returns
`false`, and `MapNameToIonHeap()` is a deprecated no-op.

### Notable integrations

- **`libcore` OpenJDK 25 flag and APIs (`libcore`)**: `libcore/JavaLibrary.bp` adds a
  `RELEASE_LIBCORE_TARGET_JAVA_25` build flag to target Java 25, defaulting to Java 21 when unset. Under
  `ojluni/`, `libcore` imports `java.time` and `jdk.internal.util` updates from `jdk-25.0.3-ga` and
  `jdk.internal.math` from `jdk-25.0.1-ga`. It also imports JDK 25
  `javax.crypto.KDF`/`KDFParameters`/`KDFSpi`/`HKDFParameterSpec`
  (`ojluni/annotations/flagged_api/javax/crypto/KDF.annotated.java`) and JDK 21
  `javax.crypto.KEM`/`KEMSpi`/`DecapsulateException` behind `com.android.libcore.openjdk_25_v3_apis`.
  `java.lang.Process.pid()` (`Process.java`) is exposed under `com.android.libcore.openjdk_25_v2_apis`
  (`Process.annotated.java`).
- **System Rust/C++ utilities (`system/liburingutils`, `system/libueventd-rs`, `system/libsysprop`)**:
  `liburingutils` adds an `eventfd`-based `Stop()` API to wake socket threads cleanly on `SIGTERM`.
  `libueventd-rs` signals initial scan completion in `Watcher` and fixes `Remove` event handling. `libsysprop`
  schematizes USB vendor-feature properties and adds a PCC audit-state sysprop.

## E.4 Native Services & Media

In `android-17.0.0_r2`, graphics splits out its first mainline APEX (`com.android.graphics`) and five new
`external/*` repositories. SurfaceFlinger wires Graphite gating, backpressure, and permission checks into
out-of-process rendering (OOPR). `frameworks/native` also adds a platform OpenXR loader and the Rust
`cpustatsd` daemon.

On the media side, `libapexcodecs` gains Rust-backed Symphonia decoders. `MediaProvider` adds deleted-files
queries, gainmap detection, HEIF transcoding, and photo editing. `LegacyCamera` is removed from the manifest.

### New projects

- **`packages/modules/Graphics` (`com.android.graphics` APEX)** and **`prebuilts/module_sdk/Graphics`**: A new
  mainline module introduces the `com.android.graphics` APEX (`packages/modules/Graphics/apex/Android.bp`,
  `manifest.json`). It builds multilib (`compile_multilib: "both"`), with an initial payload packaging the
  Khronos Vulkan Validation Layers (`libVkLayer_khronos_validation`) and exporting a visible linker namespace
  (`linker.config.json`). `RELEASE_GRAPHICS_MODULE` keeps the module off by default
  (`build/release/flag_declarations/RELEASE_GRAPHICS_MODULE.textproto`, `bool_value: false`, with no `cp*` or
  `trunk_staging` override). Platform `libvulkan` prepares for the split in the legacy loader
  (`frameworks/native/vulkan/libvulkan/layers_extensions.cpp`) and a refactored layer loader
  (`vulkan/libvulkan/layers/DiscoveredLayerLibrary.cpp`). The refactored loader is gated by
  `com.android.graphics.libvulkan.flags.next_gen_vulkan_layers` (`libvulkan_flags.aconfig`). Both loaders scan
  `/apex/com.android.graphics/lib{,64}` and open libraries in the `"com_android_graphics"` exported linker
  namespace.

### New modules

- **Platform OpenXR loader (`frameworks/native/libs/openxr/`)**: Adds an Android fork of the Khronos OpenXR
  loader (`libs/openxr/Android.bp`, `active_runtime.json`, `libopenxr.map.txt`), exposed as `libopenxr` in the
  NDK. The loader strips non-Android and broker paths. It drops JNI wrappers for runtime discovery and
  resolves runtimes natively through `XrEnvironment`, while keeping JNI-based API layer loading. The module
  adds `android.openxr.flags.openxr_loader_flag` (`libs/openxr/openxr_flags.aconfig`), which stays enabled
  only in `trunk_staging`. `openxr_loader_flag` also gates `PackageManagerService`
  (`frameworks/base/services/core/java/com/android/server/pm/PackageManagerService.java`), which registers
  `Settings.Global.OPENXR_RUNTIME_PACKAGE` (`Settings.java`) via
  `mAppsFilter.addDynamicForceQueryablePackage()`.
- **Userspace BPF CPU stats daemon (`frameworks/native/services/cpustats/`)**: Introduces `cpustatsd`, a Rust
  (`edition: "2024"`) daemon (`services/cpustats/Android.bp`, `cpustats.rc`). It runs as `user system` with
  `BPF SYS_NICE PERFMON` capabilities at `SCHED_FIFO` priority 1, started `on property:bpf.progs_loaded=1`.
  The read-only flag `com.android.os.cpustats.cpu_stats_migration_infra_enabled` (`cpustats.aconfig`) gates
  the daemon at compile time, while `cpu_stats_client_migration_enabled` gates clients. `cpustatsd` drains BPF
  CPU-accounting events in an `epoll` loop using per-CPU `sched_process_free` barrier synchronization and
  `timerfd` watermark advancement.
- **Native Memory Budget Manager NDK (`frameworks/native/include/android/memory_budget_manager.h`)**: Exposes
  four NDK APIs (`__INTRODUCED_IN(38)`) backed by cgroup v2 memory events (`memory_budget_manager.h`). These
  are `AMemoryBudgetManager_getPackageCurrentUsageBytes()`,
  `AMemoryBudgetManager_getProcessCurrentUsageBytes()`, `AMemoryBudgetManager_getPackageMemoryEventsFd()`, and
  `AMemoryBudgetManager_getProcessMemoryEventsFd()`. Callers poll the returned file descriptors with `epoll`
  to react when a package or process exceeds its memory budget.
- **Symphonia Rust in-process codecs (`frameworks/av`)**: Adds `C2ApexFlacDec`
  (`media/module/libapexcodecs/C2ApexFlacDec.{h,cpp}`) and `C2ApexMp3Dec`
  (`media/module/libapexcodecs/C2ApexMp3Dec.{h,cpp}`). Both call Symphonia Rust decoder shims under
  `media/module/codecs/flac/symphonia/` and `media/module/codecs/mp3dec/symphonia/`. `ApexCodecsStoreImpl.cpp`
  registers them behind `android.media.swcodec.flags.flac_inproc_software_decoder` and
  `mp3_inproc_software_decoder` (`media/aconfig/swcodec_flags.aconfig`). The `com.android.media.swcodec` APEX
  enables multilib builds under `RELEASE_APEX_CODECS` (enabled in `cp2a` and `trunk_staging`) to serve both
  32-bit and 64-bit `ApexCodecs` clients.
- **Sandboxed native `ImageDecoderSandboxService` (`frameworks/base/services/imagedecoder`)**: Compiles
  `libimagedecoder_sandbox.so` (`Android.bp`, `ImageDecoderService.cpp`) as an isolated native service
  implementing `IImageDecoderService` (`ImageDecoder.java`, `AndroidManifest.xml`). `cp4a` enables
  `image_decoder_allocation_limit`, while `image_decoder_sandbox` stays unlaunched by default.

### Architecture changes

**Out-of-process rendering (OOPR) and RenderEngine Graphite updates (`frameworks/native`).** Building on r1's
`RenderCommandBuffer` scaffolding (`com.android.graphics.libgui.flags.out_of_process_rendering`), r2 wires
OOPR into `SurfaceFlinger` and `libipcrenderbuffer`. The `out_of_process_rendering` flag
(`frameworks/native/libs/gui/libgui_flags.aconfig`) stays disabled by default in `cp4a` and `trunk_staging`,
with no `ENABLED` override in `build/release/`:

- `SurfaceFlinger` constructs `mOoprServer` when OOPR is active and exposes
  `ISurfaceComposer::isGraphiteEnabled()` (`libs/gui/aidl/android/gui/ISurfaceComposer.aidl`,
  `SurfaceComposerClient.h`). ActivityManager checks this method so it skips OOPR on non-Graphite devices.
  `SurfaceFlinger` also requires `android.permission.ACCESS_OUT_OF_PROCESS_RENDERING` on OOPR transactions
  (`libs/gui/LayerStatePermissions.cpp`).
- `TransactionHandler` and `SurfaceFlinger::transactionReadyBufferCheck()` enforce frame-number backpressure
  on non-buffer OOPR updates. `Transaction::takeScreenshot()` adds IPC parceling, and `TransactionState`
  merges `OoprTransaction` lists. In `libipcrenderbuffer`, OOPR adds `OoprOffscreenPass`, unified
  `OoprNode`/`OoprBitmap` caching on Graphite GPU contexts, and SurfaceView hole-punch rewriting.
- `RenderEngine` adds `ro.surface_flinger.renderengine_graphite_vulkan`
  (`services/surfaceflinger/sysprop/SurfaceFlingerProperties.sysprop`) to select Skia's Graphite Vulkan
  backend. It retries transient Vulkan init failures instead of silently falling back to GaneshGL.
  `libs/renderengine/skia/` also adds `SerializedPipelineKeyCache` and `SharedSkiaDiskCache` to persist and
  rebase precompiled pipeline keys across reboots.

**Remote `BLASTBufferQueue` and structured `WindowInfosUpdate` (`frameworks/native`).** Behind
`com.android.graphics.libgui.flags.use_remote_blast_buffer_queue`, `libgui` adds `IBLASTBufferQueue`
(`libs/gui/aidl/android/gui/IBLASTBufferQueue.aidl`) with `setRemote()` and `clearRemote()`. A `SurfaceView`
producer such as `cameraserver` can hand off buffer submission straight to SurfaceFlinger instead of hopping
through the app process. `WindowInfosUpdate` moves from manual C++ parceling to structured AIDL
(`libs/gui/android/gui/WindowInfosUpdate.aidl`). `SurfaceComposerClient::Transaction` adds
`reparentOnBinderDeath()` to detach embedded layers automatically when a parent token dies.

#### Remote BLASTBufferQueue handoff for SurfaceView producers

```mermaid
flowchart LR
    PROD["Producer (e.g., cameraserver)"] -->|"setRemote(remoteBBQ)"| IPC["IBLASTBufferQueue AIDL<br/>(App host BBQ)"]
    IPC -->|"returns BLASTBufferQueueState"| PROD
    PROD -->|"direct buffer transactions"| SF["SurfaceFlinger"]
    PROD -.->|"clearRemote(state) restores host path"| IPC
```

**Lockless `libbinder` `PermissionCache` invalidation (`frameworks/native`).** When
`android.os.binder.flags.invalidate_permission_cache_fix` is enabled, `PermissionCache::checkPermission()`
(`libs/binder/PermissionCache.cpp`) fetches a shared-memory ashmem descriptor from
`IPermissionController::getPermissionInvalidationCacheFd()`
(`libs/binder/include/binder/IPermissionController.h`). It maps the 32-bit version word `PROT_READ` and purges
its local cache without an IPC whenever `system_server` bumps the version.

**HID service FMQ report streaming (`frameworks/native`).** `hidservice` (`services/hidservice/Android.bp`)
allocates `SynchronizedReadWrite` Fast Message Queues (FMQ), polls `hidraw` in the background into 64-byte
packets, and enforces per-device permissions on demand. Behind
`com.android.hardware.input.enable_hid_api_input_reports`, it also enables `FocusTracker` window-focus
monitoring by default.

**Frozen-app codec reclamation and Codec2/MediaMetrics updates (`frameworks/av`).**

- `ResourceManagerServiceNew` (`services/mediaresourcemanager/ResourceManagerServiceNew.cpp`) overrides the
  no-op `ResourceManagerService::onProcessFrozen()` stub (`ResourceManagerService.cpp`). Behind
  `android.media.codec.reclaim_resources_on_process_frozen`, it reclaims codecs asynchronously when an owning
  app freezes. `onProcessFrozen` calls coalesce by PID on a `releaseLoop` background thread using the
  `IComponent` binder plumbed from `Codec2Client` through `CCodec` and `MediaCodec`.
- `C2SoftXheAacEnc` (`media/codec2/components/xhe_aac/C2SoftXheAacEnc.cpp`) gates factory creation on
  `GetApiLevelFull() > 3700000` (`>= 37.1`). This stops the updatable Media SWCodec APEX from exposing the
  encoder on API 37.0 base `/system` `libstagefright` builds that lack its container fixes.
- `C2SoftHevcDec` adds monochrome (4:0:0), 4:2:2, and 4:4:4 profile decoding behind `hevc_400`, `hevc_422`,
  and `hevc_444` (`media/aconfig/swcodec_flags.aconfig`). `CCodec` tracks per-frame local parameters for
  dynamic HDR and AGTM metadata. `codec_fwk.aconfig` adds `adaptive_buffer_batching` and `codec_onerror_ack`.
- `AMessage` adds 15-character Small String Optimization (`mNameLocal[16]`) to avoid heap allocations on
  common keys. `libmediametrics` restores NDK `stubs` and removes
  `com.android.media`/`com.android.media.swcodec` from `apex_available` (`media/libmediametrics/Android.bp`)
  so Mainline trains on Android 14–16 do not hit Binder payload mismatches with `/system/bin/mediametrics`.
  AIDL audio effects move from `frameworks/av/media/libeffects` to `hardware/interfaces/audio/aidl/default`.

**Audio and Camera pipeline updates (`frameworks/av`, `system/media`, `hardware/google/camera`).**
`libaaudio`, `audio_utils` (`ChannelMix`), `AudioFlinger`, and `AudioPolicyManager` add Ambisonics (ACN)
channel masks and trivial up/downmixing. Two flags gate this path:
`com.android.media.aaudio.ambisonics_support_api` and `com.android.media.audioserver.ambisonics_updownmix`.
Audio also adds classic PCM offload `flushFromFrame` and batch playback capture (`capture_offloaded_audio`).
Behind `android.media.audiopolicy.multi_zone_audio` (`cp4a`), `AudioProductStrategy`
(`AudioProductStrategy.h`), `EngineInterface`, and `AudioPolicyManager` (`AudioPolicyManager.cpp`) add
zone-aware matching and UID routing.

On the camera side, `cameraserver` adds `TARGET_LAZY_CAMERASERVER` (`camera/cameraserver/Android.bp`,
`cameraserver_lazy.rc`) to launch on demand for external USB cameras. It adds `camera_freeze_aware` callback
suppression for frozen clients, a `camera1_disable` flag targeting SDK 37+, and
`android.extension.subjectSegmentationPath` dynamic-key filtering (`extension_green_screen`).
`hardware/google/camera` adds a `kLowPower` (`0x8000`) stream configuration mode and separates the Lyric and
EmulatedCamera HAL binary targets.

**Photo Picker, MediaStore, and Media3 updates (`packages/providers/MediaProvider`,
`packages/modules/Media`).**

- `MediaProvider` adds `MediaStore.queryDeletedFiles()` backed by a `deleted_files` SQLite table
  (`enable_deleted_files_api`). It also adds `MediaStore.Images.ImageColumns.HAS_GAIN_MAP`
  (`enable_gainmap_detection`), which `ModernMediaScanner` populates for JPEG, PNG, HEIF, and AVIF.
- Photo Picker adds on-device HEIF-to-JPEG transcoding (`PhotoPickerTranscodeHelper.java`,
  `enable_photopicker_heif_image_transcoding`) and an image editing feature
  (`photopicker/src/com/android/photopicker/features/edit/EditFeature.kt`, `photopicker_image_editing`). It
  also adds location-metadata consent and sharing-aware URIs (`enable_photopicker_location_metadata`),
  Embedded Picker V2.1 launch-tab and selection-bar customization (`enable_embedded_picker_v2_apis`), async
  category/album sync, and semantic-embedding retries.
- `PdfRenderer` exposes native pdfium grayscale rendering as a `@SystemApi`. `Signature` is bundled into the
  `com.android.mediaprovider` APEX (`packages/providers/MediaProvider/apex/Android.bp`), gated by
  `com.android.signature.flags.enable_signature`.
- `packages/modules/Media` deletes the legacy ExoPlayer V2 `MediaParser` implementation and
  `exoplayer-media_apex` dependency in favor of `androidx.media3.media3-extractor`. It also blocks
  PCC/sandboxed processes from publishing `MediaSession2`.

### Notable integrations

- **New Vulkan and OpenCL external dependencies (`external/*`)**: Five new `external/*` repositories land in
  r2. `external/vulkan-utility-libraries` builds `libvulkan_utility_libraries` (`apex_available` for
  `"com.android.graphics"`, `Android.bp`), which `external/vulkan-validation-layers`
  (`libVkLayer_khronos_validation`) links statically for the Graphics APEX. `external/glslang` (`libglslang`)
  provides shader compilation, and `external/vulkan-profiles` (`libvulkan_profiles`) supplies Android baseline
  Vulkan profile headers. `external/vulkan-shader-profiler` builds `libVkLayer_shader_profiler` and
  `vulkan-shader-profiler-runner` with Perfetto instrumentation. `external/opencl-kernel-profiler` installs a
  vendor OpenCL layer (`Khronos/OpenCL/layers/opencl-kernel-profiler.lay`).
- **Unconditional Skia OOPR text (`external/skia`)**: `libskia_renderengine` now links `libft2.so` and
  `libskia_fontations_rust_ffi.so` unconditionally for OOPR text. It drops the
  `out_of_process_rendering_text_support` Soong config variable and the split
  `libskia_renderengine_default`/`libskia_renderengine_oopr` targets.
- **Gfxstream (`hardware/google/gfxstream`) and Mesa3D (`external/mesa3d`)**: Gfxstream adds
  `rcSetDisplayPowerMode`/`rcGetDisplayPowerMode` renderControl commands, `VulkanProtectedMemoryEmulation`
  (`VK_EXT_pipeline_protected_access`), and `U32FeatureInfo`/`VulkanVersionFeatureInfo`. It also updates
  Vulkan headers to v1.4.350 and adds macOS host support via `VK_USE_PLATFORM_METAL_EXT` in Meson, CMake, and
  Bazel. `external/mesa3d` updates `gfxstream` guest format mappings (`DRM_FORMAT_ARGB8888`/`XRGB8888` to
  `VK_FORMAT_B8G8R8A8_UNORM`).

### Removed projects

- **`platform/packages/apps/LegacyCamera`**: Removed from the r2 manifest (`manifest_diff.json`).

## E.5 Runtime

ART extends `.prof` and `.art` app images per process and narrows `.odex` startup `madvise` hints to
profile-guided code. `frameworks/native` adds Zygote-Aware Page Table Sharing (ZAPTS) library bundles.
`system/zygote` (`zygote_next`) adds Rust scaffolding for managed Android apps, RELRO passing, and
`nativebridge` support for native subspecies. In `cp4a` and `trunk_staging`, DEX container v41, JDK 25 builds,
and D8 release mode by default all switch to `true`.

### Architecture changes

**Multi-process `.prof` profiles and `.art` app images (`platform/art`).** ART splits `.prof` and `.art` files
by process (`art/build/flags/art-rw-flags.aconfig`) so multi-process apps do not duplicate unused image pages.
Two flags gate the format: `com.android.art.rw.flags.per_process_profiles_and_app_images` and
`per_process_app_images`:

- `ProfileCompilationInfo` (`art/libprofile/profile/profile_compilation_info.h`) adds `kProcesses` and
  `kProcessStartupClasses` sections. `ProfileSaver` records per-process startup class sets into them.
- `.art` files use a two-level container layout (`art/runtime/oat/image.h`, `image.cc`). A `GlobalImageHeader`
  sits at offset 0, followed by per-process `ImageHeader` slices. A `ProcessMetadata` directory maps process
  names (or the wildcard `"*"`) to slice offsets, and grouped GC bitmaps sit at the end.
- `dex2oat` loops over each process in the profile, purging `ClassLoader`, interned app strings, and heap
  state between slices. At runtime, `ImageSpace::Init` maps only the slice for the active process.

#### Multi-process `.art` container layout

```mermaid
flowchart LR
    GIH["GlobalImageHeader (offset 0)<br/>container metadata & table offset"] --> SLICE1["Process Slice A<br/>(ImageHeader + data)"]
    GIH --> SLICE2["Process Slice B<br/>(ImageHeader + data)"]
    SLICE1 --> PM["ProcessMetadata Directory<br/>(process name or '*' -> slice offsets)"]
    SLICE2 --> PM
    PM --> BMAP["Grouped GC Bitmaps<br/>(end of file)"]
```

**Profile-guided startup `madvise` hints for OAT files (`platform/art`).** `OatHeader` bumps `kOatVersion` to
`281` (`art/runtime/oat/oat.h`) and adds `executable_startup_code_size_` (`oat.h`). During profile-guided
compilation, `OatWriter` records the contiguous startup-method size in the header. At runtime,
`OatFile::GetMadviseRegions()` (`art/runtime/oat/oat_file.cc`) is gated by
`com.android.art.rw.flags.madvise_odex_using_profile` (`art-rw-flags.aconfig`). When enabled, it restricts
`madvise` to the startup code slice and `.data.img.rel.ro` instead of the full `.odex`.

**Zygote-Aware Page Table Sharing (`frameworks/native` + `build/release`).**
`frameworks/native/libs/zygotebundle/Android.bp` defines the `libzygote_bundle` `cc_library_bundle`. It packs
native shared libraries rooted at `app_process`, `JNI_LIBRARIES`, and `PUBLIC_LIBRARIES` so Zygote-forked
processes share page tables. `EARLY_PROCESSES`, `LLNDK_LIBRARIES`, and (temporarily for app compatibility)
`libandroid_runtime` and `libandroidfw` are excluded. `RELEASE_ZYGOTE_AWARE_PAGE_TABLE_SHARING` gates the
build (default `false` in `build/release/flag_declarations/RELEASE_ZYGOTE_AWARE_PAGE_TABLE_SHARING.textproto`,
`true` in `trunk_staging`). At runtime, `system/core/rootdir/init.zapts.rc` snapshots
`persist.device_config.memory_management_native_boot.zapts.ptshare` into `ro.zapts.ptshare`, which
`system/core/rootdir/init.zygote64.rc` exports as `LD_PTSHARE`.

**`system/zygote` (`zygote_next`) managed species scaffolding and native updates.** `system/zygote` adds
managed-app scaffolding and native spawning options:

- A new `species/android-managed/` crate (`libzygote_species_android_managed` in
  `species/android-managed/Android.bp`, `src/lib.rs`, `src/registrar.rs`, `src/arguments.rs`,
  `src/arguments_builder.rs`) re-implements `AndroidRuntime` JVM option building and core JNI registration in
  Rust. `zygote-messages/schemas/messages.fbs` adds matching `SpawnAndroidManaged` and
  `SpawnSubspeciesAndroidManaged` schemas.
- Each `Species` implementation (`android-native`, `lib-app`, `mock`) moves into a `rust_ffi_shared` library.
  `Species::preload()` (`zygote/src/species.rs`) adds single-threaded checks after library loading, and
  `preload()` receives RELRO region fields (`library_relro_path`, `reserved_address`, `reserved_size` in
  `messages.fbs`).
- `AndroidNative` and its subspecies gain `libnativebridge` and `instruction_set` support.
  `zygote/src/server.rs` switches back from `fork()` to `sys::clone3()`, adds `cgroup_uid` targeting
  (`messages.fbs`), and logs `NativeSubspeciesZygoteForked` statsd atoms.

**ART compiler, GC, and language feature updates (`platform/art`, `system/libartpalette`,
`libnativehelper`).**

- `UseCompactObjectHeader()` (`art/runtime/read_barrier_config.h`) gates 32-bit compact object headers on
  `gUseUserfaultfd` and `com.android.art.rw.flags.compact_object_header` (`art-rw-flags.aconfig`).
  Generational CMC is now permanent in `mark_compact.cc`, and `use_generational_cmc` is removed.
- `dex2oat` and `artd` add optional decoupled app images (`--app-image-optional`,
  `optional_app_image_support`, `skip_background_optional_app_image`, `skip_nonowned_optional_app_image`).
  They also add secure `compOS` compilation (`android.content.pm.verified_dexopt`), a `--fast` JIT compiler
  lock in `JitOptions`, and `clear_softrefs_early` GC heuristics (`art-rw-flags.aconfig`).
- `VMRuntime::preloadDexCaches` (`art/runtime/native/dalvik_system_VMRuntime.cc`) now initializes boot-image
  classes outside `art/build/boot/nopreload-classes`. A guard limits it to platforms newer than Android 17
  (`device_api_level >= 38` or an unreleased SDK 37 preview codename).
- Value-class support adds `Object::IsValueObject()`, `System.identityHashCode`, and CAS `VarHandle`
  operations (`com.android.art.flags.value_classes`). Virtual threads add a `VirtualThreadParkedStates` mirror
  class and `VirtualThreadFlag::kForceSwitchInterpreter`.
- `system/libartpalette` adds `PaletteWaitPrivateWithBlockerHint`
  (`system/libartpalette/libartpalette.map.txt`, `art/libartpalette/include/palette/palette.h`) to pass
  blocker-thread priority-inheritance hints on ART `Mutex` contention. `libnativehelper` fixes JNI lifecycle
  bugs in `ScopedCriticalArray`, `ScopedPrimitiveArrayRO`/`RW`, `ScopedUtfChars`, and `ScopedLocalFrame`.

### Notable integrations

- **Runtime release flags (`platform/build/release`)**: In `cp4a` and `trunk_staging`, `RELEASE_USE_DEX_V41`,
  `RELEASE_BUILD_WITH_JDK_25`, and `RELEASE_D8_RELEASE_MODE_BY_DEFAULT` are all `true`
  (`build/release/flag_values/cp4a/`). This makes DEX container v41, JDK 25 builds, and D8 release mode
  standard on the r2 train. `RELEASE_DEPRECATE_RUNTIME_APEX` stays `false` by default
  (`flag_declarations/RELEASE_DEPRECATE_RUNTIME_APEX.textproto`).
- **APEX mounting and permission checks (`system/apex`)**: `apexd` removes the launched
  `erofs_file_backed_mount`, `mount_before_data`, `microdroid_no_loop_device`, and
  `RELEASE_AVF_ENABLE_EARLY_VM` flags. EROFS file-backed mounts check block-device major IDs via
  `IsFileOnPhysicalBlockDevice` to reject OverlayFS mismatches and re-enable Direct I/O under
  `apexd.config.erofs_file_backed_mount.use_dio` (`apexd/apexd.cpp`). To close a TOCTOU window in
  `InstallPackage`, `apexd` copies unpinned APEXes before re-verifying them. It also mounts pinned APEX
  DM-linear devices read-only, rejects path-traversal characters in Binder-supplied APEX names, and restricts
  OTA methods to `system`/`root` UIDs. `MediaHostTest` raises its Media JAR cap from 800 KB to 900 KB for
  Media3 extractors.

## E.6 Framework Core

Compared with `android-17.0.0_r1`, `r2` defines Android 17 minor SDK constants (`37.1` and `37.2`) in
`frameworks/base` and updates `build/release` configs to `cp4a`. `SystemServer` adds three services for native
window focus, gesture intents, and on-device power attribution. `ActivityManagerService` expands
`MemoryLimiter`, adds Perfetto process-state dumps, and blocks spoofed `PendingIntent` fill-ins. Mainline
`SdkExtensions` bumps to versions 23 and 24.

### New modules

Three system services join `SystemServer` in `android-17.0.0_r2`:

- **WindowManagerNativeService & FocusNotificationController**: A standalone `"window_native"` Binder service
  exposes `IWindowManagerNative` (`frameworks/base/core/java/android/view/IWindowManagerNative.aidl`) and
  `IFocusListener` (`IFocusListener.aidl`). `WindowManagerNativeService` registers separately from
  `IWindowManager`, enforces `MONITOR_INPUT`, and is gated by
  `com.android.hardware.input.enable_hid_api_input_reports` (`WindowManagerNativeService.java`). Native and
  Rust daemons such as `hidservice` use it to track per-display window focus and focused-display changes
  without pulling in `IWindowManager`
  (`frameworks/base/services/core/java/com/android/server/wm/WindowManagerNativeService.java`,
  `FocusNotificationController.java`).
- **GestureIntentService**: A gesture-intent lifecycle service
  (`frameworks/base/services/java/com/android/server/SystemServer.java`,
  `Context.GESTURE_INTENT_SERVICE = "gesture_intent"` at `Context.java`). Both
  `android.view.flags.Flags.enableGestureIntent()` and `R.bool.config_enableGestureIntentService` must be true
  to start it.
- **PowerAttributionService**: An early-boot service
  (`com.android.server.power.stats.attribution.PowerAttributionService`) started before
  `ActivityManagerService` (`SystemServer.java`). `android.bpfprogs.flags.Flags.wattsonOnDevice()` gates it
  for Wattson on-device energy attribution.

### Architecture changes

**SDK minor-version constants (`37.1` / `37.2`, `CINNAMON_BUN_1` / `CINNAMON_BUN_2`, `cp3a` / `cp4a`).**
Android 17 keeps `Build.VERSION_CODES.CINNAMON_BUN = 37` (`frameworks/base/core/java/android/os/Build.java`)
and `VERSION_CODES_FULL.CINNAMON_BUN = 3700000` (`Build.java`). `r2` adds two minor-release constants to
`Build.VERSION_CODES_FULL`:

- `CINNAMON_BUN_1 = 3700001` (`Build.java`) for Android 17 minor release 1 (`37.1`).
- `CINNAMON_BUN_2 = 3700002` (`Build.java`) for Android 17 minor release 2 (`37.2`), with Android 37.2
  resource finalization in `frameworks/base`.
- In `build/release`, `release_config_map.textproto` moves `aosp_current` from `cp2a` to `cp4a`. `cp3a`
  inherits `mainline_2026_07` and `cp2a` (`release_configs/cp3a.textproto`), and `cp4a` inherits
  `mainline_2026_09` and `cp3a` (`release_configs/cp4a.textproto`).

**ActivityManager `MemoryLimiter` expansion and manifest memory budgets.** `MemoryLimiter`
(`frameworks/base/services/core/java/com/android/server/am/MemoryLimiter.java`) grows from a prototype into a
full cgroup and budget enforcer in AMS:

- It adds UID-level limits alongside per-process limit stacks, exempts `pmgd` targets, records `AppExitInfo`
  kill reasons, and logs `statsd` atoms. In
  `frameworks/base/services/core/jni/com_android_server_am_MemoryLimiter.cpp`, `mMemWatcher` watches
  `memory.events.local` only for `kMemoryHigh` (`kSwapMax` is unwatched, and `getEventCount(kSwapMax)` returns
  `0`). On breach, `handle_modify()` switches `Monitor::run()` to 30-second `RED_POLL_PERIOD_MS` polling.
- Behind `com.android.server.am.memory_limiter_sets_memory_budget`, it applies `ManifestMemoryBudgets` capped
  at system ceilings and recalculates them with `WindowMetrics` on display changes.
- Behind `android.app.memory_budgets_enabled`, `getMemoryBudgets(ApplicationInfo)` moves from
  `ApplicationInfo` to `PackageManager`. `ApplicationInfo` caches the result to skip repeated Binder calls.

**AMS tracing, `OomAdjuster` offloading, and `PendingIntent` creator checks.** AMS adds trace sources,
background stats updates, and deadlock/spoofing fixes:

- `ProcessStateDataSource`
  (`frameworks/base/services/core/java/com/android/server/am/ProcessStateDataSource.java`) adds the
  `"android.process_state"` Perfetto trace-stop dump. It emits `AndroidProcessStateSnapshot` (PID, UID,
  `proc_state`, OOM score, capability flags) and `AndroidFreezerStateSnapshot`, plus named Perfetto tracks for
  `freezer`, `broadcast`, `proc_lifecycle`, and `proc_state`.
- `OomAdjuster` adds `ProcStatsUpdater` (`ProcStatsUpdaterImpl.java`, flag
  `com.android.server.am.offload_association_state_tracking`). It moves `AssociationState` tracking and
  process-stats updates onto a dedicated `OomAdjuster:procstats` background thread.
- AMS releases its lock across freezer JNI calls to avoid deadlocks and caches display-to-user mappings. It
  also disables the `isCreatorSameAsTarget` shortcut on `PendingIntent` `fillIn` paths so spoofed fill-in
  components cannot skip creator-token stamping.

**Optimized self-broadcast delivery (`frameworks/base`).** Behind
`com.android.server.am.Flags.downgradeSelfBroadcasts()` (`broadcasts_flags.aconfig`, enabled `READ_ONLY` in
`cp4a`), `BroadcastQueueImpl.enqueueBroadcastLocked()` (`BroadcastQueueImpl.java`) checks
`BroadcastRecord.isSelfBroadcast()` (`BroadcastRecord.java`). It matches when every non-skipped receiver runs
in the sender's process and `callingUid == realCallingUid`. `BroadcastQueueImpl.redirectSelfBroadcastLocked()`
(`BroadcastQueueImpl.java`) then bypasses server queuing and sends a `SelfBroadcastData` parcelable
(`frameworks/base/core/java/android/app/SelfBroadcastData.aidl`) via oneway
`IApplicationThread.scheduleSelfBroadcast()` (`ActivityThread.java`).

The server also records the entry in `BroadcastHistory.mSelfBroadcastHistory` (`BroadcastHistory.java`). On
the client side, `SelfBroadcastQueue` (`frameworks/base/core/java/android/app/SelfBroadcastQueue.java`) runs
receivers on the main `Looper`. It pairs with `ReceiverFinishController`
(`frameworks/base/core/java/android/content/ReceiverFinishController.java`) to handle receiver completion
locally without Binder finish IPCs. `SelfBroadcastFinishController` tracks ordered deliveries on `mHandler`,
whereas `NO_OP_FINISH_CONTROLLER` skips tracking for unordered non-`resultTo` receivers and final `resultTo`
delivery.

**WindowManager, DisplayManager, and InputManager updates.**

- **Trusted presentation and touch passthrough**: `TrustedPresentationThresholds` adds
  `SIGNAL_MODE_VERIFIED_TRANSPARENT_REGION`. `SurfaceControlViewHost` and `ViewRootImpl` add touch-passthrough
  APIs behind `com.android.window.flags.verified_transparent_region_for_tpl`.
- **Desktop windowing and PiP updates**: WindowManager Shell keeps desktop tiling across display rotations and
  supports minimizing and closing desktop tasks. It also removes the desktop status bar input layer. `Task`
  adds `canOrganizedChildTaskOverrideBounds`. WM cleans up task-level letterbox state when a task vanishes and
  adds a PiP CTA overlay menu.
- **Tree-based split (`SplitMode`)**: WindowManager Shell introduces a `ContainerHierarchy`-based split mode
  (`SplitMode.kt`, `SplitHierarchyManager.kt`) supporting up to `MAX_ALLOWED_TASKS = 3` concurrent tasks
  (`SplitLayoutManager.kt`). `DefaultSplitTreeGenerator` (`SplitTreeGenerator.kt`) builds recursive
  `SplitLayoutNode.Branch`/`Leaf` trees (`SplitLayoutNode.kt`). `SplitLayoutManager` then emits cropped
  multi-divider `LayoutResult` updates to `SplitDividerController` (`SplitDividerController.kt`).
- **Display brightness range overrides and thermal floors**: `DisplayManager.setBrightnessRangeOverride`
  (`BrightnessRangeOverrideRequest`, requiring `CONTROL_DISPLAY_BRIGHTNESS`) enforces reason-keyed min/max
  brightness bounds behind `com.android.server.display.feature.flags.min_brightness_override_enabled`.
  `BrightnessPowerModifier` adds per-thermal-level brightness floors. `DisplayManager` also adds Multi-Point
  auto-brightness configs, ColorFilter luminance/HDR limits, and renames `VRR` to `ARR`.
- **Display event diffing and 4-tier topology store**: `LogicalDisplayEventController`
  (`LogicalDisplayEventController.java`) tracks per-display and display-group event masks for
  `LogicalDisplayMapper`. `DisplayTopologyStoreManager` (`DisplayTopologyStoreManager.java`) stores topologies
  across `vendor`, `product`, `system`, and `user` tiers, adding the `system` MRU tier behind
  `last_used_topologies_store` (`cp4a`).
- **Shared-surface transitions and launch strict mode**: `SharedSurfaceAnimationManager`
  (`SharedSurfaceAnimationManager.java`) coordinates with `ViewRootImpl`'s `SharedAnimationController`
  (`SharedAnimationController.java`) behind `shared_surface_transition_animation` (`trunk_staging`).
  `ActivityLaunchStrictModeController` (`ActivityLaunchStrictModeController.java`) reports task trampolines
  (`TaskTrampolineDetector.java`, `trampoline_tracing` in `cp3a`) and aborted background starts
  (`BackgroundActivityStartController.java`, `bal_report_aborted_activity_starts` in `cp4a`).
- **Parallel `onBootPhase()` dispatch**: `SystemServiceManager.startBootPhase()` (`SystemServiceManager.java`,
  `parallelize_onbootphase` in `cp3a`/`cp4a`) runs non-serial services on `SystemServerInitThreadPool` unless
  `ro.system_settings.service.disable_parallelize_onbootphase` is set.
- **VirtualTouchpad and input topology sync**: `InputManager` adds `VirtualTouchpad`
  (`frameworks/base/core/java/android/hardware/input/VirtualTouchpad.java`, flag
  `com.android.hardware.input.enable_virtual_touchpad_api`) for multi-touch emulation. It routes
  `DisplayTopology` updates through `InputReader::onDisplayTopologyChanged` so topology changes stay in sync
  with input events. It also disables mouse pointer auto-fade by default, makes lights-out mode display-aware,
  and adds a flag for `Global Keyboard Window Navigation`.

**`FeatureFlagsService` removal and `ProtoLog` dual-registration.** With platform flags migrated to `aconfigd`
(`ConfigInfrastructure`), `SystemServer.java` removes `com.android.server.flags.FeatureFlagsService`.
`ProtoLogConfigurationServiceImpl` now receives `mSystemContext` and publishes under both
`Context.PROTOLOG_SERVICE` (`"protolog"`, `Context.java`) and `Context.PROTOLOG_CONFIGURATION_SERVICE`
(`SystemServer.java`).

### Notable integrations

**`SdkExtensions` bumped to versions 23 and 24.** `packages/modules/SdkExtensions` updates
`gen_sdk/extensions_db.textpb` to version **23** and version **24** across mainline modules (`EXT_SERVICES`
stays at 20). It also updates `sdk-extensions-info.xml` to backport `HAS_GAIN_MAP` to SDK `U` and
file-deletion APIs to Android `S`.

**Core looper diagnostics and Ravenwood host tests.** `LooperDoctor`
(`android.os.message_queue_monitoring_enabled`) attaches to `IoThread`, `FgThread`, `DisplayThread`, and
`UiThread` to catch handler-thread stalls. `Transition` adds `@RavenwoodKeepPartialClass` for partial
host-test support (`Transition.java`), though `ravenwood-framework-policies.txt` still keeps
`package android.transition throw`.

## E.7 Framework Services

In `android-17.0.0_r2`, a new updatable `Files` Mainline module (`com.android.files` APEX) arrives to replace
`DocumentsUI`. `Scheduling` adds a centralized `RebootScheduler` system service, while `frameworks/base` adds
`DataLeakPreventionService` and expands `AppInteractionManagerService`. `Profiling` lands a configurable
AST-based anomaly rule engine. `StatsD` adds `JourneyMetric`, and `UprobeStats` introduces a `libbpf-rs`
loader.

### New projects

**`packages/modules/Files` (`com.android.files` APEX & `FilesApp`)** and **`prebuilts/module_sdk/Files`**.
Android 17 r2 adds `packages/modules/Files`, an updatable Kotlin and Jetpack Compose file manager (`FilesApp`,
package `com.android.filesapp`, `min_sdk_version: "36"`, `target_sdk_version: "37"`). `FilesApp` is packaged
inside the compressible `com.android.files` APEX (`packages/modules/Files/apex/Android.bp`).

- **Build-flag gating and `DocumentsUI` replacement.** `com.android.files` is disabled by default behind
  `RELEASE_FILES_MODULE` (`bool_value: false` in
  `build/release/flag_declarations/RELEASE_FILES_MODULE.textproto`). Product makefiles
  (`build/make/target/product/generic/Android.bp`, `handheld_system.mk`, `base_system.mk`) enforce strict
  mutual exclusion so a build includes either `com.android.files` or `DocumentsUI`, never both.
  `prebuilts/module_sdk/Files` enters the manifest as an initial empty placeholder repository.
- **Layered and plugin architecture.** `packages/modules/Files/Android.bp` isolates UI plugins from the
  backend and core shell. `FilesAppGlobalShared` holds shared models, and `FilesAppClientShared` provides
  shared Compose UI. `FilesAppServiceLocal` hosts `LocalBoundService` (`LocalBoundService.kt`) and
  `LocalServiceImpl` (`LocalServiceImpl.kt`), whose `query()` still returns an empty `PagingSource` stub. It
  also runs an in-memory Room 3 `CacheDatabase` (`CacheDatabase.kt`, with an on-disk database planned via
  `ServiceModule.kt`) and Paging 3. `FilesAppProviderLocal` provides `LocalDocumentsProvider`
  (`LocalDocumentsProvider.kt`). Its `queryRoots()` returns an empty cursor to stay hidden from the picker
  sidebar. It scaffolds `FileSystemDocumentHandler` (`createUniqueFile`/`createUniqueDirectory`) and
  `MediaDocumentHandler` (`TODO` stub), while `openDocument`/`deleteDocument` and other document ops throw
  `UnsupportedOperationException` stubs in r2.
- **Hilt-multibound plugins and lint checks.** Nine isolated plugin libraries (`Delete`, `Directory`,
  `PickerSaver`, `Preview`, `Recents`, `Roots`, `Search`, `SelectionTitle`, `UserSwitch`) register
  `PluginSpec` entries only through `PluginsModule` (`@PluginRegistry`, `PluginsModule.kt`) into
  `PluginManager` (`PluginManager.kt`). `PluginManager` computes a `@NavParent` `RouteGraph` and adaptive
  desktop or mobile slot visibility. Soong rules (`Android.bp`) prohibit plugins from depending on
  `FilesAppCore`. Custom lint checks (`FilesAppLintChecks`, e.g., `PluginRegistryUsageDetector.kt`) forbid
  registering `@PluginRegistry` or `@Provides @IntoSet PluginSpec` outside `PluginsModule.kt` and
  `PluginManager.kt`.
- **Picker ingress and `DocumentsContract` decoupling.** `PickActivity` (`AndroidManifest.xml`) declares
  `GET_CONTENT` at `android:priority="130"` (set higher than `DocumentsUI`'s `TrampolineActivity`) and
  `OPEN_DOCUMENT`, `CREATE_DOCUMENT`, and `OPEN_DOCUMENT_TREE` at `priority="110"`. To prepare for moving
  `DocumentsContract` and `DocumentsProvider` into the `Files` module, `frameworks/base` moved `@Hide` helpers
  (`matchSearchQueryArguments`, `getHandledQueryArguments`, `openImageThumbnail`) to
  `com.android.internal.content.FileSystemProvider`
  (`core/java/com/android/internal/content/storage/FileSystemProvider.java`). `DocumentsUI` and
  `DownloadProvider` removed those `@Hide` callsites.

#### `FilesApp` layered module and Hilt plugin architecture (`packages/modules/Files/Android.bp`)

```mermaid
flowchart TD
    Core["FilesAppCore<br/>(MainActivity, PickActivity, PluginManager)"]
    Plugins["9 FilesAppPlugin* Libraries<br/>(Delete, Directory, Preview, Roots, Search, ...)"]
    ClientShared["FilesAppClientShared<br/>(Shared Composables & Glide)"]
    ProviderLocal["FilesAppProviderLocal<br/>(LocalDocumentsProvider)"]
    ServiceLocal["FilesAppServiceLocal<br/>(LocalBoundService, Room3 CacheDatabase, Paging3)"]
    GlobalShared["FilesAppGlobalShared<br/>(Data models & resources)"]

    Core --> Plugins
    Core --> ClientShared
    Core --> ProviderLocal
    Core --> ServiceLocal
    Plugins --> ClientShared
    ClientShared --> GlobalShared
    ProviderLocal --> GlobalShared
    ServiceLocal --> GlobalShared
```

### New modules

**RebootScheduler (`packages/modules/Scheduling`).** `Scheduling` introduces a centralized privileged reboot
service (`RebootSchedulerManager` at `@SystemService("reboot_scheduler")`,
`packages/modules/Scheduling/framework/java/android/scheduling/RebootSchedulerManager.java`). It is gated by
`com.android.scheduling.flags.enable_reboot_scheduler_implementation` and requires
`Manifest.permission.REBOOT`.

- `RebootSchedulerManager` exposes `scheduleReboot`, `cancelReboot`, `getScheduledReboot`, and unified
  `RebootWindow` get/set APIs. It randomizes reboot timing inside the configured window and supports
  `RebootRequestUrgency` levels.
- `RebootScheduler` evaluates pluggable preconditions via `RebootEvaluationCoordinator`
  (`ChargingRequiredCondition`, `NoAlarmInTenMinutesCondition`, `DeviceNotInCallCondition`,
  `DeviceNotInSosModeCondition`, `DeviceIdleCondition`, `MinimumBatteryLevelMonitor`,
  `MinimumStorageSpaceMonitor`, `NetworkAvailabilityCondition`). The service integrates
  `LskfPreparationMonitor` and SIM PIN replay preparation. It notifies clients asynchronously via
  `RebootSchedulerListenerService` and persists active requests and windows across reboots in protobuf storage
  (`RebootSchedulerDataStore`).

**DataLeakPreventionService (`frameworks/base`).** `SystemServer.java` starts this service behind
`android.app.dataleakprevention.flags.Flags.enableDataLeakPrevention()`. It exposes `@SystemApi`
`DataLeakPreventionManager` (`Context.DATA_LEAK_PREVENTION_SERVICE = "data_leak_prevention"` at
`Context.java`, `IDataLeakPreventionManager.aidl`). `DataLeakPreventionManager` evaluates content URI access
(`CheckContentUriAccessParams`), URI operations (`CheckContentUriOperationParams` for copy, move, zip),
storage destinations, and printing actions.

**AppInteractionManagerService and PermissionController UI (`frameworks/base`,
`packages/modules/Permission`).** `AppInteractionManagerService` (`SystemServer.java`,
`Context.APP_INTERACTION_SERVICE = "app_interaction"` at `Context.java`) adds `AppInteractionSession` creation
and update APIs. It also wires sessions into `ExecuteAppFunctionRequest`, gated by
`android.permission.flags.app_interaction_access_control_enabled`. `PermissionController` refactors its
`AppFunction` packages into `appinteraction` (`ManageAccess`, `InteractorList`, `TargetAccess`, clickable
timeline targets, and `AppInteractionManagerCompat`).

**Additional `SystemServer` services and flag graduations.**

- **ClockManagerService** (`SystemServer.java`, `ClockManagerService.java`), gated by
  `android.app.Flags.clockManagerService()`, backing SystemUI's `clock_modernization` (`cp4a`) via
  `IClockManagerService`.
- **Battery, agent icon, and People linkage services**: `BatteryService` (`BatteryService.java`) adds filtered
  `IBatteryStateListener` callbacks behind `android.os.battery_state_change_listener` (`trunk_staging`).
  `StatusBarManagerService.setAgentTask()` (`StatusBarManagerService.java`) handles `AgentTaskUpdate`
  (`android.agenticon`, `status_bar_agent_icon_egress` in `trunk_staging`). `PeopleService` adds
  `EntityLinkageManager` (`EntityLinkageManager.java`) and `EntityLinkageSyncManager` to cache contact,
  shortcut, and app-package edges in SQLite.
- **Multi-user `cp3a`/`cp4a` expansions (`UserManagerService`, `MultiuserComplianceLogger`)**:
  `UserManagerService` (`UserManagerService.java`) enables `private_profiles_for_all` (`cp3a`/`cp4a`) and
  `disable_precreated_users` (`cp4a`). It also publishes `MultiuserComplianceLogger`
  (`MultiuserComplianceLogger.java`, `UserManagerService.java`, `multiuser_compliance_logger_service` in
  `cp4a`) to log HSU non-compliance.
- **ContentSafetyManagerService** (`SystemServer.java`, `Context.CONTENT_SAFETY_SERVICE = "content_safety"` at
  `Context.java`), gated by `android.app.contentsafety.flags.Flags.enableContentsafety()`.
  `ContentRestrictionService` remains at `SystemServer.java`, while `PermissionController` renames the
  `CONTENT_RESTRICTION` role's action and permission to `BIND_CONTENT_SAFETY_SERVICE`.
- **HidPermissionManagerService** (`SystemServer.java`), gated by `com.android.hardware.input.Flags.hidApi()`.
  It ships with `@PermissionManuallyEnforced` `IHidManager.getGrantedPermissions` and `updatePermission`
  administrative APIs restricted to `SYSTEM_UID`.
- **SafetyEvaluatorManagerService** (`SystemServer.java`,
  `Context.SAFETY_EVALUATOR_SERVICE = "safety_evaluator_manager"` at `Context.java`). This OEM opt-in service
  starts only when `R.string.config_defaultSafetyEvaluatorService` is overlaid.
- Several services added behind flags in `r1` drop their launch guards in `SystemServer.java` and now start
  unconditionally when configured: `PccSandboxManagerService` (`1887`), `SerialManagerService` (`2594`),
  `AnomalyDetectorService` / `SignalCollectorService`, `UprobeStatsService`, and `TradeInModeService`.

### Architecture changes

**Registered App Stores (`[RAS]`) across PackageManager, JobScheduler, and PackageInstaller.** Android 17 r2
adds full lifecycle support for registered app stores (`android.permission.flags.registered_app_store`):

- `PackageManager` adds `@SystemApi` `isQualifiedRegisteredAppStore(String)` and
  `isInstallingRegisteredAppStore(...)`. `RegisteredAppStoreController` and
  `RegisteredAppStoreAllowlistConnector` back these APIs with certificate lineage verification, multi-user
  profile unlocking, region support tracking, reboot-persisted transition state, and
  `pm list registered-app-stores`.
- `JobInfo.setCategory(CATEGORY_APP_UPDATES)` lets registered app stores exempt update jobs from app standby.
- `PackageInstaller` gates its registered app store UI and three-button sideloading confirmation screen to
  `Build.VERSION.SDK_INT_FULL > Build.VERSION_CODES_FULL.CINNAMON_BUN_1` (`37.2+`).

**Search Engine Role (`ROLE_SEARCH_ENGINE`).** `packages/modules/Permission` defines
`RoleManager.ROLE_SEARCH_ENGINE` and `SearchEngineRoleBehavior` behind
`android.permission.flags.search_engine_role_enabled`. `SearchManager` (`frameworks/base`) adds `@SystemApi`
methods (`setSearchRoleAvailability`, `isSearchRoleAvailable`, `getUserSetupSearchEngineRoleHolder`,
`setUserSetupSearchEngineRoleHolder`, and availability listeners) to manage regional search-engine
switchability.

**Profiling Pulse Flexible Rule Engine (`packages/modules/Profiling`).** `Profiling` adds a configurable
AST-based anomaly detection engine (`FlexibleRuleDetector`) behind
`android.os.profiling.anomaly.beta.flags.anomaly_detector_rule_engine`:

- `@SystemApi` `AstNode` and `RuleDataSource` facades (`AstNodeParcel.aidl`, `RuleDataSourceParcel.aidl`)
  carry `CONDITION_TYPE_FLEXIBLE_RULE` rules over IPC without opaque byte arrays.
- `EvaluationNodeFactory` evaluates rule trees (math, logic, relational, stateful aggregation/time-bucketing,
  `SystemConstantNode`) fed by `StatsdAtomCollector`. `FlexibleRuleDetector` supports `ACTION_TYPE_CRASH` and
  `ACTION_TYPE_KILL` anomaly treatments.
- `Profiling` removes all `@FlaggedApi` annotations and runtime usages of `anomaly_detector_core_c` (its flag
  declaration remains in `anomaly-detector/flags/flags.aconfig`). Base `AnomalyDetectorService` is now enabled
  by default.

**UprobeStats `libbpf-rs` loader, JIT cookie filtering, and `GenericInstrumentationV2`
(`packages/modules/UprobeStats`).**

- A new Rust `libbpf-rs` loader (`bpf/loader/uprobestatsbpfload.rs`) pins programs to
  `/sys/fs/bpf/uprobestats/` with fixed `AID_UPROBESTATS` ownership and daisy-chains `/system/bin/bpfloader`.
  It is switched via `RELEASE_UPROBESTATS_LIBBPF` (`false` by default in
  `build/release/flag_declarations/RELEASE_UPROBESTATS_LIBBPF.textproto`, and set to `true` in `cp4a` via
  `build/release/flag_values/cp4a/RELEASE_UPROBESTATS_LIBBPF.textproto`), and wired in
  `packages/modules/UprobeStats/apex/Android.bp`.
- Kernel-side `should_filter_probe` decodes uprobe attach cookies (stripping ARM64 TBI/MTE pointer tags) to
  prevent cross-talk on multiplexed JIT stubs. `GenericInstrumentationV2.c` and `AidlMethodMapping` (behind
  `com.android.uprobestats.flags.generic_instrumentation`) extract primitive, `String`, and array arguments
  directly.
- `UprobeStats` removes the `nfc_transceive` flag and enables `NfcTransceive` instrumentation unconditionally,
  including on user builds.

**StatsD `JourneyMetric`, `AsyncQueue`, and unconditional `io_uring` (`packages/modules/StatsD`).**

- `JourneyMetricProducer` tracks multi-step Critical User Journeys using join keys, required/excluded event
  groups, `uid_fields`, and `max_events_per_journey` guardrails.
- `StatsD` moves metric pulls and state/config updates off the main lock onto `AsyncQueue`. It adds system
  suspend/wakeup awareness and introduces `AStatsEvent_setTimestampNanos` and
  `StatsEvent.Builder.setTimestampNanos`.
- `StatsD` removes the `use_iouring_socket_listener` flag so the `io_uring` socket listener activates
  unconditionally on API 37+ when runtime support is present (`statsd/src/main.cpp`). `IStats` also adds
  `IVendorPullAtomCallback` (`vendor_pulled_atoms_enabled` in `trunk_staging`, Section E.3), while
  `ProfcollectForwardingService` (`ProfcollectForwardingService.java`, `RELEASE_ALLOW_PROFCOLLECT_IN_USER` in
  `cp4a`) binds `IDebugFileUploadService` on user builds.

**ConfigInfrastructure flag grouping and boot-loop counter (`packages/modules/ConfigInfrastructure`).**

- `aconfigd` extracts flag-grouping metadata into `/metadata/aconfig/maps/<container>.group.pb` (flag
  `com.android.aconfig.flags.enable_aconfig_flag_grouping`). It propagates group-flag overrides to member
  flags across containers and rejects direct member overrides (`CannotOverrideMemberFlag`). `aflags` adds
  tree-view support for these groups.
- `system-aconfigd` records early-boot attempts in `/metadata/aconfig/flags/boot_count.pb`. The counter resets
  on fingerprint changes and clears when `sys.boot_completed=1`. `aconfigd` also adds `update_bootloader()`
  (`storage_files_manager.rs`, `aconfigd.rs`), gated by `enable_bootloader_sync` (`cp3a`/`cp4a`), to sync
  `kcmdline.*` properties when `kcmdline.loaded=1`.
- `ConfigInfrastructure` adds `DeviceConfig.NAMESPACE_PERSONAL_CONTEXT` (`public_apis`) and removes the legacy
  `enable_aconfigd_from_mainline` and `enable_aconfig_storage_daemon` flags.

**HealthFitness Shared UID, dynamic pagination, and multi-user lifecycle (`packages/modules/HealthFitness`).**

- `HealthFitness` adds Shared UID permission aggregation and rationale/revocation routing
  (`com.android.healthfitness.flags.shared_uid_support` beta flag).
- It implements sample-count-based dynamic reads (`dynamic_reads_v2`,
  `flags/healthfitness-mainline-beta-flags.aconfig`) and Change Logs pagination (`change_logs_pagination_v2`).
  It exposes `ACTION_SHOW_HEALTH_PERMISSIONS` (`show_health_permissions` beta flag), scopes
  `HealthConnectInjector` per user (`multi_user_support` beta flag), and computes distance and calories from
  the native step sensor (`distance_and_calories_tracking_enabled`).

**IntentResolver slimming and Tap-to-Share (`packages/modules/IntentResolver`).** `IntentResolver` removes
`ResolverActivity` (along with `ResolverViewModel` and `ResolverMultiProfilePagerAdapter`) and
`IntentForwarderActivity` to focus exclusively on Sharesheet (`ChooserActivity`). It also adds Tap-to-Share
onboarding notifications and education (`TapShareController`, `TapToShareNotificationInteractor`).

### Notable integrations

**ContactsProvider `PeopleProvider`, `PeopleContract`, and `PeopleMaintenanceJobService`.** Behind
`android.provider.enable_people_contract` (`frameworks/base/core/java/android/provider/flags.aconfig`, enabled
`READ_ONLY` in `cp4a`), `ContactsProvider` adds `PeopleProvider`
(`packages/providers/ContactsProvider/src/com/android/providers/contacts/people/PeopleProvider.java`). This
read-only hub uses `PeopleContract` (`frameworks/base/core/java/android/provider/PeopleContract.java`) and
`PeopleContractInternal` (`frameworks/base/core/java/android/provider/PeopleContractInternal.java`).
`PeopleProvider` omits manifest `readPermission` and `writePermission` attributes (`AndroidManifest.xml`).
Instead, `PeopleProviderDelegate.enforceManageContactsPermissions()` (`PeopleProviderDelegate.java`) checks
`MANAGE_CONTACTS` or `READ_CONTACTS` on `query()` and `call()`.

`PeopleMaintenanceJobService` (`PeopleMaintenanceJobService.java`) runs `JobScheduler` background backfills
for `PeopleProvider`. `ContactsProvider2` also adds a second `<provider>` entry (`AndroidManifest.xml`) under
`fix_wm_deadlock_in_content_uri_permission_apis` that calls `setReadPermission()` and `setWritePermission()`
in `onCreate()` (`ContactsProvider2.java`). `ContactsProvider` also adds `COLOR` and `color_flags` schema
support.

**DownloadProvider network restrictions.** `DownloadProvider` adds `ACCESS_LOCAL_NETWORK`,
`USE_LOOPBACK_INTERFACE` (supporting CTS local HTTP servers under `full_loopback_protections_enabled`), and a
network security configuration.

**Private Compute Core (PCC) 180-day egress reminder and Privacy Dashboard.** `PccSandboxManagerService` adds
`EgressReminderHandler` and `PccEgressPeriodicService` (a 12-hour `JobScheduler` job querying
`pcc_egress_reminders`) to post 180-day egress reminder notifications on device unlock. `PermissionController`
adds `privacy_dashboard_pcc_activity_enabled` to display PCC audit logs in Privacy Dashboard, and
`system/vold` provisions the PCC audit directory.

**`vold` and native memory daemons (`mmd`, `pmgd`, `amemdiff`, `lmkd`).**

- `system/vold` adds `IVold.controlAliasingSpace` and `getAliasingState` (`F2FS_IOC_RESERVE_DEV_ALIAS` /
  `RELEASE_DEV_ALIAS` / `GET_DEV_ALIAS_STATUS` with legacy fallback). It precreates
  `/dev/block/mapper/zram_wb` (`dm-default-key`) from `mmd` properties and reports `dm-verity` FEC recovery
  counts at boot via `StatsBootstrapAtomService`.
- `system/memory/mmd` attaches the DM-based `zram_wb` backing device with loop-device fallback. It increases
  the default daily ZRAM writeback cap from 1 GB to 24 GB (`src/zram/writeback.rs`). It also adds a sysprop to
  count suspend duration as idle age.
- `system/memory/guardian` (`pmgd`) monitors vendor targets with application UIDs (`>= 10000`) via
  `/sys/fs/cgroup/apps/` and removes `process_kill_enabled` and `memory_guardian_uses_vendor_config`.
  `amemdiff` adds a slab-memory system probe and multithreaded execution. `lmkd` removes legacy in-kernel LMK
  driver support and includes PID in `LMK_KILL_OCCURRED` packets.

**CrashRecovery and ExtServices.** `CrashRecovery` removes `FLAG_ENABLE_CRASHRECOVERY`. It fixes a
confused-deputy rollback vulnerability by UID-gating `INSTALL_ENABLE_ROLLBACK` in `PackageInstallerService`
and restricting `RollbackPackageHealthObserver`'s `rollbackAllLowImpact` fallback to native crashes or
persistent system apps. `ExtServices` adds `Assistant` support for ACE adjustments
(`enable_personal_context_service`) and moves OTP detection onto the `TextClassifier` static library.

**Notifications and JobScheduler.** `Notification` decodes URI icons to hardware memory and scales ashmem
bitmaps directly. `SystemUI` adds tri-state status bar notification icons. `JobScheduler` introduces
`DesktopIdlenessTracker` and `CATEGORY_APP_UPDATES` standby exemptions.

## E.8 Connectivity

Connectivity in `android-17.0.0_r2` introduces new Rust components in NFC, Bluetooth, and `DnsResolver`, while
removing `external/mdnsresponder` and `external/openscreen`. Bluetooth adds a Rust LE Audio Broadcast Sink,
Transient Application Key (TAK) link encryption, and `CallAudioServer` for HFP and LE Audio CCP. `DnsResolver`
exposes an unstable Mainline AIDL interface with a Rust DNS proxy and runtime-loaded DoH libraries. `APFv7+`
(`next/`) introduces a new packet filter interpreter, and `NetworkStack` adds a `net_apf` netlink fast path.
Wi-Fi adds `MlConnectedScorer2`, managed-profile policy enforcement, and Aware auto-pairing, while
Opportunistic Network Service (ONS) moves into the `com.android.telephonycore` APEX.

### New modules

**Rust NFC NCI stack (`packages/modules/Nfc/rust`).** An experimental Rust NFC NCI stack (`libnfc_nci_rust`
and `nfc_rust_jni`) sits next to the legacy C/C++ `libnfc-nci` stack. It is gated off by default behind
`com.android.nfc.module.nonexported.flags.rust_stack`
(`packages/modules/Nfc/flags/non_exported_flags.aconfig`). When enabled, `NativeNfcManager.loadLibrary()`
(`NfcNci/nci/src/com/android/nfc/dhimpl/NativeNfcManager.java`) loads `nfc_rust_jni` instead of `nfc_nci_jni`.
The core crate (`packages/modules/Nfc/rust/core/src/lib.rs`) uses an asynchronous `actor` state machine and
PDL-generated NCI and Type 4 Tag (T4T) packet codecs (`nci_packets.pdl`). It also includes a serialized
`TagWorker` / `Endpoint` trait engine (`tag.rs`) for NDEF check/read/write and transceive commands, plus
`routing`, `connection`, `discovery`, and `capabilities` managers.

**Rust LE Audio Broadcast Sink and LC3 software decoder (`packages/modules/Bluetooth`).** Bluetooth adds a
Rust LE Audio Broadcast Sink (`packages/modules/Bluetooth/system/rust/src/le_audio/broadcast_sink.rs`), backed
by Rust `periodic_advertising_sync` and `iso_manager` modules. `@SystemApi BluetoothLeBroadcastSink`
(`framework/java/android/bluetooth/BluetoothLeBroadcastSink.java`, gated by
`com.android.bluetooth.flags.leaudio_broadcast_sink_feature`) exposes this role. It handles two-stage Periodic
Advertising (PA) and Broadcast Isochronous Group (BIG) synchronization, BAP BASE/metadata parsing, and JNI
worker dispatch. In the software offload crate, `offload/leaudio/audio/lc3.rs` adds an LC3 decoder
(`com.android.bluetooth.swoffload.swoffload_peripheral_decoding_feature`) for peripheral audio decoding.

**Bluetooth Call Control Profile (CCP) Client, `CallAudioServer`, and `MediaAudioServer`
(`packages/modules/Bluetooth`).** `CcpClientService`
(`android/app/src/com/android/bluetooth/ccp/CcpClientService.kt`, gated by
`com.android.bluetooth.flags.leaudio_ccp_integration`) implements `BluetoothProfile.CCP_CLIENT` for TBS/GTBS
bearer control. `CallAudioServer` (`android/app/src/com/android/bluetooth/call_audio/sink/CallAudioServer.kt`,
gated by `com.android.bluetooth.flags.call_audio_server`) adds a coroutine-backed `CallSource` registry that
owns the `ConnectionService` lifecycle (`BluetoothCallingConnectionService`). HFP HF and CCP/TMAP call sources
can now coexist on dual-mode devices. `MediaAudioServer` (`media_audio/sink/MediaAudioServer.kt`,
`com.android.bluetooth.flags.media_audio_server` in `cp4a`) pairs with `CallAudioServer` for Bluetooth sink
media browsing and audio routing.

**`DnsResolver` unstable Mainline AIDL and Rust DNS proxy (`packages/modules/DnsResolver` +
`packages/modules/Connectivity`).** `DnsResolver` introduces an unversioned Mainline-only binder contract
`IDnsResolverUnstable`
(`packages/modules/DnsResolver/binder/android/net/resolv/unstable/IDnsResolverUnstable.aidl`), served by
`DnsResolverUnstableService`. Its `initialize()` entrypoint starts the in-process Rust DNS proxy (`resolvrs`)
when `com.android.tethering.flags.use_new_dns_proxy` is enabled, or falls back to `dnsmasq` when
`canUseDnsProxy()` is false. It accepts an `IDnsResolverUnstableCallback` that replaces netd's legacy
`check_calling_permission` callback (`system/netd/server/main.cpp`). In `Connectivity`, `DnsConfigService`
(`service/src/com/android/server/connectivity/dns/DnsConfigService.java`, gated by
`com.android.tethering.flags.multi_private_dns_config`) routes per-config DNS rules
(`setQueryParamsListForNetwork` / `setQueryParamsAssignmentsForNetwork`) into `DnsResolver`'s
`configId`-isolated DNS cache.

**IMS Diagnostics framework (`packages/modules/ImsStack`).** A hidden diagnostics subsystem exposes SIP,
call-state, and registration events to privileged clients. `ImsStackDiagnosticsManager`
(`packages/modules/ImsStack/framework/src/android/telephony/ims/diagnostics/ImsStackDiagnosticsManager.java`)
binds `ImsDiagnosticService` (`java/src/com/android/imsstack/diagnostics/ImsDiagnosticService.java`). Before
dispatching `ImsSipDiagnosticsInfo`, `ImsCallDiagnosticsInfo`, or `ImsRegistrationDiagnosticsInfo` over
`IImsDiagnosticService`, a "Parse-Then-Mask" pipeline (`SipMessageProcessor` and `SipPiiMasker`) redacts URIs,
IP addresses, and sensitive SDP fields.

**`APFv7+` (`next/`) interpreter (`hardware/google/apf`).** `hardware/google/apf/next/` adds the
next-generation Android Packet Filter interpreter (`APFv7+`). It defines `struct apf_fw_ctx`,
`apf_get_info()`, `apf_run_packet()`, and a `__KERNEL__`-compatible build path (`next/apf_interpreter.h`),
plus the `apf_tool` CLI debugging utility.

### Architecture changes

**OMAPI dual Java/Rust execution path (`system/secure_element` + `packages/apps/SecureElement`).** Android 17
r2 supports switching the Open Mobile API (OMAPI) service between the legacy Java `SecureElementService` and
the native Rust `omapi` daemon. `system/secure_element/omapi/Android.bp` selects `omapi_enabled.rc` vs
`omapi_disabled.rc` and compiles `DEFAULT_BACKEND` (`"rust"` vs `"java"`) from `RELEASE_NATIVE_OMAPI` or
`RELEASE_NATIVE_OMAPI_CUTTLEFISH`. When enabled, `omapi_enabled.rc` launches `/system/bin/omapi` in
`class early_hal` to prevent early-boot Strongbox HAL timeout panics. `persist.sys.secure_element.backend`
(`java` or `rust`) selects the backend at runtime.

**Opportunistic Network Service (ONS) Mainline migration (`packages/modules/Telephony` +
`packages/services/AlternativeNetworkAccess`).** ONS moves out of the standalone platform service into the
`com.android.telephonycore` APEX under `packages/modules/Telephony/ons/`
(`com.android.internal.telephony.ons.OpportunisticNetworkService`). `TelephonyServicesInitializer`
(`framework/java/android/telephony/TelephonyServicesInitializer.java`) loads
`/apex/com.android.telephonycore/javalib/ons-lib.jar` via `PathClassLoader` and registers
`Context.TELEPHONY_ONS_SERVICE` when `com.android.telephony.flags.enable_ons_mainline_api` is active. When
`com.android.internal.telephony.flags.use_ons_mainline` is enabled, the legacy service in
`packages/services/AlternativeNetworkAccess` exits early at `ONSAutoBoot`, `ONSProfileResultReceiver`, and
`OpportunisticNetworkService`. `ONSProfileDownloader` is removed from both trees.

**Transient Application Key (TAK) encryption across Bluetooth and Generic Ranging
(`packages/modules/Bluetooth` + `packages/modules/Uwb`).** Android 17 r2 adds an end-to-end TAK encryption
pipeline for BLE Channel Sounding without persistent device bonding. It ships **disabled by default** on the
Generic Ranging side:

- **Bluetooth link encryption.** `BluetoothDevice` adds `@SystemApi` methods (`startTakSession`,
  `getTakStatus`) and `TakStatus` (`framework/java/android/bluetooth/TakStatus.java`, gated by
  `com.android.bluetooth.flags.encryption_using_transient_application_key`). BTA/BTM security-record support
  and manual encryption checks in the RAS server/client (`system/bta/ras/ras_server.cc`) and distance
  measurement manager back these APIs.
- **Generic Ranging L2CAP handshake.** `TakClient`
  (`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/tak/TakClient.java`) and `TakServer`
  establish on-demand BLE L2CAP Connection-oriented Channels (falling back to GATT when already bonded) to
  exchange TAK credentials during OOB negotiation
  (`com.android.ranging.flags.ranging_ble_cs_tak_bug_fix_updates_26_q_4`). Because certification is still
  pending, `<bool name="ble_cs_tak_enabled">false</bool>` disables BLE CS TAK by default in
  `packages/modules/Uwb/service/ServiceUwbResources/res/values/config.xml`.

#### End-to-end TAK Channel Sounding flow across UWB Generic Ranging and Bluetooth

```mermaid
flowchart LR
  GR["RangingService<br/>(OobInitiator/Responder)"] -->|"L2CAP CoC / GATT"| TAK["TakClient / TakServer<br/>(ble_cs_tak_enabled=false default)"]
  TAK -->|"startTakSession()"| BTAPI["BluetoothDevice<br/>(encryption_using_transient_application_key)"]
  BTAPI --> BTM["BTM/BTA BLE Security<br/>(transient link key)"]
  BTM --> RAS["RAS Client/Server +<br/>distance_measurement_manager"]
  RAS -->|"CS results"| GR
```

**Multi-profile proxy routing and dynamic DoH loading (`packages/modules/Connectivity` +
`packages/modules/DnsResolver`).** `ConnectivityManager.setProfileProxyConfig()`
(`packages/modules/Connectivity/framework/src/android/net/ConnectivityManager.java`, gated by
`com.android.tethering.flags.enable_multi_proxy_system`) and `ProfileProxyConfig`
(`framework/src/android/net/ProfileProxyConfig.java`) enforce per-profile and per-UID proxy policies.
Five-tier precedence orders global proxy > per-app proxy > excluded UIDs > profile default > per-network
proxy, alongside `NetworkCallback.onProxyChanged` and UID-based proxy resolution. `PacCoordinator`
(`service/src/com/android/server/connectivity/proxy/PacCoordinator.java`), `PacDownloader`, and
`MultiProxyTracker` manage PAC script downloads and bind `IMultiPacService` instead of the deleted
`MultiProxyHandler` app. In `DnsResolver`, `doh/doh.cpp` splits DoH into a shared library loaded via
`dlopen()`/`dlsym()` so `com.android.tethering.flags.use_quiche_0_24` can toggle between quiche 0.17 and
quiche 0.24 builds. The unused `socketbroker` binary is removed.

**`NetworkStack` APF netlink fast path and `Connectivity` eBPF updates.** `ApfController`
(`packages/modules/NetworkStack/src/android/net/apf/ApfController.java`) and `IpClient` route non-HAL APF
operations over the `net_apf` generic netlink family (`nl_android_apf`) and invoke `setFastPath` after IP
provisioning succeeds. `ApfFilter` always enables the mDNS reply filter on 26Q4+, drops NBNS packets to reduce
host wakeups, and tracks kernel neighbor events and GARP replies. In `Connectivity`, `TcpMetricsLogger`
(`service/src/com/android/server/connectivity/TcpMetricsLogger.java`, gated by
`android.net.platform.flags.move_connect_hooks_to_bpf`) reads `TcpConnectEvent` records over a Java
`BpfRingbuf` wrapper from `sockops_prog` (5.15+ kernels). `egress_accecn_auto_{eth,rawip}` BPF programs enable
L4S on cellular data in automatic mode, with AccECN enabled on Linux 6.18. Tethering native libraries move out
of the APK into the APEX, and BPF JNI is moved into `BpfUtils`.

**Bluetooth stack refactoring and GATT/Bond updates (`packages/modules/Bluetooth`).** `ProfileManager.kt`
(`android/app/src/com/android/bluetooth/btservice/ProfileManager.kt`) extracts profile lifecycle and getters
from `AdapterService`. `LeConnectionManager.kt` extracts LE connection management from
`btif`/`AdapterService`. Other structural changes include:

- **GATT preloading and discovery decoupling.** `BluetoothAdapter.preloadGattDatabase` (`IBluetoothGatt.aidl`,
  `IBluetoothGattDatabaseCallback.aidl`, gated by `preload_gatt_database`) preloads GATT databases. Native
  service discovery is split out of `tBTA_GATTC_CLCB` state machines into `tBTA_GATTC_SERV`.
- **LE connection proximity thresholds.** `BluetoothGattConnectionSettings`
  (`framework/java/android/bluetooth/BluetoothGattConnectionSettings.java`, gated by
  `com.android.bluetooth.flags.rssi_threshold_for_le_conn`) adds RSSI and pathloss thresholds to trigger LE
  GATT connections.
- **LE Audio IPU, HDT, and OTP.** ISO Parameter Update (`core_ipu_support`) supports warm CIG/CIS
  reconfiguration via `SuspendStream`. HDT adds LE PHY/ISO/encryption HCI plumbing
  (`leaudio_hdt_control_path_improvements`). `OtpClient` (`system/bta/otp/otp_client.cc`,
  `leaudio_peripheral_otp_features`) and `SharedL2capChannel` implement Object Transfer Profile client
  support.
- **Transport-scoped bonds, HAL multi-transport, and bidirectional SW offload.** `manage_bonds_by_transport`
  tracks bond state per transport and adds transport extras on `ACTION_BOND_STATE_CHANGED`.
  `AdapterSuspendCallback` (`framework/java/android/bluetooth/AdapterSuspendCallback.java`, gated by
  `powered_off_finding_callbacks`) exposes adapter suspend/resume notifications. `BluetoothDevice` adds
  write-only Automotive RDI telemetry setters (`add_carkit_rdi_metadata_api`), and `system/rust/src/lib.rs`
  introduces internal `stack` and `core` Rust abstractions. The Bluetooth HAL also enables multi-transport
  routing (`transport_factory.cc`, `bluetooth_hal_multi_transport` in `cp4a`) and LE Audio bidirectional
  software offload (`leaudio_bidirectional_sw_offload` in `cp4a`).

### Notable integrations

- **Generic Ranging FLP, 802.15.4ab, and UWB updates (`packages/modules/Uwb`).** `LocationAdapter`
  (`ranging/service/java/com/android/server/ranging/location/LocationAdapter.java`, gated by
  `com.android.ranging.flags.ranging_location_enabled` in `ranging_flags.aconfig`) integrates Fused Location
  Provider (FLP) as a ranging technology in the UWB APEX. It converts geodetic coordinates into relative
  East-North-Up Cartesian offsets for the fusion engine. Sensor fusion and odometry APIs (`Odometry`, `Pose`,
  `SensorFusionService`) landed under `ranging_stack_updates_26_q_4` and were then deferred to
  `ranging_stack_updates_27_q_2` (`ranging_flags.aconfig`). UWB also adds IEEE 802.15.4ab Narrow-Band Assisted
  (NBA) ranging (`Uwb4abCapabilities`, `ranging_stack_updates_26_q_4`) and FiRa 4.0 DL-TDoA floor elevation
  fields. It adds a privileged UCI passthrough mode (`com.android.uwb.flags.uci_passthrough_mode` at
  `flags/uwb_flags.aconfig`), plus FiRa Hybrid UWB Scheduling (HUS) and Contention-Based Ranging shell and
  support-library plumbing (`UwbShellCommand.java`).
- **Nearby Powered Off Finding and D2D (`packages/modules/Connectivity`).** `PowerStateManager`
  (`nearby/service/java/com/android/server/nearby/managers/PowerStateManager.java`,
  `com.android.nearby.flags.powered_off_finding_callbacks`) subscribes to Bluetooth's `AdapterSuspendCallback`
  and `ACTION_SHUTDOWN` to coordinate `CachedEidManager` EID offload for Find Hub. A separate scaffolded flag
  `android.bettertogether.flags.enable_d2d_connectivity_service` (`nearby/flags/d2d_connectivity.aconfig`)
  gates D2D connectivity service integration. Connectivity also adds
  `NetworkCapabilities.NET_CAPABILITY_SATELLITE_MESSAGING` (value `39`,
  `framework/src/android/net/NetworkCapabilities.java`, gated by `net_capability_satellite_messaging`).
- **Wi-Fi ML scorer, Managed Wi-Fi, Aware Auto-Pairing, and P2P GC `NetworkAgent` (`packages/modules/Wifi` +
  `frameworks/opt/net/wifi`).** `MlConnectedScorer2`
  (`service/java/com/android/server/wifi/ml_connected_scorer2/MlConnectedScorer2.java`, gated by
  `com.android.wifi.flags.new_ml_scorer`) runs in shadow mode next to `MlConnectedScorer`.
  `enable_wifi_voip_detection_by_default` runs `WifiVoipDetector` by default with optimization still
  overlay-gated. `WifiDevicePolicyChangeManager` (`managed_wifi_for_mum`) enforces `DevicePolicyManager`
  `WIFI_NETWORK_SELECTION` policies, matching `WifiTrackerLib` `isManaged()` / `isForceManagedWifiOnly()`.
  `WifiAwareAutoPairingManager`
  (`service/java/com/android/server/wifi/aware/WifiAwareAutoPairingManager.java`, `aware_auto_pairing`)
  handles offloaded Aware auto-pairing and pending datapath caching, while Aware ranging routes over
  `IMainlineSupplicant` (`1760627dea`). `WifiP2pServiceImpl` (`p2p_gc_network_agent`) adds `NetworkAgent`
  registration and external-gateway route updates for Group Clients. `DeviceWiphyCapabilities` and
  `WifiSignalPollResults` become `@SystemApi` behind `com.android.wifi.flags.wificond_replacement_apis`, and
  the unused `202608` `wpa_supplicant_mainline` prebuilt is removed ahead of `202610`.
- **NFC payment AID access control, OEM hooks, and Rust HAL (`packages/modules/Nfc`,
  `hardware/interfaces/nfc`).** `NfcAdapter.getAidsForPaymentPermission()`
  (`framework/java/android/nfc/NfcAdapter.java`, gated by
  `com.android.nfc.module.flags.nfc_payment_aid_permissions`) exposes protected payment AIDs with CE/reader
  enforcement. `NfcOemExtension` adds Retail Demo Mode and `onEeSelected` APIs. `Tag.getTechExtras()` moves to
  public API with `EXTRA_*` constants, alongside the pure-Rust default AIDL V2 NFC HAL
  (`hardware/interfaces/nfc/aidl/default/`, Section E.3).
- **Dynamic `NetworkSecurityPolicy.Builder`, ECH Required mode, and `Usb4Manager` (`external/conscrypt`,
  `frameworks/base/services/usb`).** `external/conscrypt` exposes `NetworkSecurityPolicy.Builder`,
  `NetworkSecurityConfig.Builder`, and `Domain` (`api/nsc/current.txt`) behind
  `dynamic_network_security_policy` (`cp4a`), plus `DOMAIN_ENCRYPTION_MODE_REQUIRED` behind
  `encrypted_client_hello_modes` (`cp4a`). `Usb4Manager` (`Usb4Manager.java`, `UsbService.java`) adds USB4
  mode checks (`enable_usb4_mode_check` in `cp3a`/`cp4a`) and PCIe tunnel control across lock and login state
  changes.
- **Telephony satellite auto-mode, carrier privilege segmentation, and WAL (`frameworks/opt/telephony` +
  `TelephonyProvider`).** `AutoModeConnectionController`
  (`frameworks/opt/telephony/src/java/com/android/internal/telephony/satellite/AutoModeConnectionController.java`,
  `satellite_upsell_26q4`) manages satellite PLMN configuration, prioritized network scans, and modem attach
  state. Telephony also adds TS.43 `PurchaseCapable` tracking (`SatelliteNetworkInfo`),
  `satellite_data_saver_mode_apis`, and `getAllSatellitePlmns()`. `CarrierPrivilegesTracker` (exported
  `carrier_privilege_segmentation`) and `CarrierPrivilegesProvider`
  (`packages/providers/TelephonyProvider/src/com/android/providers/telephony/CarrierPrivilegesProvider.java`,
  not yet wired into active paths) stage protobuf/SQLite segmented carrier privileges. `MmsSmsDatabaseHelper`
  enables SQLite WAL for `mmssms.db` (`com.android.providers.telephony.flags.enable_wal_for_mms_sms_db` at
  `telephonyprovider_flags.aconfig`).
- **Telecom routing lifecycle, tethered calling, OEM call screening, and CellBroadcast
  (`packages/services/Telecomm` + `packages/apps/CellBroadcastReceiver`).** `CallAudioRouteController` ties
  route session lifecycles to `onCallAdded`/`onCallRemoved`/`onExternalCallChanged`. External tethered calling
  (`Connection.PROPERTY_IS_TETHERED_CALL`, `android.telecom.flags.support_tethered_call_property`) skips
  `ON_CALL_ADDED` physical routing in `CallAudioManager.java`. `CallAudioModeStateMachine`
  (`CallAudioModeStateMachine.java`) bypasses `MODE_IN_CALL` and `MODE_IN_COMMUNICATION`, calling
  `setMode(AudioManager.MODE_NORMAL)` to clear any prior `MODE_RINGTONE`. It also sets
  `CallAudioRouteController.ACTIVE_FOCUS`, skipping `AudioManager.requestAudioFocus(CALL)` when
  `CallAudioManager.isCallAudioRouteRf()` is true under `callAudioRouteRf`, SDK `37.2`, and
  `mIsScoManagedByAudio`. `OemCallScreeningSettings`
  (`src/com/android/server/telecom/OemCallScreeningSettings.java`, `oem_call_screening_hook`) manages OEM
  screening enablement. `CallSessionMetrics`
  (`src/com/android/server/telecom/metrics/CallSessionMetrics.java`) instruments the `CallSession` pulled
  atom, and `framework-telecom` bumps `min_sdk_version` to 37.
- **CellBroadcast dynamic config (`packages/apps/CellBroadcastReceiver`).** `DynamicConfigManager`
  (`src/com/android/cellbroadcastreceiver/DynamicConfigManager.java`, `enable_dynamic_config_update`) supports
  regional config updates via `ConfigProvider`, and `CellBroadcastTranslateManager` adds server-based WEA
  alert translation.
- **Call-forwarding USSD restriction and Mobile Radio Ciphering Transparency (`frameworks/opt/telephony`,
  `packages/services/Telephony`).** Behind `com.android.internal.telephony.flags.restrict_send_ussd_request`
  (`frameworks/opt/telephony/flags/calling.aconfig`, enabled in `cp4a`),
  `PhoneInterfaceManager.handleUssdRequest()`
  (`packages/services/Telephony/src/com/android/phone/PhoneInterfaceManager.java`) calls
  `shouldRestrictCallForwardingUssd()`. Activation and registration requests from unprivileged callers
  (including default dialers, which should use `TelecomManager.placeCall()`) fail with
  `TelephonyManager.USSD_ERROR_NOT_ALLOWED = -3`
  (`frameworks/base/telephony/java/android/telephony/TelephonyManager.java`), while deactivation,
  interrogation, and erasure remain allowed. Separately, `GsmCdmaPhone.handleRadioAvailable()`
  (`GsmCdmaPhone.java`) invokes `handleNullCipherEnabledChange()`,
  `handleIdentifierDisclosureNotificationPreferenceChange()`, and
  `handleNullCipherNotificationPreferenceChanged()` at modem startup. Behind
  `key_enable_cellular_security_api` (`enabled` in `cp4a`), `GsmCdmaPhone.java` keeps
  `setCellularIdentifierTransparencyEnabled(true)` and `setSecurityAlgorithmsUpdatedEnabled(true)` enabled
  even when user notifications are off. `NetworkSecurityEvent` (`NetworkSecurityEvent.java`) and
  `TelephonyCallback.NetworkSecurityEventsListener` (`TelephonyCallback.java`) surface modem alerts, while
  `sms_network_security_events` (`enabled` in `cp4a`) adds `ACTION_SMS_NETWORK_SECURITY_EVENT_RECEIVED`
  (`Telephony.java`) and `EXTRA_NETWORK_SECURITY_EVENT` (`TelephonyManager.java`, `InboundSmsHandler.java`).
- **IPsec EAP-TTLS certificate pinning (`packages/modules/IPsec`) and `NetworkStack` DDR.** `IPsec` requires
  pinned leaf certificates for EAP-TTLS in `EapOnly` authentication, caps EAP-TTLS TLS messages at 72 KB, and
  defers 3GPP `BACKOFF_TIMER` handling until authenticated. `NetworkStack` re-enables Encrypted DNS Resolver
  Discovery (DDR) behind `com.android.networkstack.flags.network_monitor_dns_ddr`.

### Removed projects

- **`platform/external/openscreen` removed.** `packages/modules/adb` deleted its openscreen host mDNS backend
  (`client/openscreen/*`) after stabilizing `libadbmdns` (`packages/modules/adb/client/adbmdns/README.md`,
  `docs/dev/adb_wifi_2.md`) as the sole host-side mDNS query stack for ADB over Wi-Fi.
- **`platform/external/mdnsresponder` removed.** `system/netd` removed `MDnsService.cpp`/`.h`, ending `netd`
  management of `mdnsd`. `NsdService` handles platform mDNS in-process, and `adbd` on API 37+ delegates mDNS
  service registration to framework `NsdManager` via `adbd_auth` (`packages/modules/adb/daemon/mdns.cpp`). For
  backward compatibility on API 36 and below, `adbd` replaced `libmdnssd` with a minimal native UDS client
  (`AdbMdnsdService` in `packages/modules/adb/daemon/mdnsd_client.h`).

## E.9 Security

In `android-17.0.0_r2` (compared to `android-17.0.0_r1`), Keystore2 moves to V7 and KeyMint V6 adds
post-quantum ML-KEM support. SELinux moves CTS assertions into `cts_sepolicy.cil`, restricts `memfd_file`
ioctls, and blocks untrusted apps from `/proc/modules`. Secretkeeper and AuthMgr enforce monotonic DICE
policies and `NotNormal` root-key checks, alongside Weaver V3. Trusty adds Linux 6.18 GKI prebuilts, FF-A
notifications, Rust user-space CFI, `keymint-in-vm`, `keymint_desktop`, and `finger_guard` v2. Framework
additions cover Cross-Device Trust, multi-user `SecurityLog` streaming, `BiometricPrompt` auth purposes, and
`LockSettings` credential and CE-storage checks.

### New projects

**`kernel/prebuilts/common-modules/trusty/6.18/arm64`** enters the r2 manifest (`manifest_diff.json`) with
prebuilt Linux 6.18 Trusty and pKVM kernel modules. The directory ships `ffa-core.ko`, `ffa-module.ko`,
`pkvm-dma-buf-heap.ko`, `system_heap.ko`, `trusty-core.ko`, `trusty-ffa.ko`, `trusty-ipc.ko`, `trusty-log.ko`,
`trusty-populate.ko`, `trusty-smc.ko`, `trusty-test.ko`, `trusty-virtio-polling.ko`, and `trusty-virtio.ko`.
`trusty/device/arm/generic-arm64/project/linux-inc.mk` sets `LINUX_PREBUILTS_VERSION := 6.18` for QEMU and
virtual Trusty images. It also adds `ANDROID_OPTIONAL_MODULES` so `pkvm-dma-buf-heap.ko` packs into the
ramdisk without forcing it into `modules.load` on hosts without protected VM support.

### New modules

- **`kmr_hal_conversions` (`system/keymint/hal/conversions/Android.bp`)**: Moves KeyMint AIDL-to-`kmr_wire`
  conversion out of `kmr_hal` into a standalone Rust crate. It builds `libkmr_hal_conversions` with `v1`
  through `v5` variants and gates `"hal_v6"` on `RELEASE_AIDL_USE_UNFROZEN`. Trusty `keymint-in-vm` uses this
  crate to host KeyMint AIDL Binder services without Android HAL service dependencies.
- **`IDice` Trusty Binder interface (`trusty/lib/interface/dice/aidl/android/trusty/dice/IDice.aidl`)**:
  Defines `getDiceChain()` and `sign(data, aad)` for VM-bound RPC Binder IPC. It replaces raw TIPC `hwbcc`
  calls for VM KeyMint clients. `authmgr-fe` hosts `DiceService` on `com.android.trusty.dice` and keeps
  `HwBccService` on `com.android.trusty.hwbcc` for Widevine OEMCrypto compatibility.
- **Desktop KeyMint TA and `HatSeedProvisioningService` (`trusty/app/keymint/desktop/`,
  `trusty/user/desktop/`)**: `trusty/app/keymint/desktop/src/main.rs` adds a dedicated desktop KeyMint TA
  configured with `desktop_keymint::uds_signer_name()` and `RequireUdsCertificates(true)`. In
  `trusty/user/desktop/lib/keymint_ta/hat_seed_provisioning_service.rs`, `HatSeedProvisioningService`
  implements `IAuthGraphKeyExchange` as an AuthGraph Sink. It mutually authenticates the Toscana FaceAuth
  Microdroid VM (`apk:com.google.android.desktop.tuscany_avf`) using DICE certificate chains and hardware
  root-key references, then provisions an encrypted `auth_token_key_seed`.
- **Advanced Security Telemetry FlatBuffers schema
  (`system/security/security_telemetry/flatbuffer/security_telemetry.fbs`)**: Converts initial security
  telemetry protobuf definitions into FlatBuffers (`android.app.admin.advanced_security_telemetry`). It models
  `TcbAttributes` (`SecurityChipKind`), `NativeProcess` vs. `AppProcess`, `AgentStartEvent`,
  `AgentHeartbeatEvent`, and `ProcessExecEvent` for sharing with `DevicePolicyManager`.
- **Cross-Device Trust (`frameworks/base` + `system/sepolicy`)**: Adds the scaffolded `@Hide`
  `CrossDeviceTrustManager` (`core/java/android/app/trust/crossdevice/CrossDeviceTrustManager.java`), gated by
  `android.security.Flags.FLAG_ENABLE_CROSS_DEVICE_UNLOCK`. `CrossDeviceTrustManagerService` and
  `CrossDeviceTrustAgentService` back it in `system_server`. Policy registers the service as
  `cross_device_trust` (`system/sepolicy/private/service.te`, `private/service_contexts:295`).
- **Talisman, Cross-Device `AgentAuthService`, and `KeyChainSystemService` (`frameworks/base`)**:
  `TrustTokenManagerService` (`SystemServer.java`, `TrustTokenManagerService.java`) manages and verifies
  signed `TrustToken` batches behind `enable_talisman_service` (`cp4a`, with `talisman_adaptive_refill`,
  `talisman_refill_on_low_inventory`, and `talisman_throttle_refill`). `AgentAuthService`
  (`SystemServer.java`, `AgentAuthService.java`) evaluates strong-auth and device-state signals for connected
  agents behind `agent_auth_xdevice_token` (`cp4a`). `KeyChainSystemService` (`SystemServer.java`,
  `KeyChainSystemService.java`) exposes `KEYCHAIN_SERVICE` and device/user-scoped certificate grants behind
  `enable_device_certificates` (`cp4a`).

### Architecture changes

**Keystore2 V7, KeyMint V6 post-quantum ML-KEM, and SQLite WAL mode (`system/security`, `system/keymint`).**
Keystore2 updates its VINTF manifest to `android.system.keystore2` V7
(`keystore2/android.system.keystore2-service.xml`). It wires KeyMint V6 support through `globals.rs`,
`security_level.rs`, and `remote_provisioning.rs`:

- **ML-KEM and cryptographic flag additions**: `system/keymint` implements ML-KEM-768 and ML-KEM-1024
  (`common/src/crypto/mlkem.rs`, `boringssl/src/mlkem.rs`). It validates `DECRYPT`/`DECAPSULATE` purposes,
  imports raw/PKCS#8 seeds, and converts `Tag::ML_KEM_VARIANT` across HAL and wire formats. `km_compat`
  ignores `Tag::ML_KEM_VARIANT` on legacy Keymaster devices. `system/security/keystore2/aconfig/flags.aconfig`
  defines fixed read-only flags `mlkem_support`, `mldsa44_support`, `x25519_algorithm_name` (registering
  `"X25519"` with `"XDH"` per JEP 324), and `upgrade_sha` (NIAP SHA-512 upgrade with SHA-variant HKDF
  support).
- **Keyblob deletion and RKP-only checks**: `system/keymint/ta/src/lib.rs` checks keyblob integrity in
  `delete_key()` via `keyblob_parse_decrypt_backlevel(keyblob, &[])` before freeing secure deletion slots.
  This stops forged keyblobs from erasing arbitrary slots.
  `system/security/keystore2/src/remote_provisioning.rs` fails key generation on RKP-only devices when RKP
  keys are missing instead of falling back to unattested keys. `trusty/app/keymint/secure_storage_manager.rs`
  enforces write-once `provision_attestation_ids` updates, and
  `trusty/app/sample/hwcryptohal/server/opaque_key.rs` adds a `KeyMaterial::MlKem` placeholder.
- **SQLite WAL mode, query optimizations, and atoms v3**: Under
  `android.security.keystore2.wal_db_journalmode_v3` (`flags.aconfig`), `keystore2/src/database.rs` switches
  the persistent SQLite database to `WAL` journal mode with `PRAGMA synchronous = NORMAL`. Keystore2 uses its
  `reserved_disk` group to allocate `-shm` files under user-space disk exhaustion and falls back to `EXTRA` if
  WAL fails. `sqlite_query_optimizations` (`flags.aconfig`) gates single-JOIN `get_app_uids_affected_by_sid`
  and `unbind_auth_bound_keys_for_user` queries plus sargable range predicates. `atoms_v3` (`flags.aconfig`)
  gates third-generation Keystore2 atoms, and `KeyOperationStreamingStats.aidl` adds bucketed update
  call-count and byte-count telemetry.

**SELinux direct CIL builds, CTS sentinels, and domain restrictions (`system/sepolicy`).** `system/sepolicy`
reworks policy compilation and restricts kernel and IPC access:

- **CTS `cts_sepolicy.cil` migration**: `system/sepolicy/Android.bp` replaces `general_sepolicy.conf` with
  `cts_sepolicy.cil`. CTS can then evaluate conditional assertions (including `neverallowxperm`) in CIL via
  `secilcheck`. Because `checkpolicy` strips comments, `public/cts_markers.te` declares sentinel types
  (`cts_marker`, `cts_marker_begin_*`, `cts_marker_end_*`, and attribute `cts_marker_user_only`) when `is_cts`
  is `true`. `cts_sentinel_neverallow` wraps conditional neverallows around sentinel `process fork` rules.
- **Direct CIL builds and unbundling**: `se_policy_cil` now compiles directly from `srcs` and drops
  intermediate `se_policy_conf` targets. `system/sepolicy/tools/rename_base_typeattr.py` renames
  `base_typeattr_NNN` to `{prefix}_typeattr_NNN` across `userdebug_plat_sepolicy.cil`
  (`system/sepolicy/Android.bp`), `system_ext_sepolicy.cil` (`Android.bp`), `product_sepolicy.cil`
  (`Android.bp`), and `cts_sepolicy.cil` (`Android.bp`). A proposed `sepolicy_compat_neverallows` build check
  was reverted before QPR2 shipped. `VendorSepolicyDirs` (`build/soong/android/config.go`) and merged
  `system/vendor` builds (`system/sepolicy/build/soong/build_files.go`) remain intact.
- **`memfd_file`, `/proc/modules`, and new domains**: Mandatory `ioctl` allow-listing now covers `memfd_file`
  (`private/domain.te`). `private/app_neverallows.te` blocks untrusted apps from `proc_modules`.
  `private/storageproxyd_system.te` moves into `system/sepolicy` for narrowly scoped `vold` binder IPC.
  `private/native_webview_zygote.te` defines a restricted `native_webview_zygote` domain, and
  `private/hal_timestamp.te` adds `hal_timestamp`. New service contexts (`private/service.te`,
  `private/service_contexts:177-181,209,233-234,295,297,370,480`) cover `app_lock_service`,
  `keychain_manager_service`, `data_leak_prevention_service`, `safety_evaluator_service`,
  `cross_device_trust_service`, `app_interaction_service`, `aiseal_system_internal_service`, and
  `accessor_trusty_keymint_device_service`.

**DICE policy monotonicity, `NotNormal` root-key enforcement, and Weaver V3 (`system/secretkeeper`,
`system/see/authmgr`, `system/weaver`, `system/lfi`).**

- **Monotonic DICE policy updates and `NotNormal` gate**: `system/secretkeeper/dice_policy/src/lib.rs` adds
  `check_policy_update_monotonicity()`. It rejects updates that drop constraints, modify
  `EXACT_MATCH_CONSTRAINT` values, or lower `GREATER_OR_EQUAL_CONSTRAINT` thresholds.
  `system/see/authmgr/authmgr-be/src/authorization.rs` enforces monotonic policy updates during rollback
  protection. It also closes the post-factory recovery gate by requiring `NotNormal` DICE chains to share the
  stored `Normal` instance's hardware root key (or match device `UDS_pub`).
- **Weaver V3 and LFI**: `system/weaver` (`hal/src/lib.rs`, `ta/src/lib.rs`, `wire/src/lib.rs`) updates to
  Weaver V3. `system/lfi` reworks its allocator and `boxrt` (adding `__stack_chk_fail` and
  `__stack_chk_guard`) for AAC. `keymint`, `authmgr`, `secretkeeper`, `gatekeeper`, and `authgraph` migrate to
  auto-generated `no_std` Soong variants.

**Trusty kernel FF-A notifications, Rust user-space CFI, and `keymint-in-vm` (`trusty/*`).**

- **FF-A notifications and virtio-msg**: `trusty/lib/interface/arm_ffa/include/interface/arm_ffa/arm_ffa.h`
  and `trusty/lk/trusty/lib/arm_ffa/rust/lib.rs` add Arm FF-A notification ABIs
  (`FFA_NOTIFICATION_BIND/UNBIND/SET/GET` and `FFA_FEAT_NOTIFICATION_PENDING_INT`).
  `trusty/lk/common/dev/virtio/vsock-rust/src/msg/driver.rs` negotiates `EventDelivery::Notifications` via
  `FFA_BUS_MSG_EVENT_CONFIGURE` and falls back to polling when unsupported.
- **Rust CFI and kernel bounds**: `trusty/lk/common/arch/arm64/toolchain.mk` enables CFI for Rust userspace
  via `aarch64-unknown-trusty-user.json` (`ARCH_arm64_SUPPORTS_RUST_CFI := true`).
  `trusty/lk/trusty/lib/trusty/handle_set.c` caps handle-set nesting depth (`MAX_HSET_DEPTH` = 8, or 9 with
  `wait_any`) to prevent stack overflow. Kernel builds drop `libcxx`/`libcxxabi`, and `tipc` adopts `accept2`.
  `trusty/lk/common` adds `ARM64_BOOT_PROTOCOL_STATIC` plus CVE-2025-10263 / CMO errata workarounds.
  `trusty/device/arm/generic-arm64` packages auth tokens into `pvmfw` reserved-memory configs
  (`project/avf/qemu_pvmfw_rmem_test_generator.rs`).
- **`keymint-in-vm` and Trusted Apps**: `trusty/app/keymint/security_vm/` implements `IKeyMintDevice`
  (`keymint_device.rs`), `IKeyMintOperation`, and `IRemotelyProvisionedComponent` directly over Binder via
  `kmr_hal_conversions` and removes legacy serialization. VM attestation moves to `IDice`
  (`trusty/app/authmgr/authmgr-fe/src/dice_service.rs`), and `trusty/lib`, `keymint`, and `gatekeeper` add an
  in-memory `secure-storage-mock` toggle. `trusty/app/storage/client.c` isolates per-session filesystems by
  client FS requirements on `TRUSTY_SHIPPING_API_LEVEL >= 202604` and falls back from TDP to TDEA
  (`block_device_tipc.c`). `trusty/user/desktop` ships `finger_guard` v2 (`IClientSession.aidl`) with
  `cancelSession()`, `enableDevOptions()`, SDCP firmware-hash pinning, and production keys. Desktop Weaver
  (`app/weaver/src/weaver.rs`) adds `getTimeout` and a 16-entry `SoftwareRateLimiter`-aligned delay schedule.

#### Trusty VM KeyMint and DICE Binder Architecture in Android 17 r2

```mermaid
flowchart LR
    K2["Android keystore2<br/>(V7, KeyMint V6)"] -->|"accessor_trusty_keymint_device_service"| VMKM["trusty/app/keymint<br/>(VmKeyMintDevice + kmr_hal_conversions)"]
    VMKM -->|"IDice Binder<br/>(com.android.trusty.dice)"| AMFE["authmgr-fe<br/>(DiceService + PvmDice)"]
    AMFE -->|"AuthMgr Phase 1/2 +<br/>DICE monotonicity"| AMBE["AuthMgr-BE<br/>(NotNormal root-key gate)"]
    WV["Widevine OEMCrypto"] -.->|"Legacy TIPC<br/>(com.android.trusty.hwbcc)"| AMFE
```

**Framework Trust Pairing, Biometrics, LockSettings, and SecurityLog (`frameworks/base`).**

- **CDM Trust Pairing and Cross-Device Trust**: `CompanionDeviceManager`
  (`core/java/android/companion/flags.aconfig`, `trust_pairing`) adds `requestDeviceTrustPairing`,
  `TrustPairingCallback`, BLE Out-of-Band (OOB) pairing (`BluetoothOobPairingInitiatorProcessor`), and
  `TrustKeyStore`-backed `TrustResumptionProcessor`. It also adds an Automation trust type (replacing
  `remoteAiAgentSupported`). These `trust_pairing` additions feed `CrossDeviceTrustManager`
  (`enable_cross_device_unlock`).
- **Biometrics, LockSettings, AAPM, and Identity deprecation**:
  `BiometricPrompt.Builder.setAuthenticationPurpose()` (`BiometricPrompt.java`,
  `android.hardware.biometrics.prompt_auth_purpose` at `biometrics/flags.aconfig`) lets apps declare
  authentication intent. Secure Lock Device (SLD) adds biometric lockout fallback to PIN
  (`secure_lock_device_flexiglass` at `security/flags.aconfig`). `LockSettingsService` adds
  `enable_previous_credential` (`security/flags.aconfig`) to verify or update LSKF against the previous
  protector. It also adds `lock_ce_storage_when_user_not_running` (`security/flags.aconfig`) to lock CE
  storage when LSKF is set on a stopped user. `android.security.authorization` (`KeyStoreAuthorization.java`)
  moves from the global framework bootclasspath into `services/core` to cut per-app memory overhead.

    - `SyntheticPassword` (`SyntheticPassword.java`, `SyntheticPasswordManager.java`) adds `VERSION_4`
      (`synthetic_password_v4` in `cp4a`) with HMAC-SHA512 derivation and raw subkeys, while
      `UnifiedProfilePasswordCrypto` (`UnifiedProfilePasswordCrypto.java`, `profile_password_aes256` in
      `cp4a`) upgrades profile password wrapping to 256-bit AES-GCM.
    - AAPM QPR2 (`AdvancedProtectionManager.java`) enables `aapm_feature_disable_debugging_features`,
      `aapm_feature_disable_insecure_wifi_autojoin_v2`, and `aapm_enterprise_integration` in `cp4a`.
    - `IdentityCredentialStore` (`IdentityCredentialStore.java`) and its `android.security.identity` package
      APIs are `@Deprecated` behind `android.security.identity.api_deprecation` (`cp4a`), directing callers to
      `java.security.KeyStore`.
- **SecurityLog, DLP, and PCC Egress**: `SecurityLogMonitor` adds per-user buffers
  (`multi_user_management_reporting`) and unified-path `USER_SECURITY_LOGGING` / `DEVICE_SECURITY_LOGGING`
  policy enforcement. `SecurityLog.java` adds `TAG_USER_LOGIN_ATTEMPT`, `TAG_DATA_LEAK_PREVENTION_EVENT`
  (`enable_data_leak_prevention`), `TAG_PACKAGE_INSTALL_FAILED`, and `TAG_PACKAGE_UNINSTALL_FAILED`
  (`package_failure_security_logging_enabled`). `DeviceConnectivityManagement` adds
  `WIFI_TETHERING_MINIMUM_SECURITY_LEVEL` (`policy_streamlining_wifi_tethering_minimum_security_level`), and
  `DevicePolicyManagerInternal` adds `unregisterAdvancedSecurityTelemetrySource()` (`xdr_reporting_enabled`).
  `PccSandboxManagerServiceImpl` and `PccEgressPeriodicService` tighten multi-user Content Protection consent
  checks. SystemUI adds `AutofillRemoteAppRenderer` (`enable_ace_autofill_remote_app_renderer`) and
  `ScreenWhisperBridgeService` Autofill whisper support (`surface_based_workflows`).

### Notable integrations

- **`platform/external/ff-a-acs` (Arm FF-A Architecture Compliance Suite)**: Imported in r2 (`METADATA:5-19`,
  v1.2 from `ARM-software/ff-a-acs`). It supplies portable C/assembly FF-A v1.2 specification compliance tests
  for Normal/Secure world communication, matching Trusty's FF-A notification and `trusty-ffa.ko` work.
- **CompOS key caching, RKPD attestation checks, and DeviceLock updates (`system/security`,
  `RemoteKeyProvisioning`, `DeviceLock`)**: `validateCompOsAppPublicKey` and `regenerateCompOsAppPublicKey`
  (`system/security/ondevice-signing/CompOsAppPublicKeyManager.h`) sign and verify CompOS public app keys and
  export `ACompOs_KeyCache_OdsignMetrics` into `odsign-metrics.txt`. `RemoteKeyProvisioning` checks that the
  public key in a generated attestation certificate matches the requested key (`Provisioner.java`). It treats
  4xx `HTTP_CLIENT_ERROR` responses as `ERROR_PERMANENT` in `RegistrationBinder` and closes `MediaDrm` leaks
  in `WidevineProvisioner`. `DeviceLock` enables offline secondary-user kiosk provisioning when preinstalled
  for another user (`ProvisionHelperImpl`). It bypasses Private DNS on non-VPN fallback gRPC channels
  (`ChannelFactory.java`) and adds `StringResolverUtils` (`StringResolverUtils.java`) for partner custom
  provisioning strings. It also removes four launched flags (`device_id_type_serial`,
  `notify_kiosk_setup_finished`, `extra_device_lock_version`, and `clear_device_restrictions`).

## E.10 UI Framework

`SystemUIAuxiliary` enters the tree as a new repository for Jetpack Ink screen-recording markup. Shared
SystemUI libraries add runtime parameter tuning (`tunable`), SafeParcelable LLM prompts
(`ondeviceintelligencelib`), and extracted Cue Bar components (`cuebarlib`). `View`, HWUI, `RemoteViews`,
`WebViewZygote`, Minikin/Fonts, Accessibility, and `Launcher3` also receive platform updates. Three new
`external/*` repositories arrive, and `external/gf-fonts` replaces 15 legacy `external/google-fonts/*`
repositories.

### New projects

**`packages/apps/SystemUIAuxiliary` (`platform/packages/apps/SystemUIAuxiliary`)** is a new top-level
repository. Its first module, `ScreenRecordingMarkup`, builds as the privileged, platform-signed,
`system_ext_specific` APK `SystemUI-ScreenRecordingMarkup` (`ScreenRecordingMarkup/Android.bp`). The manifest
defines the signature-level permission `com.android.systemui.screenrecord.permission.USE_MARKUP` and requests
`SYSTEM_ALERT_WINDOW` (`ScreenRecordingMarkup/AndroidManifest.xml`). It also exports `MarkupService`
(`android:foregroundServiceType="systemExempted"`) guarded by `USE_MARKUP`.

- **AIDL contract (`IMarkupService` / `IMarkupServiceCallback`)**: SystemUI's markup pod defines
  `IMarkupService.aidl` at
  `frameworks/base/packages/SystemUI/pods/screencapture/record/markup/aidl/src/api/com/android/systemui/screencapture/record/markup/IMarkupService.aidl`.
  It exposes `show(int displayId, int windowType)`, `hide()`, `isVisible()`, `setColor(int color)`, and
  `setCallback(IMarkupServiceCallback)`. `IMarkupServiceCallback.aidl` defines
  `onVisibilityChanged(in boolean isVisible)`.
- **Jetpack Ink overlay**: `ScreenRecordingMarkup` depends on `androidx.ink_ink-authoring`,
  `ink-authoring-compose`, `ink-brush`, `ink-rendering`, `ink-storage`, and `ink-strokes`
  (`ScreenRecordingMarkup/Android.bp`). `MarkupInteractor`
  (`ScreenRecordingMarkup/src/main/com/android/systemui/screenrecord/markup/domain/interactor/MarkupInteractor.kt`)
  decodes `R.raw.screenrecording_markup` (`screenrecording_markup.brushfamily`) into an Ink `BrushFamily` and
  resolves the target `Display`. `MarkupViewModel` (`ui/viewmodel/MarkupViewModel.kt`) builds a `Brush` (size
  `15f`, epsilon `0.1f`, caller-supplied ARGB color). `MarkupDialogFactory` (`ui/MarkupDialogFactory.kt`)
  mounts Jetpack Ink's `InProgressStrokes` composable inside a full-screen translucent `ComponentDialog`
  driven by `MarkupService` (`MarkupService.kt`). `DismissExceptionHandler` (`DismissExceptionHandler.kt`)
  calls `onVisibilityChanged(false)` synchronously via `onProcessAboutToCrash()` if the auxiliary process
  crashes.
- **SystemUI wiring and scaffolding status**: SystemUI's pod
  `frameworks/base/packages/SystemUI/pods/screencapture/record/markup/` supplies `MarkupServiceComponentName`
  (`aidl/.../MarkupServiceComponentName.kt`), `MarkupServiceRepository`
  (`src/api/.../MarkupServiceRepository.kt`), `MarkupServiceRepositoryImpl`
  (`src/main/.../MarkupServiceRepositoryImpl.kt`), and `ScreenCaptureMarkupModule`
  (`src/dagger/.../ScreenCaptureMarkupModule.kt`). `MarkupServiceRepositoryImpl` binds via
  `bindServiceAsUser(..., Context.BIND_AUTO_CREATE, UserHandle.CURRENT)`. The feature flag
  `com.android.systemui.large_screen_record_markup`
  (`frameworks/base/packages/SystemUI/aconfig/systemui.aconfig`) is enabled in `trunk_staging`
  (`build/release/aconfig/trunk_staging/com.android.systemui/large_screen_record_markup_flag_values.textproto`).
  `SystemUI_pod_monolith_apis` includes the `.aidl_api` and `_api` libraries (`packages/SystemUI/Android.bp`).
  However, in `android-17.0.0_r2`, `com.android.systemui.screencapture.record.markup_dagger` is not yet wired
  into `packages/SystemUI/pods/bundle/{aosp,core,phone}/Android.bp`, and
  `packages/SystemUI/AndroidManifest.xml` does not yet request `USE_MARKUP`. The cross-process markup path
  remains scaffolded pending UI integration.

#### SystemUI-to-ScreenRecordingMarkup cross-process architecture

```mermaid
flowchart LR
    SYSUI["SystemUI<br/>(MarkupServiceRepositoryImpl)"] -->|"bindServiceAsUser<br/>(IMarkupService, USE_MARKUP)"| SVC["SystemUIAuxiliary<br/>(MarkupService)"]
    SVC -.->|"IMarkupServiceCallback<br/>(onVisibilityChanged)"| SYSUI
    SVC -->|"show/hide/setColor"| INT["MarkupInteractor<br/>(BrushFamily.decode)"]
    SVC -->|"createFullscreenDialog"| DLG["MarkupDialogFactory<br/>(ComponentDialog + InProgressStrokes)"]
    DLG -->|"creates"| VM["MarkupViewModel<br/>(Brush builder)"]
    VM -.->|"observes state"| INT
```

### New modules

- **`frameworks/libs/systemui/tunable/`** (flag `com.android.systemui.shared.tunable`): Adds a runtime
  parameter-tuning library (`TunableValue`, `SettingsRepository`, `StaticRepository`) and proto schema
  generator `tools/definitions_generator.py`. Clients can adjust motion and spring parameters without
  rebuilding binaries.
- **`frameworks/libs/systemui/ondeviceintelligencelib/`**: Adds a `SafeParcelable` annotation processor
  (`SafeParcelProcessor.java`) and SafeParcelable on-device LLM prompt models (`Content`, `Candidate`,
  `GenerateContentRequest`, `GenerateContentResponse`).
- **`frameworks/libs/systemui/cuebarlib/`** (extracted from `Launcher3`): Moves shared Cue Bar / Proactive
  Assistance components (`ActionModel`, `InsightListener`, `AmbientCueLogger`, `AmbientCueAceLogger`,
  `PillStyleViewModel`, `EnergyEffectsModifier`) out of `Launcher3`. "Magic Cue" terminology is renamed to
  "Proactive Assistance".
- **`frameworks/libs/systemui/monet/generator/` (`monet_dynamiccolors_generator`)**: Adds a build-time host
  generator (`MonetColorsGenerator.java`) that emits `colors_dynamic.xml` directly from `DynamicColors.java`,
  replacing static XML copies in `dynamiccolors/`. `dynamiccolors` also adds `gen_widget`, `SurfaceEffect4`,
  and a Wear theme service flag package.
- **SystemUI pods and Flexiglass scenes (`frameworks/base/packages/SystemUI/`)**: Adds `UserSelectionScene`
  (`compose/features/src/com/android/systemui/login/ui/composable/UserSelectionScene.kt`), a Flexiglass HSUM
  signed-out user-selection scene gated by `com.android.systemui.enable_hsum_login_screen_in_sysui`.
  `VisualizerViewHostService` (`src/com/android/systemui/personalcontext/VisualizerViewHostService.kt`) hosts
  `SurfaceControlViewHost` instances for embedded personal-context views under
  `android.service.personalcontext.surface_based_workflows`. `ScreenRecordingControlService`
  (`src/com/android/systemui/screenrecord/service/ScreenRecordingControlService.kt`) exposes
  `IScreenRecordingControlService` to `MediaProjectionManagerService` (`MediaProjectionManagerService.java`).
  SystemUI also enables `clock_modernization` and `clock_modernization_shade_header` (`cp4a`) alongside
  `ClockManagerService` (Section E.7), and adds an `IAutofillInsightConverterService` implementation and
  `pinpad_copy` / `bouncer_copy` pods.
- **`OverlayHost` and `WorkspaceSignalProvider` (`packages/apps/Launcher3`)**:
  `quickstep/src/com/android/launcher3/overlay/OverlayHost.kt` defines the Launcher-to-overlay view and
  transition contract. `src/com/android/launcher3/organizer/data/WorkspaceSignalProvider.kt` serializes
  workspace cell coordinates and widget dimensions behind `com.android.launcher3.condo_planner`.

### Architecture changes

**View, HWUI, and Gesture Tunneling (`frameworks/base`).**

- **Public backdrop effects**: `View.setBackdropRenderEffect(@Nullable RenderEffect)`
  (`frameworks/base/core/java/android/view/View.java`) and `RenderNode.setBackdropRenderEffect(...)` become
  public APIs gated by `com.android.graphics.hwui.flags.set_backdrop_render_effect_api`
  (`libs/hwui/aconfig/hwui_flags.aconfig`). `BackgroundBlurDrawable` moves onto `android.view.BlurRegion`.
- **Rust PNG codec in HWUI**: Registers `SkPngRustDecoder` and `SkPngRustEncoder` across HWUI entry points and
  `ImageDecoderService` (`libs/hwui/hwui/CodecRegistration.cpp`, `libs/hwui/utils/PngEncoder.h`), gated by
  `com.android.graphics.hwui.flags.enable_rust_png` (`libs/hwui/aconfig/hwui_flags.aconfig`).
- **ADPF Timeline API in HWUI**: `CanvasContext` passes `ANativeWindow` and `ASurfaceControl` surface handles
  through `HintSessionWrapper`, `libandroid`, and `HintManagerService` to SurfaceFlinger's `ISessionManager`
  for CPU/GPU timeline telemetry. The path is gated by `adpf_timeline_api` and
  `com.android.graphics.hwui.flags.adpf_hwui_timeline` (`hwui_flags.aconfig`).
- **Paint and renderer flags**: `android::Paint` drops public `SkPaint` inheritance next to the new
  `native_paint_auxiliary_effects` flag (`hwui_flags.aconfig`). HWUI and `View` also add
  `vulkan_default_and_fallback` (`288-293`, disabled by default in `cp4a` and `trunk_staging` with no
  `ENABLED` override), `wide_color_gamut_by_default` (`312-317`), `progressive_blur_api` (`334-339`), and
  `render_ahead` flags.
- **View-tree gesture tunneling and shared surfaces**: Gated by
  `android.view.flags.abstract_gesture_action_view_api`, `ViewRootImpl`, `ViewGroup`, and `View` add top-down
  gesture event dispatch to the focused leaf child. `ViewGroup` also adds parent interception and subscription
  aggregation. `ViewRootImpl` adds `SharedAnimationController` (`shared_surface_transition_animation` in
  `trunk_staging`, Section E.6), while `SelectionToolbarRenderService2`
  (`SelectionToolbarRenderService2.java`, `ISelectionToolbarService.aidl`) backs
  `SelectionToolbarProviderFactory` (`system_selection_toolbar_session_enabled` in `cp4a`) alongside
  `ImageDecoderSandboxService` (Section E.4).

**Native WebView Zygote (`android.webkit.native_webview_zygote`).** When the renderer ABI matches the device
primary ABI and the flag is enabled, `WebViewZygote`
(`frameworks/base/core/java/android/webkit/WebViewZygote.java`) prewarms `NativeZygoteProcess`. It spawns
`SpawnSubspeciesAndroidNative` instead of a Java child zygote. Both
`libs/native_activity_thread/src/library_loader.rs` and `native/webview/loader/loader.cpp` map the reserved
`WebViewLibraryLoader` address space with `MAP_FIXED_NOREPLACE`. Clean `/data/misc/shared_relro/*.relro` pages
thus remain shared across the Native WebView Zygote and app processes.

**RemoteViews and RemoteCompose (`frameworks/base`).**

- **Mixing and payload caps**: Under `android.appwidget.flags.enforce_remote_compose_limits`, `RemoteViews`
  (`core/java/android/widget/RemoteViews.java`) forbids mixing `DrawInstructions` (RemoteCompose) with
  traditional XML-based `RemoteViews`. `AppWidgetServiceImpl`
  (`services/appwidget/java/com/android/server/appwidget/AppWidgetServiceImpl.java`) enforces a 21 MB total
  cap (1 MB instructions plus 20 MB image assets).
- **Extensible player and asset offloading**: When `android.appwidget.flags.replaceable_remote_compose_player`
  is enabled, `RemoteViews` inflates `RemoteComposePlayer` from `R.layout.remote_compose_player`
  (`RemoteViews.java`). Hosts can substitute custom players via `LayoutInflater.Factory`. `RemoteViews`
  replaces raw `Bitmap` actions with `Icon`-backed actions and `ImageCache` deduplication. It also exposes
  `@SystemApi` `VisualizerViewAction` and `InsightVisualizerSession`
  (`android.service.personalcontext.public_apis`) so agent understanders return `RemoteViews` instead of raw
  `View` objects.
- **XR widget draw-instruction APIs (`android.appwidget.flags.xr_widgets_support`)**: Exported flag
  `android.appwidget.flags.xr_widgets_support` (`core/java/android/appwidget/flags.aconfig`, enabled read-only
  in `build/release/aconfig/cp4a/android.appwidget.flags/xr_widgets_support_flag_values.textproto`) exposes
  two public getters in `core/api/current.txt`. `RemoteViews.getDrawInstructions()` (`RemoteViews.java`)
  returns the attached `DrawInstructions` from `SetDrawInstructionAction`, resolving responsive containers to
  `findSmallestRemoteView()` for sized layouts or `mPortrait` for orientation layouts.
  `RemoteViews.DrawInstructions.getBytes()` (`RemoteViews.java`) returns an unmodifiable list of copied
  `byte[]` payloads so XR hosts (such as `GlassesCore`) and custom RemoteCompose players can render widgets
  without standard `RemoteViews` inflation. Although the flag description still mentions a system permission
  from an initial `@SystemApi` prototype (`READ_REMOTEVIEWS_DRAW_INSTRUCTIONS` in `baab6d51d7658`), both
  getters shipped as public APIs (`0a8e1a6603d64`, `5ad8a939cb96e`) with no permission check.

**Fonts and Text (`frameworks/base` and `frameworks/minikin`).**

- **Lazy font loading**: `MinikinFontSkia` (`libs/hwui/hwui/MinikinSkia.cpp`) and `Typeface` defer `SkData`
  and `SkTypeface` loading until accessed, gated by `com.android.text.flags.lazy_font_loading`. The companion
  `hb_font` lazy initialization in `frameworks/minikin` (`lazy_font_loading2`) was reverted before r2
  (`f93ea31e`).
- **Supplemental font updates and default font customization**: `FontUpdateRequest` and
  `PersistentSystemFontConfig` add supplemental font file and family updates
  (`com.android.text.flags.add_supplemental_font`) for dynamic geopolitical symbol updates. Under
  `com.android.text.flags.default_font_customization`, `FontConfig` and `Typeface` add `preload="always"`
  support in fallback XML during Zygote init. `ActivityThread` reads per-app default font overrides from
  manifest metadata, and OEMs gain configurable default font selection.
- **Minikin fallback scoring**: `frameworks/minikin` adds region-matching locale scoring
  (`com.android.text.flags.use_region_for_font_fallback`) and default emoji presentation scoring (`ce36cc7f`).

**Accessibility (`frameworks/base`).**

- **Shortcut-driven service lifecycle**: `AccessibilityManagerService` and `ShortcutUtils` implement delayed
  binding and persistence for services declaring `FLAG_REQUIRE_SHORTCUT`, gated by
  `android.view.accessibility.new_shortcut_lifecycle`.
- **System-owned ComputerControl proxy**: Moves `ComputerControlAccessibilityProxy` and `IStabilityListener`
  ownership from VDM client processes into `ComputerControlSessionImpl` in `system_server`
  (`android.companion.virtualdevice.flags.computer_control_system_owned_a11y_proxy`).
- **Batching and Color Filter**: Batches accessibility event dispatch via `Choreographer`, adds
  `VirtualMouseInterceptor`, and defines `android.view.accessibility.enable_color_filter`
  (`core/java/android/view/accessibility/flags/accessibility_flags.aconfig`).

**SystemUI and Shared Libraries (`frameworks/base`, `frameworks/libs/systemui`, `packages/apps/SystemUIGo`).**

- **Strict deps and SystemUIGo**: `SystemUI-core` enables `strict_deps` enforcement, while
  `packages/apps/SystemUIGo` adopts `PerDisplaySystemDecorationsReferenceModule`
  (`src/com/android/systemui/go/PerDisplaySystemUIGoModule.java`) to support per-display system decorations.
- **MSDL and Wireless Connected Displays**: `msdllib` adds `MultisensoryDelegate` to route simple haptic
  tokens through `MultisensoryManager` (`android.os.multisensory.enable_multisensory_feedback`) and fall back
  to `Vibrator` for dynamically scaled tokens. `displaylib` and SystemUI introduce the Wireless Connected
  Displays repository, interactor, view model, and QS tile details stack
  (`com.android.systemui.wireless_connected_displays`).
- **Dream policy and SystemUI surfaces**: `DreamPolicy` extracts dream policy evaluation from
  `PowerManagerService` and `DreamManagerService`. SystemUI adds
  `RequestEnablePersonalContextUnderstanderActivity` (`PERSONAL_CONTEXT_*` permissions) and `AgentIcon`
  lockscreen integration. It also adds QS Camera Launch and IME tiles, a 3-state HID permission dialog, and
  `ComputerControl` task-based screenshot policy enforcement.

**Launcher3 (`packages/apps/Launcher3`).**

- **Home Organizer ("Condo Planner")**: Adds `OrganizerActivity` Material Shared Axis X transitions,
  entry/exit animations, and `RenderNode`-backed workspace page previews (`WorkspacePreviewLoader`) behind
  `com.android.launcher3.condo_planner`. `condo_planner_just_overview` replaces `isolate_workspace_organizer`.
- **Workspace AppFunctions**: Expands `WorkspaceAppFunctions`
  (`modules/appfunctions/src/com/android/launcher3/appfunctions/workspace/WorkspaceAppFunctions.kt`) with
  `moveItem`, `removeItem`, `removeScreen`, and `addItem` transactions/validators plus `AppFunctionException`
  error mapping.
- **Home Screen Files**: `FileOperationServiceProxy`
  (`src/com/android/launcher3/homescreenfiles/FileOperationServiceProxy.kt`), gated by
  `enableHomeScreenFilesFileOperationServiceProxy`, forwards copy and move operations to `DocumentsUI`'s
  `HomeScreenFileOperationProvider` until public FileManager APIs arrive. `Launcher3` also adds custom
  home-screen file icon shapes and trashed-file cell restoration.
- **Taskbar and Workspace Performance**: `TaskbarInteractionPolicyController`
  (`quickstep/src/com/android/launcher3/taskbar/TaskbarInteractionPolicyController.kt`) centralizes drag,
  long-press, and right-click gating. Taskbar recents show desktop and split tasks with
  `TaskbarRecentAppsIconCache` and add a Remote Apps button
  (`com.android.launcher3.enable_taskbar_remote_apps`). `LauncherExecutorsModule` adds the `@TaskbarUi` thread
  executor (`Executors.java`, `enable_taskbar_ui_thread` in `cp3a`/`cp4a`). Workspace swipe tests per-widget
  hardware layers (`enable_individual_hw_layers_on_swipe`), while the page indicator
  (`enable_compose_page_indicator`) and `TaskHeaderView` migrate to Compose.

### Notable integrations

- **`external/gf-fonts` (unified Google Fonts and desktop supplemental fonts)**: Replaces the 15 removed
  per-font repositories under `platform/external/google-fonts/*` with one repository. It also adds
  metric-compatible desktop fonts (`arimo`, `cousine`, `tinos`, `gelasio`, `comedicsans`, `comicrelief`,
  `whendings1`-`4`, and siblings). `external/gf-fonts/Android.bp` gates the `google-fonts` `filegroup` on
  `release_flag("RELEASE_ENABLE_SUPPLEMENTAL_FONT_FOR_DESKTOP")` and
  `soong_config_variable("product_characteristics", "has_desktop")`.
  `supplemental_desktop_fonts.mk` adds those 42 TTF files to `PRODUCT_PACKAGES` on desktop builds to match the
  Windows/desktop font aliases in `frameworks/base`.
- **`external/combo-breaker` (Compose multi-column text flow)**: Vendors Romain Guy's `combo-breaker` Compose
  widget (`external/combo-breaker/Android.bp`) for flowing text around arbitrary shapes across columns.
  Visibility is restricted exclusively to `//frameworks/base/packages/SystemUI/pods/notifications/content/ui`.
  Because `Android.bp` there does not yet link it into `com.android.systemui.notifications.content.ui_main`,
  it is pre-staged in r2.
- **`external/impress-prebuilts` (display-safety rendering library)**: Ships `cc_prebuilt_library_shared`
  `libimpress` (`arm64`, `x86_64`, `linux_x86_64`, plus `include/impress.h`) in
  `external/impress-prebuilts/Android.bp`, with visibility restricted exclusively to
  `//packages/services/display_safety:__subpackages__` (the AAOS HARry display-safety runtime).
- **`packages/modules/WebApp` (TWA Installer)**: Raises `minSdk` to 37 and binds generated TWA APKs to the
  installing browser (`WebAppInstaller.kt`, `enable_web_app_service_v2`). It adds monochrome/maskable/fallback
  icon generation, CSS color parsing, and confirmation screenshots.
  `com.android.webapp.flags.enable_web_app_service_by_default` lets Settings hide the Web App Service
  Developer Option when enabled by default.

### Removed projects

The manifest drops 15 standalone `platform/external/google-fonts/*` repositories and merges them into
`platform/external/gf-fonts`: `arbutus-slab`, `arvo`, `barlow`, `big-shoulders-text`, `carrois-gothic-sc`,
`coming-soon`, `cutive-mono`, `dancing-script`, `fraunces`, `karla`, `lato`, `lustria`, `rubik`,
`source-sans-pro`, and `zilla-slab`.

## E.11 System Apps

`Settings` adds automated Catalyst API-contract checks and reorganizes Desktop Settings. It also ships new
screens for PCC Audit Logs, App Lock, Android OS Verification, Accessibility Color Filter, and Supervision App
Limits. `DocumentsUI` bridges desktop Home Screen Files for `Launcher3` and yields SAF intents via priority
rules when the new Mainline `packages/modules/Files` module is enabled.

### New modules

- **Settings: PCC Audit Log Dashboard (`packages/apps/Settings/src/com/android/settings/privacy/pcc/`)**:
  Registers `Settings$PccDashboardActivity` (`AndroidManifest.xml`) behind
  `com.android.settings.flags.privacy_dashboard_pcc_audit_logs_enabled`. `PccDashboardFragment`,
  `PccDashboardScreen.kt`, `PccDashboardViewModel.kt`, and `AuditLogViewerFragment` back the UI with JSON
  audit-log export (`pcc_kotlin_migration_enabled`).
- **Settings: App Lock (`packages/apps/Settings/src/com/android/settings/safetycenter/ui/applock/`)**: Adds
  `AppLockFragment.kt`, `AppLockAuthenticationActivity.kt` (`android.settings.APP_LOCK_SETTINGS`,
  `AndroidManifest.xml`), `AppLockApiScreen.kt`, a Safety Center source, and a Private Space promo.
  `android.security.app_lock_apis` and `android.security.app_lock_core` gate the feature.
- **Settings: Android OS Verification
  (`packages/apps/Settings/src/com/android/settings/binarytransparency/`)**: Adds
  `BinaryTransparencyFragment.kt`, `BinaryTransparencyViewModel.kt`, and
  `BinaryTransparencyFragmentApiScreen.kt` behind
  `com.android.settings.flags.enable_binary_transparency_in_safety_center`. They surface Key Attestation
  device info (`AttestationUtils.kt`), boot state, and risks, together with `DeviceIdentifierFragment.kt` and
  the multi-step `VerifyAnotherDeviceActivity.kt` flow.
- **Settings: Accessibility Color Filter
  (`packages/apps/Settings/src/com/android/settings/accessibility/colorfilter/`)**: Adds
  `ColorFilterFragment.kt`, `ColorFilterApiScreen.kt`, `ColorSpectrumSlider.kt`, hue/intensity sliders, and
  interactive peek comparison under `android.view.accessibility.enable_color_filter`.
- **Settings: Supervision App Limits
  (`packages/apps/Settings/src/com/android/settings/supervision/applimits/`)**: Adds
  `SupervisionManageAllAppsScreen.kt`, `SupervisionAppLimitEditorScreen.kt`, and `SupervisionTimePicker.kt`
  (`android.app.supervision.flags.enable_supervision_package_usage_apis`) for per-app time limits and
  blocking.
- **Settings: USB Device Details
  (`packages/apps/Settings/src/com/android/settings/connecteddevice/usb/UsbDeviceDetailsFragment.java`)**:
  Surfaces apps holding persistent USB device permissions
  (`android.hardware.usb.flags.enable_persistent_usb_device_permissions`).
- **Settings: Cellular Security UI (`packages/apps/Settings/src/com/android/settings/network/telephony/`)**:
  Adds `CellularSecuritySettingsFragment.java`, `CellularSecurityScreenApi.kt`, and
  `cellularsecurity/{CellularSecurityTimeline.kt, SecurityEventReceiver.kt}` gated by
  `key_enable_cellular_security_api` (`cp4a`).
- **`packages/apps/Login` HSUM user-selection app (`packages/apps/Login`)**: Adds a `system_ext` Hilt/MVVM
  `HOME` and `LAUNCHER_APP` (`LoginLauncherActivity.kt`, `AndroidManifest.xml`). It is preinstalled in `user0`
  via `preinstalled-packages-platform-hsu-as-login.xml` to display the boot user picker on HSUM devices.

### Architecture changes

**DocumentsUI coexistence and transition with `packages/modules/Files`.** Android 17 r2 adds the Compose-based
`packages/modules/Files` Mainline module (`com.android.filesapp`). It ships in the `com.android.files` APEX
and is gated off by default via `RELEASE_FILES_MODULE` (`packages/modules/Files/apex/Android.bp`). Rather than
deleting `DocumentsUI`, the two coexist through intent-filter priority preemption and phased API decoupling:

- **Intent-filter priority preemption**: In `packages/apps/DocumentsUI/AndroidManifest.xml`,
  `TrampolineActivity` handles `ACTION_GET_CONTENT` at `android:priority="120"`. `PickActivity` handles
  `ACTION_OPEN_DOCUMENT`, `ACTION_CREATE_DOCUMENT`, `ACTION_GET_CONTENT`, and `ACTION_OPEN_DOCUMENT_TREE` at
  `android:priority="100"`. In `packages/modules/Files/AndroidManifest.xml`, `PickActivity` raises
  `ACTION_GET_CONTENT` to `android:priority="130"` to override `DocumentsUI`'s `TrampolineActivity`. It also
  raises `OPEN_DOCUMENT`, `CREATE_DOCUMENT`, and `OPEN_DOCUMENT_TREE` to `android:priority="110"`.
  `preinstalled-packages-com.android.filesapp.xml` installs `com.android.filesapp` for `FULL`, `MANAGED`, and
  `PRIVATE` profiles. When `RELEASE_FILES_MODULE` is enabled, SAF picker/saver intents resolve to `FilesApp`.
  Otherwise `DocumentsUI` remains active.
- **API migration prep**: `DocumentsUI` removes `@Hide` `DocumentsContract` API usage
  (`matchSearchQueryArguments` in `TestDocumentsProvider.java`) before `DocumentsContract` moves into the
  `Files` module. It also replaces `enableDocumentsTrashApi` checks with an SDK 37 runtime check
  (`FlagUtils.kt`).

#### Coexistence and intent routing between `DocumentsUI` and `packages/modules/Files`

```mermaid
flowchart TD
    APP["App SAF Intent<br/>(GET_CONTENT / OPEN_DOCUMENT / CREATE_DOCUMENT)"] --> PM["PackageManager Intent Resolution"]
    PM -->|"RELEASE_FILES_MODULE=true<br/>priority 130 / 110"| FILES["packages/modules/Files<br/>(com.android.filesapp PickActivity)"]
    PM -->|"RELEASE_FILES_MODULE=false<br/>priority 120 / 100"| DOCS["packages/apps/DocumentsUI<br/>(TrampolineActivity / PickActivity)"]
    L3["Launcher3<br/>(FileOperationServiceProxy)"] -->|"ContentProvider.call()<br/>HOME_SCREEN_FILE_OPERATIONS"| HSF["HomeScreenFileOperationProvider<br/>(DocumentsUI)"]
```

**DocumentsUI: `HomeScreenFileOperationProvider`, Peek handlers, and async loaders.**

- **Launcher3 bridge**:
  `packages/apps/DocumentsUI/src/com/android/documentsui/provider/HomeScreenFileOperationProvider.kt` exposes
  `call()` methods (`moveToHomeScreen`, `copyToHomeScreen`) so `Launcher3`'s `FileOperationServiceProxy` can
  enqueue `FileOperationService` jobs from any `DocumentsProvider` to the home screen.
  `com.android.documentsui.flags.homescreen_file_operations_contentprovider` gates the provider, and
  `com.android.documentsui.HOME_SCREEN_FILE_OPERATIONS` (`signature|recents`, `AndroidManifest.xml`) guards
  access.
- **Peek and query architecture**: `src/com/android/documentsui/peek/` adds `FileTypeHandlerFactory`,
  `PdfTypeHandler`, `WebViewTypeHandler`, `AudioAndVideoTypeHandler`, and `PeekInputHandler` (Space/Enter/Esc
  keyboard control). `DocumentsUI` also adds `InMemorySortingCursorWrapper` (`ColumnStorage`),
  `SingleProviderSearchLoader`, `ObserverRegistrationManager`, and platform-offloaded async directory queries
  (`documentsprovider_async_sequence_number`).

**Settings: Catalyst API-contract tracking and Desktop reorganization.**

- **API-contract validation registry**: Adds `packages/apps/Settings/settings-api-registry/` (`README.md`,
  `golden_list_screens.json`, `golden_list_preferences.json`, and `golden_list_preferences_validated.json`)
  and `generate_settings_api_json.sh`.
  `src/com/android/settings/validation/{ApiContractModels.kt, schema.md, settings_api.json}`
  (`SettingsApiGeneratorTest`) enforces key, type, sensitivity, and write-permission contracts across Catalyst
  screens.
- **AppFunctions and Catalyst migrations**: Links `getDeviceStateScreens`, `getDeviceStateItem`,
  `getDeviceStateItems`, `setDeviceStateItem`, and preference-list AppFunctions with
  `SettingsApiCallerSourceContext` and `SettingsApiProviderMetricsLogger`. Catalyst migrations advance across
  `26q4`, `27q1`, and `27q2` flags.
- **Desktop Settings reorganization**: Adds `com.android.settings.flags.desktop_settings_reorg`
  (`DesktopSettingsUtils.shouldShowDesktopSettingsReorg()`), top-level Bluetooth (`top_level_bluetooth`) and
  desktop Connected Devices pages, and password-by-default LSKF for desktop.

### Notable integrations

- **Settings: Special App Access and Privacy/Connectivity additions**: Special App Access adds per-device HID
  permission toggles (`src/com/android/settings/spa/app/specialaccess/HidAccess.kt`,
  `com.android.hardware.input.hid_api`), `MANAGE_CONTACTS` (`ManageContactsPreferenceController.kt`,
  `android.permission.flags.manage_contacts_permission_enabled`), and `MANAGE_ASSISTANT_AUDIO`. Developer
  Options adds `DisableUserspaceAoaPreferenceController` and hides the Web App Service Developer Option when
  `enable_web_app_service_by_default` is active. Settings also adds Proactive Assistance settings and
  app-inclusion controls, SIM theft protection (locked-SIM removal notification and unenrollment PIN flow),
  and Notification Intelligence settings. Settings also adds Auracast live mic and Audio Stream QS tile
  integration. Expanded Status Bar Settings add tri-state notification icons, mute/vibrate icons, and battery
  percentage.
- **WallpaperPicker2 and ThemePicker**: `WallpaperPicker2` adds a direct-set desktop wallpaper flow
  (`DesktopPreviewScene.kt`, `com.google.android.desktop.personalization.flags.desktop_streamline`) and a
  main-screen promo carousel (`enable_picker_main_screen_promo_carousel`). It also moves categories to Jetpack
  Compose, integrates AI Clocks (`enable_ai_clocks`), and adds `REQUEST_FULLSCREEN_MODE`. `ThemePicker`
  integrates the clock editor and AI clock presets into `WallpaperPicker2`, adds app-launch quick-affordance
  icon support (`com.android.systemui.shared.app_launch_quick_affordances`) with deletion confirmation, and
  removes `librenderscript-toolkit`.
- **ContactsPicker and Contacts**: `ContactsPicker` (`minSdk`/`targetSdk` 37) switches from `READ_CONTACTS` to
  `MANAGE_CONTACTS` behind `android.security.fix_wm_deadlock_in_content_uri_permission_apis`
  (`AndroidManifest.xml`). It enables `ACTION_PICK_CONTACTS` for `targetSdk < 37` callers, forwards
  `ACTION_PICK` via `startActivityAsCaller`, and disables system overlays against tapjacking. `Contacts`
  updates to SDK 37 and fixes restricted PII columns in `AggregationSuggestionEngine`.
- **EyeDropper, DeviceDiagnostics, VirtualGamepad, AvatarPicker, StorageManager**: `EyeDropper` upgrades
  `ScreenCaptureHelper.kt` to 16-bit half-float (`RGBA_F16`) capture and CPU-side WCG-to-sRGB conversion to
  prevent color quantization shifts. `DeviceDiagnostics`, `VirtualGamepad`, `AvatarPicker`, and
  `StorageManager` receive targeted Truth test migrations, Switch/Voice Access and TalkBack fixes, rotation
  handling, and desktop string overrides. None introduces new architectural modules.

## E.12 AI & Devices

Android 17 r2 removes the legacy NNAPI vendor stacks (`external/armnn`, `external/android-nn-driver`,
`external/ComputeLibrary`) and `external/renderscript-intrinsics-replacement-toolkit` from the manifest
alongside the `android.hardware.neuralnetworks` HAL deprecation (E.3). `NpuManager` adds `USE_NPU` permission
gating, `WorkStatusListener`, and a Rust-backed `INpuAllocator`. `packages/modules/NeuralNetworks` expands
`OnDeviceIntelligence` gateway sessions and Content Protection APIs. `AdServices` and `SdkSandbox` delete
deprecated Privacy Sandbox on-device implementations, and `PersonalContext` is emptied. `AppSearch` adds
Aegis-to-AiSeal VM-to-VM migration, `AppFunctions` adds safety evaluation, and `ComputerControl` moves input
APIs to async callbacks. `system/chre` advances to CHRE API v1.13 with `DataFlowAllocator`, `MessageProxy`,
Motion Context HAL, and ML-DSA-44 verification.

### New modules

- **Rust `INpuAllocator` Binder service and `NpuMemoryManager` (`packages/modules/NpuManager`)**: Adds
  `NpuAllocatorImpl` (`service/jni/npu_allocator.rs`), `WorkerThreadPool`, and `AllocatorBufferRegistry`.
  `NpuMemoryManager.nativeCreateAllocator()`
  (`service/java/com/android/server/npumanager/NpuMemoryManager.java`) initializes the native allocator. The
  feature is gated behind `com.android.npumanager.memory_preempt_reuse` (`flags/npumanager_flags.aconfig`). It
  handles NPU shared buffer allocation, preemption, and cross-client reuse asynchronously.

- **`NpuManager` `WorkStatusListener` and `WorkInfo` (`packages/modules/NpuManager`)**: Adds `@SystemApi`
  `WorkStatusListener` (`framework/java/android/npumanager/WorkStatusListener.java`) with `onWorkRequested`,
  `onWorkStarted`, and `onWorkEnded` callbacks. Also adds `WorkInfo` (`WorkInfo.java`), which provides
  `getId()`, `getGroupId()`, `getUid()`, `getPid()`, and original requesting UID attribution. Both APIs are
  gated by `com.android.npumanager.work_status_listener` (`flags/npumanager_flags.aconfig`).

- **`OnDeviceIntelligence` Gateway Sessions and Content Protection (`frameworks/base` +
  `packages/modules/NeuralNetworks`)**: Adds `@SystemApi` `GatewaySession`
  (`packages/NeuralNetworks/framework/platform/java/android/app/ondeviceintelligence/GatewaySession.java`) and
  `IOnDeviceIntelligenceGatewayService`. Both are gated behind
  `android.app.ondeviceintelligence.flags.on_device_intelligence_26q4`
  (`packages/modules/NeuralNetworks/flags/ondevice_intelligence.aconfig`). Binding-restricted PCC apps can now
  open direct binder sessions to an OEM AI Gateway verified to hold `PROVIDE_ON_DEVICE_INTELLIGENCE`. The
  update also adds `OnDeviceModel.prewarm()`, `EmbeddingModel` lifecycle dates, and `EmbeddingRequest`
  options. Under `android.app.privatecompute.flags.enable_intent_classification`, it adds
  `ContentProtectionModel`, `ProtectionRequest`, and `ProtectionResponse` APIs.

- **CHRE `DataFlowAllocator`, `MessageProxy`, Motion Context HAL, and ML-DSA-44 (`system/chre`)**:

    - **`DataFlowAllocator` (`data_flow/include/data_flow/data_flow_allocator.h`)**: Packs sub-80-byte queue
      metadata into contiguous 1 KB blocks. It allocates data blocks from Pigweed `BuddyAllocator` slabs using
      an adaptive `calculateConfig` cost model.
    - **`MessageProxy` (`util/include/chre/util/message_proxy.h`)**: Combines `MessageRouter` proxy hubs,
      endpoint/session state, and `MessageProxyTransport` serialization. It adds a `Primary`/`Secondary`
      peer-role startup handshake.
    - **Motion Context HAL (`host/motioncontext/aidl_service/MotionContextService.h`)**: Implements
      `IMotionContext` over an injectable `MotionContextChreClient` (in-process or standalone) and tracks
      clients with `ClientHandler`.
    - **ML-DSA-44 verification and `contexthub_cli` plugins**:
      `platform/shared/include/chre/platform/shared/boringssl/mldsa.h` adds `mldsa44_verify()`, which wraps
      BoringSSL for post-quantum nanoapp authentication. `contexthub_cli` (renamed from
      `chre_aidl_hal_client`) adds a dynamic `.so` plugin engine (`PluginManager`, `PluginContext`, and a
      `nearby` power-testing plugin).

- **AiSeal DMA donation and Supervision Scene (`frameworks/base`)**: `AiSealManager`
  (`core/java/android/aiseal/AiSealManager.java`) adds `DonateMemoryBufferRequest`, `DonatedMemoryBuffer`, and
  memory-sharing capability checks. These APIs are gated by `android.aiseal.aiseal_memory_sharing_api`. In
  SystemUI, `Scenes.Supervision`, `SupervisionRestrictedModeInteractor`, and `SupervisionInteractor` handle
  Supervision Scene redirection. This is gated behind `com.android.systemui.supervision_lockscreen_scene` and
  `android.app.supervision.flags.enable_supervision_modes`.

### Architecture changes

**`NpuManager` permission gating, priority updates, and flag stabilization (`packages/modules/NpuManager`).**
`PriorityManager.java` requires `Manifest.permission.USE_NPU` for apps targeting SDK 38+ (above
`CINNAMON_BUN`) when `com.android.npumanager.npumanager_use_npu_permission` (`npumanager_flags.aconfig`) is
enabled. Apps targeting SDK 37 keep `PackageManager.FEATURE_NEURAL_PROCESSING_UNIT` checks. `NpuManager` also
adds `OPPORTUNISTIC` priority (`opportunistic_priority`) and propagates `libwrapfd` initialization errors. It
deprecates single-argument `ModelLoadRequestCallback.onRequestUnloadModel(ModelLoadRequest)`
(`ModelLoadRequestCallback.java`) in favor of the overload that takes a reason. On flags, it removes
`@FlaggedApi` and code usages of `npumanager_enabled` (keeping the exported declaration in
`npumanager_flags.aconfig`) and deletes `npumanager_block_missing_feature`.

**`AppSearch` Aegis-to-AiSeal VM migration, ANN scheduling, and client pagination
(`packages/modules/AppSearch`).**

- **Bidirectional Aegis/AiSeal VM migration**: `IsolatedStorageServiceManager` introduces `VmBackend`
  (`service/java/com/android/server/appsearch/isolated_storage_service/VmBackend.java`) with `AegisBackend`
  and `AiSealBackend`. `DataMigrationUtil` (`DataMigrationUtil.java`) implements `MIGRATE_AEGIS_TO_AISEAL` and
  reverse `MIGRATE_AISEAL_TO_AEGIS` (wiping AiSeal Icing data on reverse migration). Both directions are gated
  by `com.android.appsearch.flags.enable_aiseal_isolated_storage` (`flags/appsearch.aconfig`) and DeviceConfig
  `appsearch.aiseal_storage_enabled`. `AppSearchAiSealConfig/assets/vm_config.json` requires tenant `uid`s
  `20000` (`com.android.appsearch`) and `20001` (`com.android.i18n`). Aegis unfreezing migration defaults to
  `true`.
- **ANN maintenance, pagination, and caller restrictions**: `AppSearchMaintenanceService` schedules
  `maintainAnnIndex` tasks on schema or document updates (`enable_embedding_approximate_nearest_neighbor`,
  `flags/appsearch.aconfig`) and cancels jobs when a user stops or is removed. `AppSearchImpl` adds
  client-side page size limits and Java-side page buffering (`enable_client_side_pagination`,
  `flags/appsearch.aconfig`). `AppFunctionStaticMetadata.java` adds `accessLevel`
  (`enable_restricting_function_callers`). `VisibilityCheckerImpl` deletes the legacy AppFunction
  `getValidAgents()` allowlist check so AppSearch no longer depends on `AppFunctionManager`. Under
  `enable_restrict_enterprise_access_without_policy`, `ENTERPRISE_ACCESS` schemas without a DPM policy
  permission require `INTERACT_ACROSS_USERS_FULL`.

#### AppSearch VM Backend Migration Path in Android 17 r2

```mermaid
flowchart LR
    HOST["Host Icing Storage"] -->|"MIGRATE_HOST_TO_VM"| AEGIS["AegisBackend<br/>(IsolatedStorageService)"]
    AEGIS -->|"MIGRATE_AEGIS_TO_AISEAL<br/>(enable_aiseal_isolated_storage)"| AISEAL["AiSealBackend<br/>(AppSearchAiSealConfig uid 20000)"]
    AISEAL -->|"MIGRATE_AISEAL_TO_AEGIS<br/>(wipe AiSeal Icing)"| AEGIS
```

**Privacy Sandbox (`AdServices` & `SdkSandbox`) deprecation (`packages/modules/AdServices`) and
`PersonalContext` removal (`packages/apps/PersonalContext`).**

- **`AdServices` and `SdkSandbox` teardown**: Under `com.android.adservices.flags.adservices_deprecated`,
  `TopicsService` (`TopicsService.java`), `AdSelectionService` (`AdSelectionService.java`),
  `CustomAudienceService`, and `ProtectedSignalsService` drop their kill-switches and return deprecation
  failures unconditionally. Deleted core on-device execution classes include `EpochManager`, `EpochJob`,
  `OnDeviceClassifier`, and `ClassifierManager` for Topics. AdSelection deletes `OnDeviceAdSelectionRunner`,
  `AdBidGenerator`, and `AuctionServerPayloadFormatter`, while Protected Signals deletes
  `PeriodicEncodingJobWorker` and `UpdateProcessingOrchestrator`. In SDK Sandbox,
  `sdk_sandbox_api_deprecation` flag cleanup completes, and `LoadSdkSession`, `SdkSandboxServiceProvider`,
  `SdkSandboxRestrictionManager`, and `SdkDexVerifier` are removed.
- **`PersonalContext` app emptied; `PersonalContextManagerService` active (`packages/apps/PersonalContext`,
  `frameworks/base`)**: Commit `aefa375` deletes all application sources, manifests, protos, `src-aicore`
  bindings, and tests from `packages/apps/PersonalContext`. Only `OWNERS` remains in r2. `frameworks/base`
  runs the active `PersonalContextManagerService` (`SystemServer.java`, `PersonalContextManagerService.java`)
  to coordinate refiners, understanders, and renderers per user.
- **PCC Framework v2 (`frameworks/base`)**: `PccSandboxManagerServiceImpl`
  (`PccSandboxManagerServiceImpl.java`) adds `AuditLogDatabaseManager` (`AuditLogDatabaseManager.java`) for
  per-user serialized SQLite audit logs. Six `android.app.privatecompute.flags` flags turn on in `cp4a`:
  `enable_pcc_framework_support_v2`, `enable_pcc_auditability_updates`,
  `enable_pcc_audit_log_pcc_to_pcs_logging`, `enable_pcc_assistant_egress`, `pcc_caller_checks_changes`, and
  `pcc_permission_changes_v2` (alongside `enable_intent_classification` and
  `implement_backoff_on_pcc_service_crash_v2`).
- **Companion continuity, Talisman attestation, and VDM single-app mirroring (`frameworks/base`)**:
  `UniversalClipboardController` (`UniversalClipboardController.java`) is rebuilt over
  `SystemDataTransportMessenger` behind `universal_clipboard` (`cp4a`). `CompanionMessageService`
  (`CompanionMessageService.java`, `CompanionMessageServiceCatalog.java`) routes typed companion messages such
  as `MESSAGE_ONEWAY_PCC`. `SecureTransport` (`SecureTransport.java`) upgrades channels to `SecureChannel.V3`
  with `TrustTokenManager` verification behind `use_talisman_attestation` (`cp4a`). VirtualDeviceManager also
  adds single-app mirroring (`VirtualDeviceImpl.java`, `support_single_app_mirroring` in `cp4a`).
- **DLP helper and DPM policy callbacks (`frameworks/base`)**: `DataLeakPreventionHelperService`
  (`android/service/dataleakprevention/DataLeakPreventionHelperService.java`,
  `packages/DataLeakPrevention/.../DataLeakPreventionHelperService.kt`) adds async content-URI logging context
  hooks. `DevicePolicyManagerService` adds `PolicyCallbackManager` (`PolicyCallbackManager.java`) to dispatch
  resolved device-wide and per-user policy callbacks.

**CHRE API v1.13, async sensors, wakeup attribution, and variants (`system/chre`).** CHRE archives API v1.12
and bumps `CHRE_API_VERSION` to `CHRE_API_VERSION_1_13` (`0x010d0000`,
`chre_api/include/chre_api/chre/version.h`). Nanoapp and PAL sensor layers add `chreSensorConfigureAsync`,
`SharedDataRegionManager` adds region invalidation, and `DataFlowManager` adds HAL debug dumpsys.
`WakeupStatsManager` (`core/include/chre/core/wakeup_stats_manager.h`) separates message-triggered host
wakeups from telemetry-triggered (`METRIC_LOG`) wakeups. CHPP adds dynamic `chppTransportEnable()` and
`chppTransportDisable()` calls plus message service publishing. Tinysys splits BLE socket offload, and the
nanoapp loader adds binary bounds checks and fixed-size `mSegments`. `xring` (`aosp_armv81m_xring`) and
`chsys` build variants are also added.

**ComputerControl, AppFunctions, and Supervision (`frameworks/base`).**

- **ComputerControl async execution and system-owned proxy**: Input APIs (`swipe`, `longPress`, `insertText`,
  `tap`, `performAction`) move to an asynchronous `InteractionOutcomeReceiver` and `CancellationSignal` model
  serialized by `AsyncInteraction` (`ComputerControlSessionImpl`). `computer_control_system_owned_a11y_proxy`
  moves accessibility proxy and `VirtualDevice` ownership to `system_server`, so
  `DisplayLaunchPermissionChecker` queries original session owners by display ID. `ComputerControl` adds
  cross-device peripheral notifications (`computer_control_cross_device_notifications`, 1-hour TTL, CDM
  payload bounds) and cross-device authentication (`computer_control_cross_device_authentication`). It also
  adds `startShortcut`, async `requestScreenshot`, `AllowlistManager` migration
  (`computer_control_allowlist_from_allowlist_manager` at `companion/virtual/flags/flags.aconfig`), and
  `AppInteractionAccess` consent migration (`app_interaction_access_control_enabled`). Version target
  requirements are gated by `computer_control_support_v5` and `computer_control_require_v5`.
- **AppFunctions and Supervision**: `AppFunctionManagerServiceImpl` integrates
  `AppFunctionSafetyEvaluationHelper` (`AppFunctionSafetyEvaluationHelper.java`, gated by
  `build.RELEASE_SAFETY_EVALUATOR_EXTENSION`) for pre-request and post-response `SafetyEvent` evaluation. It
  also decouples from access control by renaming `MANAGE_APP_FUNCTION_ACCESS` to
  `MANAGE_APP_INTERACTION_ACCESS`. `SupervisionService` requires `QUERY_USERS` or `MANAGE_USERS` on listener
  registration. It protects Settings while supervision is active and unsuspends `SUPERVISION_SYSTEM_ENTITY`
  packages when disabled.

### Notable integrations

- **TensorFlow/TSL 2.19, LiteRT externalization, and OpenCL/LLVM (`external/tensorflow`,
  `external/opencl/llvm-project`, `packages/modules/NeuralNetworks`, `NpuManager`)**: `external/tensorflow`
  removes `tensorflow/lite/experimental/litert` (moved upstream to `google-ai-edge/litert`) and prunes
  `tensorflow/compiler/Android.bp`. `NpuManager` CTS `DelegateApp` (`tests/cts/DelegateApp/jni/Android.bp`)
  builds `libLiteRt_client` against `litert_cc_sdk_srcs.txt` and packages prebuilt `libLiteRt.so`
  (`libLiteRt_testing`). It skips LiteRT initialization during legacy NNAPI tests.
  `packages/modules/NeuralNetworks` updates its remaining CPU operations (`Reverse`, `Multinomial`) for
  TensorFlow/TSL 2.19 and `ml_dtypes_headers`. `external/opencl/llvm-project` regenerates `Android.bp` and
  `cmake_generated` headers for `libclvk`.
- **`OnDevicePersonalization`**: Packages test APKs and TradeFed configs
  (`OnDevicePersonalizationPerfScenariosTests.xml`, `FederatedComputePerfScenariosTests.xml`) for CrystalBall
  benchmarking across TensorFlow and Federated Compute changes.

### Removed projects

- **`platform/external/armnn`**, **`platform/external/android-nn-driver`**,
  **`platform/external/ComputeLibrary`**, and
  **`platform/external/renderscript-intrinsics-replacement-toolkit`** are removed from the r2 manifest
  (`manifest_diff.json`). Removing `android.hardware.neuralnetworks` (`IDevice`) from
  `compatibility_matrix.202704.xml` (E.3) and extracting LiteRT from `external/tensorflow` accompany this
  shift. These changes retire AOSP-bundled vendor NNAPI driver stacks and legacy RenderScript migration shims.
  On-device ML shifts to `NpuManager`, `OnDeviceIntelligence`, and standalone LiteRT SDKs.

## E.13 Infrastructure

Between `android-17.0.0_r1` and `android-17.0.0_r2`, release configs advance to `cp3a` and `cp4a` with JDK 25
and DEX v41 enabled, alongside Linux `arm64` host toolchain support. Soong adds `cc_library_bundle`, Bonsai
test-suite pruning, and `SNAPI` SBOM/notice generation, while Metalava moves to declarative `--api-surface`
configs. In testing, `libpts` runs Bluetooth SIG PTS in headless Wine, and `netsim` switches builds to Rust
`netsim-next`. `atest` streams results to AnTS V4, while `Tradefed` drops `ddmlib` for pure ADB.
Virtualization splits `vm_profiles.json` into `libvm_profiles`, adds `crosvm_minimal`, modularizes `crosvm`,
and extends `TerminalApp` with Wayland and USB passthrough.

### New projects

- **`tools/libpts` (`platform/tools/libpts`)**: Adds a host Python library (`Android.bp`, module `libpts`) and
  32-bit MinGW Windows server (`server/main.cc`). Together, the two automate the Bluetooth SIG Profile Tuning
  Suite (PTS) in headless Wine on Linux without Xvfb. `libpts` binds Wine COM ports over Linux PTYs to
  Rootcanal TCP sockets with real-time BTSnoop H4 logging (`libpts/hci.py`). It parses `.picsx`, `.pixitx`,
  and `.ets` XML definitions (`libpts/config_models.py`, `libpts/ets.py`) and maps numeric MMI prompts via
  `libpts/data/mmi_ids.json` (`libpts/mmi.py`). Test verdicts travel over bidirectional TCP JSON IPC
  (`libpts/pts.py`, `libpts/runner.py`). Tradefed integrates this via `PtsBotMoblyTest`
  (`tools/tradefederation/test_framework/com/android/tradefed/testtype/pandora/PtsBotMoblyTest.java`), which
  extends `MoblyBinaryHostTest` to run PTS-bot Mobly scripts.
- **`prebuilts/metalava` (`platform/prebuilts/metalava`)**: A new prebuilt Maven dependency repository
  (`Android.bp`). It provides `prebuilts-metalava-antlr4-runtime`, `prebuilts-metalava-antlr4-tool`,
  `prebuilts-metalava-asm`, and supporting AndroidX and Apache libraries for building Metalava in AOSP.
- **Linux `arm64` host toolchain prebuilts (3 repositories)**: `platform/prebuilts/clang/host/linux-arm64`
  (`clang-r584948b`, `clang-r596125`, `clang-r614150`), `platform/prebuilts/go/linux-arm64` (Go `1.25.9`), and
  `platform/prebuilts/rust-toolchain/linux-arm64` (`1.95.0`/`1.96.0`, which defines `libstd.linux-arm64`)
  supply native `linux-arm64` host build toolchains for AOSP builds.

#### Headless Bluetooth SIG PTS automation flow (`tools/libpts` + Tradefed)

```mermaid
flowchart LR
    TF["Tradefed PtsBotMoblyTest<br/>(MoblyBinaryHostTest)"] --> PY["libpts Python runner<br/>(runner.py / pts.py)"]
    PY --> WINE["Headless Wine prefix<br/>(graphics=null, ALSA dummy)"]
    WINE --> SRV["server.exe (i686 MinGW)<br/>ETSManager.dll SDK"]
    SRV <-->|TCP JSON IPC| PY
    SRV <-->|Wine COMx symlink| PTY["HciBridge (hci.py)<br/>PTY-to-TCP + BTSnoop"]
    PTY <--> RC["Rootcanal / virtual BT<br/>(Android DUT stack)"]
```

### New modules

- **Soong native ESP and `ota_recovery` partition modules (`build/soong`, `build/make`)**: `build/soong` adds
  `prebuilt_esp_file` (`etc/prebuilt_etc.go`), `vfat` (`vfat:12/16/32`) filesystem generation, and
  `android_esp` partition wiring in `android_device` and `fsgen` (`android_esp.img`). `build/make` and
  `bootable/prebuilts` consume these modules. For OTA recovery isolation, Soong adds `ota_recovery_ramdisk`
  image variants across CC, Rust, shell, and `gen_build_prop.py`, plus `ota_recovery_container` packaging in
  `fsgen` and `build/make`.
- **`cc_library_bundle` (`build/soong/cc`)**: Adds a shared-library bundle module type (`cc/library.go`,
  `cc/bundle_test.go`) that merges `bundled_libs` into one platform image library. Consumers automatically
  link against the bundle for ZAPTS page-table sharing, and `apex` disables symlink optimization when ZAPTS
  redirect is active.
- **Bonsai test-suite pruning and `test_ownership` (`build/soong/test_suites`)**: Adds `#REFERENCED_SUITES:`
  macro suite pruning, differential denylists for unselected tests, and `bonsai_pruning_report.json`
  telemetry. It also exports `test_ownership` and `test_ownership_defaults` Soong modules to Soong API.
- **AVF `libvm_profiles` and `crosvm_minimal` (`packages/modules/Virtualization`)**: Moves `vm_profiles.json`
  parsing into `libs/libvm_profiles/src/lib.rs`. It adds `setProfileName` LLNDK/Java APIs, `vcpu_affinity`,
  and `boostUclamp` support, gated by `RELEASE_AVF_VM_PROFILES` (`true` in `trunk_staging`).
  `build/apex/Android.bp` adds `crosvm_minimal` to the AVF APEX to reduce Microdroid RAM usage.
- **`LinuxVmManager` and `smol-usernet` (`packages/modules/Virtualization/android/TerminalApp`)**: Adds the
  `LinuxVmManager` client library (`Android.bp`) so external apps can run commands through
  `TerminalIntentActivity`. It also adds `GuestDocumentsProvider` host-guest directory sharing (`virtmgr`) and
  `smol-usernet`, a userspace TCP/UDP/ICMP proxy with `traceroute` gated by
  `com.android.system.virtualmachine.flags.vhost_user_network`.

### Architecture changes

**Release configuration and build flag progression (`build/release`).** `build/release/release_configs/` adds
`cp3a.textproto` (inheriting `mainline_2026_07` and `cp2a`) and `cp4a.textproto` (inheriting
`mainline_2026_09` and `cp3a`). Key toolchain and runtime flags in `flag_declarations/` and `flag_values/` at
`android-17.0.0_r2` include:

- **Enabled in `cp4a` (and `trunk_staging`)**: `RELEASE_BUILD_WITH_JDK_25` (`true`), `RELEASE_USE_DEX_V41`
  (`true`), `RELEASE_UPROBESTATS_LIBBPF` (`true`, which switches UprobeStats to `libbpf-rs` and `.bpf`
  programs), `RELEASE_D8_RELEASE_MODE_BY_DEFAULT` (`true`), `RELEASE_AVF_ENABLE_UDS_CERTS_IN_VM_ATTESTATION2`
  (`true`), `RELEASE_BUILD_CLANG_VERSION` (`clang-r596125`), and `RELEASE_PLATFORM_SDK_VERSION_FULL="37.2"`
  (inheriting `RELEASE_PLATFORM_SDK_VERSION="37"` from `cp2a`).
- **Enabled in `trunk_staging` only**: `RELEASE_ART_ENABLE_BUILD_TIME_DEXOPT` (image-level build-time dexopt),
  `RELEASE_ZYGOTE_AWARE_PAGE_TABLE_SHARING`, `RELEASE_SISO_RACING`, `RELEASE_CAR_SDV_ENABLE_INTEGRATION`,
  `RELEASE_AVF_VM_PROFILES`, `RELEASE_AVF_ENABLE_WAYLAND_BRIDGE`, `RELEASE_STRIP_UNUSED_JNI_ARCH_BY_DEFAULT`,
  and `RELEASE_DMESGD_RUST_BACKEND`.
- **Scaffolded (`false` by default)**: `RELEASE_FILES_MODULE`
  (`flag_declarations/RELEASE_FILES_MODULE.textproto`, Files APEX replacing DocumentsUI),
  `RELEASE_GRAPHICS_MODULE` (`flag_declarations/RELEASE_GRAPHICS_MODULE.textproto`, Graphics APEX),
  `RELEASE_LIBCORE_TARGET_JAVA_25` (`flag_declarations/RELEASE_LIBCORE_TARGET_JAVA_25.textproto`), and
  `RELEASE_R8_OPTIMIZE_BY_DEFAULT`.

**Soong, Blueprint, `build/make`, and Aconfig (`build/*`).**

- **Linux `arm64` host builds**: `build/envsetup.sh` and `core/envsetup.mk` detect `linux-arm64` hosts.
  `build/soong/android/config.go` and `android/arch.go` enable host musl (`UseHostMusl`) on `linux-arm64` and
  stage `libc_musl.so` and remote JDK inputs into sandboxes. `build/soong` also adds `armv9-2a-sme2-nosve-sme`
  and `armv9-3a-nomops` CPU variants.
- **Soong API (`SNAPI`), Siso, and sandboxing**: `SnapiService` adds Unix Domain Socket (UDS) and TCP dual
  transport plus filesystem, device, and test-suite metadata collection. It also adds `--snapi` backends for
  `gen_sbom` and `gen_notice_xml` (`tools/sbom/gen_notice_xml.py`) backed by `soong_api.db`. Siso adds
  `USE_RBEPROXY`, `SOONG_BOOTSTRAP_WITH_RBE`, `SOONG_SISO_RACING`, and `SOONG_TWO_PHASE_CACHING`, and removes
  legacy `rewrapper` code. It also expands `nsjail` action sandboxing to `javac`, `turbine`, `kotlinc`/`ksp`,
  `droidstubs`, `rust_protobuf`, and `target-files` packaging.
- **Blueprint partial analysis & Variants-on-Demand (VoD)**: `build/blueprint` upgrades to Go 1.25 and adds
  automatic fallback from partial analysis to full analysis. It adds passive-module activation, on-demand
  variant dependency checks (`OtherModuleDependencyExactVariantExists`), `bpmodify` batch/select operations,
  and `nsjail` sandboxing for Go unit tests.
- **Aconfig v4 integer flags & flag grouping**: `build/make` and `build/soong` add `v4` storage format support
  for `int64` flags and `--lazy-init` C++ codegen (`RELEASE_ACONFIG_CPP_LAZY_INIT`). They also add flag
  grouping (`group_declarations`, `PURPOSE_FLAG_GROUP`, `enable_aconfig_flag_grouping`, `--verify-groups`).

**Metalava declarative API surfaces (`tools/metalava`).** Metalava deprecates `--show-*-annotation` and
`--show-for-stub-purposes-annotation` flags in `ApiSelectionOptions.kt`. In their place, it uses
`<api-surface>` and `<selection-criteria>` config files with `--api-surface` and `SelectedApiUpdater`
(supporting `contents=delta|standalone`). It removes `@doconly` Javadoc tag support in favor of configured
annotations (`Issues.UNSUPPORTED_DOC_TAG`) and deprecates `@removed`. `stub-annotations` gains `@Hide` and
`ChecksFlag`, and Metalava adds `HidingApiMethodOverride` and `REQUIRES_SYSTEM_PERMISSION` lint checks.
Metalava also adds Java `sealed`/`record` and Kotlin context-parameter/multiplatform signature support, and
embeds Perfetto tracing.

**Virtualization and `crosvm` (`packages/modules/Virtualization`, `external/crosvm`).** Microdroid adds
`android17-6.18` GKI guest kernel support (`build/microdroid/microdroid_gki-android17-6.18.json`).
`TerminalApp` adds an experimental Wayland bridge (`wayland_bridge=true`), which starts `sommelier` in the
guest when `RELEASE_AVF_ENABLE_WAYLAND_BRIDGE` is set. It also adds USB device passthrough (`openUsbDevice()`,
gated by `terminal_usb_support`), SFTP copy-and-run, and `ProfilingManager` memory-anomaly and OOM heap-dump
capture (`TerminalProfilingManager.kt`). `security_vm` adds `ISecureClock` and `IAuthGraphKeyExchange` proxies
in `virtmgr`. `virtualizationservice` adds `AssignableDeviceSelector` (`byLabel` or `byPath`,
`AssignableDeviceSelector.aidl`) and `IVfioBindingGuard` (`IVfioBindingGuard.aidl`,
`vfio_handler/src/vfio.rs`) for RAII VFIO device bindings. Downstream, `external/crosvm` adds AArch64 virtual
EL2 (`FEAT_NV2` via `--nested`), pKVM device assignment, CLI MTE support, `pvclock` snapshot restore,
`rutabaga_gfx` 1.80, and Android `virtio_wl` builds. It also begins splitting `virtio-blk`, `virtio-net`,
`virtio-scsi`, `virtio-snd`, `virtio-tpm`, `virtio-rng`, and `virtio-vsock` into separate crates with
`VirtioDeviceModule`.

**Test harnesses and virtual connectivity (`netsim`, `asuite`, `tradefederation`, `mobly`, `acloud`, `cts`,
`platform_testing`).**

- **`tools/netsim`**: Switches builds and distribution to the Rust `netsim-next` daemon (`netsimd`) and CLI
  (`netsim`). This retires `netsimdx` and deprecates legacy C++ targets and CMake. It adds `modem-rs` cellular
  emulation (VSOCK/dual-FD, XML SIM profiles, STK/SMS/UICC) and a Casimir NFC bridge with `NfcService` gRPC,
  spatial NFC, and PCAP. It also adds a runtime-switchable pure-Rust `slirp` network engine, Bluetooth Channel
  Sounding ranging, and the `Verify` BDD/HDD test runner.
- **`tools/asuite` (`atest`, `adevice`)**: Implements an asynchronous AnTS V4 REST/GCS streaming daemon
  (`ants_v4_client.py`, `background_upload_daemon.py`) and removes legacy AnTS V3 fallbacks and
  `background_uploader` replay. It adds `--fail-fast` CLI chaining (auto-enabled at 100% in agentic runs and
  rolled out via A/B experiment) and experimental `--fast-run` for instrumentation tests. `--ai-debugging`
  (`ai_debugging.py`) invokes Jetski CLI on test failures.
- **`tools/tradefederation` & `tools/acloud`**: Enables AnTS V4 (`--use-ants-v4`) and Build API v4 by default.
  Tradefed adds `ResultDBLogSaver`, `GsiValidityPreparer`, `run_on_pcc_sandbox` module parameterization, and
  `--fail-fast` suite/instrumentation cancellation. It also adds `linux_arm64` host artifact handling
  (`STANDARD_PLATFORMS`) with deviceless remote execution, `AndroidDesktopDeviceFlasher`, and pure-ADB
  migration (`DeviceStateMonitor`, `BackgroundDeviceAction`, and reboot dropping `ddmlib`). `tools/acloud`
  migrates `GetBuildInfo` and `DownloadArtifact` Build API clients to v4 and sets `CVD_INVOKER`.
- **`tools/test/desktop/mobly`**: Expands PASIT (Peripheral & Display) automation with Thunderbolt/USB4
  suites, Unigraf UTC274/power-role/data-role suites, and `PasitFwupd` dock firmware checks. It also adds
  IGT/UCD Mobly wrappers, HMR robot updates, and a `pasit-runner` skill.
- **`cts` and `platform_testing` themes**: `cts` adds Audio RTS (`audio_rts_api.proto`, `RtsRigController`,
  `RigControlServicer`) host-side rig testing, `CtsPersonalContextTestCases` (`ContextHintFlow*`), and
  `CtsMemoryBudgetManagerTestCases`. It also adds KernelTelemetry tests (`dmabuf`, `compaction`), App Lock,
  DataLeakPreventionManager, >4 GB ZIP64 APK install tests, and `run_on_pcc_sandbox` parameter support.
  `platform_testing` adds the experimental `MotionTest` library (`timeseries`, `assertions.golden`, Compose
  integration), the `PerfLib` base performance framework, and `vkms_controller` Mobly display testing. It also
  adds `sdv_test_fw` for Device Host Interface (`DHI`), `QvmManager`, and Power Management (`PWM`)
  suspend-to-RAM testing.

### Notable integrations

- **Perfetto (`external/perfetto`)**: Updates prebuilts to v58.2 (with `CHANGELOG:15` reaching v58.3). Adds
  trace recovery across device reboots (`recovered_trace_info`), `mergedClasses` heap-dump de-obfuscation, and
  updated `frameworks/base` tracing protos.
- **New testing & telemetry external dependencies**: `external/python/mypy` (with
  `external/python/mypy-extensions` and `external/python/pathspec`) backs opt-in `enable_mypy: true` Python
  static type-checking in Soong (`build/soong/python/python.go`). `external/python/pillow` (`12.1.1`) provides
  prebuilt host imaging for SDV media tests in `platform_testing`. `external/selenium`,
  `external/apache-commons-exec`, `external/opentelemetry-java`, and `external/opentelemetry-semconv` provide
  JVM WebDriver automation, process execution, and OpenTelemetry tracing hooks (`apache-commons-exec` and
  `opentelemetry-*` are scoped to `//external/selenium:__subpackages__`).

### Removed projects

- **`platform/external/rust/crates/vhost-device-vsock`**: Removed as a standalone repository after
  `vhost-device-vsock` 0.3.0 moved into the unified `platform/external/rust/android-crates-io` monorepo.

## E.14 Device Support

Between `android-17.0.0_r1` and `android-17.0.0_r2`, Software-Defined Vehicle (SDV) components relocate from
`/system_ext` to `/system` and drop VINTF stability on telemetry AIDLs. `sdv_gateway` is removed, so IVI apps
talk directly to comms agents through `libsdvgatewayclient`. `display_safety` integrates the 3D `Impress`
engine next to Impeller. AAOS adds Slim Profiles, per-root-task UX restrictions, RemoteCompose widgets, and
AppFunctions V2. Android TV adds Watchdog monitor-only and opt-out controls, and `device/google/trout` is
removed from the manifest. Android XR and MicroXR (`xr_peripheral`) add projected-mode surfaces, standalone
D2D Wi-Fi, cross-device authentication metadata, spatial audio tracking, and telemetry.

### New modules

- **Impress 3D ADAS bindings (`packages/services/display_safety`, `external/impress-prebuilts`)**:
  `display_safety` adds `impress-rs-bindgen` and safe `impress` wrapper crates
  (`framework/graphics/impress/src/lib.rs`) that link against `libimpress` from the new
  `external/impress-prebuilts` repository (`Android.bp`). These bindings drive `har-adas-viz`
  (`CameraController`, `DynamicSplineMesh`, road lane and blindspot overlays, and parking sensor proximity
  arcs).
- **HAR Reference Audio HAL Daemon, Vendor PALs, & Lazy gRPC Plugin (`packages/services/display_safety`)**:
  Adds a Rust TinyALSA-based Audio HAL daemon for HAR chime and safety audio. It defines `@VintfStability`
  vendor PAL interfaces `IHarAudioVendor`
  (`service/aidl/audio/com/google/displaysafety/audio/IHarAudioVendor.aidl`) and `IHarCameraVendor`
  (`service/aidl/camera/com/google/displaysafety/camera/IHarCameraVendor.aidl`). It also splits
  `harry-grpcio-server` into a dynamically `dlopen`-loaded plugin (`libharry_grpcio_server_plugin.so`) behind
  a lightweight `HarGrpcioServer` trait shim.
- **SDV Identity & Telemetry Modules (`system/software_defined_vehicle/*`)**: `middleware` adds
  `sdv_spiffe_id_resolver` (`spiffe_id_resolver/src/main.rs`, `ISpiffeIdResolver.aidl`), gated by
  `com.android.sdv.middleware.flags.spiffe`. `lifecycle_management` adds `IIdentityRegistry.aidl` in place of
  `IIdentityVerifier`. `sdv_gateway` introduces `libsdvgatewayclient_sdk` (a `C++` SDK-backed compatibility
  shim). `telemetry` adds `NetworkPublisher` (`publishers/network/.../NetworkPublisherService.kt`, which
  queries `NetworkStatsManager`) and a `stats` publisher (`publishers/stats/`).
- **AAOS RemoteCompose & Widget Picker (`packages/services/Car`, `packages/apps/Car/Launcher`)**:
  `car-builtin-lib` adds `CarRemoteComposePlayer` (`CarRemoteComposePlayer.java`) and
  `CarRemoteComposeApplier` to map VHAL properties and OEM tokens into RemoteCompose widgets. `CarLauncher`
  adds `WidgetPickerActivity`, `AdaptiveControlBar` with `FlexibleControlBarController` and
  `FlexibleControlBarBinder` (`FlexibleControlBarController.kt`, flag `flexible_control_bar`), and Prism
  AppGrid (`enable_prism_appgrid_features`).

### Architecture changes

**SDV `/system` relocation, `sdv_gateway` removal, and permissions-only Authz
(`system/software_defined_vehicle/*`, `hardware/sdv/interfaces`).** Across the 16
`system/software_defined_vehicle/*` repositories and `hardware/sdv/interfaces`, three structural changes land:

- **Partition & VINTF migration**: SDV agents, middleware, telemetry, lifecycle, orchestration, and
  `hardware/sdv/interfaces` move from `/system_ext` to `/system`. Telemetry AIDLs (`google.sdv.telemetry*`)
  drop `stability: "vintf"` and `vintf_fragment_modules`. With VINTF stability gone,
  `packages/services/Car/car_product/build/car_system.mk` can conditionally include `sdv_ivi_system.mk` when
  `ENABLE_SDV_INTEGRATION=true` (guarded by `RELEASE_CAR_SDV_ENABLE_INTEGRATION`).
- **`sdv_gateway` daemon removal**: Because IVI Android apps now talk directly to SDV comms agents through
  `libsdvgatewayclient` (`libsdvgatewayclient/Android.bp`), `sdv_gateway` deletes `libsdvgateway`
  (`CommStackForGateway`, `SdvGatewayContextImpl`, `SdvGatewaySessionImpl`). It also splits
  `sdv_ivi_rt_service` into `sdv_ivi_rt.identity_verifier` and `sdv_ivi_rt.privileged_gateway_networking`
  (`power_state_dispatcher.rs`).
- **Permissions-only Authz**: `service_authz` makes `PermissionsOnly` the default enforcement strategy instead
  of legacy ACLs. Configurations in `vsidl`, `samples`, `orchestration`, `vpm`, and `middleware` update to
  match.

#### SDV r2 consolidation (direct IVI-to-agent comms and `/system` migration)

```mermaid
flowchart TB
    subgraph Core["SDV Core VM (/system)"]
        LCM["lifecycle_management<br/>(IIdentityRegistry, sched presets)"]
        ORCH["orchestration (SOA 2.0)"]
        TEL["telemetry (non-VINTF)<br/>Network + Stats publishers"]
        SOME["some_ip (dynamic VSIDL configs)"]
        VSIDL["vsidlc (System Graph +<br/>integrated RC generator)"]
    end

    subgraph IVI["AAOS IVI VM (/system + /product)"]
        APP["IVI App / VHAL Proxy"] --> LIB["libsdvgatewayclient<br/>(direct agent comms; sdv_gateway removed)"]
        LIB --> AGENTS["sd_agent_ivi / DT / RPC<br/>+ sdv_spiffe_id_resolver (flagged)"]
        HAR["HARry (bootstrap/updatable APEX)<br/>Impeller + Impress ADAS + Audio HAL"]
        CAR["car_system.mk<br/>(ENABLE_SDV_INTEGRATION)"] --- AGENTS
    end

    AGENTS <-->|SOME/IP + Authz PermissionsOnly| Core
```

**VSIDL System Graph and SOA 2.0 (`vsidl`, `some_ip`, `lifecycle_management`, `samples`).** `vsidlc` folds the
standalone `vsidl_rc_generator` into unified `GenerateDiagnosticsConfig`, `GenerateSomeipConfig`, and
`GenerateVsidlConfig` `.binpb` steps. It adds `Host` and `Apex` System Graph grammar and context conditions
for multi-APEX service bundles. It also adds SOME/IP v2 mapping blocks and Provider APIs loaded dynamically by
`some_ip`. `lifecycle_management` adds privileged scheduling presets (`is_privileged` granting the
`priority_service_bundle` SELinux domain), `rlimits`, and `SCHED_FLAG_RESET_ON_FORK`. `samples` moves
`sdv_cloud_agent` to `/system/bin/` backed by `libasync_nats`.

**Display Safety bootstrap vs. updatable APEX (`packages/services/display_safety`).**
`com.google.sdv.display_safety.har` uses a `har_apex` Soong config module (`HARRY_APP:HAR_DEPLOYMENT_TYPE`) to
select its deployment mode. It can build either an early `post-early-init` bootstrap APEX
(`harry_app_standalone` with `bootstrap: true`, `-Wl,-rpath,/product/lib64`, ThinLTO) or an updatable
`/data`-backed mode (`harry_rw_data`), gated on `ro.boot.sdv.har.start_harry=true`.

**AAOS Multi-User, UX Restrictions, and System App Architecture (`Car`, `Car/Launcher`, `Car/Settings`,
`Car/SystemUI`, `Car/Notification`, `opt/car/services`).**

- **Slim Profiles & MUMD**: Under `android.car.feature.manage_slim_profile`, `CarUserService` adds
  `createSlimProfile`, `isSlimProfile`, `accept_shared_tokens`, and driver-to-slim app uninstall sync. It also
  adds boot-time auto-provisioning and auto-start (bypassing the User Picker when mapped). `Car/SystemUI`
  enables MUMD ScalableUI (`enable_mumd_car_wm_shell` in `cp4a`) and splits `Keyguard`, `Users`, `Window`,
  `Decor`, `Volume`, and `SystemDialogs` into modular pods. Cross-process MUMD WM Shell runs
  `CarWmShellHostService` (`CarWmShellHostService.java`) exposing `ICarWmShellHost` (`ICarWmShellHost.aidl`)
  to secondary `CarWmShellProxyController` clients (`CarWmShellProxyController.java`). It also adds
  `CarBouncerSceneContainerStartable` (`automotive_scene_container_bouncer`).
- **Root-task UX restrictions & Visibility Barrier**: `Car`, `opt/car/services`, and `Car/SystemUI` scope UX
  restrictions per root task (`enable_car_uxre_per_root_task`) and centralize per-root-task visibility
  barriers in `AutoVisibilityBarrierController` (`AutoTaskRepository`). `Car/Services` enforces
  `MANAGE_ACTIVITY_TASKS` on `onRootTask*` Binder APIs and adds `CarLaunchRulesManager`.
- **CarSettings AppFunctions V2 & Computer Control**: `Car/Settings` moves to `system_ext` and migrates to
  Jetpack AppFunctions V2 with KSP metadata generation (`DeviceStateAppFunctionService`). It also adds Screen
  Automation (`computer_control_permissions`) agent, target, and consent screens.
- **CarNotification Magic Cue**: `Car/Notification` adds `MagicCueData` (`magic_cue` flag) and Ranking
  callback integration for proactive Smart Actions and Smart Replies. `Car/systemlibs` adds a reactive
  `PanelPoolRepository` and `PanelUpdateConsumer` pipeline for ScalableUI.
- **Soong SSI & partition cleanup**: `Car` adds Soong-defined system image modules
  (`car_product/build/Android.bp`), deletes `RotaryIME` and `RotaryPlayground`, and moves `CarSettings` and
  `CarMapsPlaceholder` out of `/system`.

**Android TV Watchdog & Print Service (`opt/tv/tvsystem`, `atv`, `TvSettings`, `TvSystemUI`,
`BuiltInPrintService`).** `TvWatchdogService` adds a Global Master Opt-Out toggle
(`TvWatchdogSettings.Global.KEY_TV_WATCHDOG_ENABLED`). It defaults to legally required V1 monitor-only mode
(`IoOveruseHandler.java`), and app disablement stays behind `persist.tv.watchdog.enforce` (`false` by
default). `device/google/atv` enables `lazy_cameraserver`, registers `com.android.tv.profile` in
`TvFrameworkOverlay`, and switches to `gf-fonts` and 2D COLRv1 emoji. `TvSettings` adds Wi-Fi enterprise EAP
identity/password, Ethernet toggle persistence, and per-language keyboard layouts. `BuiltInPrintService` adds
a network security config (`cleartext` migration) and `media-col-ready` photo media-type selection.

**Android XR, MicroXR (`xr_peripheral`), and Projected Mode (`frameworks/base`, `packages/modules/Wifi`,
`frameworks/av`, `frameworks/proto_logging`).** Building on `libopenxr` (Section E.4) and `xr_widgets_support`
(Section E.10), QPR2 expands projected-mode, XR glasses, spatial-audio, and telemetry scaffolding:

- **Projected mode and manifest surfaces:** `Intent.CATEGORY_XR_PROJECTED_LAUNCHER` (`Intent.java`) identifies
  projected XR launchers behind `android.xr.xr_manifest_entries` (`trunk_staging`).
  `DisplayManager.DISPLAY_CATEGORY_XR_PROJECTED` (`DisplayManager.java`) exposes projected displays, and
  unflagged `Notification.ProjectedExtender` (`Notification.java`) removes `api_projected_extender` gating.
  Windowing adds `projected_mode_app_display_move_bugfix` (`lse_desktop_experience.aconfig`, enabled
  `READ_ONLY` in `cp3a`/`cp4a`) and `projected_mode_launch_keep_source_display_bugfix`
  (`DesktopModeLaunchParamsModifier.java`, `trunk_staging`).
- **XR peripheral (`FEATURE_XR_PERIPHERAL`) integration:**
  `com.android.wifi.flags.allow_d2d_without_sta_on_xr` (`wifi_flags.aconfig`, enabled `READ_ONLY` in
  `cp3a`/`cp4a`) enables standalone D2D Wi-Fi on XR peripherals. When active,
  `WifiGlobals.isD2dSupportedWhenInfraStaDisabled()` (`WifiGlobals.java`) skips the active infrastructure STA
  requirement. `CrossDeviceAuthenticationSourceDeviceInfo` (`CrossDeviceAuthenticationSourceDeviceInfo.java`)
  exposes `isDeviceXrPeripheral()` and `setDeviceXrPeripheral()`, wired through
  `CrossDeviceAuthenticatedMessageParser` and `CrossDeviceAuthenticationCache`. CTS mirrors the feature via
  `FeatureUtil.isXrPeripheral()`
  (`cts/common/device-side/util-axt/src/com/android/compatibility/common/util/FeatureUtil.java`).
- **Spatial multi-resume, audio, and MicroXR telemetry:** `AuthController` (`AuthController.java`) adds
  `onTaskFocusChanged()` and queries `getFocusedRootTaskInfo()` to evict biometric prompts during spatial
  multi-window focus shifts. `android.media.audio.leaudio_member_spatial_enable` (`audio_framework.aconfig`,
  enabled `READ_ONLY` in `cp4a`) gates LE Audio CSIP earbud tracking in `SpatializerHelper` and `BtHelper`,
  alongside `SPATIALIZER_PARAM_SPATIALIZED_CHANNEL_MASKS` AIDL mapping (`AidlConversionSpatializer.cpp`).
  `frameworks/proto_logging/stats/atoms/microxr/microxr_extension_atoms.proto` expands to 30 `MicroXr*` atoms
  covering boot, Bluetooth, LPAI, camera sessions, input latency, and MCU sensors.

### Notable integrations

- **`device/generic/car` & `device/google_car`**: `device/generic/car` adds VSOCK support to the Vehicle HAL
  emulator and enables Camera2 and `SampleRearViewCameraService`. It also sets `emulator_car64` `super`
  partition size to 5.0 GB (after reverting `sdk_car` Soong SSI conversion in r2). `device/google_car`
  (`tangorpro_car`) sets display density to 140, disables screen touch wake-up and AAudio MMAP, and bypasses
  the Bluetooth LE Audio allowlist for Automotive.

### Removed projects

- **`device/google/trout`**: Removed from the Android 17 r2 manifest and pruned from
  `build/make/core/tasks/meta-lic.mk` 1p license copy declarations. This ends Google's legacy Trout reference
  virtualized automotive target as AAOS virtualization shifts to Cuttlefish and SDV targets.

## E.15 Practical

`device/google/cuttlefish` adds a vendor Codec2 HEVC HAL, `virtio-media` cameras, a Rust Weaver HAL and TA,
nested pKVM host provisioning, `android_esp`, and Netsim cellular/NFC plumbing. `device/generic/goldfish` adds
Bluetooth Channel Sounding, HWC v6, DSDS, and `virtserialport` transport. `device/generic/trusty` moves QEMU
Trusty to the 6.18 GKI kernel and adds `memshare_vm`. `Traceur` builds Perfetto `TraceConfig` protos directly
and records display video, while `development/` adds AI-assisted ASan and Clippy autofix tools.

### New modules

- **Cuttlefish vendor Codec2 HAL & HEVC decoder (`device/google/cuttlefish/guest/hals/codec2/`)**: Adds
  standalone vendor AIDL daemon `android.hardware.media.c2-service-cuttlefish` (`Android.bp`) with
  `CuttlefishComponentStore` (`dmabuf`/`ion` allocator params). Includes `c2.cuttlefish.hevc.decoder`
  (`hevc/`), which handles dynamic color aspects and up to 32 concurrent instances.
- **Cuttlefish `virtio-media` camera provider (`device/google/cuttlefish/guest/hals/virtio_media/`)**: Adds
  `android.hardware.camera.provider-virtio-media-service-impl` (`src/provider/Android.bp`) and
  `BnCameraDeviceSession`. It exposes V4L2 `virtio-media` emulated cameras with multi-planar and
  concurrent-camera support.
- **Cuttlefish Rust Weaver HAL & `secure_env` TA (`device/google/cuttlefish`)**: Adds guest Rust service
  `android.hardware.weaver-service.cuttlefish` (`guest/hals/weaver/Android.bp`). On the host side,
  `secure_env` adds a matching Rust Weaver TA (`host/commands/secure_env/weaver/`).
- **`qemu_trusty_extended_arm64` & `memshare_vm` (`device/generic/trusty`)**: Adds the
  `qemu_trusty_extended_arm64` target (`trusty_extended/qemu_trusty_extended_arm64.mk`), which boots Trusty
  and Android with AVF/`pvmfw` on QEMU. Also enables `memshare_vm` with `IVmCapabilitiesService`
  (`custom_vm/capabilities_service/default/`), which calls `PKVM_VENDOR_IOCTL_ENABLE_SMC` on
  `/dev/pkvm_dma_buf_heap`.
- **AI-assisted ASan and Clippy autofix tooling (`development/tools/al-toolchain/`)**: Adds
  `asan_audit_runner.py` to run `SANITIZE_TARGET=address` builds, symbolize crashes, and apply 3-strategy
  patches. Also adds a Clippy lint autofix engine using Gemini prompt templates.

### Architecture changes

**Cuttlefish pKVM, `android_esp`, Netsim routing, and target cleanup (`device/google/cuttlefish`).**

- **Nested pKVM host provisioning**: Adding `--enable_pkvm` passes `--nested=on` to `crosvm`, disables
  `virtio-pmem`, appends `kvm-arm.mode=protected kvm-arm.protected_modules=pkvm_iommu_temp`, and stages
  `pkvm_iommu_temp.ko` in the first-stage ramdisk. Phone targets enable `pvmfw` (1 MB in
  `shared/BoardConfig.mk` after a 2 MB increase was reverted, with an optional A/B `pvmfw` partition). Trusty
  VM on Cuttlefish, NNAPI HAL, and `mdnsd` are disabled or removed.
- **Native `android_esp` & desktop alignment**: `shared/BoardConfig.mk` and `shared/device.mk` configure
  native `android_esp` partition generation (`BOARD_ANDROID_ESPIMAGE_*`). `aosp_cf_x86_64_pc` is removed.
  `aosp_cf_x86_64_desktop` (`device/google/cuttlefish/AndroidProducts.mk`) aligns with standard desktop
  makefiles (HSUM re-enabled, `Launcher3QuickStep`, `dock_mode`, DocumentsUI Material 3 overlay). `auto`
  targets conditionally inherit `sdv_ivi.mk` behind `RELEASE_CAR_SDV_ENABLE_INTEGRATION`.
- **Netsim cellular & NFC integration**: `--netsim_modem` routes cellular modem VSOCK sockets
  (`SharedFD::VsockServer`) directly to `netsimd` and disables standalone `modem_simulator`. An attempt to
  flip `--netsim_nfc` on by default was reverted before r2, so `CF_DEFAULTS_NETSIM_NFC` stays `false`
  (`host/commands/assemble_cvd/flags_defaults.h`).
- **Native OMAPI & KeyMint**: Switches Cuttlefish to native OMAPI (`RELEASE_NATIVE_OMAPI_CUTTLEFISH`), enables
  KeyMint V6 version negotiation, and makes KeyMint APEX packaging hermetic.

**Goldfish emulator HAL parity (`device/generic/goldfish`).** Upgrades `hwc3` to Composer3 V6, adds
`android.hardware.bluetooth.ranging-service.default` with LE Channel Sounding permissions, and enables Vulkan
1.4. First shipping API bumps to 37, and the NNAPI HAL is removed. NFC and UWB migrate from `/dev/hvc*` to
dynamic `virtserialport` discovery (`vendor.qemu.vport.{nfc,uwb}`). Cellular adds Dual-SIM (DSDS) support
(`iccprofile_for_sim1.xml`, comma-separated `ro.boot.modemsimulator.ports`) and virtio-console RIL fallback.

**Trusty QEMU 6.18 GKI & hermetic TEE APEXes (`device/generic/trusty`).** Switches `BoardConfigCommon.mk` to
the `6.18` GKI kernel (required for `pkvm-dma-buf-heap.ko`) and delegates `memshare-launcher` console and log
redirection to `virtmgr`. KeyMint, Gatekeeper, and HwCrypto APEXes and init scripts become hermetic, and
`widevine-vm` decrypt build support is added.

### Notable integrations

- **Traceur Perfetto capture upgrades (`packages/apps/Traceur`)**: Updates `PerfettoUtils.java` to build
  `TraceConfig` protos directly and integrates centralized `MemoryBudgetManager`. Adds `android.aflags`
  (`PerfettoUtils.java`), `buddyinfo` (`sys_stats`) sampling, and higher input-event tracing. An opt-in
  "Record display video" toggle records `android.display.video` into a `display_video` buffer
  (`PerfettoUtils.java`), gated by `debug.video_tracing_allowed`.
- **Winscope & `development/` host tools (`platform/development`)**: Winscope (`tools/winscope`) adds Jank CUJ
  tracing via `PerfettoConfigBuilder`, a CLI trace collector, and an HTTP RPC `TraceProcessor` engine. It also
  adds Winscope Assistant conversation history and direct Issue Tracker trace fetching, and removes
  `abt_chrome_extension`. `development/` adds `linux-arm64` host build support for `header-abi-dumper` and
  `cargo_embargo` `ota_recovery_ramdisk_available` support. It also adds new sample apps (`AgentTaskSample`,
  `AppCompatTest`, `TargetAppSample`, `BitmapStressApp`) and kernel swap/reclaim memory guides.

## E.16 Key Source Files Reference

| Subsystem | Key files |
| --- | --- |
| Kernel & Boot | `bootable/prebuilts/Android.bp`; `system/usb/aoa/daemon/{Android.bp, main.rs, ffi.rs, aoad.rc}`; `system/core/init/{Android.bp, init.cpp, first_stage_init.cpp, property_service.cpp, ota_utils.cpp, init.aconfig}`; `system/core/storaged/{Android.bp, rust/src/lib.rs}`; `system/core/modprobe/Android.bp`; `system/core/rootdir/{ueventd.rc, init.zapts.rc, init.zygote64.rc}`; `system/core/libcutils/ashmem-dev.cpp`; `system/fs/fs_mgr/libsnapshot/{capabilities.cpp, libsnapshot_cow/PULL_OTA_DESIGN.md, libsnapshot_cow/reconstruct_target_image.cpp}`; `system/fs/fs_mgr/liblp/super_layout_builder.cpp`; `system/update_engine/Android.bp`; `system/bpf/loader/bpfloader.rs`; `system/bpfprogs/{Android.bp, progs.aconfig, wattson.c, include/bpf_telemetry.h}`; `system/memory/lmkd/lmkd.cpp`; `system/memory/libdmabufheap/include/BufferAllocator/BufferAllocator.h`; `build/make/core/Makefile`; `kernel/configs/kernel-lifetimes.xml` |
| Native Foundation | `hardware/interfaces/compatibility_matrices/compatibility_matrix.202704.xml`; `hardware/interfaces/drm/aidl/android/hardware/drm/{IDecrypt.aidl, IDecryptFactory.aidl}`; `hardware/interfaces/security/keymint/aidl/android/hardware/security/keymint/MlKemVariant.aidl`; `hardware/interfaces/graphics/composer/aidl/android/hardware/graphics/composer3/DisplayCommand.aidl`; `hardware/interfaces/bluetooth/{bluetooth_hal/rust/src/lib.rs, bluetooth_hal/flags/bluetooth_hal.aconfig, ranging/aidl/algorithm/Android.bp}`; `hardware/interfaces/nfc/aidl/default/{Android.bp, src/main.rs}`; `hardware/interfaces/wifi/supplicant/aidl/android/hardware/wifi/supplicant/ISupplicantNanIface.aidl`; `hardware/interfaces/audio/aidl/Android.bp`; `hardware/interfaces/vibrator/aidl/android/hardware/vibrator/IVibratorManager.aidl`; `hardware/interfaces/tv/mediaquality/aidl/android/hardware/tv/mediaquality/DisplayPipelineFeature.aidl`; `frameworks/hardware/interfaces/{debugfileupload/aidl/android/frameworks/debugfileupload/IDebugFileUploadService.aidl, stats/aidl/android/frameworks/stats/{IStats.aidl, IVendorPullAtomCallback.aidl}}`; `system/hardware/interfaces/{keystore2/aidl/Android.bp, suspend/aidl/default/WakeLockEntryList.cpp, media/Android.bp}`; `frameworks/native/libs/binder/ndk/{include_ndk/android/binder_ibinder.h, ibinder.cpp, libbinder_ndk.map.txt}`; `bionic/linker/{Android.bp, linker_soinfo.h}`; `bionic/libc/{include/sys/membarrier.h, include/unistd.h, bionic/libc_init_static.cpp, bionic/libc_init_mte.cpp}`; `libcore/{JavaLibrary.bp, ojluni/src/main/java/java/lang/Process.java, ojluni/annotations/flagged_api/javax/crypto/KDF.annotated.java}`; `frameworks/libs/binary_translation/{cpu_emulation/backend/x86_64/ssa.cc, kernel_api/include/berberis/kernel_api/scoped_enter_translation_runtime.h, runtime_primitives/include/berberis/runtime_primitives/host_stack.h}`; `frameworks/libs/native_bridge_support/native_bridge_support.mk`; `system/tools/aidl/build/aidl_gen_rule.go`; `system/libvintf/include/vintf/VintfObject.h`; `system/memory/libmeminfo/{include/meminfo/kernel_page_size.h, tools/cachestat.rs}`; `system/memory/libion/ion.c`; `system/memory/libdmabufheap/BufferAllocator.cpp`; `system/librustutils/rustutils/src/bump/mod.rs` |
| Native Services & Media | `packages/modules/Graphics/apex/{Android.bp, linker.config.json, manifest.json}`; `frameworks/native/vulkan/libvulkan/{layers_extensions.cpp, libvulkan_flags.aconfig, layers/DiscoveredLayerLibrary.cpp}`; `frameworks/native/libs/openxr/{Android.bp, active_runtime.json, openxr_flags.aconfig}`; `frameworks/native/services/cpustats/{Android.bp, cpustats.rc, cpustats.aconfig}`; `frameworks/native/include/android/memory_budget_manager.h`; `frameworks/native/libs/gui/{LayerStatePermissions.cpp, aidl/android/gui/IBLASTBufferQueue.aidl, aidl/android/gui/ISurfaceComposer.aidl, android/gui/WindowInfosUpdate.aidl}`; `frameworks/native/libs/binder/PermissionCache.cpp`; `frameworks/native/services/surfaceflinger/sysprop/SurfaceFlingerProperties.sysprop`; `frameworks/base/services/imagedecoder/{Android.bp, ImageDecoderService.cpp}`; `frameworks/base/graphics/java/android/graphics/ImageDecoder.java`; `frameworks/av/media/module/libapexcodecs/{ApexCodecsStoreImpl.cpp, C2ApexFlacDec.cpp, C2ApexMp3Dec.cpp}`; `frameworks/av/media/libaudioclient/include/media/AudioProductStrategy.h`; `frameworks/av/services/audiopolicy/managerdefault/AudioPolicyManager.cpp`; `frameworks/av/media/codec2/components/xhe_aac/C2SoftXheAacEnc.cpp`; `frameworks/av/camera/cameraserver/{Android.bp, cameraserver_lazy.rc}`; `packages/providers/MediaProvider/{apex/Android.bp, src/com/android/providers/media/PhotoPickerTranscodeHelper.java, photopicker/src/com/android/photopicker/features/edit/EditFeature.kt}` |
| Runtime | `art/runtime/oat/{image.h, oat.h, oat_file.cc}`; `art/libprofile/profile/profile_compilation_info.h`; `art/build/flags/art-rw-flags.aconfig`; `art/build/boot/nopreload-classes`; `art/runtime/read_barrier_config.h`; `art/runtime/native/dalvik_system_VMRuntime.cc`; `frameworks/native/libs/zygotebundle/Android.bp`; `system/zygote/{Android.bp, zygote/src/species.rs, zygote/src/server.rs, zygote-messages/schemas/messages.fbs, species/android-managed/src/lib.rs}`; `system/apex/apexd/apexd.cpp`; `system/libartpalette/libartpalette.map.txt`; `build/release/flag_values/cp4a/{RELEASE_USE_DEX_V41, RELEASE_BUILD_WITH_JDK_25, RELEASE_D8_RELEASE_MODE_BY_DEFAULT}.textproto` |
| Framework Core | `frameworks/base/core/java/android/os/Build.java`; `build/release/release_config_map.textproto`; `frameworks/base/services/java/com/android/server/SystemServer.java`; `frameworks/base/services/core/java/com/android/server/SystemServiceManager.java`; `frameworks/base/services/core/java/com/android/server/wm/{WindowManagerNativeService.java, ActivityLaunchStrictModeController.java, TaskTrampolineDetector.java, BackgroundActivityStartController.java, SharedSurfaceAnimationManager.java}`; `frameworks/base/services/core/java/com/android/server/display/{LogicalDisplayEventController.java, DisplayTopologyStoreManager.java}`; `frameworks/base/services/core/java/com/android/server/am/{MemoryLimiter.java,ProcessStateDataSource.java,ProcStatsUpdaterImpl.java,BroadcastQueueImpl.java,BroadcastRecord.java,BroadcastController.java,BroadcastHistory.java}`; `frameworks/base/services/core/jni/com_android_server_am_MemoryLimiter.cpp`; `frameworks/base/core/java/android/app/{SelfBroadcastQueue.java,SelfBroadcastData.aidl,ActivityThread.java}`; `frameworks/base/core/java/android/content/ReceiverFinishController.java`; `frameworks/base/core/java/android/hardware/display/DisplayManager.java`; `frameworks/base/core/java/android/hardware/input/VirtualTouchpad.java`; `frameworks/base/core/java/android/window/sharedsurface/SharedAnimationController.java`; `packages/modules/SdkExtensions/{gen_sdk/extensions_db.textpb,sdk-extensions-info.xml}`; `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/splitscreen/{SplitMode.kt,SplitHierarchyManager.kt,SplitLayoutManager.kt,SplitLayoutNode.kt,SplitTreeGenerator.kt,SplitDividerController.kt}` |
| Framework Services | `packages/modules/Files/{Android.bp,AndroidManifest.xml,apex/Android.bp,src/com/android/filesapp/clients/core/{PluginManager.kt,PluginsModule.kt},src/com/android/filesapp/services/local/{LocalBoundService.kt,CacheDatabase.kt},src/com/android/filesapp/providers/local/LocalDocumentsProvider.kt}`; `build/release/flag_declarations/{RELEASE_FILES_MODULE.textproto,RELEASE_UPROBESTATS_LIBBPF.textproto}`; `packages/modules/Scheduling/framework/java/android/scheduling/RebootSchedulerManager.java`; `frameworks/base/services/core/java/com/android/server/dataleakprevention/DataLeakPreventionService.java`; `frameworks/base/services/appinteraction/java/com/android/server/appinteraction/AppInteractionManagerService.java`; `frameworks/base/services/core/java/com/android/server/{BatteryService.java, customization/clock/ClockManagerService.java, statusbar/StatusBarManagerService.java, pm/UserManagerService.java, pm/MultiuserComplianceLogger.java}`; `frameworks/base/services/people/java/com/android/server/people/prediction/linkage/{EntityLinkageManager.java, EntityLinkageSyncManager.java}`; `frameworks/base/services/profcollect/src/com/android/server/profcollect/ProfcollectForwardingService.java`; `frameworks/base/core/java/android/{os/IBatteryStateListener.aidl, agenticon/AgentTaskUpdate.aidl}`; `frameworks/base/core/java/android/provider/{PeopleContract.java,PeopleContractInternal.java,flags.aconfig}`; `packages/providers/ContactsProvider/{AndroidManifest.xml,src/com/android/providers/contacts/ContactsProvider2.java,src/com/android/providers/contacts/people/{PeopleProvider.java,PeopleProviderDelegate.java,maintenance/PeopleMaintenanceJobService.java}}`; `packages/modules/Profiling/anomaly-detector/service/java/com/android/os/profiling/anomaly/detector/FlexibleRuleDetector.java`; `packages/modules/UprobeStats/{apex/Android.bp,bpf/loader/uprobestatsbpfload.rs,bpf/progs/GenericInstrumentationV2.c}`; `packages/modules/StatsD/statsd/src/{main.cpp,metrics/JourneyMetricProducer.cpp}`; `packages/modules/ConfigInfrastructure/aconfigd/src/{aconfigd.rs,storage_files.rs,storage_files_manager.rs}`; `packages/modules/HealthFitness/framework/java/android/health/connect/common/PermissionUtils.java`; `packages/modules/Permission/PermissionController/role-controller/java/com/android/role/controller/behavior/SearchEngineRoleBehavior.java`; `system/vold/{VoldNativeService.cpp,MetadataCrypt.cpp}`; `system/memory/mmd/src/zram/{setup.rs,writeback.rs}` |
| Connectivity | `packages/modules/Nfc/{flags/non_exported_flags.aconfig, NfcNci/nci/src/com/android/nfc/dhimpl/NativeNfcManager.java, rust/core/src/lib.rs, framework/java/android/nfc/NfcAdapter.java}`; `system/secure_element/omapi/{Android.bp, omapi_enabled.rc}`; `packages/modules/Bluetooth/{framework/java/android/bluetooth/BluetoothLeBroadcastSink.java, system/rust/src/le_audio/broadcast_sink.rs, offload/leaudio/audio/lc3.rs, framework/java/android/bluetooth/TakStatus.java, android/app/src/com/android/bluetooth/call_audio/sink/CallAudioServer.kt, android/app/src/com/android/bluetooth/media_audio/sink/MediaAudioServer.kt, android/app/src/com/android/bluetooth/ccp/CcpClientService.kt, android/app/src/com/android/bluetooth/btservice/ProfileManager.kt, framework/java/android/bluetooth/BluetoothGattConnectionSettings.java, framework/java/android/bluetooth/AdapterSuspendCallback.java}`; `hardware/interfaces/bluetooth/bluetooth_hal/transport/transport_factory.cc`; `packages/modules/Uwb/{ranging/service/java/com/android/server/ranging/tak/TakClient.java, service/ServiceUwbResources/res/values/config.xml, ranging/service/java/com/android/server/ranging/location/LocationAdapter.java, ranging/flags/ranging_flags.aconfig, flags/uwb_flags.aconfig}`; `packages/modules/Connectivity/{framework/src/android/net/ConnectivityManager.java, framework/src/android/net/ProfileProxyConfig.java, service/src/com/android/server/connectivity/proxy/PacCoordinator.java, service/src/com/android/server/connectivity/dns/DnsConfigService.java, service/src/com/android/server/connectivity/TcpMetricsLogger.java, nearby/service/java/com/android/server/nearby/managers/PowerStateManager.java, framework/src/android/net/NetworkCapabilities.java}`; `external/conscrypt/api/nsc/current.txt`; `frameworks/base/services/usb/java/com/android/server/usb/{Usb4Manager.java, UsbService.java}`; `packages/modules/DnsResolver/{binder/android/net/resolv/unstable/IDnsResolverUnstable.aidl, doh/doh.cpp}`; `hardware/google/apf/next/apf_interpreter.h`; `packages/modules/NetworkStack/src/android/net/apf/ApfController.java`; `packages/modules/Wifi/{service/java/com/android/server/wifi/ml_connected_scorer2/MlConnectedScorer2.java, service/java/com/android/server/wifi/WifiDevicePolicyChangeManager.java, service/java/com/android/server/wifi/aware/WifiAwareAutoPairingManager.java, framework/java/android/net/wifi/DeviceWiphyCapabilities.java, framework/java/android/net/wifi/WifiSignalPollResults.java}`; `packages/modules/Telephony/{ons/src/com/android/internal/telephony/ons/OpportunisticNetworkService.java, framework/java/android/telephony/TelephonyServicesInitializer.java}`; `frameworks/opt/telephony/{flags/calling.aconfig, src/java/com/android/internal/telephony/{GsmCdmaPhone.java, InboundSmsHandler.java, satellite/AutoModeConnectionController.java}}`; `packages/services/Telephony/src/com/android/phone/PhoneInterfaceManager.java`; `frameworks/base/telephony/java/android/telephony/{TelephonyManager.java, NetworkSecurityEvent.java}`; `frameworks/base/core/java/android/{telephony/TelephonyCallback.java, provider/Telephony.java}`; `packages/modules/ImsStack/{framework/src/android/telephony/ims/diagnostics/ImsStackDiagnosticsManager.java, java/src/com/android/imsstack/diagnostics/ImsDiagnosticService.java}`; `packages/services/Telecomm/src/com/android/server/telecom/{CallAudioManager.java, CallAudioModeStateMachine.java, OemCallScreeningSettings.java, metrics/CallSessionMetrics.java}`; `frameworks/base/telecomm/framework/java/android/telecom/{Connection.java, Call.java}`; `packages/providers/TelephonyProvider/{src/com/android/providers/telephony/CarrierPrivilegesProvider.java, telephonyprovider_flags.aconfig}`; `packages/modules/adb/{daemon/mdns.cpp, daemon/mdnsd_client.h, adbd_flags.aconfig, docs/dev/adb_wifi_2.md}` |
| Security | `system/sepolicy/{Android.bp, tools/rename_base_typeattr.py, public/cts_markers.te, private/domain.te, private/app_neverallows.te, private/service.te, private/service_contexts:177-480}`; `system/security/{keystore2/android.system.keystore2-service.xml, keystore2/aconfig/flags.aconfig, keystore2/src/database.rs, keystore2/aidl/android/security/metrics/KeyOperationStreamingStats.aidl, security_telemetry/flatbuffer/security_telemetry.fbs, ondevice-signing/CompOsAppPublicKeyManager.h}`; `system/keymint/{hal/conversions/Android.bp, common/src/crypto/mlkem.rs, ta/src/lib.rs}`; `system/see/authmgr/authmgr-be/src/authorization.rs`; `system/secretkeeper/dice_policy/src/lib.rs`; `system/weaver/hal/src/lib.rs`; `trusty/lib/{interface/arm_ffa/include/interface/arm_ffa/arm_ffa.h, interface/dice/aidl/android/trusty/dice/IDice.aidl}`; `trusty/lk/trusty/lib/{arm_ffa/rust/lib.rs, trusty/handle_set.c}`; `trusty/lk/common/{arch/arm64/toolchain.mk, dev/virtio/vsock-rust/src/msg/driver.rs}`; `trusty/app/keymint/{desktop/src/main.rs, security_vm/keymint_device.rs}`; `trusty/app/authmgr/authmgr-fe/src/dice_service.rs`; `trusty/app/storage/client.c`; `trusty/user/desktop/{lib/keymint_ta/hat_seed_provisioning_service.rs, interface/finger_guard/aidl/android/desktop/security/finger_guard/IClientSession.aidl, app/weaver/src/weaver.rs}`; `trusty/device/arm/generic-arm64/project/linux-inc.mk`; `packages/modules/RemoteKeyProvisioning/app/src/com/android/rkpdapp/provisioner/Provisioner.java`; `packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/{provision/grpc/impl/ChannelFactory.java, activities/util/StringResolverUtils.java}`; `frameworks/base/services/core/java/com/android/server/{security/trusttoken/TrustTokenManagerService.java, security/authenticationpolicy/agent/AgentAuthService.java, security/keychain/KeyChainSystemService.java, locksettings/SyntheticPassword.java, locksettings/SyntheticPasswordManager.java, locksettings/UnifiedProfilePasswordCrypto.java}`; `frameworks/base/core/java/android/security/advancedprotection/AdvancedProtectionManager.java`; `frameworks/base/identity/java/android/security/identity/IdentityCredentialStore.java`; `frameworks/base/core/java/android/{app/trust/crossdevice/CrossDeviceTrustManager.java, hardware/biometrics/BiometricPrompt.java, hardware/biometrics/flags.aconfig, security/flags.aconfig, companion/flags.aconfig, app/admin/SecurityLog.java}` |
| UI Framework | `packages/apps/SystemUIAuxiliary/ScreenRecordingMarkup/{Android.bp, AndroidManifest.xml, MarkupService.kt, ui/MarkupDialogFactory.kt, ui/viewmodel/MarkupViewModel.kt, domain/interactor/MarkupInteractor.kt}`; `frameworks/base/packages/SystemUI/pods/screencapture/record/markup/{aidl/.../IMarkupService.aidl, src/main/.../MarkupServiceRepositoryImpl.kt}`; `frameworks/base/packages/SystemUI/src/com/android/systemui/screenrecord/service/ScreenRecordingControlService.kt`; `frameworks/base/packages/SystemUI/aconfig/systemui.aconfig`; `frameworks/libs/systemui/{tunable/, ondeviceintelligencelib/, cuebarlib/, monet/generator/}`; `frameworks/base/core/java/android/view/{View.java, selectiontoolbar/ISelectionToolbarService.aidl, selectiontoolbar/SelectionToolbarProviderFactory.java}`; `frameworks/base/core/java/android/service/selectiontoolbar/SelectionToolbarRenderService2.java`; `frameworks/base/libs/hwui/aconfig/hwui_flags.aconfig`; `frameworks/base/core/java/android/webkit/WebViewZygote.java`; `frameworks/base/core/java/android/widget/RemoteViews.java`; `frameworks/base/core/java/android/appwidget/flags.aconfig`; `build/release/aconfig/cp4a/android.appwidget.flags/xr_widgets_support_flag_values.textproto`; `frameworks/base/services/appwidget/java/com/android/server/appwidget/AppWidgetServiceImpl.java`; `packages/apps/Launcher3/{quickstep/src/com/android/launcher3/overlay/OverlayHost.kt, src/com/android/launcher3/homescreenfiles/FileOperationServiceProxy.kt, src/com/android/launcher3/util/Executors.java, src/com/android/launcher3/util/dagger/LauncherExecutorsModule.kt, modules/appfunctions/.../WorkspaceAppFunctions.kt}`; `external/gf-fonts/{Android.bp, supplemental_desktop_fonts.mk}`; `external/combo-breaker/Android.bp`; `external/impress-prebuilts/Android.bp` |
| System Apps | `packages/apps/Settings/{AndroidManifest.xml, settings-api-registry/README.md, generate_settings_api_json.sh, src/com/android/settings/validation/, src/com/android/settings/privacy/pcc/, src/com/android/settings/safetycenter/ui/applock/, src/com/android/settings/binarytransparency/, src/com/android/settings/accessibility/colorfilter/, src/com/android/settings/supervision/applimits/, src/com/android/settings/network/telephony/CellularSecuritySettingsFragment.java, src/com/android/settings/network/telephony/CellularSecurityScreenApi.kt, src/com/android/settings/network/telephony/cellularsecurity/CellularSecurityTimeline.kt}`; `packages/apps/Login/{Android.bp, app/src/main/AndroidManifest.xml}`; `packages/apps/DocumentsUI/{AndroidManifest.xml, src/com/android/documentsui/provider/HomeScreenFileOperationProvider.kt, src/com/android/documentsui/peek/}`; `packages/modules/Files/{AndroidManifest.xml, apex/Android.bp}`; `packages/apps/WallpaperPicker2/src/com/android/wallpaper/config/BaseFlags.kt`; `packages/apps/ContactsPicker/AndroidManifest.xml`; `packages/apps/EyeDropper/src/com/android/eyedropper/util/ScreenCaptureHelper.kt` |
| AI & Devices | `packages/modules/NpuManager/{flags/npumanager_flags.aconfig, framework/java/android/npumanager/WorkInfo.java, framework/java/android/npumanager/WorkStatusListener.java, framework/java/android/npumanager/ModelLoadRequestCallback.java, service/java/com/android/server/npumanager/PriorityManager.java, service/java/com/android/server/npumanager/NpuMemoryManager.java, service/jni/npu_allocator.rs, tests/cts/DelegateApp/jni/Android.bp}`; `packages/modules/AppSearch/{flags/appsearch.aconfig, AppSearchAiSealConfig/assets/vm_config.json, service/java/com/android/server/appsearch/isolated_storage_service/VmBackend.java, service/java/com/android/server/appsearch/isolated_storage_service/DataMigrationUtil.java, service/java/com/android/server/appsearch/appsindexer/appsearchtypes/AppFunctionStaticMetadata.java}`; `packages/modules/AdServices/adservices/apk/java/com/android/adservices/{topics/TopicsService.java, adselection/AdSelectionService.java}`; `packages/modules/NeuralNetworks/{flags/ondevice_intelligence.aconfig, framework/api/system-current.txt}`; `system/chre/{chre_api/include/chre_api/chre/version.h, data_flow/include/data_flow/data_flow_allocator.h, util/include/chre/util/message_proxy.h, platform/shared/include/chre/platform/shared/boringssl/mldsa.h, host/motioncontext/aidl_service/MotionContextService.h, core/include/chre/core/wakeup_stats_manager.h}`; `frameworks/base/services/core/java/com/android/server/{personalcontext/PersonalContextManagerService.java, privatecompute/PccSandboxManagerServiceImpl.java, privatecompute/AuditLogDatabaseManager.java}`; `frameworks/base/services/companion/java/com/android/server/companion/{CompanionMessageServiceCatalog.java, transport/SecureTransport.java, datatransfer/continuity/universalclipboard/UniversalClipboardController.java, virtual/VirtualDeviceImpl.java}`; `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyCallbackManager.java`; `frameworks/base/packages/DataLeakPrevention/src/com/android/dataleakprevention/DataLeakPreventionHelperService.kt`; `frameworks/base/{core/java/android/companion/CompanionMessageService.java, core/java/android/service/dataleakprevention/DataLeakPreventionHelperService.java, core/java/android/companion/virtual/flags/flags.aconfig, services/appfunctions/java/com/android/server/appfunctions/safety/AppFunctionSafetyEvaluationHelper.java, core/java/android/aiseal/AiSealManager.java, packages/NeuralNetworks/framework/platform/java/android/app/ondeviceintelligence/GatewaySession.java, core/java/android/app/supervision/flags.aconfig}` |
| Infrastructure | `tools/libpts/{Android.bp, README.md, libpts/{runner.py, pts.py, hci.py, wine.py, ets.py, mmi.py, config_models.py}, server/main.cc}`; `build/release/release_configs/{cp3a.textproto, cp4a.textproto}`; `build/release/flag_declarations/RELEASE_{FILES_MODULE,GRAPHICS_MODULE,BUILD_WITH_JDK_25,USE_DEX_V41,UPROBESTATS_LIBBPF,ART_ENABLE_BUILD_TIME_DEXOPT,SISO_RACING}.textproto`; `build/soong/{android/config.go, etc/prebuilt_etc.go, cc/bundle_test.go, test_suites/test_suites.go, python/python.go}`; `build/make/{envsetup.sh, core/tasks/meta-lic.mk, tools/sbom/gen_notice_xml.py}`; `tools/metalava/.../ApiSelectionOptions.kt`; `prebuilts/metalava/Android.bp`; `prebuilts/{clang/host,go,rust-toolchain}/linux-arm64`; `packages/modules/Virtualization/{libs/libvm_profiles/src/lib.rs, android/TerminalApp/Android.bp, build/microdroid/microdroid_gki-android17-6.18.json, android/virtualizationservice/aidl/android/system/virtualizationservice/AssignableDeviceSelector.aidl, android/virtualizationservice/aidl/android/system/virtualizationservice_internal/IVfioBindingGuard.aidl, android/virtualizationservice/vfio_handler/src/vfio.rs}`; `tools/tradefederation/.../pandora/PtsBotMoblyTest.java`; `tools/asuite/atest/{ai_debugging.py, logstorage/ants_v4_client.py}` |
| Device Support | `packages/services/Car/{car_product/build/car_system.mk, car-builtin-lib/src/android/car/builtin/remotecompose/CarRemoteComposePlayer.java, libs/car-wm-shell-lib/src/com/android/wm/shell/automotive/mumd/{host/CarWmShellHostService.java, remote/internal/CarWmShellProxyController.java, aidl/com/android/wm/shell/automotive/mumd/host/ICarWmShellHost.aidl}}`; `packages/apps/Car/Launcher/app/src/com/android/car/carlauncher/homescreen/flexiblecontrolbar/{FlexibleControlBarController.kt, AdaptiveControlBar.kt}`; `packages/services/display_safety/{reference/harry-app/Android.bp, framework/graphics/impress/src/lib.rs, service/aidl/audio/com/google/displaysafety/audio/IHarAudioVendor.aidl, service/aidl/camera/com/google/displaysafety/camera/IHarCameraVendor.aidl}`; `external/impress-prebuilts/Android.bp`; `system/software_defined_vehicle/middleware/spiffe_id_resolver/src/main.rs`; `system/software_defined_vehicle/sdv_gateway/libsdvgatewayclient/Android.bp`; `system/software_defined_vehicle/telemetry/publishers/network/src/google/sdv/telemetry/networkpublisher/NetworkPublisherService.kt`; `system/software_defined_vehicle/{vsidl, lifecycle_management, orchestration, some_ip, samples}`; `hardware/sdv/interfaces`; `frameworks/opt/tv/tvsystem/.../watchdogservice/IoOveruseHandler.java`; `device/google/atv/overlay/TvFrameworkOverlay/res/xml/config_user_types.xml`; `packages/services/BuiltInPrintService`; `frameworks/base/services/core/java/com/android/server/pm/PackageManagerService.java`; `frameworks/base/core/java/android/content/Intent.java`; `frameworks/base/core/java/android/app/Notification.java`; `frameworks/base/core/java/android/window/flags/lse_desktop_experience.aconfig`; `packages/modules/Wifi/service/java/com/android/server/wifi/WifiGlobals.java`; `frameworks/base/core/java/android/security/authenticationpolicy/CrossDeviceAuthenticationSourceDeviceInfo.java`; `frameworks/base/packages/SystemUI/src/com/android/systemui/biometrics/AuthController.java`; `frameworks/av/media/audio/aconfig/audio_framework.aconfig`; `frameworks/proto_logging/stats/atoms/microxr/microxr_extension_atoms.proto` |
| Practical | `device/google/cuttlefish/{AndroidProducts.mk, guest/hals/codec2/Android.bp, guest/hals/virtio_media/src/provider/Android.bp, guest/hals/weaver/Android.bp, host/commands/assemble_cvd/flags_defaults.h, shared/BoardConfig.mk}`; `device/generic/goldfish/{product/generic.mk, hals/hwc3/Android.bp}`; `device/generic/trusty/trusty_extended/qemu_trusty_extended_arm64.mk`; `packages/apps/Traceur/src_common/com/android/traceur/PerfettoUtils.java`; `development/{tools/al-toolchain/autofix-asan/scripts/asan_audit_runner.py, tools/winscope/src/trace_collection/controller/perfetto_session_moderator.ts, vndk/tools/header-checker/android/build-prebuilts.sh}` |
