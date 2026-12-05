# Appendix F: Android 18 Updates

This appendix documents platform changes planned and introduced for **Android 18**. **Its current content reflects the Android 18 Beta 1 emulator system image (`sdk_gphone16k_x86_64`, build `DP21.261120.006`, `preview_sdk=3801`, kernel `6.18.32-android17-5`).** This appendix will be updated against the final AOSP source tree when Android 18 releases.

> **Note (Beta 1 Status):** Android 18 source code is not yet public. These observations come from runtime surfaces, VINTF manifests, init `.rc` scripts, SELinux policy, and `aconfig_flags.pb` files. Pulled framework and APEX bytecode on a `user` build (`uid=2000`) supplies the remaining class and method details. The comparison baseline is the `android-17.0.0_r2` (`CP4A.261205.010`, SDK `37.2`) AOSP release. Where a subsystem already had early scaffolding in `android-17.0.0_r2`, this appendix distinguishes net-new surfaces from scaffolds newly enabled, mounted, or bumped in Beta 1.

## F.1 How to Read This Appendix

Section `F.2` highlights the major architectural deltas and illustrates two core Beta 1 pipelines. Sections `F.3` through `F.15` walk through verified changes across Chapters `02`–`66`, organized by book Part in chapter order. Section `F.16` collects the standout Binder services, APEX modules, HAL interfaces, init `.rc` services, and `aconfig` flag packages in a compact reference table.

| Property / Metric | Observed Value on Android 18 Beta 1 Emulator |
| --- | --- |
| `ro.build.fingerprint` | `google/sdk_gphone16k_x86_64/emu64xa16k:DEV/DP21.261120.006/17058340:user/dev-keys` |
| `ro.build.id` | `DP21.261120.006` |
| `ro.build.version.codename` | `DEV` (`ro.build.version.release_or_codename=DEV`) |
| `ro.build.version.preview_sdk` | `3801` (`ro.build.version.preview_sdk_fingerprint=32aa907c148b5f776ffff5fcee13aa9b`) |
| `ro.build.version.release` | `17` (`ro.build.version.sdk=37`, `ro.build.version.sdk_full=37.2`) |
| `ro.build.version.security_patch` | `2026-11-05` |
| `ro.build.date` | `Sun Nov 29 03:37:20 UTC 2026` |
| `ro.board.api_level` / `ro.vendor.api_level` | `202604` |
| `ro.boot.avb_version` | `1.4` |
| `ro.build.backported_fixes.alias_bitset.long_list` | `242` |
| `Build$VERSION_CODES` (framework DEX) | Highest named constant `CINNAMON_BUN = 37`, `CUR_DEVELOPMENT = 10000` (no API 38 named constant yet) |
| `Build$VERSION_CODES_FULL` (framework DEX) | `CINNAMON_BUN = 3700000`, `CINNAMON_BUN_1 = 3700001`, `CINNAMON_BUN_2 = 3700002` |
| Kernel (`uname -a`) | `Linux localhost 6.18.32-android17-5-gee03b8f987e0-ab16361945 #1 SMP PREEMPT Wed Sep 16 17:55:07 UTC 2026 x86_64 Toybox` |
| Toolchain & page size (`/proc/version`, ELF notes) | `clang 22.0.1` (`r584948c`), `PAGESIZE=16384` (`16 KB`, `page_shift=14`) |
| Build type & shell identity | `user` build, `uid=2000(shell)` |
| Live surface inventory | 335 Binder services, 325 `cmd` entries, 104 `pm` features, 1,520 permissions (419 outside `android-17.0.0_r2` core/module manifests), 267 `pm` packages, 53 `pm list packages --apex-only` entries, 3,676 `aconfig` flags across 252 packages |

### Coverage and Access Limits (`user` Build, `uid=2000`)

The emulator runs a `user` build without `adb root`. SELinux and DAC permissions blocked several commands and files, so every affected section notes those boundaries explicitly:

- **`aflags list` CLI:** Returned `Error: must be root`. Instead, 34 raw `aconfig_flags.pb` files were pulled from `/system/etc/`, `/system_ext/etc/`, `/vendor/etc/`, and 31 `/apex/*/etc/` directories and decoded against `aconfig.proto` (`3,676` flags total).
- **Directory listings for `/apex` and `/vendor/etc/aconfig`:** `ls /apex` and `ls /vendor/etc/aconfig` returned `Permission denied`. Parsing `/proc/mounts` revealed the mounted APEX paths, yielding 40 readable `/apex/*/apex_manifest.pb` files, 31 `aconfig_flags.pb` files, 15 VINTF `.xml` manifests, 26 `.rc` scripts, and `javalib/` JARs.
- **Unreadable native binaries:** `/system/bin/pmgd`, `/system/bin/cpustatsd`, `/system/bin/aisealhostservice`, `/system/bin/mtpd`, `/system/bin/aoad`, `/system/bin/hidservice`, `/system/bin/casefolding_remover`, `/apex/com.android.art/bin/dex2oat64`, and `/apex/com.android.adbd/bin/adbd` could not be read or pulled by `uid=2000`. By contrast, `/system/bin/zygote_next` and `/system/bin/app_process64` were readable. Inspection of the unreadable daemons relied on their `.rc` definitions, SELinux types (`plat_sepolicy.cil`), `plat_property_contexts`, `plat_service_contexts`, and `.dylib.so` names in `/system/lib64`.
- **SELinux special files (`mode = 0o0`):** `{plat,system_ext,product}_{hwservice_contexts,keystore2_key_contexts,mac_permissions.xml,tee_service_contexts}` and `vendor_service_contexts` were skipped during file pulls. `plat_service_contexts`, `plat_property_contexts`, `plat_file_contexts`, `plat_sepolicy.cil` (2,245 types), and `plat_sepolicy_genfs_202704.cil` remained readable.
- **Empty `dumpsys` output from `uid=2000`:** `app_interaction`, `app_lock`, `memory_budget`, `pcc_sandbox`, `safety_evaluator_manager`, `file`, `task_continuity`, `hid_permission`, and `uprobestats_bridge` returned 0 bytes to unprivileged `shell`. Dexdumping the backing JARs in `/system/framework/`, `/system_ext/framework/`, and `/apex/*/javalib/` verified their APIs and server classes.
- **Closed-source GMS and vendor binaries:** `/product/priv-app/Velvet` and `/apex/com.google.android.gmssystem` (`PrebuiltGmsCoreVic.apk`) were observed only through package, mount, and flag metadata.

## F.2 High-Level Architectural Highlights

Comparing the Android 18 Beta 1 emulator image against `android-17.0.0_r2` shows two classes of changes. Some surfaces are net-new in Beta 1, while earlier Android 17 r2 scaffolds now run actively or mount as APEX modules.

### Net-New Surfaces Not Present in `android-17.0.0_r2`

1. **On-demand 4 KB compatibility Zygote (`zygote_4k`) on 16 KB kernels:** `init.zygote64.rc` defines a secondary `oneshot`, `disabled` service `zygote_4k` (`/system/bin/app_process64 ... --nice-name=zygote_4k --socket-name=zygote_4k`) with `per_process_page_size 4096` and `/dev/socket/zygote_4k`. `ActivityManager` manages it under `pm.16kb.app_compat.force_enabled` and `service.adb.shell.force_4k_page_size`.
2. **Application and process lifecycle extensions:** `services.jar` adds `ProcessLifecycleInfo` (`com.android.server.am.pli.*`), `IActivityManagerStructured` (`activity_structured`), and `CooperativeCleaner` (`com.google.android.cooperativecleaner.*`). Init and system server also add `aapmctrl` (`aapm.bootctl.*`, `aapm.state.*`) and `post_ota_boot_completed_deferral` (`ota.merge_progress_percent`).
3. **Security, scam detection, and data governance APIs:** `ScamDetectionManager` (`android.app.scamdetection.*`, service `scam_detection`) integrates with `PccSandbox` egress and ingress payloads. Framework packages also add `android.app.admin.reporting`, `dataleakprevention`, `securitytelemetry`, `validator`, `AssociatedDeviceTrustManager` (`android.app.trust.crossdevice`), `ui_tree`, and `multi_device_context`.
4. **Wireless Power AIDL HAL:** `android.hardware.wireless_power.IWirelessPower/default` (`IWirelessPower` and `IWirelessPowerCallback`) appears in `services.jar` and `plat_service_contexts`.
5. **USB MTP Rust rewrite and storage processing:** `mtpd` moves to Rust (`mtpd.rc`, `libmtpd_rs.dylib.so`, `libandroid_hardware_usb_mtpd.dylib.so`, `ctl.start$mtpd`). `framework-files-platform.jar` adds `FileOperationProcessorService` (`android.os.storage.processor.*`).
6. **ART image and OAT format bumps:** `boot.oat` advances from version `281` to `oat\n292`, and `boot.art` advances from `120` to `art\n127`. Meanwhile, `boot.vdex` stays `vdex027` and DEX bytecode stays `dex\n041`.
7. **Post-quantum TLS and network stack updates:** `com.android.org.conscrypt.flags` enables `tls_pqc_default_named_groups`. Connectivity adds the 12-flag `com.android.net.flags` package (10 enabled), `use_quiche_0_24` (`0.24.8`), `l4s_automatic_mode`, and `multi_private_dns_config`.
8. **14 new `aconfig` flag packages and 663 new flags in existing packages:** Release tracepoints include `dp1a`, `dp20`, `dp2a`, `mainline_2027_01`, `mainline_2027_02`, and `beta`. Across all packages, 780 flags carry these tracepoints, and 266 new flags in existing packages are enabled.

#### On-demand 4 KB compatibility Zygote (`zygote_4k`) on 16 KB kernels

```mermaid
flowchart TD
    PROP["pm.16kb.app_compat.force_enabled or<br/>service.adb.shell.force_4k_page_size"] --> AM["ActivityManager compat check"]
    AM -->|"4 KB compat needed"| CTL["init starts disabled oneshot zygote_4k"]
    CTL --> Z4K["/system/bin/app_process64 --socket-name=zygote_4k<br/>per_process_page_size 4096"]
    Z4K --> SOCK4K["/dev/socket/zygote_4k"]
    Z16["Primary zygote (16 KB pages)<br/>LD_PTSHARE=${ro.zapts.ptshare:-0}"] -->|"onrestart stop zygote_4k"| Z4K
```

### Android 17 r2 Scaffolds Newly Enabled, Mounted, or Bumped

Several subsystems that had early code or disabled flags in `android-17.0.0_r2` run actively or mount as APEXes in Android 18 Beta 1:

