# Appendix F: Android 18 Updates

This appendix documents platform changes planned and introduced for **Android 18**. **Its current content
reflects the Android 18 Beta 2 emulator system image (`sdk_gphone16k_x86_64`, build `DP21.261204.009`,
`preview_sdk=3802`, kernel `6.18.32-android17-5`).** Earlier Beta 1 (`DP21.261120.006`,
`preview_sdk=3801`) differences and Beta 2 deltas are noted explicitly. This appendix will be updated
against the final AOSP source tree when Android 18 releases.

> **Note (Beta 2 Status):** Android 18 source code is not yet public. These observations come from runtime
> surfaces, VINTF manifests, init `.rc` scripts, SELinux policy, `aconfig_flags.pb` files, and on-disk
> partition diffs between Beta 1 and Beta 2 emulator images. Pulled framework and APEX bytecode on a `user`
> build (`uid=2000`) supplies the remaining class and method details. The comparison baseline is the
> `android-17.0.0_r2` (`CP4A.261205.010`, SDK `37.2`) AOSP release. Where a subsystem already had early
> scaffolding in `android-17.0.0_r2`, this appendix distinguishes net-new surfaces from scaffolds newly
> enabled, mounted, or bumped in Beta 1 and Beta 2.

## F.1 How to Read This Appendix

Section `F.2` highlights the major architectural deltas and illustrates three core Beta 1/Beta 2 pipelines.
Sections `F.3` through `F.15` walk through verified platform changes organized by subsystem. Section `F.16`
collects the standout Binder services, APEX modules, HAL interfaces, init `.rc` services, and `aconfig` flag
packages in a compact reference table.

| Property / Metric | Observed Value on Android 18 Beta 2 Emulator |
| --- | --- |
| `ro.build.fingerprint` | `google/sdk_gphone16k_x86_64/emu64xa16k:DEV/DP21.261204.009/17239458:user/dev-keys` |
| `ro.build.id` | `DP21.261204.009` |
| `ro.build.version.codename` | `DEV` (`ro.build.version.release_or_codename=DEV`) |
| `ro.build.version.preview_sdk` | `3802` (`ro.build.version.preview_sdk_fingerprint=d5080474252ab22adbd3babe9dea832d`) |
| `ro.build.version.release` | `17` (`ro.build.version.sdk=37`, `ro.build.version.sdk_full=37.2`) |
| `ro.build.version.security_patch` | `2026-12-05` |
| `ro.build.date` | `Tue Dec 15 18:31:26 UTC 2026` |
| `ro.board.api_level` / `ro.vendor.api_level` | `202604` |
| `ro.boot.avb_version` | `1.4` |
| `ro.build.backported_fixes.alias_bitset.long_list` | `242` |
| `Build$VERSION_CODES` (framework DEX) | Highest named constant `CINNAMON_BUN = 37`, `CUR_DEVELOPMENT = 10000` (no API 38 named constant yet) |
| `Build$VERSION_CODES_FULL` (framework DEX) | `CINNAMON_BUN = 3700000`, `CINNAMON_BUN_1 = 3700001`, `CINNAMON_BUN_2 = 3700002` |
| Kernel (`uname -a`) | `Linux localhost 6.18.32-android17-5-gee03b8f987e0-ab16361945 #1 SMP PREEMPT Wed Sep 16 17:55:07 UTC 2026 x86_64 Toybox` |
| Toolchain & page size (`/proc/version`, ELF notes) | `clang 22.0.1` (`r584948c`), `PAGESIZE=16384` (`16 KB`, `page_shift=14`) |
| Build type & shell identity | `user` build, `uid=2000(shell)` |
| Live surface inventory | 336 Binder services, 325 `cmd` entries, 104 `pm` features, 1,525 permissions, 267 `pm` packages, 53 `pm list packages --apex-only` entries, 3,825 `aconfig` flags across 260 packages |

### Coverage and Access Limits (`user` Build, `uid=2000`)

The emulator runs a `user` build without `adb root`. SELinux and DAC permissions blocked several commands and
files, so every affected section notes those boundaries explicitly:

- **`aflags list` CLI:** Returned `Error: must be root`. Instead, 35 raw `aconfig_flags.pb` files were pulled
  from `/system/etc/`, `/system_ext/etc/`, `/vendor/etc/`, and 32 `/apex/*/etc/` directories and decoded
  against `aconfig.proto` (`3,825` flags across `260` packages).
- **Directory listings for `/apex` and `/vendor/etc/aconfig`:** `ls /apex` and `ls /vendor/etc/aconfig`
  returned `Permission denied`. Parsing `/proc/mounts` revealed the mounted APEX paths, yielding readable
  `/apex/*/apex_manifest.pb`, `aconfig_flags.pb`, VINTF `.xml` manifests, `.rc` scripts, and `javalib/` JARs.
- **Unreadable native binaries:** `/system/bin/usbauth_bootservice` (and previously `/system/bin/pmgd` in Beta
  1, removed in Beta 2), `/system/bin/cpustatsd`, `/system/bin/aisealhostservice`, `/system/bin/mtpd`,
  `/system/bin/aoad`, `/system/bin/hidservice`, `/system/bin/casefolding_remover`,
  `/apex/com.android.art/bin/dex2oat64`, and `/apex/com.android.adbd/bin/adbd` could not be read via live
  `uid=2000` shell, though the Beta 2 system image files were inspected directly on host disk. By contrast,
  `/system/bin/zygote_next` and `/system/bin/app_process64` remained readable on the live device.
- **SELinux special files (`mode = 0o0`):**
  `{plat,system_ext,product}_{hwservice_contexts,keystore2_key_contexts,mac_permissions.xml,tee_service_contexts}`
  and `vendor_service_contexts` were skipped during live pulls. `plat_service_contexts` (`577` entries),
  `plat_property_contexts` (`1,546` entries), `plat_file_contexts` (`919` entries), `plat_sepolicy.cil`
  (`2,261` types), and `plat_sepolicy_genfs_202704.cil` remained readable.
- **Empty `dumpsys` output from `uid=2000`:** `app_interaction`, `app_lock`, `memory_budget`, `pcc_sandbox`,
  `safety_evaluator_manager`, `file`, `task_continuity`, `hid_permission`, and `uprobestats_bridge` returned 0
  bytes to unprivileged `shell`. Dexdumping the backing JARs in `/system/framework/`,
  `/system_ext/framework/`, and `/apex/*/javalib/` verified their APIs and server classes.
- **Closed-source GMS and vendor binaries:** `/product/priv-app/Velvet` and
  `/apex/com.google.android.gmssystem` (`PrebuiltGmsCoreVic.apk`) were observed only through package, mount,
  and flag metadata.

## F.2 High-Level Architectural Highlights

Comparing the Android 18 Beta 2 emulator image (`DP21.261204.009`) against Beta 1 (`DP21.261120.006`) and
`android-17.0.0_r2` shows two classes of changes. Beta 2 adds new graphics, media-presentation, USB
authorization, and VINTF modules alongside Beta 1's architectural shifts, while pruning early Beta 1 daemons
such as `pmgd`.

### Net-New Surfaces Not Present in `android-17.0.0_r2`

1. **Vulkan platform WSI layer and Rust OOPR (Beta 2):** `/system/lib64/vulkan/libVkLayer_android_wsi.so`
   registers globally via `ro.vulkan.layers.platform.0=libVkLayer_android_wsi.so:VK_LAYER_ANDROID_wsi:10` and
   `32` `ro.vulkan.layers.*` properties. Separately, Rust out-of-process rendering ships in
   `/system/lib64/liboopr_client.so`, `/system/lib64/liboopr_server.so` (linked into `surfaceflinger`), and
   `liboopr_sys.dylib.so`, while `libhwui.so` resolves `liboopr_client` dynamically and `libgui.so` adds
   `OoprTransaction::HardwareBitmapBinding`.
2. **Media Presentation Timeline service and `libfileidentity` (Beta 2):** `mediaserver` links
   `/system/lib64/libmediapresentationservice.so` and registers `media.presentation_timeline`
   (`android.media.IPresentationTimelineService`, `android.hardware.media.presentation-V1-ndk.so`).
   `/system/lib64/libfileidentity.so` adds deterministic file, APEX digest, and dm-block identity helpers.
3. **On-demand 4 KB compatibility Zygote (`zygote_4k`) on 16 KB kernels:** `init.zygote64.rc` defines a
   secondary `oneshot`, `disabled` service `zygote_4k`
   (`/system/bin/app_process64 ... --nice-name=zygote_4k --socket-name=zygote_4k`) with
   `per_process_page_size 4096`, `/dev/socket/zygote_4k`, and Beta 2's
   `onrestart restart --only-if-running zygote_next`.
4. **Application and process lifecycle extensions:** `services.jar` adds `ProcessLifecycleInfo`
   (`com.android.server.am.pli.*`), `IActivityManagerStructured` (`activity_structured`), and
   `CooperativeCleaner` (`com.google.android.cooperativecleaner.*`). Init and system server also add
   `aapmctrl` (`aapm.bootctl.*`, `aapm.state.*`) and `post_ota_boot_completed_deferral`
   (`ota.merge_progress_percent`).
5. **Security, scam detection, and data governance APIs:** `ScamDetectionManager`
   (`android.app.scamdetection.*`, service `scam_detection`) integrates with `PccSandbox` egress and ingress
   payloads. Framework packages also add `android.app.admin.reporting`, `dataleakprevention`,
   `securitytelemetry`, `validator`, `AssociatedDeviceTrustManager` (`android.app.trust.crossdevice`),
   `ui_tree`, and `multi_device_context`.
6. **Wireless Power AIDL HAL and `202704` VINTF matrix:** `android.hardware.wireless_power.IWirelessPower`
   (`IWirelessPowerCallback`) appears in `services.jar` and `compatibility_matrix.202704.xml` (shipped on
   `/system/etc/vintf/` in Beta 2, targeting kernel `7.3.0` and adding `media.presentation` plus
   `npu.{compilation,execution}` while dropping `neuralnetworks`, `identity`, and `automotive.evs`).
7. **USB MTP / Host Authorization Rust daemons and storage processing:** `mtpd` (`mtpd.rc`, `libmtpd_rs`) is
   joined in Beta 2 by Rust `/system/bin/usbauth_bootservice` (`usbauth_bootservice.rc`, `late-fs`).
   `framework-files-platform.jar` adds `FileOperationProcessorService` (`android.os.storage.processor.*`).
8. **ART image and OAT format bumps (bumped again in Beta 2):** `boot-framework.oat` advances from `281`
   (17r2) to `292` (Beta 1) to **`oat\n294`** (Beta 2), and `boot-framework.art` advances from `120` to `127`
   to **`art\n128`**. Beta 2 also restores the missing `java.lang.invoke.SwitchPoint` class.
9. **Post-quantum cryptography, network updates, and expanded flag packages:** Conscrypt enables both
   `tls_pqc_default_named_groups` and Beta 2's `tls_pqc_default_signature_algorithms`, while Keystore2 (`@v7`)
   adds `AndroidKeyStoreMlKem*` and AdServices enables `adservices_removal_enabled`. Connectivity adds
   `com.android.net.flags`, `use_quiche_0_24`, `l4s_automatic_mode`, and `multi_private_dns_config`. Across 35
   decoded `aconfig_flags.pb` files, Beta 2 tracks `3,825` flags across `260` packages (plus 149 net flags
   over Beta 1's `3,676`).

#### Android 18 Beta 2 Rust OOPR, Vulkan WSI, and Media Presentation pipelines

```mermaid
flowchart TD
    subgraph OOPR["Rust OOPR and Vulkan WSI"]
        direction TD
        HWUI["libhwui.so<br/>dlopen liboopr_client.so"]
        OCli["liboopr_client.so + libgui.so<br/>memfd queue / OoprFrameInfo"]
        OSrv["surfaceflinger<br/>liboopr_server.so<br/>TaskBatch / Scene::flush_gpu"]
        WSI["libVkLayer_android_wsi.so<br/>ro.vulkan.layers.platform.0"]
        HWUI -->|"nEnableOopr"| OCli
        OCli -->|"setOoprFrame /<br/>HardwareBitmapBinding"| OSrv
        OSrv -->|"Vulkan / RenderEngine"| WSI
    end

    subgraph MEDIA["Media Presentation Timeline"]
        direction TD
        APP["Media App / Player"]
        MPS["mediaserver<br/>libmediapresentationservice.so"]
        HAL["media.presentation HAL v1<br/>IPresentation / SurfaceBridge"]
        APP -->|"media.presentation_timeline"| MPS
        MPS -->|"PresentationAnchorParcel"| HAL
    end
```

#### On-demand 4 KB compatibility Zygote (`zygote_4k`) on 16 KB kernels

```mermaid
flowchart TD
    PROP["4 KB compat triggers<br/>pm.16kb.app_compat.force_enabled<br/>service.adb.shell.force_4k_page_size"]
    AM["ActivityManager<br/>page-size compat check"]
    CTL["init starts oneshot<br/>disabled zygote_4k"]
    Z16["Primary zygote (16 KB)<br/>LD_PTSHARE from<br/>ro.zapts.ptshare"]
    Z4K["app_process64 (zygote_4k)<br/>--socket-name=zygote_4k<br/>per_process_page_size 4096"]
    SOCK4K["/dev/socket/zygote_4k"]

    PROP --> AM
    AM -->|"4 KB needed"| CTL
    CTL --> Z4K
    Z16 -->|"onrestart stop"| Z4K
    Z4K --> SOCK4K
```

### Android 17 r2 Scaffolds Newly Enabled, Mounted, or Bumped

Several subsystems that had early code or disabled flags in `android-17.0.0_r2` run actively or mount as
APEXes in Android 18 Beta 1 and Beta 2:

- **Mainline APEX reorganization:** `com.android.telephonycore@380299999`, `com.android.webapp@380299999`
  (`enable_web_app_service_by_default`), `com.android.npumanager@380299999`, and
  `com.google.android.gmssystem@26453200` are mounted and active (`ro.apex.updatable=true`). Conversely,
  `com.android.files`, `com.android.graphics`, and `com.android.ranging` do not mount as standalone APEXes in
  this build. `framework-files-platform.jar` (`file`) and `framework-graphics.jar` (`ColorMatrix`) reside in
  `/system/framework/`, and `ranging` runs directly.
- **Computer Control Version 7:** `dumpsys virtualdevice` reports `Computer Control Version: 7`, backed by
  `com.android.extensions.computercontrol.jar`, `feature:com.android.extensions.computercontrol`,
  `InteractiveMirror`, `ComputerControlConsentManager`, and newly enabled `computer_control_*` flags (Beta 2
  removes Beta 1's `ComputerControlAutofillSession`).
- **Safety, AI, and privacy compute services:** `AiSeal` (`aisealhostservice.rc`), `AppInteractionManager`
  (`app_interaction`), `SafetyEvaluator` (`safety_evaluator_manager`), and `PccSandboxManager` (`pcc_sandbox`
  / `pcc_sandbox_native`) are active. `AppLock` (`app_lock` with six newly enabled flags),
  `ContextualModeManager` (`contextual_mode`), `ThemeManager` (`theme`), and `TaskContinuityManager`
  (`task_continuity`) also run. `AnomalyDetectorManager` (`anomaly_detector`), `BinderStatsConsumerService`
  (`binder_stats_consumer`), and `cpustatsd` (`wattson_telemetry`) remain active, while Beta 2 removes
  `pmgd`. In Beta 2, Google's release notes also highlight stability fixes for Pixel Launcher page dragging,
  Microsoft Teams onboarding, notification inline-reply layout/truncation with active media, App Bubbles,
  Health Connect permission checks, and `ScanResult.getWifiStandard`.

#### Android 18 safety, scam detection, and Computer Control pipeline

```mermaid
flowchart LR
    subgraph SCAM["Scam Detection and PCC"]
        direction LR
        SD["ScamDetectionManager<br/>(scam_detection)"]
        PCC["PccSandbox<br/>(pcc_sandbox / SQLite)"]
        SD -->|"Ingress / Egress<br/>payloads"| PCC
    end

    subgraph SAFETY["Safety Evaluation"]
        direction LR
        CC["Computer Control v7<br/>InteractiveMirror / Consent"]
        AI["AppInteractionManager<br/>(app_interaction)"]
        AF["AppFunctions<br/>(ExecuteAppFunction)"]
        SE["SafetyEvaluator<br/>(safety_evaluator_manager)"]
        CC -->|"Control events"| SE
        AI -->|"Session events"| SE
        AF -->|"Function events"| SE
    end

    subgraph SEAL_GRP["AiSeal Memory Donation"]
        direction LR
        AMSEAL["AiSealManager"]
        SEAL["AiSeal Host<br/>(aisealhostservice.rc)"]
        AMSEAL -->|"donateMemoryBuffer"| SEAL
    end
```

## F.3 Getting Started, Kernel, and Boot

Beta 1 and Beta 2 advance release tracepoints to `dp1a`–`dp2a` and `mainline_2027_01`/`2027_02` while
expanding decoded `aconfig` coverage from `252` to `260` packages. On the boot side, `init.zygote64.rc`
introduces the on-demand `zygote_4k` service alongside GKI `6.18.32` with `16 KB` pages and `74` net new
`plat_property_contexts` entries across Beta 1 and Beta 2.

### Release Configuration and Build Metadata

- **Build identity:** The release advances from `CP4A.261205.010` (`37.2`) through Beta 1 (`DP21.261120.006`,
  `preview_sdk=3801`, `security_patch=2026-11-05`) to Beta 2 (`DP21.261204.009`, `preview_sdk=3802`,
  `codename=DEV`, `security_patch=2026-12-05`).
- **Release tracepoints:** `aconfig_flags.pb` records post-17r2 stages `dp1a`, `dp20`, `dp2a`,
  `mainline_2027_01`, `mainline_2027_02`, and `beta` under `build/release/aconfig/...` and
  `vendor/google_shared/build/release/aconfig/...`.
- **Vendor API baseline and toolchain:** `ro.board.api_level` and `ro.vendor.api_level` report `202604`,
  paired with `compatibility_matrix.202604.xml`, net-new Beta 2 `compatibility_matrix.202704.xml`
  (`level="202704"`, targeting kernel `7.3.0`), and `plat_sepolicy_genfs_202704.cil`. `/proc/version`
  identifies the compiler as `clang 22.0.1` (`r584948c`).

### Feature Flags and `aconfig` Infrastructure

- **Inventory totals:** Extraction from 35 `aconfig_flags.pb` files (`system`, `system_ext`, `vendor`, and 32
  `/apex/*/etc/aconfig_flags.pb` files) yields `3,825` flags across `260` packages (up from `3,676` across
  `252` in Beta 1). Across Beta 1 to Beta 2, `system` adds `226` flags, removes `132`, and flips `12` flags
  from `DISABLED` to `ENABLED`; `system_ext` adds `30` and removes `12`; and APEX modules add `69`, remove
  `32`, and flip `45` flags (`44` `DISABLED` to `ENABLED` and `1` `ENABLED` to `DISABLED`). `aflags list`
  requires root, and listing `/vendor/etc/aconfig` fails with `Permission denied`, though
  `/vendor/etc/aconfig_flags.pb` is readable.
- **New packages (`252` to `260` in Beta 2):** Platform packages include `android.os.profiling.beta` (`15`
  flags, `2` enabled: `java_heap_dump_smaps_config`, `rate_limiter_updates`) and `com.android.net.flags` (12
  flags, 10 enabled). Other platform additions are `com.android.server.power.stats.attribution.flags` (`2`,
  `1` enabled: `wattson_telemetry`; `1` disabled: `wattson_telemetry_kernel_threads_and_apps`),
  `com.android.providers.calendar.flags` (1, 1 enabled), and
  `com.android.permissioncontroller.wear.permission.components.flags` (1, 0 enabled). Deparallelization test
  flags now live in `com.android.crashrecovery.flags` (`5` flags, `1` enabled, `4` disabled), as Beta 2
  removes Beta 1's `com.android.crashrecovery.beta.test` package. Google and Wear packages add
  `com.google.android.settings.flags` (`14`, `14` enabled), `com.google.android.systemui` (`10`, `10`
  enabled), and `com.google.android.apps.nexuslauncher` (`9`, `6` enabled). They also add
  `com.google.wear.services.infra.flags` (6, 6 enabled), `com.google.wear.sdk` (5, 5 enabled),
  `com.google.android.haptics.flags` (1, 1 enabled), `com.google.android.settings.dawn.flags` (`2`, `2`
  enabled), and `com.google.android.apps.miphone.aiai.matchmaker.overview.ui` (1, 1 enabled). Across Beta 1
  to Beta 2, ten net-new packages enter (`+7` in `system`, `+2` in `system_ext`, `+1` APEX package, minus
  removed `android.memory.guardian.flags` and `com.android.crashrecovery.beta.test`):
  `android.hardware.hid.flags` (`enable_hid_report_packet_report_id`, enabled), `com.android.apex.flags`
  (`rebootless_update_requires_active_support`, enabled), `com.android.ext.services.flags`
  (`merge_system_adjustments_with_smart_suggestions`, enabled),
  `com.android.ext.services.mainline.flags` (`fix_system_adjustment_merging`, disabled),
  `com.android.graphics.egl.flags` (`enable_updatable_drivers_for_native_shell_proc`, disabled),
  `com.android.graphics.libui.flags` (`preload_gralloc5_mapper`, disabled), `com.android.linkerconfig.flags`
  (`omit_sanitizer_paths`, enabled), `com.android.printspooler.flags` (`enable_live_update_notifications`,
  enabled), `com.android.compose.animation.scene` (`redesign_element_state`, enabled), and
  `com.google.android.sphyrnidae.flags` (`enable_screenshot_generation`, enabled), alongside native
  `/system/lib64/aconfig_minikin_flags_c_lib.so`, `android.hardware.boot.flags-aconfig-cc.so`, and
  `android.media.tv.flags-aconfig-cc.so`.
- **Existing packages:** `663` new flags appear across `109` existing packages (`266` enabled). The largest
  expansions occur in `com.android.bluetooth.flags` (`+148`, 27 enabled), `com.android.window.flags` (`+37`,
  28 enabled), and `com.android.wifi.flags` (`+31`, 1 enabled). Other notable gains sit in
  `com.android.appsearch.flags` (`+21`, 6 enabled), `com.android.internal.telecom.flags` (`+21`, 5 enabled),
  and `com.android.systemui` (`+21`, 21 enabled).
- **Infrastructure:** `com.android.aconfig.flags` adds `enable_aconfig_flag_grouping` (`dp2a`, enabled).
  `framework.jar` contains `android.aconfig.nano.Aconfig` and `android.aconfigd.{Aconfigd,AconfigdTelemetry}`,
  backed by active `aconfigd-system` and `aconfigd-mainline` `.rc` sockets.

### Boot, Init, and On-Demand `zygote_4k`

- **`init.zygote64.rc`:** Primary `zygote` adds `setenv LD_PTSHARE ${ro.zapts.ptshare:-0}` alongside
  `init.zapts.rc` (`persist.device_config.memory_management_native_boot.zapts.ptshare` mapped to
  `ro.zapts.ptshare`), and Beta 2 adds `onrestart restart --only-if-running zygote_next`. A net-new
  `zygote_4k` service runs
  `/system/bin/app_process64 -Xzygote /system/bin --zygote --nice-name=zygote_4k --socket-name=zygote_4k` with
  `socket zygote_4k stream 660 root system`, `per_process_page_size 4096`, `oneshot`, `disabled`, and
  `onrestart stop zygote_4k` on `zygote`.
- **`zygote_next64.rc`:** Defines `zygote_next`
  (`/system/bin/zygote_next --name zygote_next --species /system/lib64/libzygote_species_android_native.so`)
  gated behind `persist.zygote.zygote_next.start_on_boot=true`, which remains inactive at boot.
- **Platform `.rc` services:** Active units include `aisealhostservice.rc` and `cpustatsd.rc` (triggered by
  `bpf.progs_loaded=1` or `sys.cpustats.state=1`), while Beta 2 adds `usbauth_bootservice.rc` (`late-fs`
  oneshot for `/system/bin/usbauth_bootservice`) and removes Beta 1's `pmgd.rc` (`/system/bin/pmgd`).
  `aoad.rc`, `hidservice.rc`, `casefolding_remover.rc`, and net-new `mtpd.rc` (`user mtp`, `group mtp`,
  `oneshot`, `seclabel u:r:mtpd:s0`) also ship. None of those seven binaries can be pulled via `uid=2000`. In
  Beta 2, `/system/etc/init/hw/init.rc` also removes the `/data/storage_area` and `/data_mirror/storage_area`
  bind mount.
- **Boot completion deferral:** `com.android.server.am` enables `post_ota_boot_completed_deferral` (`dp1a`).

### GKI Kernel 6.18 and 16 KB Page Size

- **Kernel and page size:** Beta 2 boots the same `6.18.32-android17-5-gee03b8f987e0-ab16361945`
  (`android17-6.18` branch) kernel binary as Beta 1 (`kernel-ranchu` SHA-256 unchanged), paired with
  `compatibility_matrix.202604.xml` and `202704.xml`. `getconf PAGESIZE` returns `16384` (`16 KB`), paired
  with `bionic_linker_16kb_app_compat_prop`, `adbd_shell_4k_prop`, `pm.16kb.app_compat.force_enabled`,
  `zygote_4k`, and Beta 2's `ro.kernel.config.{arm64.per.process.page.size,ptshare}`.
- **Genfs and BPF flags:** `plat_sepolicy_genfs_202704.cil` labels `sysfs` paths `/class/udc`,
  `/power/mem_sleep`, `/class/typec`, and `/devices/system/gpu`, plus `proc` `/sys/kernel/firmware_config`.
  `android.bpfprogs.flags.{load_kernel_telemetry_bpf,wattson_on_device}` (`dp1a`) and
  `com.android.libdm.dm_verity_verify_in_tasklet` (`dp20`) are enabled.

### System Properties

`plat_property_contexts` adds 37 new entries in Beta 1 relative to `android-17.0.0_r2`, plus 38 additions and
1 removal (`persist.profcollectd.enabled`) in Beta 2 (`1,546` total entries, up from `1,509` in Beta 1):

- **App lifecycle and compat:** `aapm.bootctl.` / `aapm.bootctl_loaded` (`aapm_bootctl_prop`), `aapm.state.`
  (`aapm_state_prop`), `pm.16kb.app_compat.force_enabled` (`pm_16kb_app_compat_prop`),
  `service.adb.shell.force_4k_page_size` (`adbd_shell_4k_prop`), `ota.merge_progress_percent` (`ota_prop`),
  and `ro.sys.pi_creator_bal_delegation_key`.
- **Daemon control:** `ctl.{start,stop,restart}$cpustatsd`, `ctl.{start,stop}$mtpd`,
  `ctl.{start,stop,restart}$profcollectd`, and `ro.boot.cpustatsd.enabled`.
- **Power, memory, and storage:** `power.enable_dynamic_autosuspend`,
  `persist.libprocessgroup.blkio_v2.enabled`, `persist.device_config.suspend_native_boot.`, and
  `ro.virtual_ab.fadvise_dontneed.enabled`.
- **Graphics, Vulkan layers, and GPU profiler:** Eight `graphics.gpu.profiler.support.*` boolean properties
  (`gpu_counters.*`, `gpu_frequency.sysfs`, `gpu_work_period`, `render_stages.*`) and `ro.ggi.first_api_level`
  in Beta 1 are joined in Beta 2 by `32` Vulkan layer properties (`ro.vulkan.layers.platform`,
  `ro.vulkan.layers.platform.{0..9}`, `ro.vulkan.layers.oem`, `ro.vulkan.layers.oem.{0..9}`,
  `ro.vulkan.layers.soc.{0..9}`).
- **Connectivity, camera, USB, kernel config, and SE:** `ro.bluetooth.leaudio.broadcast_sink.offload_supported`,
  `bluetooth.hardware.degraded_performance_mode.enabled`,
  `bluetooth.core.classic.sniff_subrating_max_latency_default`,
  `settings.bluetooth.discovery_relevance_filter.enabled`, `camera.enableFrameworkRotateAndCrop`,
  `ro.camera.cameraserver_lazy`, `persist.usb.host.authorization.enabled`,
  `ro.kernel.config.{arm64.per.process.page.size,ptshare}`, `ro.vendor.build.version.sdk_full`, and
  `ro.vendor.se.omapi.vintf_enabled`.

Android 18 Beta 1 also enables `validate_zygote_sigchld_messages`, `offload_settings_write`, and
`concurrent_settings_cache` (`dp1a`).

## F.4 Native Foundation

Bionic still tops out at `LIBC_37` with no `LIBC_38` symbols in Beta 2. Memory management retains
`CooperativeCleaner` and `memory_budget`, while Beta 2 **removes `pmgd`**, adds `libfileidentity.so` and
`android.os.binder.flags.defer_bc_reply`, and ships `compatibility_matrix.202704.xml`.

### Bionic and Linker

`readelf -V` on `/apex/com.android.runtime/lib64/bionic/libc.so` shows version definitions through `LIBC_V`
and numeric node `LIBC_37` (`sched_setattr`, `sched_getattr`; `LIBC_36` holds `mseal`, `lchmod`,
`pthread_{get,set}affinity_np`, `str2sig`, `sig2str`, `qsort_r`; `secure_getenv@@LIBC` is present). No
`LIBC_38` symbol version exists yet. The dynamic linker wires ZAPTS page-table sharing via
`LD_PTSHARE=${ro.zapts.ptshare:-0}` in `init.zygote{32,64}.rc` and supports per-process 4 KB emulation
(`bionic_linker_16kb_app_compat_prop`), while Beta 2 adds `com.android.linkerconfig.flags.omit_sanitizer_paths`
(enabled).

### Memory Management

- **Net-new `CooperativeCleaner`:** `services.jar` adds `com.google.android.cooperativecleaner.*`
  (`CooperativeCleaner`, `CleanableReference`, `Registration`), absent from `android-17.0.0_r2`.
- **Memory budget and Guardian (`pmgd` removed in Beta 2):** The `memory_budget` service exposes
  `IMemoryBudgetService`, `MemoryBudgetManager`, `OverBudgetEvent` (`memory_budget_over_budget_event`),
  `MemoryBudgetInfo` (`FEATURE_{AUTOMOTIVE,LEANBACK,PC,WATCH,XR}`), `MemoryBudgetService`, and
  `SystemMemoryBudgetManager` (`android.app.memory_budgets_enabled` and `memory_limiter_sets_memory_budget`
  enabled). Beta 1's `/system/bin/pmgd`, `pmgd.rc`, `libpmgd_{flags_rust,statslog}.dylib.so`, and
  `android.memory.guardian.flags.*` are completely removed in Beta 2. `dumpsys memory_budget` returned 0 bytes
  to `uid=2000`.
- **ZRAM writeback, `mmd`, and `fadvise`:** `com.android.server.am` enables `cancel_zram_writeback_on_unfreeze`,
  `stop_ongoing_zram_writeback_on_unfreeze`, and `prefetch_and_pause_writeback_on_app_start`, while Beta 2
  adds `android.os.IMmdProcessPrefetchCallback` (`mmd` process-prefetch callback in `services.jar`).
  `com.android.libcore.fadvise` is enabled (`dp2a`).
- **`pmgd` historical SELinux types:** `plat_sepolicy.cil` retains `ashmem_toggle_device`
  (`/dev/ashmem_{ignore_unset_prot_exec,ignore_unset_prot_read,unpinning_enable}`) and per-domain
  `*_userfaultfd`, `*_wrapfd`, and `*_block_io_uring` types even after `pmgd` binary removal in Beta 2.

### Binder IPC

- **Flags and stats consumer:** `android.os.binder.flags` adds and enables `defer_bc_reply` and
  `binder_stats_v3` alongside `native_binder_rust_array_queue` and `invalidate_permission_cache_fix`.
  `binder_stats_consumer` (`IBinderStatsConsumerService`, `BinderStatsConsumerService`) is active in
  `services.jar` and registered in `service list`. `android.os.profiling.beta` adds
  `redacted_binder_transactions` (disabled), and `AnomalyDetector` includes binder-spam detection
  (`BinderStatsConsumer` plus `ProfilingService`).
- **Service inventory and contexts:** `service list` reports `336` live services in Beta 2 (up from `335` in
  Beta 1). `plat_service_contexts` (`577` entries, up from `576` in Beta 1) adds `media.presentation_timeline`
  (`media_presentation_timeline_service`) on top of Beta 1's additions
  (`android.hardware.wireless_power.IWirelessPower/default`, `gesture_intent`, `login`, `mtpd`, `multi_device`,
  `multi_device_context`, `scam_detection`, `ui_tree`, `wifi_mainline_hostapd`) and removes conditional
  `is_flag_enabled(...)` entries and `android.system.microfuchsiad`. `plat_sepolicy.cil` also adds
  `gpuservice_tmpfs` and `servicemanager_tmpfs`.

### HAL and VINTF Compatibility Matrix

- **Net-new Wireless Power & Media Presentation AIDL HALs:** `android.hardware.wireless_power.IWirelessPower`
  (`IWirelessPowerCallback`) and Beta 2's `android.hardware.media.presentation` (`IPresentation`,
  `PresentationAnchorParcel`, `android.hardware.media.presentation-V1-ndk.so`) join `compatibility_matrix.202704.xml`.
- **`202604` vs. `202704` compatibility matrices:** Beta 2 ships `/system/etc/vintf/compatibility_matrix.202704.xml`
  (`version="9.0"`, `level="202704"`, targeting `<kernel version="7.3.0" level="202704"/>`, `91` HALs) alongside
  `202604` (`90` HALs, `<kernel version="6.18.0" level="202604"/>`). Compared against `202604`, `202704` adds
  `media.presentation`, `npu.compilation`, `npu.execution`, and `wireless_power`, removes
  `automotive.evs`, `identity`, and `neuralnetworks`, and bumps 38 HAL version ranges (`audio.core@1-5`,
  `audio.effect@1-5`, `bluetooth@2`, `camera.provider@1-5`, `composer3@4-6`, `drm@1-3`, `gnss@2-8`, `light@2-4`,
  `media.c2@1-3`, `nfc@1-3`, `power.stats@3`, `radio.*@3-6`, `keymint@1-4`, `usb@4`, `wifi@2-5`).
- **Unfrozen manifests and emulator HAL shifts:** Software Codec2 (`manifest_media_c2_software_unfrozen.xml`,
  AIDL `v3`) and Clearkey DRM (`android.hardware.drm-service.clearkey-unfrozen.xml`, AIDL `v3`) adopt
  `-unfrozen.xml` manifests. On the Beta 2 emulator, Lights switches from Rust `lights-service.example` (V4) to
  `android.hardware.lights-service.goldfish` (`android.hardware.light-V2-ndk.so`), and legacy `gatekeeper@1.0.so`
  / `gatekeeper-V1-ndk.so` / `android.service.gatekeeper-cpp.so` client libraries are removed (`ISharedSecret/gatekeeper`
  remains active). Legacy HIDL services remain for `audio@7.1`, `audio.effect@7.0`, `hidl.allocator@1.0`,
  `hidl.manager@1.2`, and `hidl.token@1.0`.

### NDK Surfaces

No `LIBC_38` symbol version exists in `libc.so`, leaving `LIBC_37` (`LIBC_V`) as the highest native libc ABI
node. Native NDK-adjacent Rust surfaces expand through `com.android.npumanager` (`ANpuBuffer` and
`INpuAllocator` NDK bindings), `libnative_activity_thread*.dylib.so`, Beta 2's
`/system/lib64/libbssl_sys.dylib.so`, and `/system/lib64/libandroid_os_permissions_aidl.dylib.so` alongside
`libzygote_species_android_native.so` (`zygote_next`). Beta 2 also removes
`/system/lib64/libprotobuf-cpp-full-7.36.2.so` (`3.5 MiB`) and `/system/lib64/storaged_aidl_interface-cpp.so`.

## F.5 Native Services and Media

`cameraserver` enables lazy on-demand startup (`ro.camera.cameraserver_lazy`), and Rust daemons add
`usbauth_bootservice` alongside `mtpd` and `aoad`, while Beta 2 removes `pmgd`. `services.jar` refactors
audio routing and volume management into three dedicated packages. `framework-graphics.jar` stays in
`/system/framework/` rather than a mounted `com.android.graphics` APEX. In Beta 2, graphics adds
`/system/lib64/vulkan/libVkLayer_android_wsi.so` (`VK_LAYER_ANDROID_wsi`) and Rust OOPR libraries
(`liboopr_client.so` / `liboopr_server.so`), while media adds `media.presentation_timeline`.

### Native Services

`com.android.internal.camera.flags.lazy_cameraserver` is enabled (`dp1a`) alongside `ro.camera.cameraserver_lazy`
in `plat_property_contexts`. Active `.rc` and SELinux daemons include `cpustatsd`
(`libcpustatsd_lib.dylib.so`), `aisealhostservice`, `aoad`, `hidservice` (`enable_hidservice_abort_if_revoked`,
`enable_hidservice_graceful_shutdown`), and Beta 2's Rust `usbauth_bootservice` (`usbauth_bootservice.rc`),
while Beta 1's `pmgd` (`/system/bin/pmgd`, `pmgd.rc`, `libpmgd_flags_rust.dylib.so`) is removed in Beta 2.
`mtpd` (`libmtpd_rs.dylib.so`), `casefolding_remover`, and `aapmctrl` remain present, and `/system/lib64/libfileidentity.so`
provides shared file and APEX digest identity helpers (`android::fileidentity`).

### Graphics and Render Pipeline

- **No `com.android.graphics` APEX:** Unlike `android-17.0.0_r2`'s Mainline packaging split, this build places
  `framework-graphics.jar` (`ColorMatrix`) on `/system/framework/` and mounts no `com.android.graphics` APEX.
- **Beta 2 Vulkan Platform WSI Layer (`VK_LAYER_ANDROID_wsi`):** `/system/lib64/vulkan/libVkLayer_android_wsi.so`
  is enabled globally in `build.prop` (`ro.vulkan.layers.platform.0=libVkLayer_android_wsi.so:VK_LAYER_ANDROID_wsi:10`),
  backed by `32` `ro.vulkan.layers.{platform,oem,soc}.*` properties. `com.android.graphics.libvulkan.flags`
  enables `ext_private_data_swapchain`, `khr_swapchain_maintenance1`, and `present_id2_khr` (`RO`), while
  `ext_multisampled_render_to_swapchain` remains disabled (`RW`).
- **GPU profiler, BootAnimation, and SurfaceFlinger flags:** `plat_property_contexts` adds eight
  `graphics.gpu.profiler.support.*` properties and `ro.ggi.first_api_level`.
  `com.android.graphics.bootanimation.flags` enables `boot_animation_2026`, `boot_animation_unify`, and
  `multithreaded_image_load`. `com.android.graphics.surfaceflinger.flags` enables `14` `dp1a`/`dp20`/`dp2a`
  flags (`41` total: `38` enabled, `3` disabled), including `renderengine_vulkan_protected_buffer_caching`,
  `game_mode_frame_rate_wm_bridge`, `fix_blur_regions_caching`, `bugfix_vrr_resync_ignore_present_fences`, and
  `blur_outline_regions`.
- **HWUI, libgui, and OOPR / Graphite status in Beta 2:** `com.android.graphics.hwui.flags` enables
  `enable_rust_png`, `force_dark_grayscale_lightness`, `zygote_preload_sksl_modules`, and
  `textureview_scale_modes`. `com.android.graphics.libgui.flags` enables
  `surface_queue_buffer_preserve_metadata`, `transaction_completed_listener_higher_priority`, and
  `bbq_support_scaling_modes`, while Beta 2 adds disabled
  `com.android.graphics.egl.flags.enable_updatable_drivers_for_native_shell_proc` and
  `com.android.graphics.libui.flags.preload_gralloc5_mapper`. Beta 2 removes the old Beta 1
  `out_of_process_rendering` / `enable_hwui_skia_graphite` `aconfig_flags.pb` entries and ships Rust OOPR
  libraries: `/system/lib64/liboopr_client.so`, `/system/lib64/liboopr_server.so`, and
  `/system/lib64/liboopr_sys.dylib.so`.
  `/system/bin/surfaceflinger` directly links `liboopr_server.so`
  (`oopr::server::manager::TaskBatch::process_tasks`, `Scene::flush_gpu`, `prepare_offscreen_layers`,
  `RE_RenderTarget_oopr_{glyph_atlas,layer,scratch}`, `submit_export_fence`), while `libhwui.so` resolves
  `liboopr_client` dynamically (`ResolveOoprSymbol`, `nEnableOopr`, `nIsOoprEnabled`,
  `AllocateOoprHardwareAhb`, `oopr_Animated*Drawable_*`). On the Beta 2 emulator,
  `ro.surface_flinger.renderengine_graphite_vulkan` stays `false`, and `dumpsys SurfaceFlinger` runs
  `RE Vulkan (Ganesh)`.

    Underneath, `libgui.so` carries `android::gui::OoprFrameInfo`, `Transaction::setOoprFrame()`,
    `Transaction::addOoprTransaction()`, and `OoprTransaction::HardwareBitmapBinding`, while
    `android.widget.Magnifier` includes `isValidOoprWindowSurfaceControl()`. Beta 2 replaces Beta 1's C++
    `OoprQueue`, `OoprClientCache`, and `OOPR_endRecording` implementation with the Rust
    `liboopr_client.so` / `liboopr_server.so` stack.

### Animation System

`android.view.flags` adds disabled `value_animator_trace_name_api` (`dp20`) and `animation_leak_detection`.
`com.android.systemui` enables `animation_library_window_offset_fix`,
`seamless_dialog_bounds_animation_update`, `bouncer_ime_transition_sync`, and
`unfold_light_reveal_skip_black_start`, while `com.android.window.flags` enables `task_restoration_animation`,
`animate_non_top_rotation_change`, and `fixed_rotation_on_pip_expand`.

### Audio System

- **Server audio refactor:** `services.jar` introduces three net-new packages absent from `android-17.0.0_r2`:
  `com.android.server.audio.routing` (12 classes), `com.android.server.audio.routing.config` (15 classes), and
  `com.android.server.audio.volume` (30 classes), plus Beta 2's
  `com.android.server.audio.PlaybackChangeDispatcher`.
- **Flags and HAL:** `android.media.audio.hac_support_api`,
  `com.android.media.audio.audio_service_routing_cache_shared_memory`, and
  `com.android.media.audioserver.mic_mute_enforcement` sit behind `dp20` (disabled).
  `com.android.media.mediasession.flags` enables `scale_queue_item_bitmap` and
  `enable_media_key_listener_fifo_queue`. Vendor audio on the emulator stays on HIDL
  `android.hardware.audio@7.1` and `effect@7.0`, while `compatibility_matrix.202604.xml` expects AIDL
  `audio.core@1-4` / `audio.effect@1-4` and `202704.xml` advances both to `1-5`.

### Media and Camera

- **Media Presentation Timeline service (Beta 2):** `/system/bin/mediaserver` links
  `/system/lib64/libmediapresentationservice.so` and registers `media.presentation_timeline`
  (`android.media.IPresentationTimelineService`, `media_presentation_timeline_service`) alongside
  `mediapresentation_aidl_interface-ndk.so` and `android.hardware.media.presentation-V1-ndk.so`
  (`IPresentation`, `PresentationAnchorParcel`, `SurfaceClaimRegistry::SurfaceBridge`).
  `compatibility_matrix.202704.xml` declares `android.hardware.media.presentation` as a non-optional HAL.
- **Codecs, player dispatch, and extractor:** `android.media.swcodec.flags` enables `hevc_422` and
  `reuse_linear_mapping` (`mainline_2027_01`), while Beta 2 adds disabled `iamf_software_encoder` and
  `thumbnail_mode` and removes `mp3_inproc_software_decoder`. `manifest_media_c2_software_unfrozen.xml` exposes
  `android.hardware.media.c2` AIDL v3 via `com.android.media.swcodec` (replacing
  `manifest_media_c2_software.xml`). On the Beta 2 emulator,
  `/vendor/etc/seccomp_policy/codec2.vendor.ext.policy` permits `socket`, `connect`, and `fcntl` for
  `libqemupipe.ranchu`'s `"media"` host pipe over `vsock`. `framework.jar` adds Beta 2's
  `android.media.PlayerEventDispatcher`, `android.media.codec` enables `native_capabilites` and
  `reclaim_resources_on_process_frozen`, and `com.android.media.extractor.flags` adds three disabled flags.
- **Camera service and providers:** `cameraservice.service` VINTF exposes AIDL `@v3` plus legacy HIDL `@2.2`.
  `com.android.internal.camera.flags.lazy_cameraserver` is enabled (`ro.camera.cameraserver_lazy`),
  `camera.enableFrameworkRotateAndCrop` enters `plat_property_contexts`, and
  `android.hardware.camera.provider.ICameraProvider/internal/1` (`ranchu` `@v3`) joins `/internal/0` (`@v4`).

### Sensors

The vendor VINTF manifest exposes `android.hardware.sensors@v3` (`ISensors/default` multihal).
`android.os.multisensory.integrate_missing_ui_sounds` is enabled (`dp1a`), backing the live
`multisensory_manager` service, and Beta 2 flips `android.chre.flags.socket_server_handle_chre_disconnect`
from `DISABLED` to `ENABLED`. Beta 2 also adds `android.hardware.contexthub.{DataFlowLifecycle,DataFlowWaiter}`,
`android.os.multisensory.IMultisensoryRealtimeSessionStateCallback`, and streaming haptics classes in
`services.jar` (`com.android.server.vibrator.{HapticOutputStream,StreamSessionQuota,VibrationEffectSlicer}`,
plus `VibratorStateTracker`).

## F.6 Runtime

ART bumps both its OAT header and boot image versions again in Beta 2 (and restores
`java.lang.invoke.SwitchPoint`) while retaining `vdex027` and DEX `041`. Berberis remains configured for
ARM-on-x86_64 emulation via `libndk_translation.so`.

### ART Runtime

- **Binary format versions:** `boot-framework.oat` advances from `281` (17r2) to `292` (Beta 1) to
  **`oat\n294`** (Beta 2), and `boot-framework.art` advances from `120` to `127` to **`art\n128`** (Beta 2).
  `boot-framework.vdex` remains `vdex027`. For DEX formats, `/system/framework/{framework,services}.jar` (`43`
  of `44` platform/`system_ext` JARs, except `android.hidl.manager-V1.0-java.jar` at `dex\n039`) remain
  `dex\n041`, while across `71` APEX `javalib/*.jar` files, `49` use `dex\n039` (including `core-oj.jar`,
  `core-libart.jar`, `framework-adservices.jar`, `framework-appsearch.jar`, `service-profiling.jar`) and `22`
  use `dex\n041` (including `framework-bluetooth.jar`, `framework-nfc.jar`, `framework-npumanager.jar`,
  `framework-anomaly-detector.jar`, `core-icu4j.jar`). Beta 2 also restores the missing
  `java.lang.invoke.SwitchPoint` runtime class reported in Beta 1. `/apex/com.android.art/bin/dex2oat64`
  could not be pulled by live `uid=2000`.
- **Runtime properties:** `getprop` confirms `ro.dalvik.vm.enable_uffd_gc=true`,
  `ro.dalvik.vm.force_cmc_stw_compaction=true`, `dalvik.vm.useartservice=true`,
  `dalvik.vm.enable_pr_dexopt=true`, and `dalvik.vm.usap_pool_enabled=false`.
- **ART flags (`com.android.art.flags` and `com.android.art.rw.flags`):** Enabled `dp2a` / `mainline_2027_01`
  flags include `value_classes_synchronization`, `enforce_permitted_subclasses_checks`,
  `executable_method_file_offsets_deprecation`, `eliminate_perfetto_hprof_listener_thread`,
  `madvise_odex_using_profile`, `madvise_type_lookup_table`, `optional_app_image_support`,
  `skip_background_runtime_app_image`, and `trim_arena_pool_after_startup`. In Beta 2,
  `com.google.android.art.apex` adds disabled `vararg_boxing`, `time_based_gc_skip_frozen_time`, and
  `com.android.libcore.openjdk_25_process_apis` while removing `hiddenapi_platform_enforcement`,
  `jfield_id_change`, and `reduce_immune_space_zram_reads`.

### Native Bridge and Berberis

`getprop` confirms `ro.dalvik.vm.native.bridge=libndk_translation.so`, `ro.dalvik.vm.isa.arm=x86`, and
`ro.dalvik.vm.isa.arm64=x86_64`. `init/system_init/berberis_arm_or_arm64.rc` is present with no running
Berberis services on `emu64xa16k`, and no Berberis architectural delta was observed.

## F.7 Framework Core

`system_server` gains `ProcessLifecycleInfo` (`com.android.server.am.pli.*`), `IActivityManagerStructured`,
and `IWindowManagerNative`, alongside active system services from `android-17.0.0_r2` scaffolds. Windowing,
input, display, and view layers expand through 37 new `com.android.window.flags` entries and `ui_tree` /
`gesture_intent` service contexts. In `SystemUIGoogle.apk`, WindowManager Shell (`com.android.wm.shell.*`)
adds PiP 2 docking, Console Mode, promoted tree-based split-screen, desk reactivation animations,
per-feature `.dagger` modularization, and Beta 2's four split WMShell ProtoLog viewer configs.

### `system_server`

- **Net-new packages and services:** `services.jar` adds `com.android.server.am.pli` (`ProcessLifecycleInfo`,
  `ProcessLifecycleInfoController`, `ProcessLifecycleInfoMap`, `ProcessLifecycleInfoNameIndex`),
  `com.android.server.am.intents`, Beta 2's `com.android.server.am.PreRebootAppStateLedger`,
  `ProfilingTriggerHelper`, `com.android.server.appprediction.builtin.BuiltInAppPredictionService`,
  `com.google.android.cooperativecleaner.*`, and `IActivityManagerStructured` (`activity_structured`).
- **Enabled `com.android.server.am` flags:** `26` `dp1a`/`dp20`/`dp2a` flags are enabled (`57` total: `41`
  enabled, `16` disabled), including `fine_grained_process_lifecycle_info`,
  `pli_binding_roles_and_ui_facts`, `finish_booting_outside_global_lock`,
  `start_service_uri_grants_outside_lock`, `post_ota_boot_completed_deferral`, `reorder_sched_group`,
  `validate_zygote_sigchld_messages`, and `enable_long_method_tracing_on_anr_timer`.
- **Active services from `android-17.0.0_r2` scaffolds:** `memory_budget`, `app_lock`, `app_interaction`,
  `pcc_sandbox`, `theme`, `contextual_mode`, `task_continuity`, `binder_stats_consumer`, `file`,
  `safety_evaluator_manager`, `uprobestats_bridge`, `anomaly_detector`, `allowlist`, and `content_restriction`
  are active.
- **TV removals and Looper:** `android.server` enables
  `remove_{ad_services,game,text_services}_manager_service_from_tv`. `dumpsys telecom` confirms `MessageQueue`
  uses the `DeliQueue` implementation.

### Intent System

`services.jar` adds the 4-class `com.android.server.am.intents` package (`ActivityLaunchOptions`,
`PendingIntentActivityStarter`, `PendingIntentController`, `PendingIntentRecord`). `com.android.intentresolver`
enables four `dp1a` flags (`avoid_content_preview_type`, `badge_text_view_pin_support`,
`desktop_ui_on_desktop_devices`, `pinning_ui_improvements`), and `com.android.server.accessibility` enables
`verify_a11y_service_intent_filter_on_init`.

### Activity and Window Management

- **Window flags (`com.android.window.flags`):** Beta 2 carries `207` total flags (`175` enabled, `32`
  disabled), including `61` enabled and `32` disabled flags across `dp1a`/`dp20`/`dp2a`. Key enabled flags
  include `task_restoration_animation`, `always_create_root_task_for_dream`,
  `activity_start_from_recents_interceptor_speedbumps`, `camera_compat_connected_display_treatment_reenable`,
  `app_compat_refactoring_use_activity_leash_for_letterboxing`, `enable_per_container_visibility_barrier`,
  `remembered_bounds_twa_visible_task_bugfix`, `persist_task_snapshot_using_jpeg`, and
  `log_snapshot_cache_exceeds_watermark`, while `enable_bal_display_scope_tokens` and
  `enable_desktop_stale_task_pruning` remain disabled. `services.jar` also adds Beta 2's
  `com.android.server.wm.{ConsoleModeSettingsObserver,ImeHidingScreenshotController}`.
- **WM Shell and BAL:** `com.android.wm.shell` carries `31` total flags (`30` enabled, `1` disabled),
  including six net-new read-only flags (`centralize_bubble_bar_translation_y`,
  `fix_bubble_stuck_in_dismiss`, `fix_split_task_reparent_to_bubble`,
  `fix_task_view_merge_redirect_transition`, `fix_task_view_surface_lifecycle_race`,
  `hide_bubble_root_task_on_exit`). It also enables `14` `dp1a` flags such as `enable_bubble_from_recents`,
  while `plat_property_contexts` adds `ro.sys.pi_creator_bal_delegation_key`. On `system_ext`, Beta 2 adds
  `/system_ext/etc/classpaths/systemserverclasspath.pb` (`0`-byte placeholder) and splits WMShell ProtoLog
  viewer configs into `/system_ext/etc/wmshell.{draganddrop,fullscreen,sysui,windowdecor}.protolog.pb`.
- **WM Shell (`SystemUIGoogle.apk`, `com.android.wm.shell.*`) subsystems and refactors:** `SystemUIGoogle.apk`
  ships `143` `com.android.wm.shell.*` packages (`1,152` top-level classes in Beta 2, up from `138` packages
  and `1,111` classes in Beta 1). Net-new `com.android.wm.shell.pip2.dock` (`12` classes) adds PiP 2 docking
  (`PipDockController`, `PipDockBottomStageController`, `PipDockDragHandler`, `PipDockIndicatorController`,
  `PipDockTransitionHandler`, `DockedAreaPolicy`). `pip2.phone` splits menu actions into
  `PipAppActionsSupplier`, `PipMediaActionsSupplier`, and `PipMenuActionsResolver`, while
  `ConsoleModeController` and Beta 2's `ConsoleModeInputDeviceAssociator` (`consolemode`) manage display-
  and user-aware game-launcher sessions. `com.android.wm.shell.splitscreen.splitmode` (`13` classes) promotes
  `SplitHierarchyManager`, `DefaultSplitTreeGenerator`, and `SplitDividerController` alongside net-new
  `SplitDividerDragController`, `SplitDividerPresenterImpl`, and `SplitscreenReconnectHandler`. Desktop mode
  adds `ReactivationTransitionHandler`, `ReactivateTaskAnimator` (`task_restoration_animation`),
  `DesktopStaleTaskPruner` (`enable_desktop_stale_task_pruning`), `ResizeLockController`,
  `DisplayConnectSettledLauncher`, home-screen peek monitors (`DesktopHomeScreenPeekViewTouchMonitor`,
  `PeekTouchableRegionCalculator`), and Beta 2's `VeilLessResizeAnimationHelper`, `DesktopFullscreenSupport`,
  `DesktopFullscreenReconnectSupport`, `DesktopPinnedLayerTaskTransfer`, `DesktopPinnedLayerWindowDragSupport`,
  `DesktopFreeformTransitionObserver`, `DesktopTilingHostImpl`, and `DisplayDisconnectTransitionHandlerV1`
  (`com.android.wm.shell.displaydisconnect`).

    Window decorations and App-to-Web add `WindowDecorUserResourceLoader`, `DualWindowingButton`,
    `SingleWindowingButton`, `FullscreenHeaderDimensions`, `TaskPositionerDecoration`,
    `OpenByDefaultDialogFactory`, and `com.android.wm.shell.shared.dialog` (`DialogAnimationController`,
    `DialogContainerSupplier`). Bubbles adds `BubbleLayerController`, `BubbleNotificationData`, and
    `DragToBubbleControllerImpl`, while `com.android.wm.shell.hierarchy.debug` adds `TaskDebugOverlay` and
    `TaskDebugOverlayController`. Additional additions include `PinnedLayerControllerApi`, `AppZoomOutHost`,
    `PackageUpdateControllerImpl`, `ActivityEmbeddingControllerImpl`, and `recents.DisplayFinishOptions`. Core
    shell bindings introduce `*Api` and registry types (`RootTaskDisplayAreaOrganizerApi`,
    `ShellTaskOrganizerApi`, `ShellCommandRegistry`, `DesktopUserRepositoriesApi`,
    `shared.MultitaskingFlagMask`). Dependency wiring splits into `18` `.dagger` packages (adding
    `draganddrop.dagger`, `fullscreen.dagger`, `onehanded.dagger`, and `performance.dagger` in Beta 2 alongside
    `appzoomout`, `compatui`, `desktopmode`, `displayareahelper`, `freeform`, `pinnedlayer`, `scrolltotop`,
    `windowdecor`, and `dagger.packageupdate`).

### Window System

- **New window and context surfaces:** `framework.jar` exposes `IWindowManagerNative`
  (`android.view.IWindowManagerNative`, `registerFocusListener`/`unregisterFocusListener`), mapped to
  `window_native` in `plat_service_contexts`, and includes `android.view.input.*`
  (`InputEventCompatHandler`, `LetterboxScrollProcessor`, `StylusButtonCompatibility`) alongside
  `android.view.InputEventCompatProcessor`. `plat_service_contexts` adds net-new `ui_tree`
  (`u:object_r:ui_tree_service:s0`) and `gesture_intent` (`u:object_r:gesture_intent_service:s0`).
- **Focus, insets, IME, and input flags:** `com.android.window.flags` enables
  `delegate_embedded_window_focus_to_host`, `drop_stale_pointer_down_outside_focus`,
  `remote_insets_controller_system_bars_fix`, `wct_provided_insets_source_visibility`,
  `clamp_tooltip_to_display_bounds`, and `enable_autonomous_focus_reset_on_display_disconnect`.
  `android.view.inputmethod` enables 12 flags (`ime_authorized_clip_access`,
  `display_ime_controller_no_hide_for_bubbles_when_locked`,
  `display_ime_controller_pause_animations_when_transitions_are_running`), and `com.android.input.flags`
  enables `enable_absolute_mouse_scroll` and `enable_resampling_in_surface_control_input_receiver`.

### Display System

`com.android.server.display.feature.flags` enables `extend_thermal_work_durations` and
`temporary_brightness_timeout` (`dp1a`), adds disabled `hdr_sdr_ratio_reason_api`,
`ignore_disabled_displays_in_group_allocator`, and `ignore_rbc_strength_when_inactive` (`dp20`), and
`services.jar` adds Beta 2's `com.android.server.display.DisplayProjectionCalculator`.
`android.service.dreams` enables `blackout_secondary_displays_while_dreaming` (`dp1a`). On the Beta 2
emulator, `dumpsys display` reports `1344x2992` at `60.0 Hz` (`[60, 30, 20]`, `normal=60.0 / high=90.0`
frame-rate categories), density `480`, `QEMU Monitor`, `brightnessDefault 0.3976`, and
`hdrSdrRatioReason NONE`.

### View System

`android.view.flags` enables `prevent_locally_managed_window_config_leak` and `skip_drawing_cache_for_layers`
(`dp1a`), while `physical_scrolling`, `physical_scrolling_feature`, `scroll_to_top`, and
`enable_view_implicit_clickability_reset` sit behind `dp20` (disabled). `com.android.text.flags` enables
`default_font_customization` (`dp1a`) and adds `add_supplemental_font` (`dp20`, disabled), while Beta 2 adds
`android.view.jank.JankTracker` and `android.graphics.fonts.SystemFontNameMatcher` in `framework.jar`.

## F.8 Framework Services

Framework services show two major packaging shifts: `com.android.webapp` mounts as an active APEX, whereas
`com.android.files` stays unmounted with `framework-files-platform.jar` on the system classpath adding
`FileOperationProcessorService`. Power management activates `wattson_telemetry` alongside `power@v7`.

### Package Manager and `WebApp` APEX

- **Mounted `com.android.webapp@380299999` APEX:** Ships `framework-webapp.jar` (`WebAppManager`,
  `WebAppInstallRequest`, `WebAppQueryRequest`, `IWebAppService`), `WebAppServiceGoogle.apk`
  (`com.google.android.webapp.service`), and `/apex/com.android.webapp/bin/aapt2`.
  `com.android.webapp.flags.enable_web_app_service_by_default` is enabled (`mainline_2027_01`).
- **Package Manager flags, permissions, and server helpers:** `android.content.pm` enables
  `offload_settings_write`, `optimize_registered_services_cache_rescan`,
  `apps_filter_serialize_component_visibility_recompute`, and
  `enable_pending_restore_shortcut_sync_suppression` (`dp1a`), alongside `libapkcache.so`
  (`apk_cache_data_file` `/data/resource-cache/apkcache`). In `services.jar`, Beta 2 adds
  `com.android.server.pm.{PackageIconResizer,PackageSnapshotProvider,PackageSnapshotQueries}`. `pm list
  permissions -f` reports `1,525` permissions in Beta 2 (`+5` net over Beta 1's `1,520`, which included `419`
  not present in `android-17.0.0_r2` core or module XML manifests), and `privapp-permissions-platform.xml`
  adds `READ_DEVICE_POLICY_MODES_SYNC` and `READ_DEVICE_POLICY_UNIVERSAL_CLIPBOARD`.

### Content Providers

`dp1a` enables `com.android.server.flags.coalesce_content_observer_notifs`,
`android.app.clean_up_spurious_provider_connections`,
`com.android.providers.contacts.flags.{notify_call_log_backup_directly,optimize_cursor_existence_checks,optimize_low_ram_database_ops}`,
`com.android.providers.calendar.flags.calendar_job_service_robust_cancellation`, and
`com.android.providers.telephony.flags.enable_wal_for_mms_sms_db`. In `framework.jar`, Beta 2 adds
`android.database.sqlite.{SQLiteQueryBuilder2,SQLTrustedString,SQLTrustedStringAppender}`.

### Notifications

`android.app` enables `enable_highlights_lights` and `invalid_channel_vibration_effect_type` (`dp1a`).
`com.android.systemui` enables `notification_mark_hun_seen`, `notification_row_hardware_uri_decoding`, and
`heads_up_notification_accessibility_hide` (`dp1a`), while `notif_focusable_with_qs_open` stays disabled
(`dp20`). `dumpsys notification` operates normally.

### Power Management and Wattson Attribution

- **Wattson telemetry:** New package `com.android.server.power.stats.attribution.flags` enables
  `wattson_telemetry` (and adds disabled `wattson_telemetry_kernel_threads_and_apps`), paired with
  `android.bpfprogs.flags.wattson_on_device`, `cpustatsd.rc`, and Beta 2's
  `com.android.server.power.stats.attribution.WattsonBpfLut`.
- **Properties, flags, and HALs:** `plat_property_contexts` adds `power.enable_dynamic_autosuspend`.
  `com.android.server.power.feature.flags.{fix_cached_uid_wakelock_attribution,sleep_adjacent_power_groups_on_nap}`,
  `com.android.server.power.optimization.{battery_history_fragment_async_write,battery_stats_bluetooth_scan_timer_fix}`,
  `android.os.battery_state_change_listener`, and `com.android.server.flags.powerstats_hal_crash_mitigation`
  are enabled, while Beta 2 adds `com.android.server.power.UidChangesBatchProxy` and
  `android.service.battery.{WirelessPowerInfoProto,WirelessQiSpecInfoProto,WirelessTransmitterInfoProto}`.
  `com.android.hardware.power` APEX mounts `android.hardware.power@v7` (`IPower/default`) and `power.stats@v2`
  (`IPowerStats/default`).

### Background Tasks

`com.android.server.job` enables five `dp1a` flags (`appscheduling_io_thread_long_watchdog_timeout`,
`prioritize_active_restrictions_over_soft_constraints`, `remove_proto_dumpsys`,
`use_shared_appscheduling_io_thread`, `wear_charging_batch_delay`), and `services.jar` adds Beta 2's
`com.android.server.job.ProcessConcurrencyTracker`. `android.app.usage` enables
`use_blob_for_large_usage_event_list`, `optimize_pending_events_write`,
`use_carrier_privileges_callback_for_app_standby`, and `ignore_non_existent_package_in_set_standby`.

### Multi-User and `LoginManager`

`plat_file_contexts` adds `/data/singleton_ce` and `/data/singleton_de` (`system_userdir_file`).
`android.multiuser` enables `consolidate_cross_user_permission_checks`, `fix_hsu_own_package_not_found_crash`,
and `reject_non_profile_parent` (`dp1a`), and adds disabled `dp20` flags `kiosk_user`,
`block_guest_exit_during_call`, `login_screen_allowlist_activities_permission`, and
`remove_can_add_private_profile`. `framework.jar` includes `LoginManager` (`android.os.login.ILoginManager`,
service context `login`).

### Account and Sync

`com.android.server.flags.enable_accounts_db_authtoken_index` (`dp1a`) and
`com.android.appsearch.flags.enable_account_property_incompatibility_check` are enabled.

### Location

`framework-location.jar` (555 classes) exposes `GnssAssistance`, `GnssAdvancedAidingCapabilities`,
`SatellitePvt`, and `PopulationDensityProviderBase`. `android.location.flags` enables
`async_emergency_sms_mode`, `enforce_location_proxy_service_permissions`, and
`prevent_extra_location_controller_sandbox_escape` (`dp1a`), and adds `enable_public_satellite_pvt_api`
(`dp20`, disabled). Vendor GNSS exposes `android.hardware.gnss@v2` (`IGnss/default`).

### Storage and Files Architecture

- **Unmounted `Files` APEX:** `com.android.files` is not mounted as an APEX;
  `/system/framework/framework-files-platform.jar` (70 classes) sits on the platform classpath and backs the
  `file` service (`IFileService`, `FileManager`). It adds net-new
  `android.os.storage.processor.{FileOperationProcessorService,IFileOperationProcessor,IFileOperationProcessorCallback}`,
  `sources/{AppDataFileSource,ContentUriSource}`, and `targets/{HomeScreenTarget,PccTarget}`.
- **Casefolding and Photo Picker:** `casefolding_remover` (`casefolding_remover.rc`,
  `casefolding_override_prop`, `casefolding_status_prop`) is present. `com.android.providers.media.flags` adds
  11 new flags, enables `enable_embedded_picker_programmatic_navigation{_apis}` (`mainline_2027_01`), flips
  `enable_directory_search` and `media_provider_create_request_bal_fix` to enabled in Beta 2, and removes
  `enable_parallel_fuse_dir_ops` and `enable_photopicker_location_metadata`.
  `android.app.blob.throw_on_past_lease_expiry` is enabled (`dp1a`). Both `dumpsys file` (0 bytes) and
  `/system/bin/casefolding_remover` were restricted for `uid=2000`.

## F.9 Connectivity

Networking enables post-quantum TLS default named groups (`tls_pqc_default_named_groups`), `quiche 0.24.8`,
L4S automatic mode, and multi-user Private DNS. Telephony mounts `com.android.telephonycore@380299999`,
Bluetooth posts the largest single flag expansion (`+148`), and USB replaces C++ `mtpd` with a Rust
implementation.

### Networking, Post-Quantum TLS, and Wi-Fi

- **New `com.android.net.flags` package (`com.android.tethering` APEX):** 10 of 12 flags are enabled,
  including `basic_background_restrictions_enabled`, `ipsec_transform_state`,
  `net_capability_not_bandwidth_constrained`, `nsd_subtypes_support_enabled`,
  `register_nsd_offload_engine_api`, `request_restricted_wifi`, `set_data_saver_via_cm`,
  `support_is_uid_networking_blocked`, `support_transport_satellite`, and `tethering_with_soft_ap_config`.
- **Conscrypt, Tethering, and QUICHE:** `com.android.org.conscrypt.flags` enables both
  `tls_pqc_default_named_groups` and Beta 2's flipped `tls_pqc_default_signature_algorithms`
  (`mainline_2027_01`). `com.android.tethering.flags` enables `use_quiche_0_24` (`0.24.8` vs. `0.17.1`),
  `l4s_automatic_mode`, `multi_private_dns_config`, `pans_simplification`, and Beta 2's flipped
  `use_new_dns_proxy` (plus adding disabled `tether_clat_bpf_offload` and `clatd_seccomp_kill` alongside
  `com.android.net.thread.flags.epskc_port_enabled`), while `com.android.tethering.readonly.flags.use_libbpf`
  is enabled (`mainline_2026_01`).
- **Wi-Fi and NetPolicy:** `com.android.wifi.flags` adds 31 flags and enables `p2p_wait_up_and_running_state`,
  `softap_wait_up_and_running_state`, and `wifi_direct_binary_psk`. `plat_service_contexts` adds
  `wifi_mainline_hostapd` alongside `/data/misc/wifi/mainline_hostapd` (`mainline_hostapd_data_file`), while
  `com.android.wifi` ships `hostapd_mainline` and `wpa_supplicant_mainline`.
  `com.android.server.net.{low_power_standby_allowlist_firewall_rules,network_policy_caller_tracking,reset_data_warning_on_factory_reset}`
  and `android.net.platform.flags.enable_vpn_eap_identity` are enabled. HALs include `wifi@v4`,
  `wifi.hostapd@v3`, `wifi.supplicant@v5`, and `threadnetwork` (`IThreadChip/chip0` via `ot-rcp`).

### Telephony and `MultiDeviceManager`

- **Mounted `com.android.telephonycore@380299999` APEX:** Packages `framework-telecom.jar`,
  `framework-telephony.jar`, `ons-lib.jar`, `service-telecom.jar`, `TelecomResourcesGoogle`, and
  `TelecomUiGoogle` (with `TelecomShim` in `/system/priv-app` and `service-telephony.jar` in
  `/system/framework`). `dumpsys telecom` confirms `Init Path: On mainline` and
  `TelecomUI package: com.google.android.telecomui`.
- **Multi-device and flags:** `android.telephony.multidevice.MultiDeviceManager` defines
  `MULTI_DEVICE_ROLE_{NONE,PRIMARY,COMPANION}` and `MULTI_DEVICE_SERVICE = "multi_device"`, backed by
  `multi_device`, net-new `multi_device_context` in `plat_service_contexts`, and Beta 2's
  `android.app.multidevice.MultiDeviceContextFrameworkInitializer`.
  `com.android.internal.telephony.flags` adds 15 flags (`39` `dp1a`/`dp20`/`dp2a` enabled; `154` total: `144`
  enabled, `10` disabled, including `cellular_security_safety_center_current_user`,
  `satellite_emergency_disaster_plmn_routing`, `defer_ims_service_teardown_during_emergency_call`, and
  `disable_nr_sa_during_call_setup`). Beta 2 flips seven SMS/MMS security hardening flags to enabled
  (`block_wap_push_from_blocked_numbers`, `deny_bal_for_sms_pending_intents`,
  `message_upgrade_security_hardening`, `rate_limit_dialog_preserve_premium_sms_permission`,
  `vvm_sms_short_code_bypass_requires_privilege`, `clear_backup_agent_caches`,
  `protect_mms_part_type_from_anonymous_callers`). `com.android.internal.telecom.flags` adds 21 flags (`18`
  `mainline_2027_*` enabled across `50` total flags, flipping `async_telecom_ui_enablement`,
  `fix_voip_bal_service_binding`, `media_ringback_tone_overlay`, `notify_call_endpoints_on_call_added`,
  `resolve_composite_route_endpoint`, `resolve_wired_or_earpiece_route_request`, and
  `cleanup_failed_call_and_service_leaks` to enabled in Beta 2), and `android.telecom.flags` enables
  `oem_call_screening_hook` and `phone_account_changed_broadcast` (`dp2a`).
- **Satellite and Radio HALs:** `/system_ext/framework/SatelliteClient.jar` (158 classes) provides wrapper
  APIs, and Ranchu VINTF exposes `radio.{config,data,messaging,modem,network,sim,voice}@v5` plus
  `radio.ims{,.media}@v4`.

### Bluetooth

- **Flag expansion:** `com.android.bluetooth.flags` adds `148` flags (`99` enabled and `34` disabled across
  `dp20`, `dp2a`, `mainline_2027_01`, and `mainline_2027_02` tracepoints; `346` total: `147` enabled, `199`
  disabled). Additions cover LE Audio broadcast (`leaudio_broadcast_pause_during_voice_assistant`,
  `leaudio_state_machine_cig_sync`), Channel Sounding (`channel_sounding_country_based_tx_power`), CSIS
  multi-SIRK, GD/shim main-thread merging (`merge_gd_main_thread`, `skip_shim_main_thread_reschedule`), and
  `swoffload_peripheral_decoding_feature`. Between Beta 1 and Beta 2, `com.google.android.bt.apex` flips `13`
  flags to enabled (including `leaudio_broadcast_sink_offload`, `migrate_btm_scan_to_gd`,
  `block_encryption_during_pairing`, `vcp_track_remote_mute`, `leaudio_bass_validate_remote_database`) and `1`
  to disabled (`fix_classic_acl_conn_discon_race_2`). `com.android.bluetooth.beta.flags` enables
  `avrcp_lazy_initialization` and `storage_batch_datastore_write` (`mainline_2027_01`).
- **Properties, HALs, and ranging:** `plat_property_contexts` adds
  `ro.bluetooth.leaudio.broadcast_sink.offload_supported`,
  `bluetooth.hardware.degraded_performance_mode.enabled`, and Beta 2's
  `bluetooth.core.classic.sniff_subrating_max_latency_default`. HALs expose `bluetooth.audio@v6`,
  `bluetooth.ranging@v2` (`IBluetoothChannelSounding/default`), and `android.hardware.bluetooth@v1`
  (`IBluetoothHci/default`). No `com.android.ranging` APEX is mounted; `ranging` runs as a system service,
  and Beta 2 flips `com.android.ranging.flags.ranging_stack_updates_26_q_4` to enabled while removing
  `com.android.uwb.flags.uci_passthrough_mode`.

### NFC and OMAPI

`com.android.hardware.nfc` serves `android.hardware.nfc@v2` (`INfc/default` over `/dev/nfc_nci`), and
`com.android.nfcservices@380299999` is mounted. `plat_property_contexts` adds
`ro.vendor.se.omapi.vintf_enabled`, while `system/vintf/omapi.xml` bumps `android.se.omapi` from `@v2` to
`@v3` in Beta 2. Beta 2 removes legacy `com.android.nfc_extras` (`com.android.nfc_extras.jar`, odex/vdex, and
`/system/etc/permissions/com.android.nfc_extras.xml`), and `compatibility_matrix.202704.xml` advances
`android.hardware.nfc` to `1-3`. `com.android.nfc.module.nonexported.flags` (`6` flags: `3` enabled including
`dialog_activity_transparent_system_bars`, `no_screen_wakeup_for_screen_on_required_service`, and
`toast_debounce`; `3` disabled including `rust_stack`),
`com.android.nfc.module.flags.nfc_payment_aid_permissions` (flipped enabled in Beta 2), and
`com.android.nfc.module.flags.nfcstack_26q4_updates` (`dp20`, 0 enabled) appear alongside enabled
`com.google.android.settings.flags.owl_enabled`.

### USB and ADB

- **Net-new Rust `mtpd` and `usbauth_bootservice`:** `/system/bin/mtpd`, `/system/lib64/libmtpd_rs.dylib.so`,
  `libandroid_hardware_usb_mtpd.dylib.so`, `mtpd.rc`, `mtpd` in `plat_service_contexts`, and
  `ctl.{start,stop}$mtpd` appear in Beta 1. In Beta 2, Rust `/system/bin/usbauth_bootservice`
  (`usbauthservice_core::{manager,authorization::Authorizer,device_info}`, configured via
  `usbauth_bootservice.rc` on `late-fs` when `[persist.]usb.host.authorization.enabled=1`) sets
  `/sys/module/usbcore/parameters/authorized_default`. `android.hardware.usb.flags` enables `dp1a`/`dp20` MTP
  flags (`enable_mtp_cancel_aio_on_error`, `enable_mtp_database_batching`,
  `enable_mtp_legacy_dev_handle_removal`, `enable_mtp_parameter_leak_fix`,
  `enable_device_and_interface_filter_separation`).
- **`aoad`, `hidservice`, and ADB:** `aoad.rc` and `hidservice.rc` are present,
  `com.android.hardware.input` enables `enable_hidservice_abort_if_revoked` and
  `enable_hidservice_graceful_shutdown`, and Beta 2 adds enabled
  `android.hardware.hid.flags.enable_hid_report_packet_report_id`. `service.adb.shell.force_4k_page_size`
  (`adbd_shell_4k_prop`) is added, `android.hardware.usb@v4` (`IUsb/default`, `usb_hal_version=20`) is active,
  `framework.jar` adds Beta 2's `android.hardware.usb.{UsbAltModeInfo,UsbCableStatus,UsbPortPartnerStatus}`
  (plus `android.service.usb.{UsbAltModeInfoProto,UsbCableStatusProto,UsbPortPartnerStatusProto}`), and
  `com.android.server.usb.flags.enable_rndis_host_not_allowed_notification` is enabled.
  `/system/bin/{mtpd,aoad,hidservice}` and `adbd` were unreadable, and `dumpsys hid_permission` returned 0
  bytes to `uid=2000`.

## F.10 Security

Security introduces `ScamDetectionManager` paired with `PccSandbox`, adds `AssociatedDeviceTrustManager`, and
enables six `AppLock` flags. Credential Manager adds one flag, while DRM and the LFI In-Process Sandbox remain
at the `android-17.0.0_r2` baseline.

### Security, `ScamDetection`, `AppLock`, and `PccSandbox`

- **Net-new `ScamDetection` (`android.app.scamdetection.*`):** Adds `ScamDetectionManager`,
  `IScamDetectionManager`, `ScamDetectionRequest`, and `ScamDetectionResult` (`VERDICT_NORMAL=1`,
  `VERDICT_SCAM=2`), paired with `ScamDetectionIngressPayload` and `ScamDetectionEgressRequest` in
  `android.app.privatecompute` (`USE_CASE_SCAM_DETECTION=2`, `ENTRY_TYPE_SCAM_DETECTION=4`).
  `plat_service_contexts` maps `scam_detection` to `scam_detection_service`.
- **Net-new `AssociatedDeviceTrustManager` (`android.app.trust.crossdevice.*`):** Provides companion-backed
  cross-device unlock and trust alongside `CrossDeviceTrustManager` (`ICrossDeviceTrustManager`).
- **`AppLock` and `PccSandbox`:** `AppLockInternal` and `AppLockService` (`app_lock`) are active with
  `app_lock_{enable_config,backup_restore,keep_visible_overlays,keyguard_reevaluation,search_role_exempt}` and
  `retain_app_lock_widget_providers` enabled (`dp1a`). `pcc_sandbox` and `pcc_sandbox_native` provide an
  egress, ingress, and audit SQLite sandbox (`EgressReceiverService`, `DataMigrationToPccService`,
  `PccEgressException$SensitiveCategoryInfo`). `dumpsys` for `app_lock`, `pcc_sandbox`, and
  `safety_evaluator_manager` returned 0 bytes to `uid=2000`.
- **Keystore2, permissions, and SELinux:** `android.security.keystore2` enables `sqlite_query_optimizations`,
  `upgrade_sha`, and `wal_db_journalmode_v3` (`dp1a`), and Beta 2 adds post-quantum ML-KEM Java classes
  (`AndroidKeyStoreMlKemKey`, `AndroidKeyStoreMlKemPrivateKey`, `AndroidKeyStoreMlKemPublicKey`,
  `AndroidKeyStoreMlKemVariant`) alongside `android.system.keystore2-service.xml` bumping `keystore2` to `@v7`.
  `android.security` enables `certificate_transparency_configuration`,
  `secure_uri_permission_{grant,revocation}_enabled`, and `disable_uwb_on_sld`, while
  `android.permission.flags.app_op_permission_bpf_map_enabled` (`dp1a`) and Beta 2's flipped
  `com.android.permission.flags.{in_call_protection_v2_enabled,full_safety_source_refresh_on_locale_change}`
  are enabled. Runtime policy includes `keystore2@v7`, `keymint@v5` (`IRemotelyProvisionedComponent@v3`),
  `ISharedSecret/gatekeeper` (while Beta 2 drops legacy `android.hardware.gatekeeper@1.0.so`,
  `android.hardware.gatekeeper-V1-ndk.so`, and `android.service.gatekeeper-cpp.so`), AVB `1.4`,
  `plat_sepolicy_genfs_202704.cil`, and `plat_sepolicy.cil` (`2,261` types in Beta 2, adding
  `android_fpif_device` for `/dev/android_fpif_UNSTABLE`, `broccolini`, and `vhost_vsock_device`). Beta 2
  also adds `com.android.server.pdb.PersistentDataBlockManagerLocal` and removes legacy
  `android.service.contentsafety.{ContentSafetyService,ContentSafetySandboxedService,ContentSafetySettingsService}`
  (`ContentSafetyException`, `android.app.contentsafety.FeatureException`) plus `services.jar`
  `DisallowEncryptedDnsOffAdvancedProtectionHook` and `EnableStrictEncryptedDnsAdvancedProtectionHook`.
  `{plat,system_ext,product}_{keystore2_key_contexts,mac_permissions.xml,tee_service_contexts}` were unreadable.

### Credential Manager, DRM, and LFI Sandbox

- **Credential Manager:** `android.credentials.flags.size_based_parceling_enabled` is enabled (`dp1a`), with
  no new Binder service or APEX packaging shift.
- **DRM:** `com.google.android.widevine.lazy` declares `android.hardware.drm@v2` (`IDrmFactory/widevine`,
  `com.google.android.widevine.lazy-rikers.rc`), Beta 2 moves vendor `clearkey` to
  `android.hardware.drm-service.clearkey-unfrozen.xml` (AIDL `v3`, removing `libmediadrmmetrics_full.so`), and
  `com.android.hardware.cas` exposes `IMediaCasService/default`.
- **LFI In-Process Sandbox:** No new LFI runtime, codec2, APEX, or `plat_service_contexts` changes appear
  beyond `android-17.0.0_r2` (`android.media.swcodec.flags` adds `hevc_422` and `reuse_linear_mapping`).

## F.11 UI Framework

`services.jar` refactors `appwidget` and `accessibility.support` into dedicated subpackages, while
`MotionCuesService` is active in framework classes. WebView and internationalization remain close to baseline
aside from disabled `dp20` timezone flags.

### Widgets and `RemoteViews`

`services.jar` adds net-new `com.android.server.appwidget.{backup,model,previews,state,validators}` packages
(34 classes total, absent from `android-17.0.0_r2`), and `framework.jar` adds Beta 2's
`android.view.autofill.AutofillWidgetHelper`. `android.appwidget.flags` enables
`delete_widget_skip_null_update` and `serialize_all_widget_options` (`dp1a`), and adds
`replaceable_remote_compose_player` (`dp20`, disabled).
`com.android.systemui.communal_widget_host_multi_listener` is enabled (`dp1a`).

### WebView

The `webviewupdate` service runs normally with `com.google.android.webview` installed. No structural WebView
sandbox or flag delta was observed beyond `com.android.webapp` (covered in `F.8`).

### Accessibility and `MotionCuesService`

`services.jar` adds net-new `com.android.server.accessibility.support` (4 classes) and
`com.android.server.accessibility.support.external` (4 classes), plus Beta 2's
`AccessibilityUserDisplayTracker`, `VirtualMouseManager`, `InputDeviceDetector`, and
`MagnificationModeStore`, while `framework.jar` adds Beta 2's
`android.view.accessibility.{AbbreviationSpan,ITouchpadDisableStateCallback}` and
`com.android.internal.accessibility.util.MagnificationHapticsHelper`. `MotionCuesService`
(`android.app.motioncues.*`) exposes `MotionCuesSettings`, `MotionCuesVisualStyle`, and
`updateBubblePixelPos`. `com.android.server.accessibility` enables 10 `dp1a` flags
(`enable_a11y_shell_commands`, `fix_anr_in_ui_mode_manager_force_invert`,
`fix_magnification_triple_tap_distance_slop`, `fix_window_magnification_event_time_corruption`,
`verify_a11y_service_intent_filter_on_init`), and `android.view.accessibility` enables
`a11y_target_adaptive_icon`, `new_shortcut_lifecycle`, `restrict_cross_user_current_to_system_contexts`, and
`clear_prefetch_on_clear_cache` (`dp1a`).

### Internationalization

`com.android.i18n@1` and `com.android.tzdata@380299999` are mounted. `android.timezone.flags` adds four
disabled `dp20` flags: `add_mnc_to_mobile_countries`, `fix_time_zone_offset_alarm_rescheduling`,
`show_tzdb_version_in_settings`, and `silent_time_zone_offset_change_notification`.

## F.12 System Apps

Google-branded flag packages ship in Beta 1 and expand in Beta 2 for SystemUI, NexusLauncher, and Settings,
alongside platform `CustomizationManager`, `ThemeManager`, `ContextualModeManager`, and `AgentTaskUpdate`
services. Settings enables `catalyst_migration_27q1` and stages `catalyst_migration_27q2`.

### SystemUI

- **New `com.google.android.systemui` package (all 10 flags enabled):** Beta 2 adds `cdas_message_service`
  and `screenshot_remember_button` alongside `enable_whiskey`, `battery_charging_qs_tile`,
  `now_playing_lockscreen_extended_interaction`, `orchestrate_personal_context_settings_visibility`,
  `screenshot_quickshare_uri_permission`, `smartspace_alarm_daypart`, `accurate_context_menu_logging`, and
  `enable_setup_receiver`.
- **`com.android.systemui` (`+21` new enabled; `36` `dp1a`/`dp20`/`dp2a` enabled) and UI flags:** Highlights
  include `compose_blur_modifier_node`, `enable_lockscreen_blur`, `lockscreen_blur_for_notifications`,
  `unified_shade_dimensions`, `qs_camera_tile`, `deprecate_can_user_skip_bouncer_fp`,
  `scene_container_full_screen_intent_logic`, `scene_overlays_interaction_barrier`,
  `restore_active_projection_on_init`, `clipboard_listen_to_work_profile`, and
  `use_take_user_task_snapshot`. Beta 2 also adds `com.android.compose.animation.scene`
  (`redesign_element_state`, enabled) and `com.google.android.sphyrnidae.flags`
  (`enable_screenshot_generation`, enabled).
- **Backing platform services:** Beta 2 adds `android.app.customization.*` (`CustomizationManager`,
  `ICustomizationManagerService`, `ICustomizationManagerCallback`, `Layout`, `LayoutSet`) and
  `android.app.WallpaperLuminanceMap` alongside `ThemeManager` (`theme`,
  `ThemeStyle.{CLOCK,CLOCK_VIBRANT,CMF}`), `ContextualModeManager` (`contextual_mode`), `AgentTaskUpdate` /
  `AgentTaskState` / `AgentTaskEvent` (`android.agenticon.*`), and
  `com.android.wallpaper.{enable_picker_main_screen_promo_carousel,refactor_categories_screen_flag}`.

### Launcher3

- **New `com.google.android.apps.nexuslauncher` package (9 flags, 6 enabled, 3 disabled):** Enables
  `allow_omni_keyguard`, `allow_omni_splitscreen`, `enable_cuebar_energy_effects`,
  `enable_dynamic_ranking_m3`, `toast_deprecation`, and `use_launcher_connector`, while `ai_icon_options` and
  Beta 2's `fallback_ai_icon` and `timestamp_field` remain disabled.
- **`com.android.launcher3` (`+13` new, `19` `dp1a`/`dp20`/`dp2a` enabled; `58` total) and Overview:** Enables
  `apply_ai_icon_for_archived_apps`, `allow_floating_tasks_in_recents_window`,
  `enable_enforce_main_thread_recents`, `enable_recents_surface_touch_controller`,
  `reapply_blur_on_window_visibility_change`, and `swipe_up_gesture_handles_state_apply`, plus Beta 2's
  `enable_focus_rings`, `enable_recents_transition_tuning`, and `update_trackpad_gesture_overview_transition`,
  and `com.google.android.apps.miphone.aiai.matchmaker.overview.ui.enable_barcode_detection_in_overview`.

### Settings

- **New Google Settings packages:** `com.google.android.settings.flags` adds `battery_advanced_info_enabled`
  and `show_desktop_version` in Beta 2 alongside `face_enroll_integrated_in_settings`,
  `face_enroll_dim_dialog`, `pixel_face_enrollment_text_responsiveness`, `pixel_fingerprint_confirm_lottie`,
  `pixel_udfps_icon_size`, `battery_advanced_info_resources_enabled`,
  `enable_power_manager_battery_estimates_v2`, `catalyst_touch_sensitivity_settings_page`, `owl_enabled`, and
  `enable_focus_ring_in_setup_wizard_read_only`. `com.google.android.settings.dawn.flags` enables
  `fast_follows_enabled` and `ui_refresh_v2_enabled` (Beta 2).
- **Catalyst and SettingsLib:** `com.android.settings.flags` enables `catalyst_migration_27q1` and Beta 2's
  `catalyst_migration_26q4`, adds `catalyst_migration_27q2` (`dp20`, disabled), and enables
  `bredr_legacy_keyboard_pairing`, `enable_bluetooth_more_settings_deep_link`,
  `enable_device_discovery_provider`, `conditional_satellite_emergency_messaging_text`, and `biometrics_nudge`.
  `com.android.settingslib.catalyst.flags.preference_graph_trim_to_budget` is enabled, and `framework.jar` adds
  Beta 2's `android.service.settings.preferences.PreferencePrecondition`.

## F.13 AI and Devices

Computer Control advances to Version 7 with `InteractiveMirror`, `ComputerControlConsentManager`, and
`SafetyEvaluator` integration, while `ondevicepersonalization` enables `odp_removal_enabled`. Companion
features add `CrossDeviceSync` alongside active `TaskContinuityManager`, and
`com.android.npumanager@380299999` mounts cleanly.

### AI, AppFunctions, and Computer Control v7

- **Computer Control v7:** `dumpsys virtualdevice` reports `Computer Control Version: 7`.
  `/system_ext/framework/com.android.extensions.computercontrol.jar` and
  `feature:com.android.extensions.computercontrol` provide `InteractiveMirror` (`getMirrorSurfaceControl`,
  `setHostDisplayId`), `ComputerControlAutomationTokenParams`, `ComputerControlConsentManager`,
  `ComputerControlUiSnapshot`, and `AutomatedPackageListener`, while `services.jar` adds Beta 2's
  `com.android.server.companion.virtual.computercontrol.{ScreenshotSurfaceBridge,allowlist.AllowlistManagerRemoteList}`.
  Beta 2 removes Beta 1's `ComputerControlAutofillSession` (shrinking `com.android.extensions.computercontrol.jar`
  from `8` to `6` top-level classes) along with `ComputerControlAutofillSessionImpl`, `AllowlistBackend`,
  `AllowlistParser`, `CustomKeyguardCallback`, and `PermissionRedirectCallback`. `computer_control_base_insets`,
  `computer_control_display_size_compat`, and `computer_control_interaction_stability_duration` were already
  enabled in Beta 1, and Beta 2 flips `computer_control_latency_optimizations`,
  `computer_control_running_app_automation_warning`, and `computer_control_safety_event_top_running_activities`
  to enabled alongside newly added and enabled `computer_control_screenshot_surface_bridge`.