- **Mainline APEX reorganization:** `com.android.telephonycore@380299999`, `com.android.webapp@380299999` (`enable_web_app_service_by_default`), `com.android.npumanager@380299999`, and `com.google.android.gmssystem@26453200` are mounted and active (`ro.apex.updatable=true`). Conversely, `com.android.files`, `com.android.graphics`, and `com.android.ranging` do not mount as standalone APEXes in this build. `framework-files-platform.jar` (`file`) and `framework-graphics.jar` (`ColorMatrix`) reside in `/system/framework/`, and `ranging` runs directly.
- **Computer Control Version 7:** `dumpsys virtualdevice` reports `Computer Control Version: 7`, backed by `com.android.extensions.computercontrol.jar`, `feature:com.android.extensions.computercontrol`, `InteractiveMirror`, `ComputerControlAutofillSession`, `ComputerControlConsentManager`, and newly enabled `computer_control_*` flags.
- **Safety, AI, and privacy compute services:** `AiSeal` (`aisealhostservice.rc`), `AppInteractionManager` (`app_interaction`), `SafetyEvaluator` (`safety_evaluator_manager`), and `PccSandboxManager` (`pcc_sandbox` / `pcc_sandbox_native`) are active. `AppLock` (`app_lock` with six newly enabled flags), `ContextualModeManager` (`contextual_mode`), `ThemeManager` (`theme`), and `TaskContinuityManager` (`task_continuity`) also run. `AnomalyDetectorManager` (`anomaly_detector`), `BinderStatsConsumerService` (`binder_stats_consumer`), `pmgd`, and `cpustatsd` (`wattson_telemetry`) round out the active set.

#### Android 18 Beta 1 safety, scam detection, and Computer Control pipeline

```mermaid
flowchart LR
    SD["ScamDetectionManager<br/>(scam_detection)"] -->|"ScamDetectionIngressPayload<br/>ScamDetectionEgressRequest"| PCC["PccSandbox<br/>(pcc_sandbox / SQLite)"]
    CC["Computer Control v7<br/>(InteractiveMirror, ConsentManager)"] -->|"ComputerControl events"| SE["SafetyEvaluator<br/>(safety_evaluator_manager)"]
    AI["AppInteractionManager<br/>(app_interaction)"] -->|"Session events"| SE
    AF["AppFunctions<br/>(ExecuteAppFunction events)"] --> SE
    AMSEAL["AiSealManager"] -->|"donateMemoryBuffer"| SEAL["AiSeal Host<br/>(aisealhostservice.rc)"]
```

## F.3 Getting Started, Kernel, and Boot (Chapters 2–6)

Beta 1 advances release tracepoints to `dp1a`–`dp2a` and `mainline_2027_01`/`2027_02` while adding 14 new flag packages. On the boot side, `init.zygote64.rc` introduces the on-demand `zygote_4k` service alongside GKI `6.18.32` with `16 KB` pages and 37 new `plat_property_contexts` entries.

### Release Configuration and Build Metadata (Chapter 2)

- **Build identity:** The release advances from `CP4A.261205.010` (`37.2`) to `DP21.261120.006` (`preview_sdk=3801`, `codename=DEV`, `security_patch=2026-11-05`).
- **Release tracepoints:** `aconfig_flags.pb` records post-17r2 stages `dp1a`, `dp20`, `dp2a`, `mainline_2027_01`, `mainline_2027_02`, and `beta` under `build/release/aconfig/...` and `vendor/google_shared/build/release/aconfig/...`.
- **Vendor API baseline and toolchain:** `ro.board.api_level` and `ro.vendor.api_level` report `202604`, paired with `compatibility_matrix.202604.xml` and `plat_sepolicy_genfs_202704.cil`. `/proc/version` identifies the compiler as `clang 22.0.1` (`r584948c`).

### Feature Flags and `aconfig` Infrastructure (Chapter 3)

- **Inventory totals:** Extraction from 34 `aconfig_flags.pb` files (`system`, `system_ext`, `vendor`, and 31 `/apex/*/etc/aconfig_flags.pb` files) yields `3,676` flags across `252` packages. `aflags list` requires root, and listing `/vendor/etc/aconfig` fails with `Permission denied`, though `/vendor/etc/aconfig_flags.pb` is readable.
- **14 new packages (72 flags total):** Platform packages include `android.os.profiling.beta` (13 flags, 2 enabled: `java_heap_dump_smaps_config`, `rate_limiter_updates`) and `com.android.net.flags` (12 flags, 10 enabled). Other platform additions are `com.android.server.power.stats.attribution.flags` (1, 1 enabled: `wattson_telemetry`), `com.android.providers.calendar.flags` (1, 1 enabled), `com.android.crashrecovery.beta.test` (3, 0 enabled), and `com.android.permissioncontroller.wear.permission.components.flags` (1, 0 enabled). Google and Wear packages add `com.google.android.settings.flags` (12, 12 enabled), `com.google.android.systemui` (8, 8 enabled), and `com.google.android.apps.nexuslauncher` (7, 6 enabled). They also add `com.google.wear.services.infra.flags` (6, 6 enabled), `com.google.wear.sdk` (5, 5 enabled), `com.google.android.haptics.flags` (1, 1 enabled), `com.google.android.settings.dawn.flags` (1, 1 enabled), and `com.google.android.apps.miphone.aiai.matchmaker.overview.ui` (1, 1 enabled).
- **Existing packages:** `663` new flags appear across `109` existing packages (`266` enabled). The largest expansions occur in `com.android.bluetooth.flags` (`+148`, 27 enabled), `com.android.window.flags` (`+37`, 28 enabled), and `com.android.wifi.flags` (`+31`, 1 enabled). Other notable gains sit in `com.android.appsearch.flags` (`+21`, 6 enabled), `com.android.internal.telecom.flags` (`+21`, 5 enabled), and `com.android.systemui` (`+21`, 21 enabled).
- **Infrastructure:** `com.android.aconfig.flags` adds `enable_aconfig_flag_grouping` (`dp2a`, enabled). `framework.jar` contains `android.aconfig.nano.Aconfig` and `android.aconfigd.{Aconfigd,AconfigdTelemetry}`, backed by active `aconfigd-system` and `aconfigd-mainline` `.rc` sockets.

### Boot, Init, and On-Demand `zygote_4k` (Chapter 4)

- **`init.zygote64.rc`:** Primary `zygote` adds `setenv LD_PTSHARE ${ro.zapts.ptshare:-0}` alongside `init.zapts.rc` (`persist.device_config.memory_management_native_boot.zapts.ptshare` mapped to `ro.zapts.ptshare`). A net-new `zygote_4k` service runs `/system/bin/app_process64 -Xzygote /system/bin --zygote --nice-name=zygote_4k --socket-name=zygote_4k` with `socket zygote_4k stream 660 root system`, `per_process_page_size 4096`, `oneshot`, `disabled`, and `onrestart stop zygote_4k` on `zygote`.
- **`zygote_next64.rc`:** Defines `zygote_next` (`/system/bin/zygote_next --name zygote_next --species /system/lib64/libzygote_species_android_native.so`) gated behind `persist.zygote.zygote_next.start_on_boot=true`, which remains inactive at boot.
- **Platform `.rc` services:** Active units include `aisealhostservice.rc`, `cpustatsd.rc` (triggered by `bpf.progs_loaded=1` or `sys.cpustats.state=1`), and `pmgd.rc` (enabled on `pmgd.configured=true`). `aoad.rc`, `hidservice.rc`, `casefolding_remover.rc`, and net-new `mtpd.rc` (`user mtp`, `group mtp`, `oneshot`, `seclabel u:r:mtpd:s0`) also ship. None of those seven binaries can be pulled by `uid=2000`.
- **Boot completion deferral:** `com.android.server.am` enables `post_ota_boot_completed_deferral` (`dp1a`).

### GKI Kernel 6.18 and 16 KB Page Size (Chapter 5)

- **Kernel and page size:** The image boots `6.18.32-android17-5-gee03b8f987e0-ab16361945` (`android17-6.18` branch) against `compatibility_matrix.202604.xml` (`<kernel version="6.18.0" level="202604"/>`). `getconf PAGESIZE` returns `16384` (`16 KB`), paired with `bionic_linker_16kb_app_compat_prop`, `adbd_shell_4k_prop`, `pm.16kb.app_compat.force_enabled`, and `zygote_4k`.
- **Genfs and BPF flags:** `plat_sepolicy_genfs_202704.cil` labels `sysfs` paths `/class/udc`, `/power/mem_sleep`, `/class/typec`, and `/devices/system/gpu`, plus `proc` `/sys/kernel/firmware_config`. `android.bpfprogs.flags.{load_kernel_telemetry_bpf,wattson_on_device}` (`dp1a`) and `com.android.libdm.dm_verity_verify_in_tasklet` (`dp20`) are enabled.

### System Properties (Chapter 6)

`plat_property_contexts` adds 37 new entries relative to `android-17.0.0_r2`:

- **App lifecycle and compat:** `aapm.bootctl.` / `aapm.bootctl_loaded` (`aapm_bootctl_prop`), `aapm.state.` (`aapm_state_prop`), `pm.16kb.app_compat.force_enabled` (`pm_16kb_app_compat_prop`), `service.adb.shell.force_4k_page_size` (`adbd_shell_4k_prop`), `ota.merge_progress_percent` (`ota_prop`), and `ro.sys.pi_creator_bal_delegation_key`.
- **Daemon control:** `ctl.{start,stop,restart}$cpustatsd`, `ctl.{start,stop}$mtpd`, `ctl.{start,stop,restart}$profcollectd`, and `ro.boot.cpustatsd.enabled`.
- **Power, memory, and storage:** `power.enable_dynamic_autosuspend`, `persist.libprocessgroup.blkio_v2.enabled`, `persist.device_config.suspend_native_boot.`, and `ro.virtual_ab.fadvise_dontneed.enabled`.
- **Graphics and GPU profiler:** Eight `graphics.gpu.profiler.support.*` boolean properties (`gpu_counters.*`, `gpu_frequency.sysfs`, `gpu_work_period`, `render_stages.*`) and `ro.ggi.first_api_level`.
- **Connectivity, camera, and SE:** `ro.bluetooth.leaudio.broadcast_sink.offload_supported`, `bluetooth.hardware.degraded_performance_mode.enabled`, `settings.bluetooth.discovery_relevance_filter.enabled`, `camera.enableFrameworkRotateAndCrop`, and `ro.vendor.se.omapi.vintf_enabled`.

In addition, `validate_zygote_sigchld_messages`, `offload_settings_write`, and `concurrent_settings_cache` are enabled (`dp1a`).

## F.4 Native Foundation (Chapters 7–11)

Bionic still tops out at `LIBC_37` with no `LIBC_38` symbols in Beta 1. Memory management adds `CooperativeCleaner` and activates `memory_budget` and `pmgd`, while Binder adds Rust array-queue flags and `services.jar` integrates the net-new `IWirelessPower` AIDL HAL.

### Bionic and Linker (Chapter 7)

`readelf -V` on `/apex/com.android.runtime/lib64/bionic/libc.so` shows version definitions through `LIBC_V` and numeric node `LIBC_37` (`sched_setattr`, `sched_getattr`; `LIBC_36` holds `mseal`, `lchmod`, `pthread_{get,set}affinity_np`, `str2sig`, `sig2str`, `qsort_r`; `secure_getenv@@LIBC` is present). No `LIBC_38` symbol version exists yet. The dynamic linker wires ZAPTS page-table sharing via `LD_PTSHARE=${ro.zapts.ptshare:-0}` in `init.zygote{32,64}.rc` and supports per-process 4 KB emulation (`bionic_linker_16kb_app_compat_prop`).

### Memory Management (Chapter 8)

- **Net-new `CooperativeCleaner`:** `services.jar` adds `com.google.android.cooperativecleaner.*` (`CooperativeCleaner`, `CleanableReference`, `Registration`), absent from `android-17.0.0_r2`.
- **Memory budget and Guardian:** The `memory_budget` service exposes `IMemoryBudgetService`, `MemoryBudgetManager`, `OverBudgetEvent`, `MemoryBudgetInfo` (`FEATURE_{AUTOMOTIVE,LEANBACK,PC,WATCH,XR}`), `MemoryBudgetService`, and `SystemMemoryBudgetManager`. `android.memory.guardian.flags` enables `post_boot_delay_enabled` and `timestamp_throttling_enabled`, while `system_process_memory_budgets` and `memory_limiter_elevated_process_limits` remain disabled (`dp20`). `dumpsys memory_budget` returned 0 bytes to `uid=2000`.
- **ZRAM writeback and `fadvise`:** `com.android.server.am` enables `cancel_zram_writeback_on_unfreeze`, `stop_ongoing_zram_writeback_on_unfreeze`, and `prefetch_and_pause_writeback_on_app_start`. `com.android.libcore.fadvise` is enabled (`dp2a`).
- **`pmgd` and SELinux types:** `pmgd.rc` and `libpmgd_{flags_rust,statslog}.dylib.so` back `/data/misc/pmgd/history.json`, though `/system/bin/pmgd` is unreadable to `uid=2000`. `plat_sepolicy.cil` adds `ashmem_toggle_device` (`/dev/ashmem_{ignore_unset_prot_exec,ignore_unset_prot_read,unpinning_enable}`) and per-domain `*_userfaultfd`, `*_wrapfd`, and `*_block_io_uring` types.

### Binder IPC (Chapter 9)

- **Flags and stats consumer:** `android.os.binder.flags` adds and enables `native_binder_rust_array_queue` and `invalidate_permission_cache_fix` (`dp1a`/`dp20`). `binder_stats_consumer` (`IBinderStatsConsumerService`, `BinderStatsConsumerService`) is active in `services.jar` and registered in `service list`. `android.os.profiling.beta` adds `redacted_binder_transactions` (disabled), and `AnomalyDetector` includes binder-spam detection (`BinderStatsConsumer` plus `ProfilingService`).
- **Service inventory and contexts:** `service list` reports `335` live services. `plat_service_contexts` (`576` entries) adds 9 new or updated contexts (`android.hardware.wireless_power.IWirelessPower/default`, `gesture_intent`, `login`, `mtpd`, `multi_device`, `multi_device_context`, `scam_detection`, `ui_tree`, `wifi_mainline_hostapd`) and removes conditional `is_flag_enabled(...)` entries and `android.system.microfuchsiad`.

### HAL and VINTF Compatibility Matrix (Chapter 10)

- **Net-new Wireless Power AIDL HAL:** `android.hardware.wireless_power.IWirelessPower` (`IWirelessPowerCallback`) is present in `services.jar` and mapped in `plat_service_contexts` (`u:object_r:hal_wireless_power_service:s0`).
- **Compatibility matrix and vendor level:** The vendor manifest runs at `target-level="8"`, while system `compatibility_matrix.202604.xml` (`version="9.0"`, `level="202604"`) requires `android.hardware.security.timestamp@1` and `android.hardware.tv.mediaquality@1-2` as non-optional.
- **Observed AIDL HAL versions (Core, Graphics, Sensors):** `power@v7`, `vibrator@v4` (`IVibrator` + `IVibratorManager`), `thermal@v3`, `health@v5`, `usb@v4`, `lights@v3`, `sensors@v3`, and `contexthub@v5` are present. Graphics and camera expose `composer3@v5`, `graphics.allocator@v3`, `camera.provider@v4` (`/internal/0`) + `@v3` (`/internal/1`), and `cameraservice.service@v3`.
- **Observed AIDL HAL versions (Security, Connectivity, Media):** Security and DRM expose `identity@v5`, `keymint@v5` (`IRemotelyProvisionedComponent@v3`), `keystore2@v6`, and `drm@v2` (`widevine` and `clearkey`). Connectivity and radio expose `bluetooth.audio@v6`, `bluetooth.ranging@v2` (`IBluetoothChannelSounding`), `wifi@v4`, `wifi.hostapd@v3`, `wifi.supplicant@v5`, `radio.{config,data,messaging,modem,network,sim,voice}@v5`, `radio.ims{,.media}@v4`, `stats@v2`, and `nfc@v2`.
- **Additional live instances and legacy HIDL:** `service list` includes `android.hardware.security.sharedsecret.ISharedSecret/gatekeeper` from `com.android.hardware.gatekeeper`. Legacy HIDL services remain active on the emulator for `audio@7.1`, `audio.effect@7.0`, `hidl.allocator@1.0`, `hidl.manager@1.2`, and `hidl.token@1.0`.

### NDK Surfaces (Chapter 11)

No `LIBC_38` symbol version exists in `libc.so`, leaving `LIBC_37` (`LIBC_V`) as the highest native libc ABI node. Native NDK-adjacent Rust surfaces expand through `com.android.npumanager` (`ANpuBuffer` and `INpuAllocator` NDK bindings) and `libnative_activity_thread*.dylib.so` alongside `libzygote_species_android_native.so` (`zygote_next`).

## F.5 Native Services and Media (Chapters 12–17)

`cameraserver` enables lazy on-demand startup, and Rust daemons expand with `mtpd` alongside `aoad` and `pmgd`. Meanwhile, `services.jar` refactors audio routing and volume management into three dedicated packages. Notably, `framework-graphics.jar` stays in `/system/framework/` rather than a mounted `com.android.graphics` APEX. Out-of-process rendering (OOPR) stays compile-time disabled, yet `libgui.so`, `libhwui.so`, and `Magnifier` ship substantial OOPR refactors.

### Native Services (Chapter 12)

`com.android.internal.camera.flags.lazy_cameraserver` is enabled (`dp1a`). Active `.rc` and SELinux daemons include `cpustatsd` (`libcpustatsd_lib.dylib.so`), `pmgd` (`libpmgd_flags_rust.dylib.so`), `aisealhostservice`, `aoad`, and `hidservice` (with `enable_hidservice_abort_if_revoked` and `enable_hidservice_graceful_shutdown` enabled). Net-new `mtpd` (`libmtpd_rs.dylib.so`), `casefolding_remover`, and the net-new `aapmctrl` domain complete the set. The executables for `pmgd`, `cpustatsd`, `aisealhostservice`, `mtpd`, `aoad`, `hidservice`, and `casefolding_remover` could not be read by `uid=2000`.

### Graphics and Render Pipeline (Chapter 13)

- **No `com.android.graphics` APEX:** Unlike `android-17.0.0_r2`'s Mainline packaging split, this build places `framework-graphics.jar` (`ColorMatrix`) on `/system/framework/` and mounts no `com.android.graphics` APEX.
- **GPU profiler and SurfaceFlinger flags:** `plat_property_contexts` adds eight `graphics.gpu.profiler.support.*` properties and `ro.ggi.first_api_level`. `com.android.graphics.surfaceflinger.flags` enables 15 `dp1a`/`dp2a` flags, including `renderengine_vulkan_protected_buffer_caching`, `game_mode_frame_rate_wm_bridge`, `fix_blur_regions_caching`, `bugfix_vrr_resync_ignore_present_fences`, and `blur_outline_regions`.
- **HWUI, libgui, and Vulkan flags:** `com.android.graphics.hwui.flags` enables `enable_rust_png`, `force_dark_grayscale_lightness`, `zygote_preload_sksl_modules`, and `textureview_scale_modes`. `com.android.graphics.libgui.flags` enables `surface_queue_buffer_preserve_metadata`, `transaction_completed_listener_higher_priority`, and `bbq_support_scaling_modes`. `android.os.enable_angle_denylist_wildcard` is enabled, while `com.android.graphics.libvulkan.flags.ext_multisampled_render_to_swapchain` sits behind `dp20` (disabled).
- **Out-of-process rendering (OOPR) and Graphite status:** `com.android.graphics.libgui.flags.out_of_process_rendering` (`aconfig_libgui_flags_c_lib.so`, `libgui.so`) and `com.android.graphics.hwui.flags.enable_hwui_skia_graphite` (`hwui_flags_cc_lib.so`) compile to read-only `false`. Because `out_of_process_rendering` is compile-time `false`, `ActivityManagerService`'s OOPR enablement branch is absent from `services.jar`, while `android.permission.ACCESS_OUT_OF_PROCESS_RENDERING` stays declared. On this AVD, `ro.surface_flinger.renderengine_graphite_vulkan` is `false`, and `dumpsys SurfaceFlinger` runs `RE Vulkan (Ganesh)` (`graphite_renderengine_preview_rollout=true`, `graphite_renderengine_desktop_rollout=true`, `graphite_renderengine_preview2_rollout=false`). Meanwhile, `use_remote_blast_buffer_queue` and `use_blast_buffer_queue_aidl` remain enabled read-only, and `bbq_priority_inheritance` sits disabled (`RW`).

    Underneath the disabled flag, `libgui.so` replaces QPR2's `Transaction::setRenderCommandBuffer()` and `setRenderCommandBufferFrameId()` with `Transaction::setOoprFrame()` taking a net-new `android::gui::OoprFrameInfo` parcelable. `Transaction::setRenderResourceToken()` and `Transaction::addOoprTransaction()` stay intact. `OoprQueue` adds futex synchronization and queue tracing (`OOPR_futexWait`, `OOPR_waitForQueueSlot`, `OOPR_queueOccupancy`, `OOPR_shrinkToFit_punch`). `libhwui.so` adds per-pipeline in-flight frame backpressure with timeout (`OOPR_endRecording`, `OOPR_pipelineInFlightFrames`, `OOPR_waitForPipelineFrameSlot`). `OoprClientCache` introduces a dedicated bitmap partition, and `IPCRecordingCanvas.cpp` splits out of `RenderBufferOps.cpp`. In `framework.jar`, `android.widget.Magnifier` adds `isValidOoprWindowSurfaceControl()` for bufferless OOPR windows alongside carried-forward `HardwareRenderer`, `SurfaceControl`, `ViewRootImpl`, and `WindowManager.LayoutParams` OOPR hooks.

### Animation System (Chapter 14)

`android.view.flags` adds disabled `value_animator_trace_name_api` (`dp20`) and `animation_leak_detection`. `com.android.systemui` enables `animation_library_window_offset_fix`, `seamless_dialog_bounds_animation_update`, `bouncer_ime_transition_sync`, and `unfold_light_reveal_skip_black_start`, while `com.android.window.flags` enables `task_restoration_animation`, `animate_non_top_rotation_change`, and `fixed_rotation_on_pip_expand`.

### Audio System (Chapter 15)