- **`AppInteractionManager`, `AppFunctions`, and `SafetyEvaluator`:** `app_interaction` and
  `safety_evaluator_manager` (`/system_ext/framework/com.android.extensions.safetyevaluator.jar`, 116 classes)
  evaluate `AppInteractionSession{Create,Update}SafetyEvent`,
  `ComputerControl{Interaction,Screenshot,SessionCreation,SessionUpdate,UiSnapshot}Event`, and
  `ExecuteAppFunction{Request,Response}SafetyEvent`. `android.app.appfunctions.flags` enables
  `clear_binder_reference_on_destroy` and `unify_app_function_access_check`, and
  `com.android.extensions.appfunctions` is active alongside Beta 2 `com.android.server.appfunctions.*` access
  classes (`AppFunctionAccessDecision`, `AppFunctionAccessRule`, `TopLevelAppsAccessRule`,
  `AppFunctionAccessDeniedException`). `framework.jar` also adds
  `android.app.contextualsearch.IOnContextualSearchRoleAvailabilityChangedListener`.
- **`AiSeal`, `OnDeviceIntelligence`, Personal Context, and ContentCapture:** `AiSealManager` and
  `IAiSealHostService` (`aisealhostservice.rc`) expose `connectService`, `donateMemoryBuffer`,
  `relinquishMemoryBuffer`, and `isMemoryDonationSupported`. `framework-ondeviceintelligence-platform.jar`
  (445 classes) backs `on_device_intelligence` with `contentprotection`, `embedding`, and `imagedescription`
  models. `android.service.personalcontext` reaches `34` flags (all `34` enabled in Beta 2 after enabling
  `get_source_package_name_impls` and adding `pause_personal_context`, alongside
  `surface_based_universal_renderer`, `augmented_autofill_insight_events`, `notification_insight_events`, and
  `enable_understander_delegation`), backed by `com.android.server.personalcontext.*` in `services.jar`
  (`BinderService`, `AppBinderService`, `AccessController`, `ContextComponentManager`,
  `ContextComponentMonitor`, `ContextSurface`, `HintAnalyzer`, `ContextLogger`, plus `.autofill`,
  `.component`, `.embedded`, `.notifications`). In Beta 2, `ContentCaptureHintConfigProviderService` replaces
  `ContentCaptureProcessingConfigurationProviderService` in `framework.jar`, and `platform.xml` gates
  `MANAGE_VOICE_KEYPHRASES` behind `!android.speech.flags.enable_third_party_hotword_detection`.