- **Server audio refactor:** `services.jar` introduces three net-new packages absent from `android-17.0.0_r2`: `com.android.server.audio.routing` (12 classes), `com.android.server.audio.routing.config` (15 classes), and `com.android.server.audio.volume` (30 classes).
- **Flags and HAL:** `android.media.audio.hac_support_api`, `com.android.media.audio.audio_service_routing_cache_shared_memory`, and `com.android.media.audioserver.mic_mute_enforcement` sit behind `dp20` (disabled). `com.android.media.mediasession.flags` enables `scale_queue_item_bitmap` and `enable_media_key_listener_fifo_queue`. Vendor audio on the emulator stays on HIDL `android.hardware.audio@7.1` and `effect@7.0`, while `compatibility_matrix.202604.xml` expects AIDL `audio.core@1-4` and `audio.effect@1-4`.

### Media and Camera (Chapter 16)

- **Codecs and extractor:** `android.media.swcodec.flags` enables `hevc_422` and `reuse_linear_mapping` (`mainline_2027_01`). `android.media.codec` enables `native_capabilites` and `reclaim_resources_on_process_frozen`, and `com.android.media.extractor.flags` adds three disabled flags.
- **Camera service and providers:** `cameraservice.service` VINTF exposes AIDL `@v3` plus legacy HIDL `@2.2`. `com.android.internal.camera.flags.lazy_cameraserver` is enabled, `camera.enableFrameworkRotateAndCrop` enters `plat_property_contexts`, and `android.hardware.camera.provider.ICameraProvider/internal/1` (`ranchu` `@v3`) joins `/internal/0` (`@v4`).

### Sensors (Chapter 17)

The vendor VINTF manifest exposes `android.hardware.sensors@v3` (`ISensors/default` multihal). `android.os.multisensory.integrate_missing_ui_sounds` is enabled (`dp1a`), backing the live `multisensory_manager` service.

## F.6 Runtime (Chapters 18–19)

ART bumps both its OAT header and boot image versions in Beta 1 while retaining `vdex027` and DEX `041`. Berberis remains configured for ARM-on-x86_64 emulation via `libndk_translation.so`.

### ART Runtime (Chapter 18)

- **Binary format versions:** `boot.oat` advances from `281` to `oat\n292`, and `boot.art` advances from `120` to `art\n127`. `boot.vdex` remains `vdex027`, and DEX files in `/system/framework/{framework,services}.jar` and APEX `javalib/*.jar` remain `dex\n041` (`dex\n039` in `boot.oat` and `service-profiling.jar`). `/apex/com.android.art/bin/dex2oat64` could not be pulled by `uid=2000`.
- **Runtime properties:** `getprop` confirms `ro.dalvik.vm.enable_uffd_gc=true`, `ro.dalvik.vm.force_cmc_stw_compaction=true`, `dalvik.vm.useartservice=true`, `dalvik.vm.enable_pr_dexopt=true`, and `dalvik.vm.usap_pool_enabled=false`.
- **ART flags (`com.android.art.flags` and `com.android.art.rw.flags`):** Enabled `dp2a` / `mainline_2027_01` flags include `value_classes_synchronization`, `enforce_permitted_subclasses_checks`, `executable_method_file_offsets_deprecation`, `eliminate_perfetto_hprof_listener_thread`, `madvise_odex_using_profile`, `madvise_type_lookup_table`, `optional_app_image_support`, `skip_background_runtime_app_image`, and `trim_arena_pool_after_startup`.

### Native Bridge and Berberis (Chapter 19)

`getprop` confirms `ro.dalvik.vm.native.bridge=libndk_translation.so`, `ro.dalvik.vm.isa.arm=x86`, and `ro.dalvik.vm.isa.arm64=x86_64`. `init/system_init/berberis_arm_or_arm64.rc` is present with no running Berberis services on `emu64xa16k`, and no Berberis architectural delta was observed.

## F.7 Framework Core (Chapters 20–25)

`system_server` gains `ProcessLifecycleInfo` (`com.android.server.am.pli.*`), `IActivityManagerStructured`, and `IWindowManagerNative`, alongside active system services from `android-17.0.0_r2` scaffolds. Windowing, input, display, and view layers expand through 37 new `com.android.window.flags` entries and `ui_tree` / `gesture_intent` service contexts. In `SystemUIGoogle.apk`, WindowManager Shell (`com.android.wm.shell.*`) adds PiP 2 docking, Console Mode, promoted tree-based split-screen, desk reactivation animations, and per-feature `.dagger` modularization.

### `system_server` (Chapter 20)

- **Net-new packages and services:** `services.jar` adds `com.android.server.am.pli` (`ProcessLifecycleInfo`, `ProcessLifecycleInfoController`, `ProcessLifecycleInfoMap`, `ProcessLifecycleInfoNameIndex`), `com.android.server.am.intents`, `com.google.android.cooperativecleaner.*`, and `IActivityManagerStructured` (`activity_structured`).
- **Enabled `com.android.server.am` flags:** 27 `dp1a`/`dp20`/`dp2a` flags are enabled, including `fine_grained_process_lifecycle_info`, `pli_binding_roles_and_ui_facts`, `finish_booting_outside_global_lock`, `start_service_uri_grants_outside_lock`, `post_ota_boot_completed_deferral`, `reorder_sched_group`, `encapsulate_cur_sched_group`, `validate_zygote_sigchld_messages`, and `enable_long_method_tracing_on_anr_timer`.
- **Active services from `android-17.0.0_r2` scaffolds:** `memory_budget`, `app_lock`, `app_interaction`, `pcc_sandbox`, `theme`, `contextual_mode`, `task_continuity`, `binder_stats_consumer`, `file`, `safety_evaluator_manager`, `uprobestats_bridge`, `anomaly_detector`, `allowlist`, and `content_restriction` are active.
- **TV removals and Looper:** `android.server` enables `remove_{ad_services,game,text_services}_manager_service_from_tv`. `dumpsys telecom` confirms `MessageQueue` uses the `DeliQueue` (`CombinedDeliMessageQueue`) implementation.

### Intent System (Chapter 21)

`services.jar` adds the 5-class `com.android.server.am.intents` package. `com.android.intentresolver` enables four `dp1a` flags (`avoid_content_preview_type`, `badge_text_view_pin_support`, `desktop_ui_on_desktop_devices`, `pinning_ui_improvements`), and `com.android.server.accessibility` enables `verify_a11y_service_intent_filter_on_init`.

### Activity and Window Management (Chapter 22)

- **Window flags (`com.android.window.flags`):** 60 flags are enabled (`dp1a`/`dp20`/`dp2a`) and 12 remain disabled. Key enabled flags include `task_restoration_animation`, `always_create_root_task_for_dream`, `activity_start_from_recents_interceptor_speedbumps`, `camera_compat_connected_display_treatment_reenable`, `app_compat_refactoring_use_activity_leash_for_letterboxing`, `enable_per_container_visibility_barrier`, `remembered_bounds_twa_visible_task_bugfix`, `persist_task_snapshot_using_jpeg`, and `log_snapshot_cache_exceeds_watermark`, while `enable_bal_display_scope_tokens` and `enable_desktop_stale_task_pruning` remain disabled.
- **WM Shell and BAL:** `com.android.wm.shell` carries `32` total flags, including six net-new read-only flags (`centralize_bubble_bar_translation_y`, `fix_bubble_stuck_in_dismiss`, `fix_split_task_reparent_to_bubble`, `fix_task_view_merge_redirect_transition`, `fix_task_view_surface_lifecycle_race`, `hide_bubble_root_task_on_exit`). It also enables `14` `dp1a` flags such as `enable_bubble_from_recents`, while `plat_property_contexts` adds `ro.sys.pi_creator_bal_delegation_key`.
- **WM Shell (`SystemUIGoogle.apk`, `com.android.wm.shell.*`) subsystems and refactors:** `SystemUIGoogle.apk` ships `139` `com.android.wm.shell.*` packages (`1,152` top-level classes). Net-new `com.android.wm.shell.pip2.dock` (`11` classes) adds PiP 2 docking (`PipDockController`, `PipDockBottomStageController`, `PipDockDragHandler`, `PipDockIndicatorController`, `PipDockTransitionHandler`, `DockedAreaPolicy`). Meanwhile, `pip2.phone` splits menu actions into `PipAppActionsSupplier`, `PipMediaActionsSupplier`, and `PipMenuActionsResolver`, while `ConsoleModeController` (`consolemode`) manages display- and user-aware game-launcher sessions. `com.android.wm.shell.splitscreen.splitmode` (`13` classes) promotes `SplitHierarchyManager`, `DefaultSplitTreeGenerator`, and `SplitDividerController` alongside net-new `SplitDividerDragController`, `SplitDividerPresenterImpl`, and `SplitscreenReconnectHandler`. Desktop mode adds `ReactivationTransitionHandler`, `ReactivateTaskAnimator` (`task_restoration_animation`), `DesktopStaleTaskPruner` (`enable_desktop_stale_task_pruning`), `ResizeLockController`, `DisplayConnectSettledLauncher`, and home-screen peek monitors (`DesktopHomeScreenPeekViewTouchMonitor`, `PeekTouchableRegionCalculator`).

    Window decorations and App-to-Web add `WindowDecorUserResourceLoader`, `DualWindowingButton`, `SingleWindowingButton`, `FullscreenHeaderDimensions`, `TaskPositionerDecoration`, `OpenByDefaultDialogFactory`, and `com.android.wm.shell.shared.dialog` (`DialogAnimationController`, `DialogContainerSupplier`). Bubbles adds `BubbleLayerController`, `BubbleNotificationData`, and `DragToBubbleControllerImpl`, while `com.android.wm.shell.hierarchy.debug` adds `TaskDebugOverlay` and `TaskDebugOverlayController`. Additional additions include `PinnedLayerControllerApi`, `IPinnedLayerListener`, `AppZoomOutHost`, `PackageUpdateControllerImpl`, and `recents.DisplayFinishOptions`. Core shell bindings introduce `*Api` and registry types (`RootTaskDisplayAreaOrganizerApi`, `ShellTaskOrganizerApi`, `ShellCommandRegistry`, `DesktopUserRepositoriesApi`, `shared.MultitaskingFlagMask`). Dependency wiring splits into per-feature `.dagger` packages (`appzoomout`, `compatui`, `desktopmode`, `displayareahelper`, `freeform`, `pinnedlayer`, `scrolltotop`, `windowdecor`, `dagger.packageupdate`).

### Window System (Chapter 23)

- **New window and context surfaces:** `framework.jar` exposes `IWindowManagerNative` (`android.view.IWindowManagerNative`, `registerFocusListener`/`unregisterFocusListener`), mapped to `window_native` in `plat_service_contexts`. `plat_service_contexts` also adds net-new `ui_tree` (`u:object_r:ui_tree_service:s0`) and `gesture_intent` (`u:object_r:gesture_intent_service:s0`).
- **Focus, insets, IME, and input flags:** `com.android.window.flags` enables `delegate_embedded_window_focus_to_host`, `drop_stale_pointer_down_outside_focus`, `remote_insets_controller_system_bars_fix`, `wct_provided_insets_source_visibility`, `clamp_tooltip_to_display_bounds`, and `enable_autonomous_focus_reset_on_display_disconnect`. `android.view.inputmethod` enables 12 flags (`ime_authorized_clip_access`, `display_ime_controller_no_hide_for_bubbles_when_locked`, `display_ime_controller_pause_animations_when_transitions_are_running`), and `com.android.input.flags` enables `enable_absolute_mouse_scroll`, `enable_resampling_in_surface_control_input_receiver`, and `optimize_input_listener_allocations`.