- **`AppSearch`, AdServices, and ODP removal:** `com.android.appsearch.flags` adds 21 flags
  (`enable_embedding_pre_quantized_data`, `enable_apps_indexer_visibility_status`,
  `enable_apps_indexer_pwa_multi_cert`, `enable_set_schema_blob_parcel`), and Beta 2 flips
  `enable_pcc_data_encapsulation`, `enable_icing_term_index_flush_fix`, and
  `enable_wipe_indexer_files_on_icing_wipe` to enabled. Both
  `com.android.adservices.ondevicepersonalization.flags.odp_removal_enabled` (`dp2a`) and Beta 2's flipped
  `com.android.adservices.flags.adservices_removal_enabled` are enabled.

### Companion and Virtual Devices

`TaskContinuityManager` (`task_continuity`, `RemoteTask`, `requestHandoff`, `requestHandoffSuggestionIcon`,
`ACTION_LAUNCH_APP_CAST`), `ContextualModeManager` (`contextual_mode`), and net-new
`android.companion.datatransfer.crossdevicesync` (`framework.jar`) are active (`dumpsys task_continuity`
returned 0 bytes to `uid=2000`), while `services.jar` adds Beta 2's
`com.android.server.companion.datatransfer.continuity.remoteresource.{RemoteResourceRequestHandler,resourceresolvers.TaskIconResourceResolver}`.
`android.companion.virtualdevice.flags` enables `cache_device_policy`, `ignore_vdm_vibration_from_appops`,
and the Computer Control flags above, while Beta 2 adds `android.companion.virtual.CustomContentRequest`,
`android.companion.virtual.camera.CaptureResultQueueWriter`, and
`android.hardware.input.{VirtualAbsoluteMouse,VirtualAbsoluteMouseConfig,VirtualMouseAbsoluteEvent}`.
`android.companion.virtualcamera` AIDL interfaces, `dumpsys companiondevice`, and `dumpsys virtualdevice` are
active.