### Display System (Chapter 24)

`com.android.server.display.feature.flags` enables `extend_thermal_work_durations` and `temporary_brightness_timeout` (`dp1a`), and adds disabled `hdr_sdr_ratio_reason_api`, `ignore_disabled_displays_in_group_allocator`, and `ignore_rbc_strength_when_inactive` (`dp20`). `android.service.dreams` enables `blackout_secondary_displays_while_dreaming` (`dp1a`). On the emulator, `dumpsys display` reports `1280x2856` at `60.0 Hz` (`[60, 30, 20]`), density `480`, `QEMU Monitor`, `brightnessDefault 0.3976`, and `hdrSdrRatioReason NONE`.

### View System (Chapter 25)

`android.view.flags` enables `prevent_locally_managed_window_config_leak` and `skip_drawing_cache_for_layers` (`dp1a`), while `physical_scrolling`, `physical_scrolling_feature`, `scroll_to_top`, and `enable_view_implicit_clickability_reset` sit behind `dp20` (disabled). `com.android.text.flags` enables `default_font_customization` (`dp1a`) and adds `add_supplemental_font` (`dp20`, disabled).

## F.8 Framework Services (Chapters 26–34)

Framework services show two major packaging shifts: `com.android.webapp` mounts as an active APEX, whereas `com.android.files` stays unmounted with `framework-files-platform.jar` on the system classpath adding `FileOperationProcessorService`. Power management activates `wattson_telemetry` alongside `power@v7`.

### Package Manager and `WebApp` APEX (Chapter 26)

- **Mounted `com.android.webapp@380299999` APEX:** Ships `framework-webapp.jar` (`WebAppManager`, `WebAppInstallRequest`, `WebAppQueryRequest`, `IWebAppService`), `WebAppServiceGoogle.apk` (`com.google.android.webapp.service`), and `/apex/com.android.webapp/bin/aapt2`. `com.android.webapp.flags.enable_web_app_service_by_default` is enabled (`mainline_2027_01`).
- **Package Manager flags and permissions:** `android.content.pm` enables `offload_settings_write`, `optimize_registered_services_cache_rescan`, `apps_filter_serialize_component_visibility_recompute`, and `enable_pending_restore_shortcut_sync_suppression` (`dp1a`), alongside `libapkcache.so` (`apk_cache_data_file` `/data/resource-cache/apkcache`). `pm list permissions -f` reports `1,520` permissions, including `419` not present in `android-17.0.0_r2` core or module XML manifests.

### Content Providers (Chapter 27)

`dp1a` enables `com.android.server.flags.coalesce_content_observer_notifs`, `android.app.clean_up_spurious_provider_connections`, `com.android.providers.contacts.flags.{notify_call_log_backup_directly,optimize_cursor_existence_checks,optimize_low_ram_database_ops}`, `com.android.providers.calendar.flags.calendar_job_service_robust_cancellation`, and `com.android.providers.telephony.flags.enable_wal_for_mms_sms_db`.

### Notifications (Chapter 28)

`android.app` enables `enable_highlights_lights` and `invalid_channel_vibration_effect_type` (`dp1a`). `com.android.systemui` enables `notification_mark_hun_seen`, `notification_row_hardware_uri_decoding`, and `heads_up_notification_accessibility_hide` (`dp1a`), while `notif_focusable_with_qs_open` stays disabled (`dp20`). `dumpsys notification` operates normally.

### Power Management and Wattson Attribution (Chapter 29)

- **Wattson telemetry:** New package `com.android.server.power.stats.attribution.flags` enables `wattson_telemetry`, paired with `android.bpfprogs.flags.wattson_on_device` and `cpustatsd.rc`.
- **Properties, flags, and HALs:** `plat_property_contexts` adds `power.enable_dynamic_autosuspend`. `com.android.server.power.feature.flags.{fix_cached_uid_wakelock_attribution,sleep_adjacent_power_groups_on_nap}`, `com.android.server.power.optimization.{battery_history_fragment_async_write,battery_stats_bluetooth_scan_timer_fix}`, `android.os.battery_state_change_listener`, and `com.android.server.flags.powerstats_hal_crash_mitigation` are enabled. `com.android.hardware.power` APEX mounts `android.hardware.power@v7` (`IPower/default`) and `power.stats@v2` (`IPowerStats/default`).

### Background Tasks (Chapter 30)

`com.android.server.job` enables five `dp1a` flags: `appscheduling_io_thread_long_watchdog_timeout`, `prioritize_active_restrictions_over_soft_constraints`, `remove_proto_dumpsys`, `use_shared_appscheduling_io_thread`, and `wear_charging_batch_delay`. `android.app.usage` enables `use_blob_for_large_usage_event_list`, `optimize_pending_events_write`, `use_carrier_privileges_callback_for_app_standby`, and `ignore_non_existent_package_in_set_standby`.

### Multi-User and `LoginManager` (Chapter 31)

`plat_file_contexts` adds `/data/singleton_ce` and `/data/singleton_de` (`system_userdir_file`). `android.multiuser` enables `consolidate_cross_user_permission_checks`, `fix_hsu_own_package_not_found_crash`, and `reject_non_profile_parent` (`dp1a`), and adds disabled `dp20` flags `kiosk_user`, `block_guest_exit_during_call`, `login_screen_allowlist_activities_permission`, and `remove_can_add_private_profile`. `framework.jar` includes `LoginManager` (`android.os.login.ILoginManager`, service context `login`).

### Account and Sync (Chapter 32)

`com.android.server.flags.enable_accounts_db_authtoken_index` (`dp1a`) and `com.android.appsearch.flags.enable_account_property_incompatibility_check` are enabled.

### Location (Chapter 33)

`framework-location.jar` (554 classes) exposes `GnssAssistance`, `GnssAdvancedAidingCapabilities`, `SatellitePvt`, and `PopulationDensityProviderBase`. `android.location.flags` enables `async_emergency_sms_mode`, `enforce_location_proxy_service_permissions`, and `prevent_extra_location_controller_sandbox_escape` (`dp1a`), and adds `enable_public_satellite_pvt_api` (`dp20`, disabled). Vendor GNSS exposes `android.hardware.gnss@v2` (`IGnss/default`).

### Storage and Files Architecture (Chapter 34)

- **Unmounted `Files` APEX:** `com.android.files` is not mounted as an APEX; `/system/framework/framework-files-platform.jar` (70 classes) sits on the platform classpath and backs the `file` service (`IFileService`, `FileManager`). It adds net-new `android.os.storage.processor.{FileOperationProcessorService,IFileOperationProcessor,IFileOperationProcessorCallback}`, `sources/{AppDataFileSource,ContentUriSource}`, and `targets/{HomeScreenTarget,PccTarget}`.
- **Casefolding and Photo Picker:** `casefolding_remover` (`casefolding_remover.rc`, `casefolding_override_prop`, `casefolding_status_prop`) is present. `com.android.providers.media.flags` adds 11 new flags and enables `enable_embedded_picker_programmatic_navigation{_apis}` (`mainline_2027_01`). `android.app.blob.throw_on_past_lease_expiry` is enabled (`dp1a`). Both `dumpsys file` (0 bytes) and `/system/bin/casefolding_remover` were restricted for `uid=2000`.

## F.9 Connectivity (Chapters 35–39)

Networking enables post-quantum TLS default named groups (`tls_pqc_default_named_groups`), `quiche 0.24.8`, L4S automatic mode, and multi-user Private DNS. Telephony mounts `com.android.telephonycore@380299999`, Bluetooth posts the largest single flag expansion (`+148`), and USB replaces C++ `mtpd` with a Rust implementation.

### Networking, Post-Quantum TLS, and Wi-Fi (Chapter 35)

- **New `com.android.net.flags` package (`com.android.tethering` APEX):** 10 of 12 flags are enabled, including `basic_background_restrictions_enabled`, `ipsec_transform_state`, `net_capability_not_bandwidth_constrained`, `nsd_subtypes_support_enabled`, `register_nsd_offload_engine_api`, `request_restricted_wifi`, `set_data_saver_via_cm`, `support_is_uid_networking_blocked`, `support_transport_satellite`, and `tethering_with_soft_ap_config`.
- **Conscrypt, Tethering, and QUICHE:** `com.android.org.conscrypt.flags.tls_pqc_default_named_groups` is enabled (`mainline_2027_01`). `com.android.tethering.flags` enables `use_quiche_0_24` (`0.24.8` vs. `0.17.1`), `l4s_automatic_mode`, `multi_private_dns_config`, and `pans_simplification` (`mainline_2027_01`/`2027_02`), while `com.android.tethering.readonly.flags.use_libbpf` is enabled (`mainline_2026_01`).
- **Wi-Fi and NetPolicy:** `com.android.wifi.flags` adds 31 flags and enables `p2p_wait_up_and_running_state` (`mainline_2027_02`), leaving `softap_wait_up_and_running_state` and `wifi_direct_binary_psk` disabled (`dp20`). `plat_service_contexts` adds `wifi_mainline_hostapd` alongside `/data/misc/wifi/mainline_hostapd` (`mainline_hostapd_data_file`), while `com.android.wifi` ships `hostapd_mainline` and `wpa_supplicant_mainline`. `com.android.server.net.{low_power_standby_allowlist_firewall_rules,network_policy_caller_tracking,reset_data_warning_on_factory_reset}` and `android.net.platform.flags.enable_vpn_eap_identity` are enabled. HALs include `wifi@v4`, `wifi.hostapd@v3`, `wifi.supplicant@v5`, and `threadnetwork` (`IThreadChip/chip0` via `ot-rcp`).

### Telephony and `MultiDeviceManager` (Chapter 36)

- **Mounted `com.android.telephonycore@380299999` APEX:** Packages `framework-telecom.jar`, `framework-telephony.jar`, `ons-lib.jar`, `service-telecom.jar`, `TelecomResourcesGoogle`, and `TelecomUiGoogle` (with `TelecomShim` in `/system/priv-app` and `service-telephony.jar` in `/system/framework`). `dumpsys telecom` confirms `Init Path: On mainline` and `TelecomUI package: com.google.android.telecomui`.
- **Multi-device and flags:** `android.telephony.multidevice.MultiDeviceManager` defines `MULTI_DEVICE_ROLE_{NONE,PRIMARY,COMPANION}` and `MULTI_DEVICE_SERVICE = "multi_device"`, backed by `multi_device` and net-new `multi_device_context` in `plat_service_contexts`. `com.android.internal.telephony.flags` adds 15 flags (30 `dp1a`/`dp20` enabled, including `cellular_security_safety_center_current_user`, `satellite_emergency_disaster_plmn_routing`, `defer_ims_service_teardown_during_emergency_call`, and `disable_nr_sa_during_call_setup`). `com.android.internal.telecom.flags` adds 21 flags (`11` `mainline_2027_*` enabled), and `android.telecom.flags` enables `oem_call_screening_hook` and `phone_account_changed_broadcast` (`dp2a`).
- **Satellite and Radio HALs:** `/system_ext/framework/SatelliteClient.jar` (158 classes) provides wrapper APIs, and Ranchu VINTF exposes `radio.{config,data,messaging,modem,network,sim,voice}@v5` plus `radio.ims{,.media}@v4`.

### Bluetooth (Chapter 37)

- **Flag expansion:** `com.android.bluetooth.flags` adds `148` flags (`27` enabled; `86` enabled and `4` disabled across `dp20`, `dp2a`, `mainline_2027_01`, and `mainline_2027_02` tracepoints). Additions cover LE Audio broadcast (`leaudio_broadcast_pause_during_voice_assistant`, `leaudio_state_machine_cig_sync`), Channel Sounding (`channel_sounding_country_based_tx_power`), CSIS multi-SIRK, GD/shim main-thread merging (`merge_gd_main_thread`, `skip_shim_main_thread_reschedule`), and `swoffload_peripheral_decoding_feature`. `com.android.bluetooth.beta.flags` enables `avrcp_lazy_initialization` and `storage_batch_datastore_write` (`mainline_2027_01`).
- **Properties, HALs, and ranging:** `plat_property_contexts` adds `ro.bluetooth.leaudio.broadcast_sink.offload_supported` and `bluetooth.hardware.degraded_performance_mode.enabled`. HALs expose `bluetooth.audio@v6`, `bluetooth.ranging@v2` (`IBluetoothChannelSounding/default`), and `android.hardware.bluetooth@v1` (`IBluetoothHci/default`). No `com.android.ranging` APEX is mounted; `ranging` runs as a system service.

### NFC and OMAPI (Chapter 38)

`com.android.hardware.nfc` serves `android.hardware.nfc@v2` (`INfc/default` over `/dev/nfc_nci`), and `com.android.nfcservices@380299999` is mounted. `plat_property_contexts` adds `ro.vendor.se.omapi.vintf_enabled`, while `system/vintf/omapi.xml` exposes `android.se.omapi@v2`. `com.android.nfc.module.nonexported.flags` (`+4`, 0 enabled) and `com.android.nfc.module.flags.nfcstack_26q4_updates` (`dp20`, 0 enabled) appear alongside enabled `com.google.android.settings.flags.owl_enabled`.

### USB and ADB (Chapter 39)

- **Net-new Rust `mtpd`:** `/system/bin/mtpd`, `/system/lib64/libmtpd_rs.dylib.so`, `libandroid_hardware_usb_mtpd.dylib.so`, `mtpd.rc`, `mtpd` in `plat_service_contexts`, and `ctl.{start,stop}$mtpd` appear in Beta 1. `android.hardware.usb.flags` enables five `dp1a`/`dp20` MTP flags (`enable_mtp_cancel_aio_on_error`, `enable_mtp_database_batching`, `enable_mtp_legacy_dev_handle_removal`, `enable_mtp_parameter_leak_fix`, `enable_device_and_interface_filter_separation`).
- **`aoad`, `hidservice`, and ADB:** `aoad.rc` and `hidservice.rc` are present, and `com.android.hardware.input` enables `enable_hidservice_abort_if_revoked` and `enable_hidservice_graceful_shutdown`. `service.adb.shell.force_4k_page_size` (`adbd_shell_4k_prop`) is added, `android.hardware.usb@v4` (`IUsb/default`, `usb_hal_version=20`) is active, and `com.android.server.usb.flags.enable_rndis_host_not_allowed_notification` is enabled. `/system/bin/{mtpd,aoad,hidservice}` and `adbd` were unreadable, and `dumpsys hid_permission` returned 0 bytes to `uid=2000`.

## F.10 Security (Chapters 40–43)

Security introduces `ScamDetectionManager` paired with `PccSandbox`, adds `AssociatedDeviceTrustManager`, and enables six `AppLock` flags. Credential Manager adds one flag, while DRM and the LFI In-Process Sandbox remain at the `android-17.0.0_r2` baseline.

### Security, `ScamDetection`, `AppLock`, and `PccSandbox` (Chapter 40)

- **Net-new `ScamDetection` (`android.app.scamdetection.*`):** Adds `ScamDetectionManager`, `IScamDetectionManager`, `ScamDetectionRequest`, and `ScamDetectionResult` (`VERDICT_NORMAL=1`, `VERDICT_SCAM=2`), paired with `ScamDetectionIngressPayload` and `ScamDetectionEgressRequest` in `android.app.privatecompute` (`USE_CASE_SCAM_DETECTION=2`, `ENTRY_TYPE_SCAM_DETECTION=4`). `plat_service_contexts` maps `scam_detection` to `scam_detection_service`.
- **Net-new `AssociatedDeviceTrustManager` (`android.app.trust.crossdevice.*`):** Provides companion-backed cross-device unlock and trust alongside `CrossDeviceTrustManager` (`ICrossDeviceTrustManager`).
- **`AppLock` and `PccSandbox`:** `AppLockInternal` and `AppLockService` (`app_lock`) are active with `app_lock_{enable_config,backup_restore,keep_visible_overlays,keyguard_reevaluation,search_role_exempt}` and `retain_app_lock_widget_providers` enabled (`dp1a`). `pcc_sandbox` and `pcc_sandbox_native` provide an egress, ingress, and audit SQLite sandbox (`EgressReceiverService`, `DataMigrationToPccService`, `PccEgressException$SensitiveCategoryInfo`). `dumpsys` for `app_lock`, `pcc_sandbox`, and `safety_evaluator_manager` returned 0 bytes to `uid=2000`.
- **Keystore2, permissions, and SELinux:** `android.security.keystore2` enables `sqlite_query_optimizations`, `upgrade_sha`, and `wal_db_journalmode_v3` (`dp1a`). `android.security` enables `certificate_transparency_configuration`, `secure_uri_permission_{grant,revocation}_enabled`, and `disable_uwb_on_sld`, while `android.permission.flags.app_op_permission_bpf_map_enabled` (`dp1a`) is enabled. Runtime policy includes `keystore2@v6`, `keymint@v5` (`IRemotelyProvisionedComponent@v3`), `ISharedSecret/gatekeeper`, AVB `1.4`, `plat_sepolicy_genfs_202704.cil`, and `plat_sepolicy.cil` (2,245 types); `{plat,system_ext,product}_{keystore2_key_contexts,mac_permissions.xml,tee_service_contexts}` were unreadable.

### Credential Manager, DRM, and LFI Sandbox (Chapters 41–43)

- **Credential Manager:** `android.credentials.flags.size_based_parceling_enabled` is enabled (`dp1a`), with no new Binder service or APEX packaging shift.
- **DRM:** `com.google.android.widevine.lazy` declares `android.hardware.drm@v2` (`IDrmFactory/widevine`, `com.google.android.widevine.lazy-rikers.rc`), vendor `clearkey` exposes `android.hardware.drm@v2`, and `com.android.hardware.cas` exposes `IMediaCasService/default`.
- **LFI In-Process Sandbox:** No new LFI runtime, codec2, APEX, or `plat_service_contexts` changes appear beyond `android-17.0.0_r2` (`android.media.swcodec.flags` adds `hevc_422` and `reuse_linear_mapping`).

## F.11 UI Framework (Chapters 44–47)

`services.jar` refactors `appwidget` and `accessibility.support` into dedicated subpackages, while `MotionCuesService` is active in framework classes. WebView and internationalization remain close to baseline aside from disabled `dp20` timezone flags.

### Widgets and `RemoteViews` (Chapter 44)

`services.jar` adds net-new `com.android.server.appwidget.{backup,model,previews,state,validators}` packages (34 classes total, absent from `android-17.0.0_r2`). `android.appwidget.flags` enables `delete_widget_skip_null_update` and `serialize_all_widget_options` (`dp1a`), and adds `replaceable_remote_compose_player` (`dp20`, disabled). `com.android.systemui.communal_widget_host_multi_listener` is enabled (`dp1a`).

### WebView (Chapter 45)

The `webviewupdate` service runs normally with `com.google.android.webview` installed. No structural WebView sandbox or flag delta was observed beyond `com.android.webapp` (covered in `F.8`).

### Accessibility and `MotionCuesService` (Chapter 46)

`services.jar` adds net-new `com.android.server.accessibility.support` (4 classes) and `com.android.server.accessibility.support.external` (4 classes). `MotionCuesService` (`android.app.motioncues.*`) exposes `MotionCuesSettings`, `MotionCuesVisualStyle`, and `updateBubblePixelPos`. `com.android.server.accessibility` enables 10 `dp1a` flags (`enable_a11y_shell_commands`, `fix_anr_in_ui_mode_manager_force_invert`, `fix_magnification_triple_tap_distance_slop`, `fix_window_magnification_event_time_corruption`, `verify_a11y_service_intent_filter_on_init`), and `android.view.accessibility` enables `a11y_target_adaptive_icon`, `new_shortcut_lifecycle`, `restrict_cross_user_current_to_system_contexts`, and `clear_prefetch_on_clear_cache` (`dp1a`).

### Internationalization (Chapter 47)

`com.android.i18n@1` and `com.android.tzdata@380299999` are mounted. `android.timezone.flags` adds four disabled `dp20` flags: `add_mnc_to_mobile_countries`, `fix_time_zone_offset_alarm_rescheduling`, `show_tzdb_version_in_settings`, and `silent_time_zone_offset_change_notification`.

## F.12 System Apps (Chapters 48–50)

Google-branded flag packages enter Beta 1 for SystemUI, NexusLauncher, and Settings, alongside platform `ThemeManager`, `ContextualModeManager`, and `AgentTaskUpdate` services. Settings enables `catalyst_migration_27q1` and stages `catalyst_migration_27q2`.

### SystemUI (Chapter 48)

- **New `com.google.android.systemui` package (all 8 flags enabled):** `enable_whiskey`, `battery_charging_qs_tile`, `now_playing_lockscreen_extended_interaction`, `orchestrate_personal_context_settings_visibility`, `screenshot_quickshare_uri_permission`, `smartspace_alarm_daypart`, `accurate_context_menu_logging`, and `enable_setup_receiver`.
- **`com.android.systemui` (`+21` new enabled; `36` `dp1a`/`dp20`/`dp2a` enabled):** Highlights include `compose_blur_modifier_node`, `enable_lockscreen_blur`, `lockscreen_blur_for_notifications`, `unified_shade_dimensions`, `qs_camera_tile`, `deprecate_can_user_skip_bouncer_fp`, `scene_container_full_screen_intent_logic`, `scene_overlays_interaction_barrier`, `restore_active_projection_on_init`, `clipboard_listen_to_work_profile`, and `use_take_user_task_snapshot`.
- **Backing platform services:** `ThemeManager` (`theme`, `ThemeStyle.{CLOCK,CLOCK_VIBRANT,CMF}` plus `android.app.customization.utils`), `ContextualModeManager` (`contextual_mode`), `AgentTaskUpdate` / `AgentTaskState` / `AgentTaskEvent` (`android.agenticon.*`), and `com.android.wallpaper.{enable_picker_main_screen_promo_carousel,refactor_categories_screen_flag}` are active.