### NPU Manager

`com.android.npumanager@380299999` is mounted and delivers `framework-npumanager.jar` (`NpuManager`,
`INpuAllocator`, `WorkInfo`, `android.npumanager.compilation.*`) and `service-npumanager.jar`
(`NpuManagerService`, `BudgetModelLoadingPolicy`, `TurnTakingModelLoadingPolicy`, `PriorityManager`,
`android.hardware.npu.IScheduling`). `com.android.npumanager` expanded from `2` disabled flags in
`android-17.0.0_r2` to `9` flags (`6` enabled, `3` disabled) in Beta 1, and adds `execution_api` (disabled) in
Beta 2 to reach `10` flags (`6` enabled: `npumanager_enabled`, `default_policy_config`, `memory_preempt_reuse`,
`opportunistic_priority`, `request_unload_reason`, `work_status_listener`; `4` disabled: `buffer_eviction`,
`compiler_api`, `execution_api`, `npumanager_use_npu_permission`). `compatibility_matrix.202704.xml` adds
`android.hardware.npu.compilation` and `android.hardware.npu.execution` while dropping
`android.hardware.neuralnetworks` (though `com.android.neuralnetworks@380299999` remains mounted as an APEX).
No vendor NPU HAL instance is present on the emulator.

## F.14 Infrastructure