### Launcher3 (Chapter 49)

- **New `com.google.android.apps.nexuslauncher` package (7 flags, 6 enabled):** Enables `allow_omni_keyguard`, `allow_omni_splitscreen`, `enable_cuebar_energy_effects`, `enable_dynamic_ranking_m3`, `toast_deprecation`, and `use_launcher_connector`, with `ai_icon_options` disabled.
- **`com.android.launcher3` (`+13` new, `18` `dp1a`/`dp20` enabled) and Overview:** Enables `apply_ai_icon_for_archived_apps`, `allow_floating_tasks_in_recents_window`, `enable_enforce_main_thread_recents`, `enable_recents_surface_touch_controller`, `reapply_blur_on_window_visibility_change`, and `swipe_up_gesture_handles_state_apply`, plus `com.google.android.apps.miphone.aiai.matchmaker.overview.ui.enable_barcode_detection_in_overview`.

### Settings (Chapter 50)

- **New Google Settings packages:** `com.google.android.settings.flags` enables all 12 flags (`face_enroll_integrated_in_settings`, `face_enroll_dim_dialog`, `pixel_face_enrollment_text_responsiveness`, `pixel_fingerprint_confirm_lottie`, `pixel_udfps_icon_size`, `battery_advanced_info_resources_enabled`, `enable_power_manager_battery_estimates_v2`, `catalyst_touch_sensitivity_settings_page`, `owl_enabled`, `enable_focus_ring_in_setup_wizard_read_only`). `com.google.android.settings.dawn.flags.fast_follows_enabled` is also enabled.
- **Catalyst and SettingsLib:** `com.android.settings.flags` enables `catalyst_migration_27q1` (`dp1a`), adds `catalyst_migration_27q2` (`dp20`, disabled), and enables `bredr_legacy_keyboard_pairing`, `enable_bluetooth_more_settings_deep_link`, `enable_device_discovery_provider`, `conditional_satellite_emergency_messaging_text`, and `biometrics_nudge`. `com.android.settingslib.catalyst.flags.preference_graph_trim_to_budget` is enabled.

## F.13 AI and Devices (Chapters 51–53)

Computer Control advances to Version 7 with `InteractiveMirror`, `ComputerControlAutofillSession`, and `SafetyEvaluator` integration, while `ondevicepersonalization` enables `odp_removal_enabled`. Companion features add `CrossDeviceSync` alongside active `TaskContinuityManager`, and `com.android.npumanager@380299999` mounts cleanly.

### AI, AppFunctions, and Computer Control v7 (Chapter 51)

- **Computer Control v7:** `dumpsys virtualdevice` reports `Computer Control Version: 7`. `/system_ext/framework/com.android.extensions.computercontrol.jar` and `feature:com.android.extensions.computercontrol` provide `InteractiveMirror` (`getMirrorSurfaceControl`, `setHostDisplayId`), `ComputerControlAutofillSession`, `ComputerControlAutomationTokenParams`, `ComputerControlConsentManager`, `ComputerControlUiSnapshot`, and `AutomatedPackageListener`. `computer_control_base_insets`, `computer_control_display_size_compat`, and `computer_control_interaction_stability_duration` are enabled, while `computer_control_latency_optimizations` and `computer_control_running_app_automation_warning` are disabled (`dp20`).
- **`AppInteractionManager` and `SafetyEvaluator`:** `app_interaction` and `safety_evaluator_manager` (`/system_ext/framework/com.android.extensions.safetyevaluator.jar`, 116 classes) evaluate `AppInteractionSession{Create,Update}SafetyEvent`, `ComputerControl{Interaction,Screenshot,SessionCreation,SessionUpdate,UiSnapshot}Event`, and `ExecuteAppFunction{Request,Response}SafetyEvent`. `android.app.appfunctions.flags` enables `clear_binder_reference_on_destroy` and `unify_app_function_access_check`, and `com.android.extensions.appfunctions` is active.
- **`AiSeal`, `OnDeviceIntelligence`, and Personal Context:** `AiSealManager` and `IAiSealHostService` (`aisealhostservice.rc`) expose `connectService`, `donateMemoryBuffer`, `relinquishMemoryBuffer`, and `isMemoryDonationSupported`. `framework-ondeviceintelligence-platform.jar` (445 classes) backs `on_device_intelligence` with `contentprotection`, `embedding`, and `imagedescription` models. `android.service.personalcontext` adds 16 flags (15 enabled, including `surface_based_universal_renderer`, `augmented_autofill_insight_events`, `notification_insight_events`, `enable_understander_delegation`, `suppress_hints_for_secure_windows`).
- **`AppSearch` and ODP removal:** `com.android.appsearch.flags` adds 21 flags (`enable_embedding_pre_quantized_data`, `enable_apps_indexer_visibility_status`, `enable_apps_indexer_pwa_multi_cert`, `enable_set_schema_blob_parcel`). `com.android.adservices.ondevicepersonalization.flags.odp_removal_enabled` is enabled (`dp2a`).

### Companion and Virtual Devices (Chapter 52)

`TaskContinuityManager` (`task_continuity`, `RemoteTask`, `requestHandoff`, `requestHandoffSuggestionIcon`, `ACTION_LAUNCH_APP_CAST`), `ContextualModeManager` (`contextual_mode`), and net-new `android.companion.datatransfer.crossdevicesync` (`framework.jar`) are active (`dumpsys task_continuity` returned 0 bytes to `uid=2000`). `android.companion.virtualdevice.flags` enables `cache_device_policy`, `ignore_vdm_vibration_from_appops`, and the Computer Control flags above. `android.companion.virtualcamera` AIDL interfaces, `dumpsys companiondevice`, and `dumpsys virtualdevice` are active.

### NPU Manager (Chapter 53)

`com.android.npumanager@380299999` is mounted and delivers `framework-npumanager.jar` (`NpuManager`, `INpuAllocator`, `WorkInfo`, `android.npumanager.compilation.*`) and `service-npumanager.jar` (`NpuManagerService`, `BudgetModelLoadingPolicy`, `TurnTakingModelLoadingPolicy`, `PriorityManager`, `android.hardware.npu.IScheduling`). `com.android.npumanager` adds two disabled `aconfig` flags, and no vendor `android.hardware.npu` HAL manifest is present on the emulator.

## F.14 Infrastructure (Chapters 54–58)

Beta 1 ships `53` APEX packages (adding `com.android.telephonycore`, `com.android.webapp`, `com.android.npumanager`, and `com.google.android.gmssystem`), while `com.android.virt` declares GPU and Vulkan shared-library requirements. Profiling adds `android.os.profiling.beta`, `anomaly_detector`, and enforcing rate limiters.

### Mainline Modules and APEX Inventory (Chapter 54)

- **Mounted APEXes:** `pm list packages --apex-only` lists `53` APEX packages. `/proc/mounts` reveals active `/apex/*` mounts at `version=380299999` for AOSP modules (`art`, `bt`, `configinfrastructure`, `crashrecovery`, `nfcservices`, `npumanager`, `profiling`, `telephonycore`, `tethering`, `uprobestats`, `virt`, `webapp`, `wifi`). `com.google.android.gmssystem@26453200` mounts alongside them as an EROFS APEX holding `PrebuiltGmsCoreVic.apk`.
- **Absent APEXes and boot tooling:** `com.android.files`, `com.android.graphics`, and `com.android.ranging` do not appear in `/apex` or `pm list packages --apex-only`. `framework.jar` exposes `android.apex.IApexService`, `prefetch_apex_record` / `replay` units appear in boot configuration, and `com.android.crashrecovery.beta.test` (`3` deparallelization flags) and `com.android.tethering.beta.test` (`beta_end_to_end_test_rw_flag`) add Mainline Beta test flags.

### OTA Updates (Chapter 55)

`com.android.server.am.post_ota_boot_completed_deferral` (`dp1a`) pairs with `ota.merge_progress_percent` (`ota_prop`) in `plat_property_contexts`. `plat_property_contexts` also adds `ro.virtual_ab.fadvise_dontneed.enabled`, and `com.android.libsnapshot.snapuserd_memory_efficient_containers` is enabled (`dp1a`).

### Virtualization (Chapter 56)

`com.android.virt@380299999` `apex_manifest.pb` declares `requireNativeLibs` for `libEGL.so`, `libGLESv2.so`, `libvulkan.so`, `libneuralnetworks.so`, `libandroid.so`, `libbinder_ndk.so`, and `libnativewindow.so` to support guest graphics and Vulkan virtualization. `com.android.system.virtualmachine.flags` adds five disabled `beta`/`dp20` flags (`guest_file_sharing`, `selective_host_file_sharing`, `terminal_backup_restore`, `terminal_display_activity_indicator`, `vhost_user_network`), and `plat_service_contexts` removes `android.system.microfuchsiad`.

### Testing Infrastructure (Chapter 57)

`com.example.android.aconfig.demo.flags` adds 19 Treehouse QA and Beta test flags (`15` enabled across `dp20`/`dp2a`, including `treehouse_qa_auto_*` and `treehouse_qa_v2_*`). `com.android.crashrecovery.beta.test` adds three deparallelization flags, and `com.android.tethering.beta.test` adds `beta_end_to_end_test_v2_templater_rw_flag`.

### Debugging Tools and Profiling (Chapter 58)

- **Profiling (`com.android.profiling` and `android.os.profiling.beta`):** Adds 13 flags with `java_heap_dump_smaps_config` and `rate_limiter_updates` enabled, plus `redacted_binder_transactions`, `system_trace_lifecycle_buffer`, `system_trace_memory`, `system_trace_oom_score_adj_update`, `typed_profiling_request`, `typed_profiling_trigger`, `profiling_result_metadata`, `api_call_rate_limiter`, and `redact_with_calling_uid`.
- **Anomaly Detector and Rate Limiter:** `dumpsys anomaly_detector` is registered (`Rules:` empty at idle). `dumpsys profiling_service` reports `RateLimiter Status: ENABLED (enforcing)` and `MemoryAnomalyRateLimiter Status: ENABLED (enforcing)`, while `android.os.profiling.anomaly.{beta.,}flags` add four disabled flags.
- **Traceur, Statsd, Perfetto, and UprobeStats:** `perfetto.flags.use_anon_rss_in_watchdog` (`dp1a`), `com.android.traceur.flags.use_trace_config_protos`, `android.tracing.betterbug_seamless_integration`, and `com.android.os.statsd.flags.{pool_stats_event_buffer_2,stats_event_overwrite_timestamp}` (`mainline_2027_01`) are enabled. `com.android.uprobestats.flags` adds five disabled flags, and `uprobestats_bridge` is registered (0-byte `dumpsys` output to `uid=2000`).

## F.15 Device Support and Practical Implications (Chapters 59–66)

Enterprise device policy adds `DataLeakPreventionManager` and 70 reporting/telemetry/validator classes in `framework.jar`, while Wear OS introduces three new flag packages. Custom ROM builders and 4 KB compatibility runtimes must account for `boot.oat` 292, `boot.art` 127, non-optional `compatibility_matrix.202604.xml` HAL entries, and `zygote_4k`.