Beta 2 ships `53` APEX packages (adding `com.android.telephonycore`, `com.android.webapp`,
`com.android.npumanager`, and `com.google.android.gmssystem`), while `com.android.virt` declares GPU and
Vulkan shared-library requirements. Profiling adds `android.os.profiling.beta`, `anomaly_detector`, and
enforcing rate limiters.

### Mainline Modules and APEX Inventory

- **Mounted APEXes and `libfileidentity.so`:** `pm list packages --apex-only` lists `53` APEX packages, and
  `34` APEXes updated between Beta 1 and Beta 2 (led by `com.google.android.telephonycore.apex` at `+1.06 MiB`
  from `7.2 -> 8.2 MiB`, `mediaprovider` `+692 KiB`, `wifi` `+520 KiB`, `media.swcodec` `+228 KiB`,
  `appsearch` `+180 KiB`, `scheduling` `+164 KiB`, and `nfcservices` `+156 KiB`). `/proc/mounts` reveals active
  `/apex/*` mounts at `version=380299999` for AOSP modules (`art`, `bt`, `configinfrastructure`,
  `crashrecovery`, `neuralnetworks`, `nfcservices`, `npumanager`, `profiling`, `telephonycore`, `tethering`,
  `uprobestats`, `virt`, `webapp`, `wifi`). `com.google.android.gmssystem@26453200` mounts alongside them as
  an EROFS APEX holding `PrebuiltGmsCoreVic.apk`. Beta 2 adds
  `com.android.apex.flags.rebootless_update_requires_active_support` (enabled), `/system/lib64/libfileidentity.so`
  (`LookupApexModuleDigest`, `ParseActiveApexInfoList`, `GetDmBlockDeviceIdentity`), and
  `/data/misc/apexdata/com.android.bettertogether`.