### Architecture Support and Emulator Target (Chapters 59–60)

- **16 KB x86_64 target:** `sdk_gphone16k_x86_64` (`emu64xa16k`) runs `x86_64` with `16 KB` (`16384`) kernel pages, paired with `zygote_4k` (`per_process_page_size 4096`) and `ro.dalvik.vm.isa.{arm=x86,arm64=x86_64}` via `libndk_translation.so`.
- **Emulator HALs and features:** The Ranchu target exposes vendor manifest `target-level="8"` on GKI `6.18.32`, `QEMU Monitor` (`1280x2856`), `allocator@v3` and `mapper@5.0` (`minigbm` + `ranchu`), and `hwcomposer-3@v5`. Virtual peripherals include `bt_vhci_forwarder` (`/dev/bluetooth0`), `uwb-service` (`/dev/uwb0`), `ot-rcp` Thread, `nfc-service` (`/dev/nfc_nci`), `fingerprint` (`oemStrength: 15`), `camera.provider@v4` (`/internal/0`) + `@v3` (`/internal/1`), and `radio.*@v5`. `pm list features` (`104` entries) includes `feature:com.android.extensions.computercontrol`, `android.hardware.hardware_keystore=400`, `android.hardware.keystore.app_attest_key`, `android.hardware.identity_credential=202301`, `android.hardware.bluetooth_le.channel_sounding`, `android.hardware.thread_network`, `android.hardware.uwb`, `android.hardware.fingerprint`, and `android.hardware.vulkan.level=1` (`4210688`). `strongbox_keystore` and `biometrics.face` are absent on this AVD target.

### Device Policy and Data Leak Prevention (Chapter 61)

- **Net-new `framework.jar` packages (absent in `android-17.0.0_r2`):** `android.app.admin.reporting` has 4 classes (`PackageDetails`, `PackageDetailsCodec`, `PackageDetailsTransport`), and `android.app.admin.reporting.dataleakprevention` has 23 classes (`DataLeakPreventionEvent`, `DataTransferPayload`, `FileItem`, `PlainTextItem`, `PrintPayload`, `PortableStorageEntity`, `Enforcement`). `android.app.admin.reporting.securitytelemetry` (38 classes) and `android.app.admin.validator` (5 classes) round out the expansion.
- **`DataLeakPreventionManager` and policy flags:** `android.app.admin.dataleakprevention.*` exposes URI checks, batch check sessions, and `ALLOW`/`BLOCK`/`REDACT` verdicts. `android.app.admin.flags` enables `push_dpc_packages_to_system_services` (`dp1a`) and adds six disabled `dp20` flags (`extend_esid_sn_length`, `lockscreen_info_coexistence`, `move_adb_role_bypassing_check`, `policy_streamlining_{application_policy,subscriptions,the_feature_pack}`).

### Device Form Factors (Chapter 62)

- **Wear OS (3 new flag packages):** `com.google.wear.sdk` enables 5 flags (`wear_api_version`, `wrist_detection_auto_locking_api`, `rotary_scroll_haptic_constants`, `enable_can_app_be_muted`, `require_manage_tiles_permission`). `com.google.wear.services.infra.flags` enables 6 flags (`enable_get_active_tiles_api`, `enable_tiles_api_for_wearsky`, `enable_transfer_editing_session`, `enable_tether_config_client_feature_extensions_v2`, `enable_get_packages_to_reinstall_from_pending_state_api`, `restrict_complications_telemetry_flag`), and `com.android.permissioncontroller.wear.permission.components.flags` adds `wear_transforming_lazy_column_enabled`. `android.server.enable_wear_activity_prewarming_service` and `com.android.server.job.wear_charging_batch_delay` are also enabled.
- **TV and Automotive:** `android.server.remove_{ad_services,game,text_services}_manager_service_from_tv` (`dp1a`) and `android.car.feature.{car_watchdog_anr_metrics,init_users_pending_unlock}` (`dp2a`) are enabled.
- **XR and Projected Mode (phone image scope):** `dumpsys package` declares `com.android.extensions.xr`, and `MemoryBudgetInfo` defines `FEATURE_XR = 5` and `FEATURE_PC = 4`. Because this Beta 1 build is a phone image (`sdk_gphone16k_x86_64`), `/system/lib64/libopenxr.so`, `android.hardware.type.xr_peripheral`, and `android.software.xr.api.openxr` are absent. QPR2 XR framework surfaces still carry forward in `framework.jar` and `services.jar` (`CATEGORY_XR_PROJECTED_LAUNCHER`, `DISPLAY_CATEGORY_XR_PROJECTED`, `FEATURE_XR_PERIPHERAL`, `OPENXR_RUNTIME_PACKAGE`, `Notification.ProjectedExtender`, `RemoteViews.getDrawInstructions()`, `CrossDeviceAuthenticationSourceDeviceInfo.{isDeviceXrPeripheral,setDeviceXrPeripheral}`, `MicroXrEnums`, and `REQUEST_COMPANION_PROFILE_GLASSES`). Active flags in `aconfig_flags.pb` include `xr_widgets_support`, `leaudio_member_spatial_enable`, `projected_mode_app_display_move_bugfix`, `api_projected_extender`, and `enable_projected_display_desktop_mode`. Meanwhile, `openxr_loader_flag`, `xr_manifest_entries`, and `xr_glasses_feature` are not enabled in this Beta 1 phone build.

    No net-new XR-only AOSP services, HALs, APEXes, or `dp1a`/`dp20`/`dp2a`/`beta` flags appear yet. Observed XR-adjacent additions include `/system/lib64/spatializer-aidl-cpp.so`, `AssociatedDeviceTrustManager` (`android.app.trust.crossdevice`), and `multi_device_context`. MediaProjection lifecycle hardening also adds `scope_content_recording_session_clear_to_owner`, `user_scoped_permission`, and `restore_active_projection_on_init`. Preinstalled GMS packages query `androidx.xr.projected.ACTION_BIND`, `androidx.xr.projected.ACTION_ENGAGEMENT_BIND`, and `com.google.android.gms.update.START_XR_PERIPHERAL_API_SERVICE`.

### Print Services and Camera2 Pipeline (Chapters 63–64)

- **Print services:** `android.print.flags.{enable_print_spooler_auto_unbind,skip_unneeded_print_cleanup}` and `com.android.bips.flags.use_media_col_ready` are enabled (`dp1a`), and `android.app.admin.reporting.dataleakprevention.PrintPayload` connects printing to DLP reporting.
- **Camera2 pipeline:** `ICameraProvider/internal/0` (`@v4`) and `/internal/1` (`@v3`) run alongside `android.frameworks.cameraservice.service@v3`. `com.android.internal.camera.flags` adds disabled `dp20` flags `default_scaling`, `fwk_rotate_and_crop`, and `optional_extension_capture` next to `camera.enableFrameworkRotateAndCrop`.

### Custom ROM and Compatibility Runtime Implications (Chapters 65–66)

Custom ROM builds targeting Android 18 (`DEV` / `preview_sdk=3801`) face `boot.oat` (`292`) and `boot.art` (`127`) format bumps. They also face `GKI 6.18` plus non-optional `timestamp` and `mediaquality` entries in `compatibility_matrix.202604.xml`. Newly mounted Mainline APEXes (`com.android.telephonycore`, `com.android.webapp`, `com.android.npumanager`), `zygote_4k` on `16 KB` devices, 247 new `plat_file_contexts` entries, and 37 new `plat_property_contexts` entries also require integration. For 4 KB-dependent translation runtimes on 16 KB devices, `zygote_4k` (`per_process_page_size 4096`) and `bionic_linker_16kb_app_compat_prop` govern 4 KB process emulation. Meanwhile, `libndk_translation.so` handles `arm`/`arm64` translation on `x86_64` without `ext_multisampled_render_to_swapchain` enabled yet (`dp20`, disabled).

## F.16 Observed Surface and Artifact Reference

| Category | Standout Surfaces / Artifacts | Observed Location / Version / Status |
| --- | --- | --- |
| Binder Services (Net-New / Activated) | `scam_detection`, `activity_structured`, `ui_tree`, `multi_device_context`, `gesture_intent`, `login`, `mtpd`, `wifi_mainline_hostapd`, `memory_budget`, `app_lock`, `pcc_sandbox`, `app_interaction`, `safety_evaluator_manager`, `binder_stats_consumer`, `file`, `task_continuity`, `contextual_mode`, `theme`, `anomaly_detector`, `uprobestats_bridge` | Registered in `plat_service_contexts` (`576` entries) and `service list` (`335` live services); backed by `framework.jar`, `services.jar`, `/system_ext/framework/`, and APEX `javalib/` |
| Mounted Mainline APEXes | `com.android.telephonycore`, `com.android.webapp`, `com.android.npumanager`, `com.android.virt`, `com.android.profiling`, `com.android.uprobestats`, `com.android.nfcservices`, `com.android.tzdata`, `com.google.android.gmssystem` | Mounted at `/apex/*` (`380299999`; GMS at `26453200`); `com.android.files`, `com.android.graphics`, and `com.android.ranging` absent from `/apex` |
| Observed VINTF HALs | `android.hardware.wireless_power.IWirelessPower/default`, `android.hardware.security.sharedsecret.ISharedSecret/gatekeeper`, `power@v7`, `vibrator@v4`, `bluetooth.audio@v6`, `bluetooth.ranging@v2`, `radio.*@v5`, `camera.provider@v4` & `@v3`, `composer3@v5`, `keymint@v5`, `keystore2@v6` | `compatibility_matrix.202604.xml` (`level="202604"`, requiring `timestamp@1` and `tv.mediaquality@1-2`), vendor manifest (`target-level="8"`), and `plat_service_contexts` |
| Init `.rc` & Native Daemons | `zygote_4k` (`init.zygote64.rc`), `zygote_next` (`zygote_next64.rc`), `mtpd.rc`, `cpustatsd.rc`, `pmgd.rc`, `aisealhostservice.rc`, `aoad.rc`, `hidservice.rc`, `casefolding_remover.rc`, `aapmctrl` | Active `.rc` / SELinux definitions; `libmtpd_rs.dylib.so`, `libcpustatsd_lib.dylib.so`, and `libpmgd_flags_rust.dylib.so` in `/system/lib64` |
| New `aconfig` Flag Packages | `android.os.profiling.beta`, `com.android.net.flags`, `com.android.server.power.stats.attribution.flags`, `com.android.crashrecovery.beta.test`, `com.android.providers.calendar.flags`, `com.android.permissioncontroller.wear.permission.components.flags`, `com.google.android.systemui`, `com.google.android.apps.nexuslauncher`, `com.google.android.settings.flags`, `com.google.android.settings.dawn.flags`, `com.google.android.haptics.flags`, `com.google.android.apps.miphone.aiai.matchmaker.overview.ui`, `com.google.wear.sdk`, `com.google.wear.services.infra.flags` | Decoded from 34 `aconfig_flags.pb` files (`3,676` total flags across `252` packages) with `dp1a`, `dp20`, `dp2a`, `mainline_2027_01`, `mainline_2027_02`, and `beta` tracepoints |