- **Absent APEXes and boot tooling:** `com.android.files`, `com.android.graphics`, and `com.android.ranging`
  do not appear in `/apex` or `pm list packages --apex-only`. `framework.jar` exposes
  `android.apex.IApexService`, `prefetch_apex_record` / `replay` units appear in boot configuration, and
  Beta 2 adds `com.android.ext.services.flags.merge_system_adjustments_with_smart_suggestions` (enabled) and
  `com.android.ext.services.mainline.flags.fix_system_adjustment_merging` (disabled).
  `com.android.crashrecovery.flags` (`5` flags, `1` enabled, `4` disabled, replacing Beta 1's removed
  `com.android.crashrecovery.beta.test`) and `com.android.tethering.beta.test` (`3` flags, `2` enabled) carry
  Mainline deparallelization and Beta test flags.

### OTA Updates

`com.android.server.am.post_ota_boot_completed_deferral` (`dp1a`) pairs with `ota.merge_progress_percent`
(`ota_prop`) in `plat_property_contexts`. `plat_property_contexts` also adds
`ro.virtual_ab.fadvise_dontneed.enabled`, and `com.android.libsnapshot.snapuserd_memory_efficient_containers`
is enabled (`dp1a`).

### Virtualization

`com.android.virt@380299999` `apex_manifest.pb` declares `requireNativeLibs` for `libEGL.so`, `libGLESv2.so`,
`libvulkan.so`, `libneuralnetworks.so`, `libandroid.so`, `libbinder_ndk.so`, and `libnativewindow.so` to
support guest graphics and Vulkan virtualization. In Beta 2, `plat_sepolicy.cil` adds restricted AVF
domains (`crosvm_restricted`, `crosvm_vu_fs_restricted` with `_exec`/`_tmpfs`) and splits `/dev/vhost-vsock`
off `kvm_device` into `vhost_vsock_device`. `com.android.system.virtualmachine.flags` adds five disabled
`beta`/`dp20` flags (`guest_file_sharing`, `selective_host_file_sharing`, `terminal_backup_restore`,
`terminal_display_activity_indicator`, `vhost_user_network`), Beta 2 adds disabled
`com.android.system.virtualmachine.flags.enable_ipv6`, and `plat_service_contexts` removes
`android.system.microfuchsiad`.

### Testing Infrastructure

`com.example.android.aconfig.demo.flags` adds 19 Treehouse QA and Beta test flags (`16` enabled across
`dp20`/`dp2a`; `31` total: `19` enabled, `12` disabled, including `treehouse_qa_auto_*` and
`treehouse_qa_v2_*`). `com.android.crashrecovery.flags` carries `deparallelize_test_api_flag` and
`deparallelize_test_boot_stable_flag` (disabled, after Beta 2 removes `com.android.crashrecovery.beta.test`),
and `com.android.tethering.beta.test` adds `beta_end_to_end_test_v2_templater_rw_flag`.

### Debugging Tools and Profiling

- **Profiling (`com.android.profiling` and `android.os.profiling.beta`):** Adds `15` flags (`2` enabled, `13`
  disabled) with `java_heap_dump_smaps_config` and `rate_limiter_updates` enabled, plus `redacted_binder_transactions`,
  `system_trace_lifecycle_buffer`, `system_trace_memory`, `system_trace_oom_score_adj_update`,
  `typed_profiling_request`, `typed_profiling_trigger`, `profiling_result_metadata`, `api_call_rate_limiter`,
  and `redact_with_calling_uid`.
- **Anomaly Detector and Rate Limiter:** `dumpsys anomaly_detector` is registered (`Rules:` empty at idle).
  `dumpsys profiling_service` reports `RateLimiter Status: ENABLED (enforcing)`,
  `MemoryAnomalyRateLimiter Status: ENABLED (enforcing)`, and `ApiCallRateLimiter Status: ENABLED (enforcing)`,
  while `android.os.profiling.anomaly.{beta.,}flags` carry `8` flags (`2` enabled: `anomaly_detector_core_c`,
  `anomaly_detector_rule_engine`; `6` disabled).
- **Traceur, Statsd, Perfetto, Profcollect, and UprobeStats:** `android.frameworks.stats-service.xml` bumps to
  `@v3`, `perfetto.flags.use_anon_rss_in_watchdog` (`dp1a`), `com.android.traceur.flags.use_trace_config_protos`,
  `android.tracing.betterbug_seamless_integration`, and
  `com.android.os.statsd.flags.{pool_stats_event_buffer_2,stats_event_overwrite_timestamp}`
  (`mainline_2027_01`) are enabled. `com.android.uprobestats.flags` carries `8` flags (`7` enabled after Beta 2
  flips `correlated_bal_detection_v2`, `developer_options_abuse_tracking_v2`, `multi_task_map_sharing_v2`,
  `remote_method_allowlist_v2`, and `support_profileable_v2`; `1` disabled: `keepalive_wakelock_abuse`), and
  `uprobestats_bridge` is registered (0-byte `dumpsys` output to `uid=2000`). Beta 2 also adds
  `com.android.internal.dev.perfetto.sdk.{NonMovableByteArrays,PerfettoRawProtoEvent}` and replaces
  `ProfcollectManagerLocal` with `com.android.server.profcollect.{HardwareProfilingManagerLocal,ProfcollectStatsLogger}`
  and `com.android.os.profcollect.Enums`.

## F.15 Device Support and Practical Implications

Enterprise device policy adds `DataLeakPreventionManager` and 70 reporting/telemetry/validator classes in
`framework.jar`, while Wear OS introduces three new flag packages. Custom ROM builders and 4 KB compatibility
runtimes must account for Beta 2's `boot-framework.oat` `294`, `boot-framework.art` `128`,
`compatibility_matrix.202704.xml`, `zygote_4k`, `VK_LAYER_ANDROID_wsi`, and Ranchu vendor updates.

### Architecture Support and Emulator Target

- **16 KB x86_64 target:** `sdk_gphone16k_x86_64` (`emu64xa16k`) runs `x86_64` with `16 KB` (`16384`) kernel
  pages, paired with `zygote_4k` (`per_process_page_size 4096`) and `ro.dalvik.vm.isa.{arm=x86,arm64=x86_64}`
  via `libndk_translation.so`.
- **Emulator HALs, vendor delta, and features:** The Ranchu target exposes vendor manifest `target-level="8"`
  on GKI `6.18.32`, `QEMU Monitor` (`1344x2992` in Beta 2), `allocator@v3` and `mapper@5.0` (`minigbm` +
  `ranchu`), and `hwcomposer-3@v5`. In Beta 2, `vendor.img` shrinks by `3.93 MiB` (`116.1 -> 112.2 MiB`):
  Lights switches from Rust `lights-service.example` (V4) to `lights-service.goldfish` (V2,
  `android.hardware.light-V2-ndk.so`, removing 16 Rust `.dylib.so` libs and `libvpx.so` /
  `libbluetooth_audio_session.so`), and `/vendor/etc/seccomp_policy/codec2.vendor.ext.policy` adds `socket`,
  `connect`, and `fcntl` for `libqemupipe.ranchu` (`"media"` host pipe over `vsock`). Virtual peripherals
  include `bt_vhci_forwarder` (`/dev/bluetooth0`), `uwb-service` (`/dev/uwb0`), `ot-rcp` Thread,
  `nfc-service` (`/dev/nfc_nci`), `fingerprint` (`oemStrength: 15`), `camera.provider@v4` (`/internal/0`) +
  `@v3` (`/internal/1`), and `radio.*@v5`. `pm list features` (`104` entries) includes
  `feature:com.android.extensions.computercontrol`, `android.hardware.hardware_keystore=400`,
  `android.hardware.keystore.app_attest_key`, `android.hardware.identity_credential=202301`,
  `android.hardware.bluetooth_le.channel_sounding`, `android.hardware.thread_network`,
  `android.hardware.uwb`, `android.hardware.fingerprint`, and `android.hardware.vulkan.level=1` (`4210688`).
  `strongbox_keystore` and `biometrics.face` are absent on this AVD target.

### Device Policy and Data Leak Prevention

- **Net-new `framework.jar` packages (absent in `android-17.0.0_r2`):** `android.app.admin.reporting` has 4
  classes (`PackageDetails`, `PackageDetailsCodec`, `PackageDetailsTransport`), and
  `android.app.admin.reporting.dataleakprevention` has 23 classes (`DataLeakPreventionEvent`,
  `DataTransferPayload`, `FileItem`, `PlainTextItem`, `PrintPayload`, `PortableStorageEntity`, `Enforcement`).
  `android.app.admin.reporting.securitytelemetry` (38 classes) and `android.app.admin.validator` (5 classes)
  complete the expansion.
- **`DataLeakPreventionManager` and policy flags:** `android.app.admin.dataleakprevention.*` exposes URI
  checks, batch check sessions, `ALLOW`/`BLOCK`/`REDACT` verdicts, and Beta 2's `AppInfo`. `services.jar` adds
  Beta 2's `com.android.server.devicepolicy.{EnrollmentSpecificIdManager,OrganizationNameManager,TelephonyPolicyManager}`,
  and `privapp-permissions-platform.xml` adds `READ_DEVICE_POLICY_{MODES_SYNC,UNIVERSAL_CLIPBOARD}`.
  `android.app.admin.flags` enables `push_dpc_packages_to_system_services` (`dp1a`) and adds six disabled
  `dp20` flags (`extend_esid_sn_length`, `lockscreen_info_coexistence`, `move_adb_role_bypassing_check`,
  `policy_streamlining_{application_policy,subscriptions,the_feature_pack}`).

### Device Form Factors

- **Wear OS (3 new flag packages):** `com.google.wear.sdk` enables 5 flags (`wear_api_version`,
  `wrist_detection_auto_locking_api`, `rotary_scroll_haptic_constants`, `enable_can_app_be_muted`,
  `require_manage_tiles_permission`). `com.google.wear.services.infra.flags` enables 6 flags
  (`enable_get_active_tiles_api`, `enable_tiles_api_for_wearsky`, `enable_transfer_editing_session`,
  `enable_tether_config_client_feature_extensions_v2`,
  `enable_get_packages_to_reinstall_from_pending_state_api`, `restrict_complications_telemetry_flag`), and
  `com.android.permissioncontroller.wear.permission.components.flags` adds
  `wear_transforming_lazy_column_enabled`. `android.server.enable_wear_activity_prewarming_service` and
  `com.android.server.job.wear_charging_batch_delay` are also enabled.
- **TV and Automotive:** `android.server.remove_{ad_services,game,text_services}_manager_service_from_tv`
  (`dp1a`) and `android.car.feature.{car_watchdog_anr_metrics,car_watchdog_memory_profiling}` (`dp2a`) are
  enabled. `android.media.tv.flags` enables `14` flags (including `media_quality_fw` and
  `apply_picture_profiles`), while Beta 2 adds `android.hardware.tv.mediaquality.*` HAL types
  (`ActivePicturePlaybackInfo`, `DisplayPanelInfo`, `FactoryParameterValue`, `FactoryTestGraphicConfig`,
  `FactoryTestPattern`, `FactoryWhiteBalancePattern`, `PictureDemoConfig`, `PictureRenderEffect`,
  `PictureScreenGeometry`, `VendorPictureRenderEffect`, `VendorScreenMode`) in `services.jar` and
  `android.media.quality.{DisplayPanelInfo,FactoryParameter,PictureScreenGeometry}` in `framework.jar`.
- **XR and Projected Mode (phone image scope):** `dumpsys package` declares `com.android.extensions.xr`, and
  `MemoryBudgetInfo` defines `FEATURE_XR = 5` and `FEATURE_PC = 4`. Because this Beta 2 build is a phone image
  (`sdk_gphone16k_x86_64`), `/system/lib64/libopenxr.so`, `android.hardware.type.xr_peripheral`, and
  `android.software.xr.api.openxr` are absent. QPR2 XR framework surfaces still carry forward in
  `framework.jar` and `services.jar` (`CATEGORY_XR_PROJECTED_LAUNCHER`, `DISPLAY_CATEGORY_XR_PROJECTED`,
  `FEATURE_XR_PERIPHERAL`, `OPENXR_RUNTIME_PACKAGE`, `Notification.ProjectedExtender`,
  `RemoteViews.getDrawInstructions()`,
  `CrossDeviceAuthenticationSourceDeviceInfo.{isDeviceXrPeripheral,setDeviceXrPeripheral}`, `MicroXrEnums`,
  and `REQUEST_COMPANION_PROFILE_GLASSES`). Active flags in `aconfig_flags.pb` include `xr_widgets_support`,
  `leaudio_member_spatial_enable`, `projected_mode_app_display_move_bugfix`, `api_projected_extender`, and
  `enable_projected_display_desktop_mode`. Neither `openxr_loader_flag`, `xr_manifest_entries`, nor
  `xr_glasses_feature` appear in Beta 2's `aconfig_flags.pb` on this phone image.

    No net-new XR-only AOSP services, HALs, APEXes, or `dp1a`/`dp20`/`dp2a`/`beta` flags appear yet. Observed
    XR-adjacent additions include `/system/lib64/spatializer-aidl-cpp.so`, `AssociatedDeviceTrustManager`
    (`android.app.trust.crossdevice`), and `multi_device_context`. MediaProjection lifecycle hardening also
    adds `scope_content_recording_session_clear_to_owner`, `user_scoped_permission`, and
    `restore_active_projection_on_init`. Preinstalled GMS packages query `androidx.xr.projected.ACTION_BIND`,
    `androidx.xr.projected.ACTION_ENGAGEMENT_BIND`, and
    `com.google.android.gms.update.START_XR_PERIPHERAL_API_SERVICE`.

### Print Services and Camera2 Pipeline

- **Print services:** `android.print.flags.{enable_print_spooler_auto_unbind,skip_unneeded_print_cleanup}`,
  `com.android.bips.flags.use_media_col_ready`, and Beta 2's
  `com.android.printspooler.flags.enable_live_update_notifications` are enabled,
  `android.app.admin.reporting.dataleakprevention.PrintPayload` connects printing to DLP reporting, and
  `framework.jar` adds Beta 2's `android.print.{CapabilityDomain,CapabilityKey,LabeledValue,MediaEntry,PrintCapability}`
  (`android.service.print.{PrintCapabilityProto,PrintCapabilityValueProto}`).
- **Camera2 pipeline:** `ICameraProvider/internal/0` (`@v4`) and `/internal/1` (`@v3`) run alongside
  `android.frameworks.cameraservice.service@v3`. `com.android.internal.camera.flags` adds disabled `dp20`
  flags `default_scaling`, `fwk_rotate_and_crop`, and `optional_extension_capture` next to
  `camera.enableFrameworkRotateAndCrop`.

### Custom ROM and Compatibility Runtime Implications

Custom ROM builds targeting Android 18 (`DEV` / `preview_sdk=3802`) face `boot-framework.oat` (`294`) and
`boot-framework.art` (`128`) format bumps. They also face `compatibility_matrix.202704.xml` (kernel `7.3.0`,
adding `media.presentation`, `npu.compilation`, `npu.execution`, and `wireless_power`, while dropping
`neuralnetworks`), newly mounted Mainline APEXes (`com.android.telephonycore`, `com.android.webapp`,
`com.android.npumanager`), `zygote_4k` on `16 KB` devices, `VK_LAYER_ANDROID_wsi`, Rust OOPR shared
libraries, and `74` net new `plat_property_contexts` entries (`75` added, `1` removed) across Beta 1 and
Beta 2. For 4 KB-dependent translation runtimes on 16 KB devices, `zygote_4k` (`per_process_page_size 4096`)
and `bionic_linker_16kb_app_compat_prop` govern 4 KB process emulation. `libndk_translation.so` handles
`arm`/`arm64` translation on `x86_64` without `ext_multisampled_render_to_swapchain` enabled yet (`dp20`,
disabled).

## F.16 Observed Surface and Artifact Reference

| Category | Standout Surfaces / Artifacts | Observed Location / Version / Status |
| --- | --- | --- |
| Binder Services (Net-New / Activated) | `media.presentation_timeline`, `scam_detection`, `activity_structured`, `ui_tree`, `multi_device_context`, `gesture_intent`, `login`, `mtpd`, `wifi_mainline_hostapd`, `memory_budget`, `app_lock`, `pcc_sandbox`, `app_interaction`, `safety_evaluator_manager`, `binder_stats_consumer`, `file`, `task_continuity`, `contextual_mode`, `theme`, `anomaly_detector`, `uprobestats_bridge` | Declared in `plat_service_contexts` (`577` entries); active services register in `service list` (`336` live services); backed by `framework.jar`, `services.jar`, `mediaserver`, `/system_ext/framework/`, and APEX `javalib/` |
| Graphics, Media & Native Libraries (Beta 2) | `libVkLayer_android_wsi.so` (`VK_LAYER_ANDROID_wsi`), `liboopr_{client,server}.so`, `liboopr_sys.dylib.so`, `libmediapresentationservice.so`, `libfileidentity.so` | `/system/lib64/` and `/system/lib64/vulkan/`; `ro.vulkan.layers.platform.0` active; `surfaceflinger` links `liboopr_server.so`; `mediaserver` links `libmediapresentationservice.so` |
| Mounted Mainline APEXes | `com.android.telephonycore`, `com.android.webapp`, `com.android.npumanager`, `com.android.virt`, `com.android.profiling`, `com.android.uprobestats`, `com.android.nfcservices`, `com.android.tzdata`, `com.google.android.gmssystem` | Mounted at `/apex/*` (`380299999`; GMS at `26453200`); `com.android.files`, `com.android.graphics`, and `com.android.ranging` absent from `/apex` |
| Observed VINTF HALs | `android.hardware.wireless_power.IWirelessPower/default`, `android.hardware.media.presentation` (`V1`), `android.hardware.npu.{compilation,execution}`, `android.hardware.security.sharedsecret.ISharedSecret/gatekeeper`, `lights-service.goldfish` (`light-V2`), `power@v7`, `vibrator@v4`, `bluetooth.audio@v6`, `bluetooth.ranging@v2`, `radio.*@v5`, `camera.provider@v4` & `@v3`, `composer3@v5`, `keymint@v5`, `keystore2@v7`, `omapi@v3`, `frameworks.stats@v3` | `compatibility_matrix.202704.xml` (`level="202704"`, kernel `7.3.0`, `91` HALs) plus `202604.xml` (`90` HALs), `-unfrozen.xml` manifests for `media.c2` / `clearkey`, and vendor manifest (`target-level="8"`) |
| Init `.rc` & Native Daemons | `zygote_4k` (`init.zygote64.rc`), `zygote_next` (`zygote_next64.rc`), `usbauth_bootservice.rc`, `mtpd.rc`, `cpustatsd.rc`, `aisealhostservice.rc`, `aoad.rc`, `hidservice.rc`, `casefolding_remover.rc`, `aapmctrl` (`pmgd.rc` removed in Beta 2) | Active `.rc` / SELinux definitions (`2,261` types in `plat_sepolicy.cil`); `usbauth_bootservice` on `late-fs`, `libmtpd_rs.dylib.so`, `libcpustatsd_lib.dylib.so` in `/system/lib64` |
| `aconfig` Flag Packages | `android.os.profiling.beta`, `com.android.net.flags`, `com.android.linkerconfig.flags`, `com.android.printspooler.flags`, `android.hardware.hid.flags`, `com.android.ext.services.{flags,mainline.flags}`, `com.android.graphics.{egl,libui,libvulkan,bootanimation}.flags`, `com.android.compose.animation.scene`, `com.google.android.sphyrnidae.flags`, `android.media.tv.flags`, `com.android.npumanager` (`10` flags, `6` enabled), `com.android.server.power.stats.attribution.flags`, `com.google.android.systemui`, `com.google.android.apps.nexuslauncher`, `com.google.android.settings.{flags,dawn.flags}`, `com.google.wear.{sdk,services.infra.flags}` | Decoded from 35 `aconfig_flags.pb` files (`3,825` total flags across `260` packages) with `dp1a`, `dp20`, `dp2a`, `mainline_2027_01`, `mainline_2027_02`, and `beta` tracepoints |
