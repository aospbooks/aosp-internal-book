# Chapter 3: Feature Flags and aconfig

Large-scale software projects face an inherent contradiction.  Developers need
to commit code to the mainline branch frequently to reduce merge conflicts.  Yet
half-finished features must never reach end users.  For over a decade, Android
OEMs addressed this tension through long-lived release branches, cherry-pick
marathons, and `#ifdef`-like compile-time switches scattered across thousands
of files.  The result was predictable -- merge debt, stale branches, and an
ever-growing distance between what developers tested and what shipped.

Starting with Android 14 (API 34) and maturing significantly in Android 15
(API 35), the **aconfig** system introduces a unified, build-and-runtime
feature flag infrastructure.  It sits at the intersection of build policy,
runtime configuration, code generation, and testing, touching nearly every layer
of the platform.  In Android 17 QPR2 (`android-17.0.0_r2`, SDK `37.2` /
`CINNAMON_BUN_2`), the tree contains 533 `.aconfig` files.  They span
frameworks, system services, HALs, Mainline modules, and vendor partitions.

Android 17 and Android 17 QPR2 advance the system on several fronts that this
chapter covers in detail:

- A **version-4 storage format** and **integer-valued flags** (`int64`), now
  with Java, C++, and Rust accessor codegen plus C++ `cxx::bridge` and Java
  storage-file parsing.  Flag declarations stay gated off by default behind
  `RELEASE_ACONFIG_ENABLE_INT_FLAG`.
- **Flag grouping** (`PURPOSE_FLAG_GROUP`, `group_declarations`, late-resolution
  codegen, `aconfigd` `.group.pb` caches, and `aflags` tree view), with runtime
  propagation gated off by default behind `enable_aconfig_flag_grouping`.
- Graduated **read-only Java optimization** and impl-interface removal, removal
  of the standalone DeviceConfig template, and removal of the legacy
  `FeatureFlagsService` from `SystemServer`.
- A pure-Rust `aconfigd-system` daemon with `early-platform-init`, a scaffolded
  early-boot loop counter (`boot_count.pb`), and removal of legacy
  `enable_aconfigd_from_mainline` and `enable_aconfig_storage_daemon` checks.

Each section covers its own changes.  Section 3.9 details flag grouping, and
Section 3.10 gives a consolidated tour of Android 17 and QPR2 changes.

This chapter traces the entire feature flag pipeline.  It starts with the policy
motivation behind trunk-stable development.  Next it covers the `.aconfig`
declaration format and the Soong module types that wire declarations into the
build.  Then it covers the Rust-based `aconfig` tool that generates type-safe
Java, C++, and Rust accessor code.  After that, it covers the runtime flag
resolution system backed by `aconfigd` and memory-mapped storage files.
Finally, it covers the testing infrastructure that lets engineers exercise every
flag combination in unit and integration tests.

---

## 3.1  Feature Flag Architecture

### 3.1.1  Why Feature Flags?

The motivation for feature flags in AOSP is captured in a single phrase:
**trunk-stable development**.  Engineers do not isolate unreleased features on
long-lived branches.  Instead, all code lives on the mainline trunk, guarded by
flags that can be flipped at build time or at runtime.  This approach has
several benefits:

1. **Reduced merge conflicts.**  Every engineer works against the same tree.
   Features-in-progress are committed behind disabled flags, eliminating the
   need for feature branches that diverge over months.

2. **Gradual rollouts.**  A feature can be enabled for dogfood builds, then
   beta users, then a staged production rollout -- all without code changes.
   If a problem is detected, the flag is disabled server-side; no OTA required.

3. **Release decoupling.**  The release train can cut at any point on trunk.
   Features not ready for a particular release remain behind disabled flags;
   their code is present but inert.

4. **Consistent testing.**  CI can run the full test suite with flags in
   multiple combinations -- enabled, disabled, and mixed -- catching
   interactions that branch-based development misses entirely.

5. **Flag-guarded APIs.**  New public APIs can be annotated with
   `@FlaggedApi`, allowing the API surface to be conditionally visible
   depending on flag state.  This is critical for Mainline modules that
   ship across multiple Android versions.

### 3.1.2  Trunk-Stable Development Model

The trunk-stable model changes the mental model for platform engineers:

```
Traditional Model:
  main ─── feature-branch-A ──┐
       ├── feature-branch-B ──┤── merge → release-branch
       └── feature-branch-C ──┘

Trunk-Stable Model:
  main ──── all features committed (behind flags) ──── cut release
            flag_a=disabled  flag_b=enabled  flag_c=disabled
```

In the trunk-stable model, the main branch is always in a releasable state.
Features are enabled or disabled through flag configuration that is
orthogonal to the code itself.  The **release configuration** selects which
flags are enabled for a given build target (for example, `cp3a`, `cp4a`, or
`trunk_staging`).  In Android 17 QPR2, `aosp_current` maps to `cp4a`
(`build/release/release_config_map.textproto:1-4`).

### 3.1.3  Flag Types and Permissions

Flags in aconfig have two orthogonal dimensions:

**State** (enabled or disabled):

| State       | Meaning                                           |
|-------------|---------------------------------------------------|
| `ENABLED`   | The feature behind this flag is active.            |
| `DISABLED`  | The feature behind this flag is inactive.          |

**Permission** (who can change the flag):

| Permission   | Meaning                                                       |
|--------------|---------------------------------------------------------------|
| `READ_ONLY`  | The flag value is baked at build time.  Cannot be overridden at runtime. |
| `READ_WRITE` | The flag can be overridden at runtime via DeviceConfig or aconfigd. |

Additionally, flags may be marked as **`is_fixed_read_only`** in their
declaration.  This forces the flag's permission to `READ_ONLY`: it can never
become runtime-overridable, though release configuration may still set its
build-time state through values files.  The build system uses this to enable
compile-time optimizations -- the R8 optimizer can completely eliminate dead
code branches behind fixed read-only flags.

Until Android 17, every flag was implicitly boolean.  Android 17 adds a
**flag type** dimension to the declaration schema (`FLAG_TYPE_BOOLEAN` versus
`FLAG_TYPE_INTEGER`).  A flag can then carry a 64-bit integer payload rather
than a mere on/off state.

Android 17 QPR2 wires integer support across the proto schema, cache, v4
storage format, and low-level storage APIs.  Java, C++, and Rust codegen also
emit typed integer accessors.  Declaring an integer flag stays gated off by
default behind `RELEASE_ACONFIG_ENABLE_INT_FLAG`.  The high-level Java runtime
wrappers (`AconfigPackage`, `AconfigPackageInternal`, and
`PlatformAconfigPackageInternal`) also do not yet expose `getInt64FlagValue`.
Sections 3.2.3 and 3.10.1 cover integer flags in detail.

### 3.1.4  High-Level Architecture

The aconfig system spans build time and runtime.

#### Build-Time and Runtime Architecture

```mermaid
flowchart TB
    subgraph "Build Time"
        A[".aconfig declarations"] --> B["aconfig create-cache"]
        C[".values overrides"] --> B
        B --> D["Cache (.pb)"]
        D --> E["aconfig create-java-lib"]
        D --> F["aconfig create-cpp-lib"]
        D --> G["aconfig create-rust-lib"]
        E --> H["Flags.java / FeatureFlags.java<br/>FeatureFlagsImpl.java"]
        F --> I["package.h / package.cc"]
        G --> J["lib.rs"]
        D --> K["aconfig create-storage"]
        K --> L["package_map / flag_map<br/>flag_val / flag_info"]
    end

    subgraph "Runtime"
        L --> M["aconfigd"]
        M --> N["/metadata/aconfig/"]
        N --> O["Memory-mapped<br/>storage files"]
        O --> P["FeatureFlagsImpl<br/>(generated code)"]
        P --> Q["Application code"]
    end

    style A fill:#e1f5fe
    style C fill:#e1f5fe
    style H fill:#c8e6c9
    style I fill:#c8e6c9
    style J fill:#c8e6c9
    style Q fill:#fff3e0
```

### 3.1.5  Containers

A **container** is a unit of software that is built and installed as a single
artifact.  The container concept is central to aconfig because flag storage
files are organized per container.  The main containers are:

- **`system`** -- the system partition
- **`system_ext`** -- the system_ext partition
- **`vendor`** -- the vendor partition
- **`product`** -- the product partition
- **APEX modules** -- each APEX (e.g., `com.android.configinfrastructure`,
  `com.android.wifi`) is its own container
- **APKs** -- independently released APKs are their own containers

The container determines where storage files are placed and how flag values
are resolved at boot.  A flag declared in one container cannot be read by
code running in a different container without explicit export.

---

## 3.2  The aconfig System

### 3.2.1  The aconfig Tool

The `aconfig` binary is a Rust tool located at:

```
build/make/tools/aconfig/aconfig/
```

It provides several subcommands that form the backbone of the build-time
pipeline:

| Subcommand         | Purpose                                                     |
|--------------------|-------------------------------------------------------------|
| `create-cache`     | Parse `.aconfig` declarations and `.values` overrides into a binary protobuf cache |
| `create-java-lib`  | Generate Java source from the cache                         |
| `create-cpp-lib`   | Generate C++ source from the cache                          |
| `create-rust-lib`  | Generate Rust source from the cache                         |
| `create-storage`   | Generate binary storage files (package_map, flag_map, flag_val, flag_info) |
| `dump-cache`       | Dump cache contents in various formats (text, protobuf, custom) |

The tool is registered as a host binary in the Soong build system.  The Go
variable that downstream build rules reference is assigned with
`Aconfig = pctx.HostTool("aconfig")` in `build/soong/aconfig/init.go`.  The
package's `init()` function separately calls `pctx.HostBinToolVariable("aconfig",
"aconfig")` to publish the corresponding Ninja variable.

### 3.2.2  The .aconfig File Format

Flag declarations use a text-protobuf format defined by the `flag_declarations`
message in `build/make/tools/aconfig/aconfig_protos/protos/aconfig.proto`.
Each `.aconfig` file declares a package, a container, and one or more flags:

```protobuf
// File: system/core/init/init.aconfig

package: "com.android.init.flags"
container: "system"

flag {
  name: "enable_init_event_timestamp"
  namespace: "system_performance"
  description: "Enables recording timestamp of `on <event>` in init for better boot time analysis"
  bug: "430701171"
  is_fixed_read_only: true
}

flag {
  name: "ueventd_priority_subsystems"
  namespace: "system_performance"
  description: "Guard the ueventd priority subsystems configuration feature."
  bug: "518959869"
  is_fixed_read_only: true
}
```

A more complex example from the ConfigInfrastructure module:

```protobuf
// File: packages/modules/ConfigInfrastructure/framework/flags.aconfig

package: "android.provider.flags"
container: "com.android.configinfrastructure"

flag {
  name: "new_storage_writer_system_api"
  namespace: "core_experiments_team_internal"
  description: "API flag for writing new storage"
  bug: "367765164"
  is_fixed_read_only: true
  is_exported: true
}

flag {
  name: "dump_improvements"
  namespace: "core_experiments_team_internal"
  description: "Added more information on `dumpsys device_config`"
  bug: "364399200"
  is_exported: true
}
```

A bugfix flag carrying `metadata { purpose: PURPOSE_BUGFIX }`, from the
aconfigd storage module (`new_aconfig_storage.aconfig:66-75`):

```protobuf
// File: system/server_configurable_flags/aconfigd/
//       new_aconfig_storage.aconfig

flag {
    name: "writeback_unstaged_ota_flags"
    namespace: "core_experiments_team_internal"
    description: "Write back unstaged OTA flags to ota.pb during boot"
    bug: "369808805"
    is_fixed_read_only: true
    metadata {
        purpose: PURPOSE_BUGFIX
    }
}
```

### 3.2.3  Declaration Fields

Each `flag_declaration` message supports these fields, as defined by the
`flag_declaration` message in `aconfig.proto` (lines 85-123):

| Field                | Type            | Required | Description                                       |
|----------------------|-----------------|----------|---------------------------------------------------|
| `name`               | `string`        | Yes      | Snake_case identifier (e.g., `ueventd_priority_subsystems`) |
| `namespace`          | `string`        | Yes      | Organizational grouping for server-side management |
| `description`        | `string`        | Yes      | Human-readable purpose of the flag                 |
| `bug`                | `string`        | Yes      | Bug tracker ID; proto-`repeated`, but aconfig requires exactly one per flag |
| `is_fixed_read_only` | `bool`          | No       | If true, permission is forced to `READ_ONLY`; the value can never change at runtime |
| `is_exported`        | `bool`          | No       | If true, flag is accessible outside its container  |
| `metadata`           | `message`       | No       | Additional metadata (purpose, storage backend)     |
| `type`               | `flag_type`     | No       | Value type; defaults to `FLAG_TYPE_UNSPECIFIED` (treated as boolean).  Added in Android 17 |
| `group`              | `FlagReference` | No       | Target group flag (`package`, `name`) that this member flag belongs to.  Added in Android 17 QPR2 |

The `type` field (field 8) is new in Android 17.  It is an enum:

```protobuf
enum flag_type {
  FLAG_TYPE_UNSPECIFIED = 0;  // assume boolean for backward compatibility
  FLAG_TYPE_BOOLEAN = 1;
  FLAG_TYPE_INTEGER = 2;
}
```

When a flag is `FLAG_TYPE_INTEGER`, the `value_int` field carries its value.
The field sits on `flag_value` (field 5), `tracepoint` (field 4), and
`parsed_flag` (field 14).  The boolean `state` remains `DISABLED` for integer
flags.  Section 3.10.1 covers integer flags and their build-flag gating in more
depth.

The `group` field (field 9, added in Android 17 QPR2) uses a `FlagReference`
message (`package` and `name`, `aconfig.proto:78-81`).  It declares which group
flag controls this member flag.  Declaring `group` alone does not activate
grouping; a release configuration must also set `grouped_by` on the flag's
value (Section 3.9).

The `metadata` message supports (`aconfig.proto:127-146`):

```protobuf
message flag_metadata {
  enum flag_purpose {
    PURPOSE_UNSPECIFIED = 0;
    PURPOSE_FEATURE = 1;
    PURPOSE_BUGFIX = 2;
    PURPOSE_FLAG_GROUP = 3;
  }

  enum flag_storage_backend {
    UNSPECIFIED = 0;
    ACONFIGD = 1;
    DEVICE_CONFIG = 2;
    NONE = 3;
  }

  optional flag_purpose purpose = 1;
  optional flag_storage_backend storage = 2;
}
```

The `purpose` field distinguishes feature flags (`PURPOSE_FEATURE`), bugfix
flags (`PURPOSE_BUGFIX`), and group flags (`PURPOSE_FLAG_GROUP`, added in
Android 17 QPR2).  `aconfig create-cache` assigns `metadata.storage`
(`ACONFIGD`, `DEVICE_CONFIG`, or `NONE`) on each `parsed_flag`.  Authors cannot
set `storage` in `.aconfig` files (see section 3.8.8).

### 3.2.4  Naming Conventions

The aconfig system enforces strict naming rules (see `aconfig.proto` lines
26-57):

- **Flag names:** lowercase snake_case, no consecutive underscores, no leading
  digits (e.g., `adjust_rate` is valid; `AdjustRate` and `adjust__rate` are
  not)
- **Package names:** dot-delimited lowercase snake_case segments, each segment
  following the same rules (e.g., `com.android.mypackage`)
- **Namespaces:** lowercase snake_case (e.g., `core_experiments_team_internal`)
- **Containers:** lowercase, dot-delimited for APEX names (e.g., `system`,
  `com.android.configinfrastructure`)

### 3.2.5  Namespaces

Namespaces serve as the organizational unit for server-side flag management.
They group related flags that are typically owned by the same team and
managed through the same rollout pipeline.  On the server side (Google's
internal "Gantry" system), namespaces map to individual configuration
surfaces that teams can independently manage.

A namespace does not correspond one-to-one with a package; multiple packages
can share a namespace, and a package can contain flags in different namespaces.
The runtime DeviceConfig system (legacy storage) uses the namespace as the
property namespace for flag lookups:

```java
DeviceConfig.getProperties("core_experiments_team_internal");
```

In the new `aconfigd` storage system, namespaces are still tracked in the
metadata.  They are less central to the lookup path, because flags are indexed
by package and name rather than namespace.

### 3.2.6  The Flag Values File

Flag values override the default state and permission of declared flags.
They use the `flag_value` protobuf message format:

```protobuf
// File: build/make/tools/aconfig/aconfig/tests/first.values

flag_value {
    package: "com.android.aconfig.test"
    name: "disabled_ro"
    state: DISABLED
    permission: READ_ONLY
}
flag_value {
    package: "com.android.aconfig.test"
    name: "enabled_rw"
    state: ENABLED
    permission: READ_WRITE
}
flag_value {
    package: "com.android.aconfig.test"
    name: "enabled_fixed_ro"
    state: ENABLED
    permission: READ_ONLY
}
```

Real release configurations store values as `.textproto` files:

```protobuf
// File: build/release/aconfig/bp1a/com.android.internal.camera.flags/
//       single_thread_executor_flag_values.textproto

flag_value {
  package: "com.android.internal.camera.flags"
  name: "single_thread_executor"
  state: ENABLED
  permission: READ_ONLY
}
```

A `flag_value` can also carry a 64-bit integer payload in `value_int` (field 5)
for `FLAG_TYPE_INTEGER` declarations.  In Android 17 QPR2, `flag_value` adds
`grouped_by` (field 6, `FlagReference`, `aconfig.proto:180`) to activate flag
grouping.  When `grouped_by` is set, the validator forbids setting `state`,
`permission`, or `value_int` on that entry (`aconfig_protos/src/lib.rs:251-266`).

### 3.2.7  Value Resolution Order

When `aconfig create-cache` processes a flag, it applies values in order:

```mermaid
flowchart LR
    A["Declaration default<br/>(DISABLED, READ_WRITE)"] --> B["Values file 1"]
    B --> C["Values file 2"]
    C --> D["Values file N"]
    D --> E["Final state<br/>in cache"]

    style A fill:#e1f5fe
    style E fill:#c8e6c9
```

1. **Declaration default:** Boolean flags start as `DISABLED` with `READ_WRITE`
   permission.  Integer flags start with `UNINITIALIZED_INT_FLAG_VALUE`
   (`i64::MAX`, `commands.rs:75-77`).
2. **Values files** are applied in order.  Later values override earlier ones.
3. **Build-time permission enforcement:** If `RELEASE_CONFIG_FORCE_READ_ONLY`
   is set, permissions coming from values files are silently rewritten to
   `READ_ONLY`.  If `RELEASE_ACONFIG_REQUIRE_ALL_READ_ONLY` is set,
   `create-cache` instead *fails the build* when any flag ends up
   `READ_WRITE`.
4. **Fixed read-only enforcement:** Values files may still set the *state* of
   flags with `is_fixed_read_only: true`.  A values file that tries to give
   them `permission: READ_WRITE` is rejected with an error.
5. **Group cache import and permission inheritance:** When a member flag
   activates grouping, `create-cache` imports referenced group caches
   (`--group-cache`).  It copies each group flag's permission onto its members
   and validates constraints via `verify_group_flags()` (`commands.rs:414-470`).

Each value application is recorded as a **tracepoint** in the cache, allowing
developers to trace exactly which file set each flag's final value
(`aconfig.proto:191-197`):

```protobuf
message tracepoint {
  optional string source = 1;
  optional flag_state state = 2;
  optional flag_permission permission = 3;
  optional int64 value_int = 4;
}
```

---

## 3.3  Flag Code Generation

### 3.3.1  Generated File Structure

The `aconfig` tool generates type-safe accessor code in three languages.  For
each package, the generated code follows a consistent pattern across all
languages: a public accessor facade, a runtime implementation, and a testing
interface.

**Java** (generated by `aconfig create-java-lib`):

| File                      | Purpose                                            |
|---------------------------|----------------------------------------------------|
| `Flags.java`              | Static accessor methods, one per flag               |
| `FeatureFlags.java`       | Interface declaring all flag methods                |
| `FeatureFlagsImpl.java`   | Runtime implementation (reads from storage)         |
| `CustomFeatureFlags.java` | Delegation wrapper for custom flag resolution       |
| `FakeFeatureFlagsImpl.java` | Test double for unit testing                     |

**C++** (generated by `aconfig create-cpp-lib`):

| File                  | Purpose                                               |
|-----------------------|-------------------------------------------------------|
| `<package>.h`         | Header with inline accessors and C-linkage functions  |
| `<package>.cc`        | Implementation reading from storage at runtime        |

**Rust** (generated by `aconfig create-rust-lib`):

| File         | Purpose                                                      |
|--------------|--------------------------------------------------------------|
| `src/lib.rs` | Module with flag accessor functions                          |

### 3.3.2  Code Generation Modes

The `aconfig` tool supports four code generation modes, controlled by the
`--mode` parameter (defined in `codegen/mod.rs` lines 102-109):

```rust
pub enum CodegenMode {
    Exported,       // For flags visible outside their container
    ForceReadOnly,  // All flags treated as read-only
    Production,     // Normal production mode
    Test,           // Test mode with mutable flag state
}
```

These modes are selected via the `mode` property on `java_aconfig_library`,
`cc_aconfig_library`, and `rust_aconfig_library` modules.  The supported
mode strings are (from `codegen/java_aconfig_library.go` line 32):

```go
var aconfigSupportedModes = []string{
    "production", "test", "exported", "force-read-only",
}
```

### 3.3.3  Flags.java -- The Public API Surface

The generated `Flags.java` is the primary entry point for flag checks.  It
provides static methods that delegate to an internal `FeatureFlags`
implementation.

Looking at the template in
`build/make/tools/aconfig/aconfig/templates/Flags.java.template`:

```java
// Generated code for package com.android.init.flags

package com.android.init.flags;

@android.annotation.Hide
public final class Flags {

    @android.annotation.Hide
    public static final String FLAG_UEVENTD_PRIORITY_SUBSYSTEMS =
        "com.android.init.flags.ueventd_priority_subsystems";

    @com.android.aconfig.annotations.AssumeTrueForR8
    public static boolean ueventdPrioritySubsystems() {
        return true;  // Read-only flag returns default directly
    }
}
```

Key observations:

1. **Flag name constants** follow the pattern `FLAG_<UPPER_SNAKE_CASE>` and
   store the fully-qualified flag name (`package.flag_name`).  Android 17 QPR2
   uses `@android.annotation.Hide` instead of `/** @hide */` and removed the
   old `@com.android.aconfig.annotations.AconfigFlagAccessor` annotation.

2. **R8 annotations** enable the R8 optimizer to assume a flag's value at
   compile time:
   - `@AssumeTrueForR8` -- on boolean flags that are `ENABLED` and `READ_ONLY`
   - `@AssumeFalseForR8` -- on boolean flags that are `DISABLED` and `READ_ONLY`
   - Read-write flags have no such annotation, since their value can change
     at runtime.

3. **Direct read-only returns** are now unconditional in non-test builds
   (`Flags.java.template:55-59`).  Read-only getters return their compile-time
   value directly, while read-write flags delegate to `FEATURE_FLAGS`.  Finalized
   exported getters also carry `@android.annotation.ChecksSdkIntAtLeast`
   (`Flags.java.template:39`).

4. **Method naming** converts snake_case flag names to camelCase method names
   (for example, `ueventd_priority_subsystems` becomes
   `ueventdPrioritySubsystems()`).  Integer flags use `long` as their return
   type (`codegen/java.rs:277-283`).

5. **In test mode**, `Flags.java` exposes `setFeatureFlags()` and
   `unsetFeatureFlags()` methods for injecting test doubles.  Every getter
   delegates through `FEATURE_FLAGS` in test mode so tests can override
   read-only flags.

### 3.3.4  FeatureFlags.java -- The Interface

The generated interface declares one typed method per overridable flag
(`boolean` for boolean flags, `long` for integer flags):

```java
package com.android.init.flags;

@android.annotation.Hide
public interface FeatureFlags {
    @com.android.aconfig.annotations.AssumeTrueForR8
    boolean ueventdPrioritySubsystems();
}
```

This interface is the contract that both the production and test
implementations must satisfy.  In production builds, read-only flags are
omitted from `FeatureFlags` unless `preserve_legacy_impl_interface: true` is
set on the `java_aconfig_library` (see section 3.6.6).

### 3.3.5  FeatureFlagsImpl.java -- Runtime Resolution

The runtime implementation varies based on the storage backend.  The aconfig
tool selects among several templates:

**New storage (aconfigd-based)** -- template
`FeatureFlagsImpl.new_storage.java.template`:

```java
package com.example.flags;

import android.os.flagging.PlatformAconfigPackageInternal;
import android.util.Log;

@android.annotation.Hide
public final class FeatureFlagsImpl implements FeatureFlags {
    private static final String TAG = "FeatureFlagsImpl";
    private static volatile boolean isCached = false;
    private static boolean myReadWriteFlag = false;

    private void init() {
        try {
            PlatformAconfigPackageInternal reader =
                PlatformAconfigPackageInternal.load(
                    "com.example.flags", 0xABCD1234L);
            myReadWriteFlag = reader.getBooleanFlagValue(0);
        } catch (Exception e) {
            Log.e(TAG, e.toString());
        } catch (LinkageError e) {
            // For mainline modules on older devices
            Log.e(TAG, e.toString());
        }
        isCached = true;
    }

    @Override
    public boolean myReadWriteFlag() {
        if (!isCached) {
            init();
        }
        return myReadWriteFlag;
    }

    @Override
    public boolean myReadOnlyFlag() {
        return true;  // Baked at build time
    }
}
```

For platform containers (`system`, `system_ext`, `product`, `vendor`), the
implementation uses `PlatformAconfigPackageInternal`.  For non-platform
containers (APEX modules), it uses `AconfigPackageInternal`.  Both read
flag values from memory-mapped storage files under `/metadata/aconfig/`.

The **package fingerprint** (`0xABCD1234L`) is a SipHash13 over the package's
sorted flag names, used to verify that the correct storage file is being read.
When a package has activated grouped flags, `init()` also loads each referenced
group package using its own SipHash13 fingerprint
(`FeatureFlagsImpl.new_storage.java.template:40-71`).  Like `Flags.java`, the
generated `FeatureFlagsImpl` class carries `@android.annotation.Hide` in
Android 17 QPR2.

**Legacy DeviceConfig storage** -- template
`FeatureFlagsImpl.legacy_flag.internal.java.template`.  (Through Android 16 this
path used a separate `FeatureFlagsImpl.deviceConfig.java.template`.  Android 17
removed that file and moved the DeviceConfig runtime read into the
`legacy_flag.internal` template.  See section 3.3.9.)

```java
package com.example.flags;

import android.provider.DeviceConfig;

@android.annotation.Hide
public final class FeatureFlagsImpl implements FeatureFlags {

    @Override
    public boolean myReadWriteFlag() {
        try {
            return DeviceConfig.getBoolean(
                "my_namespace",
                Flags.FLAG_MY_READ_WRITE_FLAG,
                false);
        } catch (NullPointerException e) {
            throw new RuntimeException(
                "Cannot read value from namespace my_namespace "
                + "from DeviceConfig. It could be that the code "
                + "using flag executed before SettingsProvider "
                + "initialization. Please use fixed read-only flag "
                + "by adding is_fixed_read_only: true in flag "
                + "declaration.", e);
        }
    }

    @Override
    public boolean myReadOnlyFlag() {
        return true;  // Baked at build time
    }
}
```

The current DeviceConfig-backed implementation reads each flag individually
via `DeviceConfig.getBoolean()` on every call, with no caching.  Android 17
removed the older namespace-grouped `getProperties()` bulk-read template.

**Test mode** -- template `FeatureFlagsImpl.test_mode.java.template`:

```java
package com.example.flags;

@android.annotation.Hide
public final class FeatureFlagsImpl implements FeatureFlags {
    @Override
    public boolean myFlag() {
        throw new UnsupportedOperationException(
            "Method is not implemented.");
    }
}
```

In test mode, the real implementation throws on every access, forcing tests
to explicitly set flag values through the fake implementation.  This ensures
tests never accidentally depend on production flag values.

### 3.3.6  FakeFeatureFlagsImpl.java -- Test Double

The `FakeFeatureFlagsImpl` is generated whenever the library is not an
exported single-file library.  It is also not generated when the read-only Java
optimization has collapsed the package (see section 3.3.9).  It provides a
map-backed implementation for testing:

```java
package com.example.flags;

import java.util.HashMap;
import java.util.Map;
import java.util.function.Function;
import java.util.function.Predicate;

@android.annotation.Hide
public class FakeFeatureFlagsImpl extends CustomFeatureFlags {
    private final Map<String, Object> mFlagMap = new HashMap<>();
    private final FeatureFlags mDefaults;
    // Template literal: true when the library is exported
    private final boolean IS_EXPORTED = false;

    public FakeFeatureFlagsImpl() {
        this(null);
    }

    public FakeFeatureFlagsImpl(FeatureFlags defaults) {
        super(null);
        mDefaults = defaults;
        for (String flagName : getFlagNames()) {
            mFlagMap.put(flagName, null);
        }
    }

    @Override
    protected boolean getValue(String flagName,
                               Predicate<FeatureFlags> getter) {
        Object value = this.mFlagMap.get(flagName);
        if (value != null) {
            return (Boolean) value;
        }
        if (mDefaults != null) {
            return getter.test(mDefaults);
        }
        throw new IllegalArgumentException(flagName + " is not set");
    }

    @Override
    @SuppressWarnings("unchecked")
    protected <T> T getGenericValue(String flagName,
                                    Function<FeatureFlags, T> getter) {
        Object value = this.mFlagMap.get(flagName);
        if (value != null) {
            return (T) value;
        }
        if (mDefaults != null) {
            return getter.apply(mDefaults);
        }
        throw new IllegalArgumentException(flagName + " is not set");
    }

    public void setFlag(String flagName, boolean value) {
        setFlagInternal(flagName, value);
    }

    public void setFlag(String flagName, long value) {
        setFlagInternal(flagName, value);
    }

    private void setFlagInternal(String flagName, Object value) {
        if (!this.mFlagMap.containsKey(flagName) && !IS_EXPORTED) {
            throw new IllegalArgumentException(
                "no such flag " + flagName);
        }
        this.mFlagMap.put(flagName, value);
    }

    public void resetAll() {
        for (Map.Entry<String, Object> entry : mFlagMap.entrySet()) {
            entry.setValue(null);
        }
    }
}
```

In Android 17 QPR2, `mFlagMap` stores `Object` values rather than only
`Boolean` (`FakeFeatureFlagsImpl.java.template:16`).  The added
`getGenericValue()` and `setFlag(String, long)` methods support integer flags
alongside boolean flags.  This class enables unit tests to set flag values
without a running system or `DeviceConfig` provider.

### 3.3.7  CustomFeatureFlags.java -- Delegation Wrapper

The `CustomFeatureFlags` class provides a delegation pattern allowing
callers to inject custom flag resolution logic:

```java
package com.example.flags;

import java.util.function.BiFunction;
import java.util.function.BiPredicate;
import java.util.function.Function;
import java.util.function.Predicate;

@android.annotation.Hide
public class CustomFeatureFlags implements FeatureFlags {
    private BiPredicate<String, Predicate<FeatureFlags>> mGetValueImpl;
    private BiFunction<String, Function<FeatureFlags, ?>, ?>
        mGetGenericValueImpl;

    public CustomFeatureFlags(
            BiPredicate<String, Predicate<FeatureFlags>> getValueImpl) {
        mGetValueImpl = getValueImpl;
    }

    @Override
    public boolean myFlag() {
        return getValue(Flags.FLAG_MY_FLAG,
            FeatureFlags::myFlag);
    }

    public boolean isFlagReadOnlyOptimized(String flagName) {
        if (mReadOnlyFlagsSet.contains(flagName) &&
            isOptimizationEnabled()) {
            return true;
        }
        return false;
    }

    @com.android.aconfig.annotations.AssumeTrueForR8
    private boolean isOptimizationEnabled() {
        return true;  // false in test mode, true otherwise
    }

    protected boolean getValue(String flagName,
                               Predicate<FeatureFlags> getter) {
        return mGetValueImpl.test(flagName, getter);
    }

    protected <T> T getGenericValue(String flagName,
                                    Function<FeatureFlags, T> getter) {
        // Invokes mGetGenericValueImpl for non-boolean flags
    }
}
```

In Android 17 QPR2, the read-only Java optimization is always enabled in
non-test builds (`CustomFeatureFlags.java.template:65-67`).  The earlier
`RELEASE_ACONFIG_OPTIMIZE_READ_ONLY_JAVA` build flag launched and was removed.
`isOptimizationEnabled()` now returns `false` in test mode and `true`
otherwise, while `@AssumeTrueForR8` still lets R8 fold read-only checks.
Non-boolean flags delegate through `getGenericValue()` using a second
`BiFunction` constructor parameter (`CustomFeatureFlags.java.template:29-40,75-80`).

### 3.3.8  ExportedFlags.java -- Simplified External API

For exported flag libraries (`mode: "exported"`, when Soong additionally
passes `--single-exported-file true`), the aconfig tool generates
`ExportedFlags.java` *instead of* `Flags.java`, `CustomFeatureFlags.java`, and
`FakeFeatureFlagsImpl.java` (`codegen/java.rs:160-173`).  Omitting `Flags.java`
in Android 17 QPR2 avoids compilation conflicts for external consumers that
expect only `ExportedFlags.java`.  Soong passes `--single-exported-file true`
in the exported-flags library rule; it is a CLI flag of `aconfig
create-java-lib`, not a `java_aconfig_library` property.  The emitted set is
`FeatureFlags.java`, `FeatureFlagsImpl.java`, and `ExportedFlags.java`.  The
generated class provides a simplified API for apps built outside the platform:

```java
// Generated: ExportedFlags.java
package com.example.flags;

import android.os.Build;
import android.os.flagging.AconfigPackage;
import android.util.Log;

public final class ExportedFlags {

    private static volatile boolean isCached = false;
    private static boolean myExportedFlag = false;

    private ExportedFlags() {}

    private void init() {
        // Loads the package's flags via
        // AconfigPackage.load("com.example.flags") and
        // reader.getBooleanFlagValue(...), then sets isCached
        // ...
    }

    @androidx.annotation.ChecksSdkIntAtLeast(api=36)
    public static boolean myExportedFlag() {
        if (Build.VERSION.SDK_INT >= 36) {
            return true;  // Finalized at API level 36
        }
        if (!featureFlags.isCached) {
            featureFlags.init();
        }
        return featureFlags.myExportedFlag;
    }

    private static ExportedFlags featureFlags = new ExportedFlags();
}
```

This class is self-contained: it never references `Flags`, instead caching
values read through `AconfigPackage` in a private static self-instance.  When a
flag belongs to an active group, `init()` loads the group's `AconfigPackage`
and reads the group flag instead (`ExportedFlags.java.template:25-34`).  Its
accessors include SDK version checks for finalized flags, preserving backward
compatibility across Android versions.  In single-exported-file mode,
`FeatureFlags` and `FeatureFlagsImpl` are annotated `@Deprecated` to encourage
migration to `ExportedFlags`.

The SDK level baked into the check is the API level at which the flag was
actually finalized.  `ApiLevel::conditional()` in
`build/make/tools/aconfig/convert_finalized_flags/src/lib.rs` builds this
condition from finalized-flags records (such as
`prebuilts/sdk/<N>/finalized-flags.txt`).  For API levels at or above Baklava,
the generated condition checks both major and minor SDK versions:
`Build.VERSION.SDK_INT >= 36 && Build.VERSION.SDK_INT_FULL >= <level>`.  Here
`SDK_INT_FULL` encodes the minor version with a multiplier of 100000.

In Android 17 QPR2, minor-SDK support and `@ChecksSdkIntAtLeast` annotations
are both unconditional.  The earlier `RELEASE_ACONFIG_SUPPORT_MINOR_SDK` and
`RELEASE_ACONFIG_GENERATE_CHECKS_SDK_ANNOTATION` build flags launched and were
removed.  `convert_finalized_flags/Android.bp:20` hardcodes the
`support_minor_sdk` Cargo feature, and `ExportedFlags.java.template:50` always
emits `@androidx.annotation.ChecksSdkIntAtLeast` on finalized exported getters.

### 3.3.9  FeatureFlagsImpl Template Selection

The aconfig Java codegen selects from four `FeatureFlagsImpl` templates.  The
choice depends on the code generation mode, whether the library is exported, and
which storage backend the package uses.  The selection logic in
`add_feature_flags_impl_template()` (`codegen/java.rs`) is:

1. **Test mode** (checked first, overrides everything else) -- uses
   `FeatureFlagsImpl.test_mode.java.template` (throws on every access).
2. **Exported library** -- uses `FeatureFlagsImpl.exported.java.template`.
   Exported codegen always relies on new storage; the generator asserts that
   exported flags do not use the DeviceConfig backend.
3. **DeviceConfig storage** (`use_device_config`, non-exported) -- uses
   `FeatureFlagsImpl.legacy_flag.internal.java.template`, which reads each flag
   via `DeviceConfig.getBoolean()` (or `DeviceConfig.getLong()` for integers).
4. **New aconfigd storage** (the default, non-exported) -- uses
   `FeatureFlagsImpl.new_storage.java.template`, which reads from memory-mapped
   files via `PlatformAconfigPackageInternal` / `AconfigPackageInternal`.

Android 17 removed the previously separate
`FeatureFlagsImpl.deviceConfig.java.template`; the DeviceConfig path shares
`legacy_flag.internal`.  Android 17 QPR2 splits C++ test codegen into its own
`cpp_test_source_file.template` (`codegen/cpp.rs:96-99`).  The complete
template inventory in `build/make/tools/aconfig/aconfig/templates/` (14 files)
is:

```
CustomFeatureFlags.java.template
ExportedFlags.java.template
FakeFeatureFlagsImpl.java.template
FeatureFlags.java.template
FeatureFlagsImpl.exported.java.template
FeatureFlagsImpl.legacy_flag.internal.java.template
FeatureFlagsImpl.new_storage.java.template
FeatureFlagsImpl.test_mode.java.template
Flags.java.template
cpp_exported_header.template
cpp_source_file.template
cpp_test_source_file.template
rust.template
rust_test.template
```

The template engine used is `TinyTemplate` (a Rust crate), with
template directives like `{{ if condition }}`, `{{ for item in list }}`,
and `{variable}` substitution.

Because read-only Java optimization and impl-interface removal are now the
default behavior in non-test builds, read-only getters in `Flags.java` return
their default values directly.  Unless `preserve_legacy_impl_interface: true`
is set on the `java_aconfig_library` (see section 3.6.6), a package with only
read-only flags collapses down to a single `Flags` class.  `FeatureFlags`,
`FeatureFlagsImpl`, `CustomFeatureFlags`, and `FakeFeatureFlagsImpl` are not
emitted.  A companion `RELEASE_ACONFIG_OPTIMIZE_READ_WRITE_JAVA` build flag is
declared (`bool_value: false`) in
`build/release/flag_declarations/RELEASE_ACONFIG_OPTIMIZE_READ_WRITE_JAVA.textproto`.
It targets direct static-field reads of read-write flags, but its codegen
changes were reverted before Android 17 QPR2.  Section 3.10 summarizes these
evolutions.

### 3.3.10  C++ Code Generation

For C++, the generated code follows a provider pattern.  The header declares
an abstract `flag_provider_interface` with virtual methods for each flag:

```cpp
// Generated: com_android_aconfig_test.h

#pragma once

#ifndef COM_ANDROID_ACONFIG_TEST
#define COM_ANDROID_ACONFIG_TEST(FLAG) \
    COM_ANDROID_ACONFIG_TEST_##FLAG
#endif

#ifndef COM_ANDROID_ACONFIG_TEST_ENABLED_FIXED_RO
#define COM_ANDROID_ACONFIG_TEST_ENABLED_FIXED_RO true
#endif

#ifdef __cplusplus

#include <memory>

namespace com::android::aconfig::test {

class flag_provider_interface {
public:
    virtual ~flag_provider_interface() = default;
    virtual bool enabled_fixed_ro() = 0;
    virtual bool disabled_rw() = 0;
};

extern std::unique_ptr<flag_provider_interface> provider_;

// Fixed read-only: resolved at compile time via macro
constexpr inline bool enabled_fixed_ro() {
    return COM_ANDROID_ACONFIG_TEST_ENABLED_FIXED_RO;
}

// Read-write: delegates to provider at runtime
inline bool disabled_rw() {
    return provider_->disabled_rw();
}

}  // namespace com::android::aconfig::test

extern "C" {
#endif

bool com_android_aconfig_test_enabled_fixed_ro();
bool com_android_aconfig_test_disabled_rw();

#ifdef __cplusplus
}
#endif
```

Key design decisions in the C++ codegen:

1. **Fixed read-only flags** become `constexpr` inline functions that
   return a preprocessor macro value.  This enables the compiler to
   eliminate dead code at compile time.

2. **Read-write flags** go through a `provider_` pointer that is
   initialized at runtime from memory-mapped storage.  In Android 17 QPR2,
   `codegen/cpp.rs:96-99` splits production and test implementations into
   `cpp_source_file.template` and `cpp_test_source_file.template`.

3. **Integer flags** generate `int64_t` accessors in Android 17 QPR2
   (`codegen/cpp.rs:206-214`).  Read-write integer values are fetched via
   `get_int64_flag_value` and cached in `std::atomic_int64_t` slots initialized
   to `INT64_MIN`.  Test mode stores overrides in an `i64_overrides_` map.

4. **C-linkage functions** (`extern "C"`) are provided for consumption
   from C code and JNI.

5. **`[[clang::no_destroy]]`** annotation is applied to the provider
   pointer to avoid destruction-order issues in thread-safe contexts.  Note
   that `build/release/flag_declarations/RELEASE_ACONFIG_CPP_LAZY_INIT.textproto`
   declares an off-by-default (`bool_value: false`) build flag intended to
   eliminate static initializers via lazy provider loading.  However, the
   corresponding `--lazy-init` C++ codegen and Soong wiring were reverted
   before `android-17.0.0_r2`, so `provider_` remains statically initialized.

6. **Testing helpers:** In test mode, each flag gets a setter (`void
   disabled_rw(bool val)` or `int64_t`) and `reset_flags()`.  Production
   headers also expose `get_flag_provider_for_internal_testing(storage_dir)`
   (`cpp_exported_header.template:79`) so integration harnesses can read from a
   custom storage directory on debuggable (`ro.debuggable=1`) builds.

### 3.3.11  Rust Code Generation

For Rust, the generated code uses a provider pattern similar to C++:

```rust
// Generated: src/lib.rs

pub fn enabled_fixed_ro() -> bool {
    true  // Fixed read-only
}

pub fn disabled_rw() -> bool {
    // Read from storage via provider
    PROVIDER.disabled_rw()
}
```

In Android 17 QPR2, Rust codegen supports `i64` integer flags via
`get_int64_flag_value` and `int_start_index` (`codegen/rust.rs:147-152`).  It
also computes SipHash13 package fingerprints unconditionally
(`commands.rs:565-571`) and supports late-resolution group package lookups
(`rust.template:53-99`).  Like C++, production Rust libraries expose
`get_flag_provider_for_internal_testing(storage_dir)` (`rust.template:163-165`)
for custom storage directories.

In test mode, Rust flags use a single global provider.  It is a `static PROVIDER:
Mutex<FlagProvider>` that holds `bool_overrides` and `i64_overrides` maps.
Tests set overrides with the generated `set_<flag>()` functions and clear them
with `reset_flags()`.  Every getter and setter goes through
`PROVIDER.lock().unwrap()`, so overrides are shared across threads under the
mutex rather than stored per-thread.

### 3.3.12  The Code Generation Pipeline

The complete pipeline flows from declarations to generated libraries.

#### End-to-End Code Generation Pipeline

```mermaid
flowchart TB
    A[".aconfig file"] --> B["aconfig_declarations<br/>(Soong module)"]
    V[".values overrides"] --> VS["aconfig_values<br/>(Soong module)"]
    VS --> VSet["aconfig_value_set<br/>(Soong module)"]
    VSet --> RC["RELEASE_ACONFIG_VALUE_SETS<br/>(release config)"]
    RC --> B

    B -->|"create-cache"| Cache["aconfig-cache.pb"]

    Cache --> JL["java_aconfig_library<br/>(Soong module)"]
    Cache --> CL["cc_aconfig_library<br/>(Soong module)"]
    Cache --> RL["rust_aconfig_library<br/>(Soong module)"]

    JL -->|"create-java-lib"| JSrc["Java source .jar"]
    CL -->|"create-cpp-lib"| CSrc[".h + .cc files"]
    RL -->|"create-rust-lib"| RSrc["lib.rs"]

    JSrc --> App["Your Java/Kotlin module"]
    CSrc --> NApp["Your C++ module"]
    RSrc --> RApp["Your Rust module"]

    style A fill:#e1f5fe
    style V fill:#e1f5fe
    style Cache fill:#fff9c4
    style JSrc fill:#c8e6c9
    style CSrc fill:#c8e6c9
    style RSrc fill:#c8e6c9
```

---

## 3.4  Flag Storage and Runtime

### 3.4.1  Storage Architecture Overview

The aconfig system supports two storage backends for runtime flag resolution.
During `create-cache`, `aconfig` assigns each flag's backend in
`metadata.storage`.

#### New aconfigd Storage vs. Legacy DeviceConfig Storage

```mermaid
flowchart TB
    subgraph "New Storage (aconfigd)"
        A1["Build: aconfig create-storage"] --> A2["Binary files:<br/>package_map, flag_map,<br/>flag_val, flag_info"]
        A2 --> A3["aconfigd-system<br/>(init service)"]
        A3 --> A4["/metadata/aconfig/<br/>mmap'd files"]
        A4 --> A5["Generated code<br/>(PlatformAconfigPackageInternal)"]
    end

    subgraph "Legacy Storage (DeviceConfig)"
        B1["SettingsProvider<br/>database"] --> B2["DeviceConfig API"]
        B2 --> B3["Generated code<br/>(DeviceConfig.getBoolean)"]
    end

    style A4 fill:#c8e6c9
    style B1 fill:#fff9c4
```

### 3.4.2  New Storage: aconfigd and Memory-Mapped Files

The new storage system was introduced to address performance and boot-time
limitations of the DeviceConfig approach.  It consists of four binary file
types, generated at build time by `aconfig create-storage`:

| File Type       | Content                                                       |
|-----------------|---------------------------------------------------------------|
| `package_map`   | Maps package names to their offset ranges in the flag files   |
| `flag_map`      | Maps flag names (within a package) to offsets in flag_val     |
| `flag_val`      | Compact array of boolean values (plus v4 64-bit integers)     |
| `flag_info`     | Metadata about each flag (permissions, attributes)            |

The `storage_file_info` proto in
`build/make/tools/aconfig/aconfig_storage_file/protos/aconfig_storage_metadata.proto`
records the location, container, and version of each generated storage file (as
used in `storage_records.pb`).  The binary layouts themselves are defined in the
Rust modules covered in section 3.4.4:

```protobuf
message storage_file_info {
  optional uint32 version = 1;
  optional string container = 2;
  optional string package_map = 3;
  optional string flag_map = 4;
  optional string flag_val = 5;
  optional string flag_info = 6;
  optional int64 timestamp = 7;
}
```

At boot time, the `aconfigd-system` service initializes the storage.  In
Android 17 `aconfigd-system` is a pure-Rust binary (a `rust_binary` Soong module
in `system/server_configurable_flags/aconfigd/Android.bp`).  The earlier
`enable_full_rust_system_aconfigd` migration flag has been removed.  This is because the Rust
daemon is now the only implementation.

```
# From system/server_configurable_flags/aconfigd/aconfigd.rc

service early_system_aconfigd_platform_init
    /system/bin/aconfigd-system early-platform-init
    class core
    user system
    group system
    oneshot
    disabled
    file /dev/kmsg w

on early-init
    mkdir /metadata/aconfig 0775 root system
    mkdir /metadata/aconfig/flags 0770 root system
    mkdir /metadata/aconfig/maps 0775 root system
    mkdir /metadata/aconfig/boot 0775 root system
    exec_start early_system_aconfigd_platform_init

on property:sys.boot_completed=1
    rm /metadata/aconfig/flags/boot_count.pb
```

The same `mkdir` block also runs under an `on post-fs` trigger, which then
`exec_start`s the `system_aconfigd_platform_init` service.  The
`early-platform-init` entry point checks `enable_earlier_aconfigd()` (enabled
and `READ_ONLY` since `cp1a`).  It writes an `/metadata/aconfig/early_init_done`
marker once it succeeds so platform storage is ready earlier in boot.  When
boot completes (`sys.boot_completed=1`), `init` deletes
`/metadata/aconfig/flags/boot_count.pb` (`aconfigd.rc:40-41`) to clear the
boot-loop counter described in section 3.4.7.

The storage files are memory-mapped read-only by client processes.  The
constant `STORAGE_LOCATION` in `aconfig_storage_read_api/src/lib.rs`
(line 63) defines the root path:

```rust
pub const STORAGE_LOCATION: &str = "/metadata/aconfig";
```

### 3.4.3  Storage Read API

The `aconfig_storage_read_api` crate provides four core functions for
reading from the memory-mapped storage files.  The three lookup functions
do not take a container name -- they operate on a mapped file handle first
obtained from `get_mapped_storage_file(container, file_type)`:

```rust
// Map a container's storage file of the given type
pub unsafe fn get_mapped_storage_file(
    container: &str, file_type: StorageFileType
) -> Result<Mmap>

// 1. Get package read context (package offset info)
pub fn get_package_read_context(
    file: &Mmap, package: &str
) -> Result<Option<PackageReadContext>>

// 2. Get flag read context (flag offset within package)
pub fn get_flag_read_context(
    file: &Mmap, package_id: u32, flag: &str
) -> Result<Option<FlagReadContext>>

// 3. Read a boolean flag value at an index
pub fn get_boolean_flag_value(
    file: &[u8], index: u32
) -> Result<bool>

// 4. Get storage file version
pub fn get_storage_file_version(
    file_path: &str
) -> Result<u32>
```

Android 17 added a fifth core reader, `get_int64_flag_value(file, index) ->
Result<i64>`, alongside `get_flag_attribute` for reading flag info bits.
Android 17 QPR2 extends integer-flag support across the full low-level storage
stack.  `aconfig_storage_read_api/src/lib.rs:222-226,252` exports
`Int64FlagValueQueryCXX` and `get_int64_flag_value_cxx` over `cxx::bridge`.
`aconfig_storage_write_api/src/lib.rs:71-80` adds `set_int64_flag_value`.

In Java, the storage-file reader under
`build/make/tools/aconfig/aconfig_storage_file/srcs/android/aconfig/storage/`
also parses v4 files (`FlagValueList.getInt64(int)` at lines 41-49).  However,
the higher-level runtime wrappers `AconfigPackage`, `AconfigPackageInternal`,
and `PlatformAconfigPackageInternal` still expose only `getBooleanFlagValue()`
in Android 17 QPR2.  These low-level APIs are for generated code only;
application developers should never call them directly.

The read path for a single flag:

```mermaid
sequenceDiagram
    participant App as Application Code
    participant Flags as Flags.java
    participant Impl as FeatureFlagsImpl
    participant Reader as AconfigPackageInternal
    participant Storage as /metadata/aconfig/

    App->>Flags: Flags.myFlag()
    Flags->>Impl: FEATURE_FLAGS.myFlag()

    alt First access (not cached)
        Impl->>Reader: load(package, fingerprint)
        Reader->>Storage: mmap(package_map)
        Reader->>Storage: mmap(flag_map)
        Reader->>Storage: mmap(flag_val)
        Reader-->>Impl: flag values
        Impl->>Impl: Cache values locally
    end

    Impl-->>Flags: true/false
    Flags-->>App: true/false
```

### 3.4.4  Storage File Internals

The four binary storage files use a versioned format with hash-table-based
lookups.  The format is spread across the `aconfig_storage_file` crate under
`build/make/tools/aconfig/aconfig_storage_file/`.  `src/lib.rs` holds the version
constants, the `HASH_PRIMES` table, and the `StoredFlagType` / `FlagValueType`
enums.  Each file's node layout lives beside its reader: `PackageTableNode` in
`src/package_table.rs`, `FlagTableNode` in `src/flag_table.rs`, and
`FlagInfoBit` in `src/flag_info.rs`.

**Package Map** (`package_map`):

The package map uses a hash table to map package names to their metadata.
Each entry contains:

```rust
pub struct PackageTableNode {
    pub package_name: String,        // e.g., "com.android.init.flags"
    pub package_id: u32,             // Unique ID within this container
    pub fingerprint: u64,            // SipHash13 of flag names (v2+)
    pub redact_exported_reads: bool, // v3: redact exported-flag reads
    pub boolean_start_index: u32,    // Offset into flag_val for this package
    pub int_start_index: u32,        // v4: offset of this package's int flags
    pub next_offset: Option<u32>,    // Hash collision chain
}
```

The `int_start_index` field is new in Android 17's version-4 format (it is only
serialized when the v4 writer is selected).  It gives the offset of the
package's first integer flag, like `boolean_start_index` for booleans.

The hash table size is chosen from a set of prime numbers
(`HASH_PRIMES` array) to minimize collisions:

```rust
pub(crate) const HASH_PRIMES: [u32; 29] = [
    7, 17, 29, 53, 97, 193, 389, 769, 1543, 3079,
    6151, 12289, 24593, 49157, 98317, 196613, ...
];
```

**Flag Map** (`flag_map`):

The flag map uses a separate hash table to map (package_id, flag_name)
pairs to flag metadata:

```rust
pub struct FlagTableNode {
    pub package_id: u32,
    pub flag_name: String,
    pub flag_type: StoredFlagType,  // ReadOnlyBoolean, ReadWriteBoolean,
                                     // FixedReadOnlyBoolean
    pub flag_index: u16,            // Index within the package's range
    pub next_offset: Option<u32>,
}
```

The `flag_type` distinguishes between:

- `ReadOnlyBoolean` -- value set at build time, not overridable at runtime
- `ReadWriteBoolean` -- value can be overridden at runtime
- `FixedReadOnlyBoolean` -- value permanently fixed, enables compiler
  optimizations

Android 17's version-4 format adds three integer counterparts to the
`StoredFlagType` enum: `ReadWriteInt64`, `ReadOnlyInt64`, and
`FixedReadOnlyInt64`.  It also adds a `FlagValueType` enum (`Boolean`, `Int64`)
that classifies how the value is stored.  These variants are only used when the
v4 parser is enabled.

**Flag Value** (`flag_val`):

In versions 1 through 3, `flag_val` is a compact array of boolean values.  Each
boolean flag occupies one byte for direct random access without bit masking.
Version 4 (`flag_value.rs:30-39,184-218`) extends `FlagValueHeader` with
`num_int_flags` and `int_value_offset` and appends an 8-byte little-endian
`i64` array after the booleans:

```
[0: header][boolean_value_offset: 1-byte booleans][int_value_offset: 8-byte LE i64 values]

boolean byte offset = header.boolean_value_offset + package.boolean_start_index + flag.flag_index
int64 byte offset   = header.int_value_offset + (package.int_start_index + flag.flag_index) * 8
```

`get_offset_for_boolean_flag()` checks that boolean offsets stay below
`int_value_offset` in v4 files.  `get_offset_for_int_flag()` first calls
`check_int_flag_support(version)` (requiring `INT_FLAG_MIN_VERSION = 4` in
`aconfig_storage_file/src/lib.rs:62-87`) and verifies all 8 bytes fit within
`file_size`.  The Java storage-file classes mirror this v4 layout in
`FlagType.java:21-26`, `PackageTable.java:153,209-222`, `FlagTable.java:191-201`,
and `FlagValueList.java:41-49,75-78`.

**Flag Info** (`flag_info`):

The flag info file stores attribute bitmasks for each flag:

```rust
pub enum FlagInfoBit {
    HasServerOverride = 1 << 0,  // 0x01
    IsReadWrite       = 1 << 1,  // 0x02
    HasLocalOverride  = 1 << 2,  // 0x04
}
```

These bits track whether a flag is read-write and whether it has been
overridden by server-side configuration or local `aflags` commands.  In v4,
`FlagInfoHeader` (`flag_info.rs:30-39,182-193`) adds `num_int_flags` and
`int_flag_offset`, and `FlagInfoList` separates `boolean_nodes` from
`int_nodes`.

**Storage file versions** are encoded as the first four bytes of each
file.  The current version scheme:

| Version | Features                                              |
|---------|-------------------------------------------------------|
| 1       | Basic package/flag maps and value storage              |
| 2       | Added package fingerprints (SipHash13 of flag names)   |
| 3       | Added exported read redaction support                  |
| 4       | Added integer flags (`int64` values, Android 17 / QPR2) |

The default write version remains 2 (`DEFAULT_FILE_VERSION`, controlled by
`RELEASE_ACONFIG_STORAGE_VERSION`).  The maximum supported read version is
conditional (`aconfig_storage_file/src/lib.rs:62-68`):
`MAX_SUPPORTED_FILE_VERSION = if cfg!(enable_parse_v4) { INT_FLAG_MIN_VERSION }
else { 3 }`.  In Android 17 QPR2, `RELEASE_ACONFIG_PARSE_V4` is enabled in
`trunk_staging`
(`build/release/flag_values/trunk_staging/RELEASE_ACONFIG_PARSE_V4.textproto`)
so parsers accept v4 files.  However, `RELEASE_ACONFIG_STORAGE_VERSION` stays
`"2"` by default because the default storage-version bump to `"4"` was reverted
before `android-17.0.0_r2`.

### 3.4.5  Package Fingerprint

Each package has a fingerprint computed using SipHash13 (from
`aconfig_storage_file/src/sip_hasher13.rs`).  The fingerprint is
computed from the sorted list of flag names within the package.  It
serves two purposes:

1. **Integrity verification:** generated code includes the fingerprint
   and verifies it at runtime against the storage file, detecting
   mismatches between code and storage.

2. **Cache invalidation:** if a flag is added or removed from a
   package, the fingerprint changes, ensuring the generated code
   re-reads from storage.

The fingerprint appears in generated code as a hex literal:

```java
PlatformAconfigPackageInternal reader =
    PlatformAconfigPackageInternal.load(
        "com.example.flags", 0xABCD1234L);
```

### 3.4.6  CXX Interop Layer

The storage read API is implemented in Rust but needs to be callable from
C++ (for `cc_aconfig_library` generated code).  The `aconfig_storage_read_api`
crate uses `cxx::bridge` to generate C++ bindings:

```rust
#[cxx::bridge]
mod ffi {
    pub struct PackageReadContextQueryCXX {
        pub query_success: bool,
        pub error_message: String,
        pub package_exists: bool,
        pub package_id: u32,
        pub boolean_start_index: u32,
        pub int_start_index: u32,
        pub fingerprint: u64,
    }

    pub struct FlagReadContextQueryCXX {
        pub query_success: bool,
        pub error_message: String,
        pub flag_exists: bool,
        pub flag_type: u16,
        pub flag_index: u16,
    }

    pub struct BooleanFlagValueQueryCXX {
        pub query_success: bool,
        pub error_message: String,
        pub flag_value: bool,
    }

    pub struct Int64FlagValueQueryCXX {
        pub query_success: bool,
        pub error_message: String,
        pub flag_value: i64,
    }

    extern "Rust" {
        pub fn get_package_read_context_cxx(
            file: &[u8], package: &str,
        ) -> PackageReadContextQueryCXX;

        pub fn get_flag_read_context_cxx(
            file: &[u8], package_id: u32, flag: &str,
        ) -> FlagReadContextQueryCXX;

        pub fn get_boolean_flag_value_cxx(
            file: &[u8], offset: u32,
        ) -> BooleanFlagValueQueryCXX;

        pub fn get_int64_flag_value_cxx(
            file: &[u8], offset: u32,
        ) -> Int64FlagValueQueryCXX;
    }
}
```

Each query returns a result struct with an explicit `query_success` field and
`error_message` (`aconfig_storage_read_api/src/lib.rs:185-260`).  This avoids
Rust's `Result` type, which does not translate directly across the FFI
boundary.  `flag_type` is encoded as a `u16` for C++ compatibility, and
`Int64FlagValueQueryCXX` adds C++ access to v4 `i64` values.

### 3.4.7  The aconfigd Service Architecture

The `aconfigd` service is split into two binaries for security and
updatability:

| Binary               | Location                                          | Purpose                        |
|----------------------|---------------------------------------------------|--------------------------------|
| `aconfigd-system`    | `/system/bin/aconfigd-system`                     | Platform flag initialization   |
| `aconfigd-mainline`  | `/apex/com.android.configinfrastructure/bin/`     | Mainline module flag handling  |

The system instance runs as three separate one-shot services defined
in `system/server_configurable_flags/aconfigd/aconfigd.rc`:

```
service early_system_aconfigd_platform_init
    /system/bin/aconfigd-system early-platform-init
    class core
    user system
    group system
    oneshot
    disabled

service system_aconfigd_platform_init
    /system/bin/aconfigd-system platform-init
    class core
    user system
    group system
    oneshot
    disabled

service system_aconfigd_socket_service
    /system/bin/aconfigd-system start-socket
    class core
    user system
    group system
    oneshot
    disabled
    socket aconfigd_system stream 666 system system
```

**Boot sequence:**

```mermaid
sequenceDiagram
    participant Init as init
    participant Early as early_system_aconfigd
    participant AconfigD as system_aconfigd
    participant Socket as aconfigd_socket

    Note over Init: early-init phase
    Init->>Init: mkdir /metadata/aconfig/*
    Init->>Early: exec_start early-platform-init
    Early->>Early: Initialize platform<br/>storage files
    Early->>Early: Write early_init_done marker
    Early-->>Init: Done

    Note over Init: post-fs phase
    Init->>AconfigD: exec_start platform-init
    alt early_init_done marker present
        AconfigD->>AconfigD: Skip init, remove marker
    else marker absent
        AconfigD->>AconfigD: Initialize platform<br/>storage files
    end
    AconfigD-->>Init: Done

    Note over Init: Later (socket service)
    Init->>Socket: start-socket
    Socket->>Socket: Listen on<br/>aconfigd_system socket
    Socket->>Socket: Handle override requests
```

The early-init step (guarded by the `enable_earlier_aconfigd` flag) runs the
platform storage initialization -- `aconfigd_commands::platform_init()` -- and
writes an `/metadata/aconfig/early_init_done` marker on success.  The post-fs
`platform-init` command is then only a fallback.  When the marker is present, it
skips initialization (and deletes the marker).  It runs again only if early
init failed, as in the first boot after a data wipe
(`system/server_configurable_flags/aconfigd/src/main.rs`).

The socket service handles runtime flag override requests.  Internally (from
`system/server_configurable_flags/aconfigd/src/aconfigd_commands.rs`), it creates
an `Aconfigd` instance and processes requests through a Unix domain socket:

```rust
const ACONFIGD_SOCKET: &str = "aconfigd_system";
const ACONFIGD_ROOT_DIR: &str = "/metadata/aconfig";
const STORAGE_RECORDS: &str =
    "/metadata/aconfig/storage_records.pb";
const PLATFORM_STORAGE_RECORDS: &str =
    "/metadata/aconfig/platform_storage_records.pb";
const ACONFIGD_SOCKET_BACKLOG: i32 = 8;

pub fn start_socket() -> Result<()> {
    let fd = sockets::android_get_control_socket(ACONFIGD_SOCKET)?;
    // ... unsafe { libc::listen(fd.as_raw_fd(),
    //              ACONFIGD_SOCKET_BACKLOG) } ...
    let listener = UnixListener::from(fd);

    let storage_records = PLATFORM_STORAGE_RECORDS;

    let mut aconfigd = Aconfigd::new(
        Path::new(ACONFIGD_ROOT_DIR),
        Path::new(storage_records));
    aconfigd.initialize_from_storage_record()?;

    for stream in listener.incoming() {
        match stream {
            Ok(mut stream) => {
                if let Err(errmsg) = aconfigd
                    .handle_socket_request_from_stream(&mut stream)
                {
                    error!("failed to handle socket \
                        request: {:?}", errmsg);
                }
            }
            Err(errmsg) => {
                error!("failed to listen for an incoming \
                    message: {:?}", errmsg);
            }
        }
    }
    Ok(())
}
```

Note that a failed request is logged rather than propagated: one malformed or
rejected override cannot take the daemon's accept loop down with it.

In Android 17 QPR2, the split between platform and Mainline daemons is
unconditional.  The legacy `enable_aconfig_storage_daemon` flag was deleted
from `new_aconfig_storage.aconfig` and all runtime checks.  Runtime checks for
`enable_aconfigd_from_mainline` were also removed across
`system/server_configurable_flags`, `frameworks/base`, and
`packages/modules/ConfigInfrastructure` (leaving only an unused declaration in
`build/make/tools/aconfig/aconfig_flags/flags.aconfig:11-16`).
`aconfigd-system` now always uses `platform_storage_records.pb`
(`aconfigd_commands.rs:45,76`), while `aconfigd-mainline` uses
`/metadata/aconfig/mainline_storage_records.pb`
(`packages/modules/ConfigInfrastructure/aconfigd/src/aconfigd_commands.rs:27`).

**Early-boot loop counter (scaffolded, off by default):** Android 17 QPR2 adds
boot-loop tracking to `Aconfigd::initialize_platform_storage()` in
`packages/modules/ConfigInfrastructure/aconfigd/src/aconfigd.rs:153-157,678-712`.
This path is gated off by default behind
`com.android.aconfig_new_storage.enable_boot_loop_detector`
(`system/server_configurable_flags/aconfigd/new_aconfig_storage.aconfig:77-83`,
`is_fixed_read_only: true`).  When enabled, `check_and_increment_boot_count()`
reads `/metadata/aconfig/flags/boot_count.pb` (`BootLoopMetadata` in
`packages/modules/ConfigInfrastructure/aconfigd/proto/aconfigd.proto:65-68`),
resets `boot_count` to `0` if `build_fingerprint` changed, increments the
counter by 1, and writes it back.  Once `boot_count >= 3`, it logs a warning
while leaving the recovery action blank in QPR2 (`aconfigd.rs:705-708`).  On a
healthy boot, `init` removes `/metadata/aconfig/flags/boot_count.pb` when
`sys.boot_completed=1` (`aconfigd.rc:40-41`).

During platform initialization, `apply_staged_ota_flags()` adds a bugfix flag,
`writeback_unstaged_ota_flags` (enabled and `READ_ONLY` in `cp4a` and
`trunk_staging`).  When enabled, it writes failed non-read-only OTA overrides
back to `/metadata/aconfig/flags/ota.pb` instead of dropping them
(`storage_files_manager.rs:452-467`).

**Bootloader and kernel-cmdline flag sync:** `aconfigd` can also propagate
next-boot flag overrides to the bootloader for flags that shape kernel startup.
The `com.android.aconfig_new_storage.enable_bootloader_sync` flag
(`system/server_configurable_flags/aconfigd/new_aconfig_storage.aconfig:52-58`)
gates this path and ships `ENABLED` and `READ_ONLY` in `cp3a` and `cp4a`
(`build/release/aconfig/cp3a/com.android.aconfig_new_storage/enable_bootloader_sync_flag_values.textproto:1-6`).
When `enable_bootloader_sync()` is true, `StorageFilesManager::update_bootloader()`
(`packages/modules/ConfigInfrastructure/aconfigd/src/storage_files_manager.rs:606-666`)
reads the `kcmdline.loaded` system property.

If `kcmdline.loaded` equals `"1"`, `update_bootloader()` walks the
`kcmdline_flags` mapping (lines 622-623) for bootloader-consumed flags such as
`com.android.kcmdline.rust_binder`
(`system/extras/kcmdlinectrl/kcmdline.aconfig:1-8`). For each flag, it resolves
the next-boot value in precedence order: `local_value`, then `server_value`,
then `default_value`. It maps `"true"` to `"rust"` and other values to
`"unset"`, then updates `kcmdline.binder` when the property differs. That
property update triggers `kcmdlinectrl store binder`
(`system/extras/kcmdlinectrl/kcmdlinectrl.rc:20-22`), persisting the choice to
`misc` for the next kernel boot. `aconfigd` runs `update_bootloader()` during
`aconfigd-mainline` initialization
(`packages/modules/ConfigInfrastructure/aconfigd/src/aconfigd_commands.rs:69`)
and after storage resets or overrides
(`storage_files_manager.rs:294,388,525,535`).

The `/metadata/aconfig/` directory structure at runtime:

```
/metadata/aconfig/
    platform_storage_records.pb # Platform-only records (aconfigd-system)
    mainline_storage_records.pb # Mainline records (aconfigd-mainline)
    storage_records.pb          # Legacy combined index
    maps/
        system.package.map      # Per-container package maps
        system.flag.map
        system.group.pb         # Lazily extracted flag-group cache (when grouping enabled)
        com.android.wifi.package.map
        com.android.wifi.flag.map
        ...
    flags/
        boot_count.pb           # Early-boot loop counter (removed on sys.boot_completed=1)
        ota.pb                  # Staged OTA flag overrides
        system.val              # Per-container flag values
        system.info
        com.android.wifi.val
        com.android.wifi.info
        ...
    boot/
        system.val              # Boot-time snapshots
        system.info
        ...
```

### 3.4.8  Legacy Storage: DeviceConfig and Settings.Config

Before the aconfigd system, flags were stored in Android's DeviceConfig
framework, which is backed by the SettingsProvider's *config* settings
namespace (`Settings.Config`, `SETTINGS_TYPE_CONFIG`), persisted to
`settings_config.xml`.  This approach has several limitations:

1. **Boot ordering dependency:** DeviceConfig requires SettingsProvider to be
   running.  Flags needed before SettingsProvider initialization cannot use
   this backend.

2. **IPC overhead:** Each `DeviceConfig.getProperties()` call involves a
   Binder IPC into system_server, which hosts SettingsProvider.

3. **No atomic multi-flag reads:** While `getProperties()` returns all
   flags in a namespace atomically, cross-namespace reads are not atomic.

4. **Permission model:** DeviceConfig access requires specific SELinux
   permissions that not all processes have.

The generated code for DeviceConfig storage includes explicit error
handling for the boot-ordering case:

```java
try {
    return DeviceConfig.getBoolean(
        "my_namespace", Flags.FLAG_MY_FLAG, false);
} catch (NullPointerException e) {
    throw new RuntimeException(
        "Cannot read value from namespace my_namespace "
        + "from DeviceConfig. It could be that the code "
        + "using flag executed before SettingsProvider "
        + "initialization. Please use fixed read-only "
        + "flag by adding is_fixed_read_only: true in "
        + "flag declaration.", e);
}
```

### 3.4.9  Flag Value Resolution at Runtime

A flag's final runtime value follows this resolution chain.

#### Runtime Flag Value Resolution Flow

```mermaid
flowchart TB
    A["Build-time default<br/>(from .aconfig declaration)"] --> B{"Release config<br/>override?"}
    B -->|Yes| C["Override value from<br/>.values files"]
    B -->|No| A2["Default value"]
    C --> D{"is_fixed_read_only?"}
    A2 --> D
    D -->|Yes| E["Value frozen in<br/>binary image"]
    D -->|No| F{"READ_WRITE?"}
    F -->|No| E
    F -->|Yes| G{"Runtime override<br/>from aconfigd?"}
    G -->|Yes| H["Runtime override value"]
    G -->|No| I["Build-time value<br/>(READ_WRITE default)"]
    E --> J["Final value returned<br/>to caller"]
    H --> J
    I --> J

    style E fill:#c8e6c9
    style J fill:#fff3e0
```

**Read-only flags** (including `is_fixed_read_only`) are fully resolved at
build time.  The generated code returns a constant:

```java
public boolean myFixedFlag() {
    return true;  // Baked at build time, never changes
}
```

**Read-write flags** require a runtime lookup.  Their build-time value
serves as the default if no runtime override is present.

### 3.4.10  The aflags CLI Tool

The `aflags` binary is a device-side tool for inspecting and manipulating
flag values.  The on-device `aflags` (`build/make/tools/aconfig/aflags/src/main.rs`)
is a thin shim that delegates to the updatable `aflags_updatable` binary in the
ConfigInfrastructure APEX.  The real subcommand logic lives there
(`packages/modules/ConfigInfrastructure/aflags/src/main.rs`):

```rust
// From build/make/tools/aconfig/aflags/src/main.rs

fn invoke_updatable_aflags() {
    let updatable_command =
        "/apex/com.android.configinfrastructure/bin/aflags_updatable";
    // ... delegate all arguments to updatable binary
}
```

Common `aflags` commands:

```bash
# List all flags (hierarchical group tree view by default in Android 17 QPR2)
adb shell aflags list

# List all flags in flat sorted rows
adb shell aflags list --plain

# Filter the list to a container or emit Base64-encoded protobuf
adb shell aflags list --container system
adb shell aflags list --format proto

# Override a flag value (read-write flags only)
adb shell aflags enable android.provider.flags.dump_improvements

# Clear an override (the subcommand is "unset", not "clear")
adb shell aflags unset android.provider.flags.dump_improvements
```

The `enable`, `disable`, and `unset` subcommands accept an `-i`/`--immediate`
flag.  In Android 17 QPR2, `aflags list --format proto` is unconditional
(`packages/modules/ConfigInfrastructure/aflags/src/main.rs:584-592`); the old
`aflags_list_proto` flag was removed.  When `aflags_list_mainline_beta` is set,
`aflags list` also merges Mainline Beta flags from `device_config`.

Android 17 QPR2 adds flag-group awareness to `aflags`
(`aflags/src/main.rs:244-319,361-369,401-409`).  `aflags list` now defaults to
a tree view showing `▼ [GROUP] <pkg>.<flag>` parents with `├──` and `└──`
member lines, followed by standalone flags.  Passing `--plain` restores flat
sorted rows with `group(<group_flag>)` provenance.  `aflags enable`, `disable`,
and `unset` reject overrides on grouped member flags and direct users to
override the parent group flag instead.

`packages/modules/ConfigInfrastructure/aflags/proto/aflags.proto` adds
`VALUE_PICKED_FROM_GROUP = 4`, `enum FlagType`, `is_group_flag`, and
`grouped_by`.  In the shim (`build/make/tools/aconfig/aflags/src/main.rs:82-85`),
an off-by-default flag `exec_to_invoke_aflags` switches from spawning a child
process to direct `exec()` to avoid stdout buffering.

---

## 3.5  Flag Lifecycle

### 3.5.1  Lifecycle Phases

Every flag follows a predictable lifecycle from creation to cleanup:

```mermaid
stateDiagram-v2
    [*] --> Development: Declare flag
    Development --> Testing: Feature complete
    Testing --> Launch: Approved
    Launch --> Cleanup: Feature stable
    Cleanup --> [*]: Flag removed

    state Development {
        [*] --> CodingBehindFlag
        CodingBehindFlag --> LocalTesting
        LocalTesting --> CodingBehindFlag
    }

    state Testing {
        [*] --> DogfoodEnabled
        DogfoodEnabled --> BetaEnabled
        BetaEnabled --> StagedRollout
    }

    state Launch {
        [*] --> EnabledForAll
        EnabledForAll --> MonitorMetrics
    }

    state Cleanup {
        [*] --> RemoveChecks
        RemoveChecks --> DeleteDeclaration
        DeleteDeclaration --> RemoveDead
    }
```

### 3.5.2  Phase 1: Development

During development, a flag is:

- **Declared** in a `.aconfig` file with `DISABLED` default state
- **Guarded** in code with `if (Flags.myNewFeature()) { ... }`
- **Tested** locally by overriding with `aflags` or build config

The developer's `Android.bp` adds the flag declaration and codegen library:

```blueprint
aconfig_declarations {
    name: "my-feature-flags",
    package: "com.android.myfeature.flags",
    container: "system",
    srcs: ["my_feature.aconfig"],
}

java_aconfig_library {
    name: "my-feature-flags-java",
    aconfig_declarations: "my-feature-flags",
}
```

### 3.5.3  Phase 2: Testing

As the feature matures:

- The release configuration for dogfood/beta builds sets the flag to
  `ENABLED` with `READ_WRITE` permission
- Server-side configuration can enable/disable the flag for specific
  user populations
- CI runs tests with the flag in both states

### 3.5.4  Phase 3: Launch

At launch:

- The flag is set to `ENABLED` and `READ_ONLY` in the release config
- For API-guarded features, the flag is finalized for the target SDK level
- The flag's value is baked into the binary and cannot be overridden

### 3.5.5  Phase 4: Cleanup

After the feature has been stable for a release cycle:

- The flag declaration is removed from the `.aconfig` file
- All `if (Flags.myFlag())` checks are replaced with the enabled branch
- Dead code from the disabled branch is removed
- The flag's codegen library dependency is removed

Cleanup is critical -- stale flags accumulate technical debt.  The aconfig
system assists cleanup by providing the `dump-cache` command to identify
flags that have been in a fixed state across all release configurations.

### 3.5.6  Bugfix Flags

Flags with `purpose: PURPOSE_BUGFIX` follow an accelerated lifecycle.  They
are typically:

- Created as `READ_WRITE` to allow quick rollback if the fix causes regression
- Promoted to `READ_ONLY` after one release cycle with the fix active
- Cleaned up in the following release

```protobuf
// File: system/server_configurable_flags/aconfigd/
//       new_aconfig_storage.aconfig

flag {
    name: "writeback_unstaged_ota_flags"
    namespace: "core_experiments_team_internal"
    description: "Write back unstaged OTA flags to ota.pb during boot"
    bug: "369808805"
    is_fixed_read_only: true
    metadata {
        purpose: PURPOSE_BUGFIX
    }
}
```

### 3.5.7  Exported and Finalized Flags

Flags marked `is_exported: true` are visible to code outside their
originating container.  This is essential for Mainline modules that expose
APIs consumed by apps built outside the platform.

When an API guarded by a flag is finalized for a given SDK level, the
flag enters the **finalized flags** system.  The `finalized_flag` proto
in `aconfig_protos/protos/aconfig_internal.proto` records:

```protobuf
message finalized_flag {
  optional string name = 1;
  optional string package = 2;
  optional int32 min_sdk = 3;
}
```

In the generated exported code, finalized flags include an SDK version
check:

```java
public static boolean myExportedFlag() {
    if (Build.VERSION.SDK_INT >= 36) {
        return true;  // Finalized at SDK 36
    }
    return FEATURE_FLAGS.myExportedFlag();
}
```

This ensures that apps running on SDK 36+ always see the flag as enabled,
regardless of the runtime flag state.

---

## 3.6  Build System Integration

### 3.6.1  Soong Module Types

The aconfig build integration registers its module types through two
packages:

**From `build/soong/aconfig/init.go`** (`RegisterBuildComponents`, lines
147-155):

```go
func RegisterBuildComponents(ctx android.RegistrationContext) {
    ctx.RegisterModuleType("aconfig_declarations",
        DeclarationsFactory)
    ctx.RegisterModuleType("aconfig_values",
        ValuesFactory)
    ctx.RegisterModuleType("aconfig_value_set",
        ValueSetFactory)
    ctx.RegisterModuleType("all_aconfig_declarations",
        AllAconfigDeclarationsFactory)
    ctx.RegisterParallelSingletonType("all_aconfig_declarations",
        AllAconfigDeclarationsSingletonFactory)
    ctx.RegisterParallelSingletonType("exported_java_aconfig_library",
        ExportedJavaDeclarationsLibraryFactory)
    ctx.RegisterModuleType("all_aconfig_declarations_extension",
        AllAconfigDeclarationsExtensionFactory)
}
```

A change worth noting for Android 17: `all_aconfig_declarations` is now
registered twice.  It is registered once as an ordinary module type
(`AllAconfigDeclarationsFactory`) and once as a parallel singleton
(`AllAconfigDeclarationsSingletonFactory`).  The previous single
`RegisterSingletonModuleType` was split into two parts.  One part is a module
that runs the finalized-flags / metalava pipeline.  The other part is a
singleton that emits the combined artifacts (see section 3.6.10).  A new
`all_aconfig_declarations_extension` module type accompanies the split.

**From `build/soong/aconfig/codegen/init.go`** (`RegisterBuildComponents`, lines
86-91):

```go
func RegisterBuildComponents(ctx android.RegistrationContext) {
    ctx.RegisterModuleType("aconfig_declarations_group",
        AconfigDeclarationsGroupFactory)
    ctx.RegisterModuleType("cc_aconfig_library",
        CcAconfigLibraryFactory)
    ctx.RegisterModuleType("java_aconfig_library",
        JavaDeclarationsLibraryFactory)
    ctx.RegisterModuleType("rust_aconfig_library",
        RustAconfigLibraryFactory)
}
```

### 3.6.2  aconfig_declarations

The `aconfig_declarations` module type is the starting point of the flag
pipeline.  It processes `.aconfig` source files and produces a binary cache.

**Properties** (from `aconfig_declarations.go` lines 39-61):

| Property             | Type                               | Required | Description                                                          |
|----------------------|------------------------------------|----------|----------------------------------------------------------------------|
| `srcs`               | `proptools.Configurable[[]string]` | Yes      | List of `.aconfig` files                                             |
| `package`            | `string`                           | Yes      | Java-style package name                                              |
| `container`          | `string`                           | Yes      | Container the flags belong to                                        |
| `group_declarations` | `[]string`                         | No       | `aconfig_declarations` modules supplying group flags (Android 17 QPR2) |
| `values`             | `[]string`                         | No       | Local value overrides restricted to internal aconfig tests           |
| `exportable`         | `bool`                             | No       | Whether flags can be repackaged for export                           |

In Android 17 `srcs` became a `proptools.Configurable[[]string]` (rather than a
plain `[]string`), so declarations can vary via `select()`.  Android 17 QPR2
adds `group_declarations` for flag grouping (see section 3.9) and an
internal-test-only `values` property restricted to `build/make/tools/aconfig`
and `build/soong/aconfig` (`aconfig_declarations.go:199-212`).

Example from frameworks/base:

```blueprint
// frameworks/base/android-sdk-flags/Android.bp

aconfig_declarations {
    name: "android.sdk.flags-aconfig",
    package: "android.sdk",
    container: "system",
    srcs: ["flags.aconfig"],
}
```

The build action invokes `aconfig create-cache` with all declaration files,
matching release-config values, and any `--group-cache` inputs.  The core build
rule in `build/soong/aconfig/init.go` (lines 33-53) passes declarations and
values through a **response file** and writes a module-specific cache file
named `<module>.aconfig.pb` (`aconfig_declarations.go:222`).  It uses Soong's
`CpIfChanged` helper instead of a hand-written `cmp`/`mv` idiom:

```go
aconfigRule = pctx.AndroidStaticRule("aconfig",
    blueprint.RuleParams{
        Command2: blueprint.NewCommand(
            Aconfig, ` create-cache`,
            ` --package ${package}`,
            ` ${container}`,
            ` @${out}.rsp`,        // declarations + values via rspfile
            ` ${default-permission}`,
            ` ${allow-read-write}`,
            ` ${mainline-beta-namespace-config}`,
            ` ${force-read-only}`,
            ` ${group_caches}`,
            ` --cache ${out}.tmp`,
            ` && `, android.CpIfChanged, ` ${out}.tmp ${out}`,
        ),
        Rspfile:        "${out}.rsp",
        RspfileContent: "${declarations} ${values}",
        Restat:         true,
    }, ...)
```

`CpIfChanged` only rewrites the cache file if its contents actually changed
(`Restat: true` re-stats the output), avoiding unnecessary rebuilds of
downstream codegen targets.  Two of the substituted arguments are wired to
release-config build flags: `${allow-read-write}` is the negation of
`RELEASE_ACONFIG_REQUIRE_ALL_READ_ONLY`, and `${force-read-only}` is driven by
`RELEASE_CONFIG_FORCE_READ_ONLY`.

### 3.6.3  aconfig_values

The `aconfig_values` module type provides flag value overrides for a specific
package.  Values modules are collected into value sets.

**Properties** (from `aconfig_values.go` lines 29-35):

| Property  | Type       | Required | Description                              |
|-----------|------------|----------|------------------------------------------|
| `srcs`    | `[]string` | Yes      | List of `.values` or `.textproto` files   |
| `package` | `string`   | Yes      | Package to which these values apply       |

Example:

```blueprint
// build/release/aconfig/cp4a/android.app/Android.bp

aconfig_values {
    name: "aconfig-values-platform_build_release-cp4a-android.app-all",
    package: "android.app",
    srcs: [
        "*_flag_values.textproto",
    ],
}
```

### 3.6.4  aconfig_value_set

The `aconfig_value_set` module type aggregates multiple `aconfig_values`
modules into a single set that can be referenced by a release configuration.

**Properties** (from `aconfig_value_set.go` lines 33-39):

| Property | Type       | Description                                    |
|----------|------------|------------------------------------------------|
| `values` | `[]string` | List of `aconfig_values` module names           |
| `srcs`   | `[]string` | Paths to `Android.bp` files containing values   |

Example:

```blueprint
// build/release/aconfig/cp4a/Android.bp

aconfig_value_set {
    name: "aconfig_value_set-platform_build_release-cp4a",
    srcs: [
        "*/Android.bp",
    ],
}
```

The `srcs` property is a newer approach that automatically discovers
`aconfig_values` modules from the specified `Android.bp` files.

### 3.6.5  Release Configuration Integration

The bridge between value sets and the build is the release configuration
variable `RELEASE_ACONFIG_VALUE_SETS`.  This variable lists the
`aconfig_value_set` modules that apply for the current build target.

In Android 17 QPR2, the release-config chain advances through `cp3a` and
`cp4a`.  `build/release/release_configs/cp3a.textproto` inherits
`mainline_2026_07` and `cp2a` (`RELEASE_PLATFORM_SDK_VERSION_FULL = "37.1"`,
SDK Extension `23`, security patch `2026-10-05`, and `gnu++23` via
`RELEASE_BUILD_CPP_STD_VERSION`).  `build/release/release_configs/cp4a.textproto`
inherits `mainline_2026_09` and `cp3a` (`37.2`, SDK Extension `24`, security
patch `2026-12-05`).  `build/release/release_config_map.textproto` aliases
`aosp_current` to `cp4a`.  Notable `cp4a` platform build flags include
`RELEASE_BUILD_WITH_JDK_25`, `RELEASE_USE_DEX_V41`,
`RELEASE_D8_RELEASE_MODE_BY_DEFAULT`, `RELEASE_UPROBESTATS_LIBBPF`, and
`RELEASE_BUILD_CLANG_VERSION` (`"clang-r596125"`).

In the Soong build, each `aconfig_declarations` module adds dependencies on
configured value sets and any `group_declarations` modules (from
`aconfig_declarations.go` lines 106-119):

```go
func (module *DeclarationsModule) DepsMutator(
        ctx android.BottomUpMutatorContext) {
    valuesFromConfig := ctx.Config().ReleaseAconfigValueSets()
    if len(valuesFromConfig) > 0 {
        ctx.AddDependency(ctx.Module(), implicitValuesTag,
            valuesFromConfig...)
    }
    // ... extra release configs ...
    if len(module.properties.Group_declarations) > 0 {
        ctx.AddDependency(ctx.Module(), groupDeclarationsTag,
            module.properties.Group_declarations...)
    }
}
```

#### Release-Config Flag Resolution Flow

```mermaid
flowchart LR
    RC["Release Config<br/>(e.g., cp4a.textproto)"] -->|"RELEASE_ACONFIG_<br/>VALUE_SETS"| AVS["aconfig_value_set<br/>modules"]
    AVS -->|"values deps"| AV["aconfig_values<br/>modules"]
    AV -->|"package match"| AD["aconfig_declarations<br/>modules"]
    AD -->|"create-cache"| Cache["Binary cache<br/>(per package)"]

    style RC fill:#e1f5fe
    style Cache fill:#c8e6c9
```

### 3.6.6  java_aconfig_library

The `java_aconfig_library` module type generates a Java library from an
`aconfig_declarations` module:

**Properties** (from `codegen/java_aconfig_library.go` lines 34-51):

| Property                        | Type     | Required | Description                                    |
|---------------------------------|----------|----------|------------------------------------------------|
| `aconfig_declarations`          | `string` | Yes      | Name of the aconfig_declarations module         |
| `mode`                          | `string` | No       | Code generation mode (default: `"production"`)  |
| `preserve_legacy_impl_interface`| `bool`   | No       | Force-keep the `FeatureFlags`/`FeatureFlagsImpl` indirection (Android 17) |

Example:

```blueprint
java_aconfig_library {
    name: "android.sdk.flags-aconfig-java",
    aconfig_declarations: "android.sdk.flags-aconfig",
}
```

In Android 17 QPR2, `allow_impl_interface_removal` defaults directly to
`!preserve_legacy_impl_interface` (`java_aconfig_library.go:111`).  The earlier
`RELEASE_ACONFIG_DEFAULT_ALLOW_JAVA_IMPL_INTERFACE_REMOVAL` build flag launched
and was removed.  Read-only flags are dropped from `FeatureFlags` and
`FeatureFlagsImpl` by default.  Setting `preserve_legacy_impl_interface: true`
opts a library out so callers that still reference those generated interfaces
keep compiling.  Because caches can now import group packages, `javaRule`,
`cppRule`, and `rustRule` in `build/soong/aconfig/codegen/init.go:41,59,73` all
pass `--package ${package}` explicitly.

The module automatically adds five shared libraries when `sdk_version` is not
`"none"` (`java_aconfig_library.go:76-85`):

- `aconfig-annotations-lib` -- for R8 optimization annotations
- `aconfig_storage_stub` -- for runtime storage access
- `checks-sdk-int-at-least-annotation` -- for `@ChecksSdkIntAtLeast` annotations
- `framework-annotations-lib` -- for `@android.annotation.Hide` and framework annotations
- `unsupportedappusage` -- for backward compatibility annotations

And registers JarJar rename rules for the generated classes to support
repackaging in the exported case:

```go
module.AddJarJarRenameRule(declarations.Package+".Flags", "")
module.AddJarJarRenameRule(declarations.Package+".FeatureFlags", "")
module.AddJarJarRenameRule(
    declarations.Package+".FeatureFlagsImpl", "")
module.AddJarJarRenameRule(
    declarations.Package+".CustomFeatureFlags", "")
module.AddJarJarRenameRule(
    declarations.Package+".FakeFeatureFlagsImpl", "")
```

### 3.6.7  cc_aconfig_library

The `cc_aconfig_library` module type generates a C/C++ library:

**Properties** (from `codegen/cc_aconfig_library.go` lines 38-48):

| Property               | Type     | Required | Description                                    |
|------------------------|----------|----------|------------------------------------------------|
| `aconfig_declarations` | `string` | Yes      | Name of the aconfig_declarations module         |
| `mode`                 | `string` | No       | Code generation mode (default: `"production"`)  |

Example:

```blueprint
cc_aconfig_library {
    name: "my-feature-flags-cc",
    aconfig_declarations: "my-feature-flags",
}
```

For every mode except `force-read-only` (that is, production, exported, and
test), the library automatically depends on:

- `libaconfig_storage_read_api_cc` -- C++ storage read API
- `libbase` -- Android base library
- `liblog` -- Android logging

For `force-read-only` mode, these dependencies are omitted since no
runtime storage access is needed.

The generated file names follow the pattern:

- **Source:** `<package_with_underscores>.cc` (e.g., `com_android_init_flags.cc`)
- **Header:** `include/<package_with_underscores>.h`

### 3.6.8  rust_aconfig_library

The `rust_aconfig_library` module type generates a Rust library crate:

```blueprint
rust_aconfig_library {
    name: "my-feature-flags-rust",
    aconfig_declarations: "my-feature-flags",
}
```

This creates a library that can be added to `rlibs`, `dylibs`, or
`rustlibs` dependencies of other Rust modules.

### 3.6.9  aconfig_declarations_group

The `aconfig_declarations_group` module type aggregates multiple
codegen libraries into a single dependency, simplifying large build
configurations like `frameworks/base/AconfigFlags.bp`:

```blueprint
aconfig_declarations_group {
    name: "framework-minus-apex-aconfig-declarations",
    aconfig_declarations_groups: [
        "aconfig_trade_in_mode_flags",
        "audio-framework-aconfig",
    ],
    java_aconfig_libraries: [
        "android.app.flags-aconfig-java",
        "android.content.flags-aconfig-java",
        "android.location.flags-aconfig-java",
        "android.os.flags-aconfig-java",
        // ... many more
    ],
}
```

### 3.6.10  all_aconfig_declarations Singleton

The `all_aconfig_declarations` singleton module collects every
`aconfig_declarations` module in the entire tree into a single
combined file.  This combined file is exported to the flag management
server (Google's internal "Gantry" system):

From `all_aconfig_declarations.go` (lines 44-50):

```go
// A singleton that collects all of the aconfig flags declared in the
// tree into a single combined file for export to the external flag setting
// server (inside Google it's Gantry).
//
// Note that this is ALL aconfig_declarations modules present in the tree,
// not just ones that are relevant to the product currently being built,
// so that that infra doesn't need to pull from multiple builds and merge
// them.
```

The singleton produces:

- `all_aconfig_declarations.pb` -- binary protobuf of all flags
- `all_aconfig_declarations.textproto` -- text protobuf of all flags
- Storage files: `.package.map`, `.flag.map`, `.flag.info`, `.val`

These artifacts are distributed as part of the `docs`, `droid`, `sdk`,
`release_config_metadata`, and `gms` build goals.

In Android 17 the old `SingletonModule` was split into a plain **module**
(`AllAconfigDeclarationsFactory`) and a **singleton**
(`AllAconfigDeclarationsSingletonFactory`).  The singleton emits the combined
artifacts above.  The module holds the API-surface properties
(`Api_signature_files`, `Finalized_flags_file`).  It runs the metalava /
record-finalized-flags pipeline to produce `finalized-flags.txt`.  The module
distributes that file for the `sdk` goal (`ctx.DistForGoalWithFilename("sdk", ...)`)
and hangs it off the `all_aconfig_declarations` phony target.

Separately, the
module publishes the paths of the combined artifacts through
`AllAconfigDeclarationsInfoProvider`.  The artifacts are the parsed-flags proto,
the textproto, and the four storage files.  The `AllAconfigDeclarationsInfo`
struct of that provider carries no finalized-flags field
(`build/soong/aconfig/all_aconfig_declarations.go`).  A companion
`all_aconfig_declarations_extension` module type
(`build/soong/aconfig/all_aconfig_declarations_extension.go`) extends a base
`all_aconfig_declarations` to generate an alternate `finalized-flags.txt` for
additional API surfaces in dist builds.  `AllDeclarationsRule` and
`AllDeclarationsRuleTextProto` (`build/soong/aconfig/init.go:71,76`) also pass
`--verify-groups` to `aconfig dump-cache` so group-flag constraints are checked
across the whole tree.  `RELEASE_ACONFIG_FINALIZE_NON_API_FLAGS` now defaults
to `true` in its flag declaration.

### 3.6.11  exported_java_aconfig_library

The `exported_java_aconfig_library` singleton generates a JAR file containing
Java flag accessor code for exported flags across the tree.  In Android 17
QPR2, `build/soong/aconfig/exported_java_aconfig_library.go:29-63` builds a
separate `.srcjar` per `aconfig_declarations` module via
`exportedJavaSourceRule` and merges them with `android.MergeZipsRule`.  This
JAR is distributed as `android-flags.jar` with the SDK:

```go
ctx.DistForGoalWithFilename("sdk", this.intermediatePath,
    "android-flags.jar")
```

Apps built outside the platform (in Android Studio) can use this JAR
to access exported flags without needing to build the full platform.

### 3.6.12  Dependency Graph

A typical flag integration connects declarations, release values, and codegen.

#### Soong aconfig Module Dependency Graph

```mermaid
flowchart TB
    subgraph "Declaration Layer"
        AD["aconfig_declarations"]
    end

    subgraph "Values Layer"
        AV1["aconfig_values<br/>(package A)"]
        AV2["aconfig_values<br/>(package B)"]
        AVS["aconfig_value_set"]
        AV1 --> AVS
        AV2 --> AVS
    end

    subgraph "Release Config"
        RC["RELEASE_ACONFIG_<br/>VALUE_SETS"]
        RC -->|"implicit dep"| AD
    end

    subgraph "Codegen Layer"
        JL["java_aconfig_library"]
        CL["cc_aconfig_library"]
        RL["rust_aconfig_library"]
    end

    subgraph "Consumer Layer"
        JM["Java/Kotlin module<br/>(static_libs)"]
        CM["C++ module<br/>(shared_libs)"]
        RM["Rust module<br/>(rustlibs)"]
    end

    AD --> JL
    AD --> CL
    AD --> RL
    JL --> JM
    CL --> CM
    RL --> RM
    AVS --> RC

    style AD fill:#e1f5fe
    style JL fill:#c8e6c9
    style CL fill:#c8e6c9
    style RL fill:#c8e6c9
```

### 3.6.13  Build Flags (build_flag_declarations)

In addition to aconfig feature flags, the build system supports
**build flags**.  This is a separate flag type that controls build-time
behavior (as opposed to runtime feature toggles).  Build flags are
managed by the `build_flags` package in
`build/soong/aconfig/build_flags/`:

```go
// build/soong/aconfig/build_flags/declarations.go

type DeclarationsModule struct {
    android.ModuleBase
    android.DefaultableModuleBase

    properties struct {
        // Build flag declaration files
        Srcs []string `android:"path"`
    }
}
```

Build flags differ from aconfig flags in that they:

- Only affect build behavior, never runtime behavior
- Do not generate accessor code (Java/C++/Rust)
- Are consumed directly by the build system (Soong, Make)
- Do not require storage files or aconfigd

Examples of build flags:

- `RELEASE_ACONFIG_REQUIRE_ALL_READ_ONLY` (force all flags to read-only)
- `RELEASE_EXPORTED_FLAG_CHECK` (enable exported flag validation)
- `RELEASE_CONFIG_FORCE_READ_ONLY` (force read-only at config level)

### 3.6.14  One Package Per Module Rule

The `all_aconfig_declarations` singleton enforces a critical constraint:
each package may only have one `aconfig_declarations` module in the
entire tree.  This is checked during the singleton's `GenerateBuildActions`
(from `all_aconfig_declarations.go`, lines 245-256):

```go
var numOffendingPkg = 0
offendingPkgsMessage := ""
for pkg, cnt := range packages {
    if cnt > 1 {
        offendingPkgsMessage += fmt.Sprintf(
            "%d aconfig_declarations found for package %s\n",
            cnt, pkg)
        numOffendingPkg++
    }
}

if numOffendingPkg > 0 {
    panic("Only one aconfig_declarations allowed " +
          "for each package.\n" + offendingPkgsMessage)
}
```

This restriction ensures that:

- Each flag has exactly one authoritative declaration
- Flag IDs and storage offsets are deterministic
- The server-side flag management system (Gantry) has an unambiguous
  mapping from package to flags

### 3.6.15  Build-Time Flags vs. Release Configuration

The aconfig system integrates with the broader release configuration
infrastructure through several build flags:

| Build Flag                                  | Effect                                                |
|---------------------------------------------|-------------------------------------------------------|
| `RELEASE_ACONFIG_VALUE_SETS`                | Product variable (not a `flag_declaration`) listing the `aconfig_value_set` modules that apply |
| `RELEASE_ACONFIG_FLAG_DEFAULT_PERMISSION`   | Default permission for all flags (defaults to `READ_WRITE`) |
| `RELEASE_ACONFIG_REQUIRE_ALL_READ_ONLY`     | If true, it is an error to set any flag to `READ_WRITE` |
| `RELEASE_CONFIG_FORCE_READ_ONLY`            | If true, aconfig forces all flag permissions to `READ_ONLY` |
| `RELEASE_ACONFIG_EXTRA_RELEASE_CONFIGS`     | Additional release configs to generate artifacts for   |
| `RELEASE_ACONFIG_STORAGE_VERSION`           | Version number for storage file format (defaults to `"2"`) |

The `RELEASE_ACONFIG_REQUIRE_ALL_READ_ONLY` flag is particularly important
for production release builds.  When set, it forbids any flag from being
`READ_WRITE`, ensuring that no flag can be changed at runtime in the released
build.  (Note that `RELEASE_ACONFIG_VALUE_SETS` is read through
`Config.ReleaseAconfigValueSets()` as a product variable; the others are
`flag_declaration` entries under `build/release/flag_declarations/`.)

Active Android 17 / QPR2 `RELEASE_ACONFIG_*` flag declarations under
`build/release/flag_declarations/`:

| Build Flag                                | Default / Status | Effect                                                                |
|-------------------------------------------|------------------|-----------------------------------------------------------------------|
| `RELEASE_ACONFIG_ENABLE_INT_FLAG`         | `false`          | Allows declaring integer-typed aconfig flags                          |
| `RELEASE_ACONFIG_PARSE_V4`                | `true` in `trunk_staging` | Enables parsing and writing the v4 storage format (`int64` values) |
| `RELEASE_ACONFIG_FINALIZE_NON_API_FLAGS`  | `true`           | Passes non-API exported flags to `record-finalized-flags`             |
| `RELEASE_ACONFIG_FINALIZE_INTERNAL_MODE`  | `false`          | Forces finalized boolean flags to `ENABLED` + `READ_ONLY` in `production` codegen (`codegen/java.rs:397-417`) |
| `RELEASE_ACONFIG_FINGERPRINT_CPP`         | `true` in release | Enables SipHash13 package fingerprint verification in C++ codegen     |
| `RELEASE_ACONFIG_CPP_LAZY_INIT`           | `false` (reverted wiring) | Declared for lazy C++ provider loading; `--lazy-init` codegen/Soong wiring reverted before QPR2 |
| `RELEASE_ACONFIG_OPTIMIZE_READ_WRITE_JAVA`| `false` (reverted wiring) | Declared for direct static-field reads of read-write Java flags; codegen reverted before QPR2 |

Four Android 17 build flags launched and were removed in Android 17 QPR2
because their behavior is now unconditional.  They are
`RELEASE_ACONFIG_OPTIMIZE_READ_ONLY_JAVA`,
`RELEASE_ACONFIG_DEFAULT_ALLOW_JAVA_IMPL_INTERFACE_REMOVAL`,
`RELEASE_ACONFIG_GENERATE_CHECKS_SDK_ANNOTATION`, and
`RELEASE_ACONFIG_SUPPORT_MINOR_SDK`.  Rust package fingerprinting
(`RELEASE_ACONFIG_FINGERPRINT_RUST`) was similarly graduated to always-on in
`commands.rs:565-571`.

---

## 3.7  Testing with Flags

### 3.7.1  The Testing Challenge

Feature flags create a combinatorial testing problem.  If a module has
N flags, there are 2^N possible flag combinations.  The aconfig testing
infrastructure provides several mechanisms to manage this complexity:

1. **SetFlagsRule** -- A JUnit `TestRule` that controls flag values within
   a test process
2. **@EnableFlags / @DisableFlags** -- Annotations for declarative flag
   configuration per test method or class
3. **@RequiresFlagsEnabled / @RequiresFlagsDisabled** -- Annotations that
   skip tests when flag preconditions are not met
4. **FlagsParameterization** -- Utility for running tests across multiple
   flag combinations
5. **FakeFeatureFlagsImpl** -- Generated test double for each flag package
6. **CheckFlagsRule** -- A `TestRule` for device-side tests that checks
   flag preconditions

### 3.7.2  SetFlagsRule

The `SetFlagsRule` class in
`platform_testing/libraries/flag-helpers/junit/src_base/android/platform/test/flag/junit/SetFlagsRule.java`
is the primary testing mechanism.  It works by replacing the `FEATURE_FLAGS`
field in each `Flags` class with a `FakeFeatureFlagsImpl` instance:

```java
public final class SetFlagsRule implements TestRule {

    // Key constants for reflection
    private static final String FAKE_FEATURE_FLAGS_IMPL_CLASS_NAME =
        "FakeFeatureFlagsImpl";
    private static final String FEATURE_FLAGS_FIELD_NAME =
        "FEATURE_FLAGS";
    private static final String FLAGS_CLASS_NAME = "Flags";

    // Two initialization modes
    public enum DefaultInitValueType {
        NULL_DEFAULT,    // Flags must be explicitly set
        DEVICE_DEFAULT,  // Use device/build default values
    }
}
```

The rule uses reflection to:

1. Find the `FEATURE_FLAGS` static field in `Flags.java`
2. Save the original `FeatureFlagsImpl` instance
3. Replace it with a `FakeFeatureFlagsImpl`
4. Restore the original after the test

### 3.7.3  @EnableFlags and @DisableFlags Annotations

These annotations provide a declarative way to set flag values for tests.
They are defined in
`platform_testing/libraries/annotations/src/android/platform/test/annotations/`:

```java
// EnableFlags.java

@Retention(RetentionPolicy.RUNTIME)
@Target({ElementType.METHOD, ElementType.TYPE})
public @interface EnableFlags {
    /**
     * The list of the feature flags to be enabled.
     * Each item is the full flag name with the format
     * {package_name}.{flag_name}.
     */
    String[] value();
}
```

```java
// DisableFlags.java

@Retention(RetentionPolicy.RUNTIME)
@Target({ElementType.METHOD, ElementType.TYPE})
public @interface DisableFlags {
    String[] value();
}
```

Usage in tests:

```java
@RunWith(AndroidJUnit4.class)
public class MyFeatureTest {
    @Rule
    public final SetFlagsRule mSetFlagsRule = new SetFlagsRule();

    @Test
    @EnableFlags(Flags.FLAG_MY_NEW_FEATURE)
    public void testWithFeatureEnabled() {
        assertTrue(Flags.myNewFeature());
        // Test the enabled code path
    }

    @Test
    @DisableFlags(Flags.FLAG_MY_NEW_FEATURE)
    public void testWithFeatureDisabled() {
        assertFalse(Flags.myNewFeature());
        // Test the disabled code path
    }

    @Test
    @EnableFlags(Flags.FLAG_MY_NEW_FEATURE)
    @DisableFlags(Flags.FLAG_OTHER_FEATURE)
    public void testMixedFlags() {
        assertTrue(Flags.myNewFeature());
        assertFalse(Flags.otherFeature());
    }
}
```

The annotations follow specific precedence rules:

- If the same flag is set by both a class-level and a method-level annotation,
  the two values must agree.  A mismatch throws an `AssertionError`.  The method
  value does not silently override the class value.  The method values are merged
  over the class values only after this consistency check
- A flag cannot be both enabled and disabled at the same level (this is an error)

### 3.7.4  @RequiresFlagsEnabled and @RequiresFlagsDisabled

While `@EnableFlags` and `@DisableFlags` actively set flag values,
`@RequiresFlagsEnabled` and `@RequiresFlagsDisabled` express preconditions.
If the flag is not in the required state, the test is skipped (via JUnit
`Assume`):

```java
@Test
@RequiresFlagsEnabled(Flags.FLAG_MY_NEW_FEATURE)
public void testOnlyWhenFeatureExists() {
    // This test only runs if the flag is already enabled
    // on the device under test
}
```

These annotations are particularly useful for CTS tests that must run on
different device configurations.

### 3.7.5  Programmatic Flag Control

In addition to annotations, flags can be set programmatically through
the `SetFlagsRule`:

```java
@Rule
public final SetFlagsRule mSetFlagsRule = new SetFlagsRule();

@Before
public void setUp() {
    mSetFlagsRule.enableFlags(Flags.FLAG_MY_FEATURE);
}

@Test
public void myTest() {
    // Flag is enabled
    mSetFlagsRule.disableFlags(Flags.FLAG_MY_FEATURE);
    // Flag is now disabled
}
```

Note: The `enableFlags()` and `disableFlags()` methods on `SetFlagsRule`
are deprecated in favor of the annotation-based approach.  The annotations
provide better readability and support for `FlagsParameterization`.

### 3.7.6  FlagsParameterization

`FlagsParameterization` enables running the same test across multiple
flag combinations:

```java
@RunWith(Parameterized.class)
public class MyParameterizedTest {
    @Parameterized.Parameters(name = "{0}")
    public static List<FlagsParameterization> getParams() {
        return FlagsParameterization.allCombinationsOf(
            Flags.FLAG_FEATURE_A,
            Flags.FLAG_FEATURE_B
        );
    }

    @Rule
    public final SetFlagsRule mSetFlagsRule;

    public MyParameterizedTest(
            FlagsParameterization flags) {
        mSetFlagsRule = new SetFlagsRule(flags);
    }

    @Test
    public void testInteraction() {
        // This test runs 4 times:
        // A=true  B=true
        // A=true  B=false
        // A=false B=true
        // A=false B=false
    }
}
```

When `@EnableFlags` is used with `FlagsParameterization`, tests that
conflict with the parameterization are skipped via JUnit assumption
failure, not failed.

### 3.7.7  Test Mode Code Generation

When `java_aconfig_library` is configured with `mode: "test"`, the
generated `FeatureFlagsImpl.java` throws on every flag access:

```java
public final class FeatureFlagsImpl implements FeatureFlags {
    @Override
    public boolean myFlag() {
        throw new UnsupportedOperationException(
            "Method is not implemented.");
    }
}
```

And `Flags.java` exposes additional methods for test setup:

```java
public static void setFeatureFlags(FeatureFlags featureFlags) {
    Flags.FEATURE_FLAGS = featureFlags;
}

public static void unsetFeatureFlags() {
    Flags.FEATURE_FLAGS = null;
}
```

This pattern forces tests to explicitly configure flag state, preventing
accidental dependencies on production defaults.

### 3.7.8  C++ Test Mode

In C++ test mode, the generated header provides setter functions and a
reset function:

```cpp
namespace com::android::aconfig::test {

// Normal accessor
inline bool my_flag() {
    return provider_->my_flag();
}

// Test setter
inline void my_flag(bool val) {
    provider_->my_flag(val);
}

// Reset all flags
inline void reset_flags() {
    return provider_->reset_flags();
}

}  // namespace
```

C++ test code:

```cpp
TEST(MyTest, FeatureEnabled) {
    com::android::aconfig::test::my_flag(true);
    // Test with flag enabled
    com::android::aconfig::test::reset_flags();
}
```

### 3.7.9  CheckFlagsRule for Device Tests

While `SetFlagsRule` actively sets flag values within the test process,
`CheckFlagsRule` is designed for device-side instrumentation tests where
flags cannot be programmatically controlled.  Instead of setting flag
values, it verifies that the device's flag state matches the test's
requirements:

```java
@RunWith(AndroidJUnit4.class)
public class MyDeviceTest {
    @Rule
    public final CheckFlagsRule mCheckFlagsRule =
        DeviceFlagsValueProvider.createCheckFlagsRule();

    @Test
    @RequiresFlagsEnabled(Flags.FLAG_MY_FEATURE)
    public void testOnlyWhenEnabled() {
        // This test only runs if the device has
        // the flag enabled
    }

    @Test
    @RequiresFlagsDisabled(Flags.FLAG_MY_FEATURE)
    public void testOnlyWhenDisabled() {
        // This test only runs if the device has
        // the flag disabled
    }
}
```

`CheckFlagsRule` reads the actual device flag state (from DeviceConfig
or aconfigd) and skips tests whose preconditions are not met.  This is
essential for CTS tests that must pass on all device configurations.

The distinction between `SetFlagsRule` and `CheckFlagsRule`:

| Aspect          | SetFlagsRule            | CheckFlagsRule              |
|-----------------|-------------------------|-----------------------------|
| Flag control    | Actively sets values    | Reads device state           |
| Test behavior   | Forces flag state       | Skips on mismatch            |
| Use case        | Unit tests, Robolectric | Device instrumentation tests |
| Annotations     | @EnableFlags/@DisableFlags | @RequiresFlagsEnabled/Disabled |
| Implementation  | FakeFeatureFlagsImpl    | DeviceFlagsValueProvider     |

### 3.7.10  Host-Side Flag Testing

Host-side tests run on the development machine, not on a device.  For these
tests, the `HostFlagsValueProvider` resolves `READ_ONLY` flags from the static
aconfig `parsed_flags` proto packaged with the test.  It resolves `READ_WRITE`
flags from the connected device:

```java
// platform_testing/libraries/flag-helpers/junit/
//   src_host/.../host/HostFlagsValueProvider.java

public class HostFlagsValueProvider implements IFlagsValueProvider {
    // READ_ONLY flags: value from the parsed_flag proto
    //   bundled as a test resource
    // READ_WRITE flags: read from the connected device via
    //   "su root aflags list" over adb (falls back to the
    //   static value on user builds, where root is unavailable)
}
```

This enables CTS and similar test suites to make flag-aware decisions
when running tests from a host machine against a connected device.

### 3.7.11  Ravenwood Flag Support

Ravenwood, Android's lightweight host-side unit testing environment for
platform code, runs real platform framework classes on the host JVM.  It uses a
subset of the framework, with no device attached.  `SetFlagsRule` works purely
through reflection on the generated `Flags` / `FakeFeatureFlagsImpl` classes.  So
the same rule and the same `@EnableFlags` / `@DisableFlags` annotations function
under Ravenwood without a dedicated Ravenwood-specific flag provider.  Flag
values resolve against the in-process fake rather than a live device.

### 3.7.12  Testing Architecture Diagram

```mermaid
flowchart TB
    subgraph "Test Setup"
        SF["SetFlagsRule"]
        EF["@EnableFlags"]
        DF["@DisableFlags"]
        EF --> SF
        DF --> SF
    end

    subgraph "Flag Injection"
        SF -->|"Reflection"| FlagsClass["Flags.FEATURE_FLAGS"]
        FlagsClass -->|"Replaced with"| Fake["FakeFeatureFlagsImpl"]
    end

    subgraph "Test Execution"
        TestCode["Test method"]
        TestCode -->|"Flags.myFlag()"| FlagsClass
        FlagsClass --> Fake
        Fake -->|"Map lookup"| Result["true/false"]
    end

    subgraph "Teardown"
        SF -->|"Restore"| Original["FeatureFlagsImpl<br/>(original)"]
    end

    style Fake fill:#c8e6c9
    style Original fill:#fff9c4
```

### 3.7.13  Best Practices for Flag Testing

1. **Test both states.** Every flag should have tests for both enabled and
   disabled paths.  Missing coverage on one path leads to regressions when
   the flag is flipped.

2. **Use annotations over programmatic control.** The `@EnableFlags` and
   `@DisableFlags` annotations are more readable and composable than
   programmatic `enableFlags()` / `disableFlags()` calls.

3. **Test interactions.** When two flags interact, use
   `FlagsParameterization.allCombinationsOf()` to cover all four states.

4. **Use DEVICE_DEFAULT for integration tests.** The
   `DefaultInitValueType.DEVICE_DEFAULT` mode starts with build-time
   defaults, matching production behavior more closely.

5. **Clean up test flags.** `SetFlagsRule` automatically restores flag
   state after each test, but be aware that static state in the code
   under test may retain flag-dependent values.

---

## 3.8  Legacy Feature Flags

Before the aconfig system, Android used several ad hoc mechanisms for
feature flagging.  Understanding these is important because they are still
widely used in the codebase and because aconfig builds upon (and
sometimes delegates to) these older systems.

### 3.8.1  SystemProperties

The `SystemProperties` class (`android.os.SystemProperties`) provides
key-value string properties, many of which function as feature flags:

```java
// Check a system property flag
boolean enabled = SystemProperties.getBoolean(
    "ro.feature.my_feature", false);
```

Property categories relevant to flagging:

| Prefix         | Mutability | Description                              |
|----------------|------------|------------------------------------------|
| `ro.*`         | Read-only  | Set at boot, cannot be changed at runtime |
| `persist.*`    | Persistent | Survives reboot, writable at runtime      |
| `sys.*`        | Volatile   | Writable, lost at reboot                  |
| `debug.*`      | Debug      | Typically used for development flags      |

**Limitations:**

- No type safety -- everything is a string
- No centralized declaration -- properties are defined by convention
- No build-system integration -- values are set in init scripts, build
  properties, or at runtime
- Property values are length-limited: `SystemProperties.PROP_VALUE_MAX` is 91
  (the key length is effectively unbounded today, `PROP_NAME_MAX =
  Integer.MAX_VALUE`)
- No support for per-user or per-profile flags

### 3.8.2  Settings.Global and Settings.Secure

The `Settings` provider offers persistent key-value storage with more
flexibility than SystemProperties:

```java
// Read a settings-based flag
int value = Settings.Global.getInt(
    context.getContentResolver(),
    "my_feature_flag", 0);
```

| Table            | Scope     | Use Case                                |
|------------------|-----------|-----------------------------------------|
| `Settings.Global`| Device-wide | System-level feature flags              |
| `Settings.Secure`| Per-user   | User-specific feature flags             |
| `Settings.System`| Per-user   | User-visible settings (not flags)       |

**Limitations:**

- Requires `ContentResolver` (context dependency)
- Not available before `SettingsProvider` starts
- No type safety beyond basic int/float/string getters
- No centralized declaration or lifecycle management

### 3.8.3  DeviceConfig

`DeviceConfig` (`android.provider.DeviceConfig`) was introduced in Android
10 as a purpose-built feature flag system.  Its implementation now lives in the
ConfigInfrastructure Mainline module at
`packages/modules/ConfigInfrastructure/framework/java/android/provider/DeviceConfig.java`
(it was modularized out of `frameworks/base`).  It stores flags organized by
namespace and supports server-side flag pushes:

```java
// Read a DeviceConfig flag
boolean enabled = DeviceConfig.getBoolean(
    "my_namespace", "my_flag", false);

// Listen for changes
DeviceConfig.addOnPropertiesChangedListener(
    "my_namespace",
    executor,
    properties -> {
        boolean newValue = properties.getBoolean(
            "my_flag", false);
    });
```

DeviceConfig was the precursor to aconfig's runtime storage and still serves as
the backend for flags whose parsed metadata carries the `DEVICE_CONFIG` storage
backend.  Flag authors do not choose that.  `assign_storage_backend()` in
`build/make/tools/aconfig/aconfig/src/commands.rs:133-152` stamps
`metadata.storage` on each `parsed_flag` during `create-cache`.  It picks
`DEVICE_CONFIG` for read-write flags that fall in a Mainline Beta namespace.
Codegen then emits a `FeatureFlagsImpl` that reads through DeviceConfig for
those flags.

Android 17 QPR2 updates `DeviceConfig.java` with a hidden
`NAMESPACE_PERSONAL_CONTEXT = "personal_context"` constant (`@Hide`, lines
433-434) for personal-context features.  It also adds `"system_performance"`
and `NAMESPACE_LATENCY_TRACKER` to `PUBLIC_NAMESPACES` (lines 651-655), which
`@SystemApi getPublicNamespaces()` returns (line 1576) for namespaces readable
without `READ_DEVICE_CONFIG`.

**Limitations:**

- Built on the SettingsProvider `config` table (`Settings.Config`), so it
  carries the same ContentProvider/IPC overhead
- Requires SettingsProvider to be initialized
- No compile-time dead code elimination
- No standardized declaration format (flags are defined by convention)

### 3.8.4  config.xml Resource Overlays

Resource-based feature flags use XML configuration files that can be
overlaid by OEMs:

```xml
<!-- frameworks/base/core/res/res/values/config.xml -->
<resources>
    <integer name="config_multiuserMaxRunningUsers">3</integer>
</resources>
```

OEMs override these through Runtime Resource Overlays (RROs) or
build-time static overlays:

```xml
<!-- device/vendor/overlay/res/values/config.xml -->
<resources>
    <integer name="config_multiuserMaxRunningUsers">5</integer>
</resources>
```

**Limitations:**

- Build-time only (RROs can change at install time, but not dynamically)
- No server-side control
- No lifecycle management
- Overlays are per-device, not per-user or per-population

### 3.8.5  Comparison Matrix

```mermaid
graph LR
    subgraph "Modern (aconfig)"
        A["Declared in .aconfig<br/>Type-safe generated code<br/>Build + Runtime control<br/>Lifecycle managed"]
    end

    subgraph "Legacy"
        B["SystemProperties<br/>String-based<br/>Boot-time only"]
        C["Settings.Global<br/>ContentProvider-based<br/>Runtime writable"]
        D["DeviceConfig<br/>Namespace-organized<br/>Server-pushable"]
        E["config.xml<br/>Resource overlays<br/>OEM-configurable"]
    end

    A -.->|"replaces"| D
    A -.->|"replaces"| B
    A -.->|"replaces"| C
```

| Feature              | aconfig       | SystemProperties | Settings.Global | DeviceConfig | config.xml |
|----------------------|---------------|------------------|-----------------|--------------|------------|
| Type safety          | Yes (codegen) | No               | No              | No           | Limited    |
| Declaration          | `.aconfig`    | Convention       | Convention      | Convention   | XML        |
| Build-time control   | Yes           | Yes              | No              | No           | Yes        |
| Runtime control      | Yes (RW)      | Limited          | Yes             | Yes          | No         |
| Server-side push     | Yes           | No               | No              | Yes          | No         |
| Dead code elim.      | Yes (R8)      | No               | No              | No           | No         |
| Lifecycle mgmt       | Yes           | No               | No              | No           | No         |
| Test infrastructure  | Yes           | Manual           | Manual          | Manual       | Manual     |
| Boot-time available  | Yes (new)     | Yes              | No              | No           | Yes        |
| Per-user             | No            | No               | Secure only     | No           | No         |

### 3.8.6  Build-Time Feature Macros

Before aconfig, native code commonly used preprocessor macros for
feature flagging:

```cpp
// Traditional approach
#ifdef ENABLE_FANCY_RENDERING
    renderFancy(scene);
#else
    renderBasic(scene);
#endif
```

These macros are set at compile time through `Android.bp` or `Android.mk`
`cflags`:

```blueprint
cc_library {
    name: "mylib",
    cflags: ["-DENABLE_FANCY_RENDERING"],
}
```

**Limitations:**

- The flag and its check are disconnected (no single declaration)
- No runtime override capability
- No test infrastructure for exercising both code paths
- Typos in macro names silently create new macros
- No centralized visibility into which flags exist

The aconfig C++ codegen preserves the zero-overhead nature of compile-time
macros for fixed read-only flags (using `constexpr inline` functions and
preprocessor defines).  It also adds runtime flexibility for read-write
flags.

### 3.8.7  @FlaggedApi Annotation

The `@FlaggedApi` annotation (`android.annotation.FlaggedApi`, whose source
lives at `frameworks/libs/modules-utils/java/android/annotation/FlaggedApi.java`)
bridges aconfig flags with the Android API surface.  When a new public API is
gated by a flag:

```java
@FlaggedApi(Flags.FLAG_MY_NEW_API)
public void myNewApi() {
    // This API only exists when the flag is enabled
}
```

The metalava documentation tool and the API surface checker use this
annotation to:

- Include or exclude the API from the public API signature based on
  flag state
- Track which APIs are gated by which flags
- Enforce that finalized APIs are properly associated with their flags
- Generate SDK stubs that reflect the flag-dependent API surface

The `all_aconfig_declarations` singleton generates metadata that
metalava consumes to verify the consistency between flag states and
API visibility.

### 3.8.8  Migration from Legacy to aconfig

When migrating a legacy flag to aconfig:

1. **Declare the flag** in a `.aconfig` file with the same semantic meaning
2. **Generate the library** with `java_aconfig_library` or `cc_aconfig_library`
3. **Replace the legacy read** (`SystemProperties.getBoolean(...)` or
   `DeviceConfig.getBoolean(...)`) with the generated accessor (`Flags.myFlag()`)
4. **Add values** to the appropriate release configuration to match the
   legacy flag's default behavior
5. **Add tests** using `@EnableFlags` / `@DisableFlags`
6. **Remove the legacy flag** once all consumers have migrated

For flags that were previously controlled via `DeviceConfig`, note that the
declaration cannot pick a storage backend.  `verify_fields()` in
`build/make/tools/aconfig/aconfig_protos/src/lib.rs:182-185` rejects any
declaration whose metadata sets `storage`, so a `.aconfig` file containing
`storage:` fails to parse.  aconfig derives the backend itself during
`create-cache`: `READ_ONLY` flags get `NONE`, read-write flags in a Mainline
Beta namespace get `DEVICE_CONFIG`, and everything else gets `ACONFIGD`.  A
migrated flag therefore keeps a DeviceConfig-backed read path only by virtue of
its namespace, not by anything the author writes in the declaration.

### 3.8.9  Removal of Legacy FeatureFlagsService

Android 17 QPR2 deletes the legacy `com.android.server.flags.FeatureFlagsService`
from `SystemServer`
(`frameworks/base/services/java/com/android/server/SystemServer.java`).  That
pre-aconfig service and its hidden `android.flags.*` client APIs, along with
`frameworks/base/services/flags/` and `Context.FEATURE_FLAGS_SERVICE`, were
removed together.  They had no production consumers and exposed unnecessary
system-server attack surface.  All framework and platform feature-flag
management now flows through `aconfig`, `aconfigd`, and (for Mainline Beta
namespaces) `DeviceConfig`.

---

## 3.9  Flag Grouping

Android 17 QPR2 introduces **flag grouping**, allowing multiple boolean member
flags to share a single parent group flag's value and permission.  Teams can
keep fine-grained flags in code while rolling out or rolling back an entire
feature set through one control knob.

### 3.9.1  Why Flag Grouping

Large platform features often span several packages and sub-features.  Without
grouping, operators must coordinate server overrides across every individual
flag to avoid half-enabled states.  Flag grouping binds member flags to one
`PURPOSE_FLAG_GROUP` parent flag at release-configuration time.  When a member
flag is ready to launch or clean up independently, release owners simply stop
referencing `grouped_by` in that release's values file.

### 3.9.2  Declarations, Release Values, and Soong Wiring

A group flag is declared with `purpose: PURPOSE_FLAG_GROUP` (enum value `3` in
`aconfig.proto:132`).  Each candidate member flag declares a `group`
`FlagReference` pointing to its parent (`aconfig.proto:78-81,122`).  Here are
real examples from `build/make/tools/aconfig/aconfig/tests/`:

```protobuf
// File: build/make/tools/aconfig/aconfig/tests/group_test.aconfig

package: "com.android.aconfig.test.group"
container: "system"

flag {
    name: "the_group_flag"
    namespace: "core_experiments"
    description: "This is the group flag"
    bug: "123"
    is_fixed_read_only: true
    metadata {
        purpose: PURPOSE_FLAG_GROUP
    }
}
```

```protobuf
// File: build/make/tools/aconfig/aconfig/tests/member1_test.aconfig

package: "com.android.aconfig.test.member1"
container: "system"

flag {
    name: "member_flag_one"
    namespace: "core_experiments"
    description: "Member flag one (grouped)"
    bug: "123"
    is_fixed_read_only: true
    group {
        package: "com.android.aconfig.test.group"
        name: "the_group_flag"
    }
}
```

Declaring `group` alone does not bind the member flag.  Activation happens in a
release-configuration `.values` / `.textproto` file through `grouped_by`:

```protobuf
// File: build/make/tools/aconfig/aconfig/tests/member1_values.textproto

flag_value {
    package: "com.android.aconfig.test.member1"
    name: "member_flag_one"
    grouped_by {
        package: "com.android.aconfig.test.group"
        name: "the_group_flag"
    }
}
```

In `Android.bp`, the member package's `aconfig_declarations` module lists the
group module(s) in `group_declarations`
(`build/make/tools/aconfig/aconfig/Android.bp:396-403`):

```blueprint
aconfig_declarations {
    name: "aconfig.test.member1.declarations",
    package: "com.android.aconfig.test.member1",
    container: "system",
    srcs: ["tests/member1_test.aconfig"],
    group_declarations: ["aconfig.test.group.declarations"],
}
```

Strict build-time validation enforces group invariants in
`build/make/tools/aconfig/aconfig_protos/src/lib.rs:251-266,447-469,538-584`:

- **No conflicting overrides:** A `flag_value` setting `grouped_by` cannot also
  set `state`, `permission`, or `value_int`.
- **Boolean only, no nesting (`parsed_flag::verify_fields()`):** Grouped member
  flags must be boolean, and a `PURPOSE_FLAG_GROUP` flag cannot itself belong
  to another group.
- **Cross-flag checks (`verify_group_flags()`):** The referenced parent must
  exist, carry `PURPOSE_FLAG_GROUP`, belong to the same container, and have a
  matching `is_fixed_read_only` setting.

During `aconfig create-cache`, Soong passes each `group_declarations` cache via
`--group-cache` (`build/soong/aconfig/init.go:44`).  The `ParsedCommand::CreateCache`
handler (`main.rs:134`) invokes `commands::parse_flags()` (`commands.rs:187`).
It imports the referenced group packages and copies each group flag's
`permission` onto its activated members (`commands.rs:414-455`).  At the tree
level, `AllDeclarationsRule` and `AllDeclarationsRuleTextProto` pass
`--verify-groups` to `aconfig dump-cache` (`build/soong/aconfig/init.go:71,76`).

### 3.9.3  Late-Resolution Code Generation

Code generation treats group flags and member flags differently across Java,
C++, and Rust (`codegen/mod.rs:34-76`, `codegen/java.rs:53-58,339-365`,
`codegen/cpp.rs:41-46,260-285`, `codegen/rust.rs:38-43,197-226`):

1. **Group flags are omitted from generated accessors.** Application and
   framework code never calls `Flags.theGroupFlag()` directly; callers keep
   checking their own member flag names.
2. **Read-only grouped members inline `group_default_value`.** When a group
   flag resolves to `READ_ONLY`, member getters return the group's compile-time
   value directly and receive matching `@AssumeTrueForR8` / `@AssumeFalseForR8`
   annotations.
3. **Read-write grouped members read the group package at runtime.** Codegen
   computes `get_group_flag_offset()` and `get_group_package_fingerprint()`
   (SipHash13 of the group package).  Generated Java
   (`FeatureFlagsImpl.new_storage.java.template:40-71`), C++, and Rust
   (`rust.template:53-99`) load the group package and read at `group_offset`.
   Exported Java code loads the group's `AconfigPackage`
   (`ExportedFlags.java.template:25-34`), while legacy DeviceConfig templates
   read the group flag's namespace and name.

Because a member cache now embeds imported group packages, Soong passes
`--package ${package}` explicitly to `create-java-lib`, `create-cpp-lib`, and
`create-rust-lib` (`build/soong/aconfig/codegen/init.go:41,59,73`).

### 3.9.4  Runtime Propagation in aconfigd and aflags

Runtime group handling in `aconfigd` is **off by default** in Android 17 QPR2.
It is gated behind `com.android.aconfig.flags.enable_aconfig_flag_grouping`
(`build/make/tools/aconfig/aconfig_flags/flags.aconfig:52-58`,
`is_fixed_read_only: true`, with no release-config override enabled).

When that flag is enabled, `aconfigd` manages group state in three steps:

1. **Lazy group-map cache:** `StorageFiles::get_group_mapping_table()`
   (`packages/modules/ConfigInfrastructure/aconfigd/src/storage_files.rs:276-383`)
   scans `/<container>/etc/aconfig_flags.pb` for flags with
   `group_info.is_group_activated = true` and caches the result at
   `/metadata/aconfig/maps/<container>.group.pb` (`GroupMapping` proto in
   `packages/modules/ConfigInfrastructure/aconfigd/proto/aconfigd.proto:32-45`).
   The container digest includes `flags_pb`, and `.group.pb` is deleted on
   container updates or wipes.
2. **Boot-time value cascade:** During boot-copy creation,
   `apply_grouping_overrides()` (`storage_files.rs:1023-1060`) copies each
   group flag's resolved boot value into its member flags' boot slots.
3. **Override guard and immediate cascade:** `override_flag_value()` in
   `storage_files_manager.rs:331-386` rejects direct overrides on grouped
   member flags with `AconfigdError::CannotOverrideMemberFlag` (`lib.rs:149-150`).
   For `LOCAL_IMMEDIATE` overrides on a group flag, it immediately writes the
   new value into every member flag's boot value file.

`FlagQueryReturnMessage` (`aconfigd.proto:176-178`) reports `grouped_by`,
`is_group_flag`, and `has_group_override` back to clients.  The `aflags` CLI
uses these fields to display hierarchical `▼ [GROUP]` trees by default.  It
also shows `group(<group_flag>)` provenance under `--plain` and rejects member
overrides client-side (see section 3.4.10).

#### Flag Grouping Build and Runtime Flow

```mermaid
flowchart TB
    GD["Group .aconfig<br/>(PURPOSE_FLAG_GROUP)"] --> GC["Group cache<br/>(--group-cache)"]
    MD["Member .aconfig<br/>(group: FlagReference)"] --> CC["aconfig create-cache"]
    MV["Release .values<br/>(grouped_by)"] --> CC
    GC --> CC

    CC --> CG["Codegen (Java / C++ / Rust)<br/>Member reads group_offset<br/>Group accessor omitted"]
    CC --> PB["/{container}/etc/aconfig_flags.pb"]

    PB -->|"Lazy extract<br/>(when grouping enabled)"| GPB["/metadata/aconfig/maps/<br/>{container}.group.pb"]
    GPB --> AD["aconfigd<br/>Boot cascade + guard<br/>(CannotOverrideMemberFlag)"]
    AD --> AF["aflags list<br/>(Tree view / --plain)"]

    style GD fill:#e1f5fe
    style MD fill:#e1f5fe
    style MV fill:#e1f5fe
    style CC fill:#fff9c4
    style CG fill:#c8e6c9
    style AD fill:#ffe0b2
```

---

## 3.10  Android 17 and QPR2 Evolution

This section consolidates Android 17 and QPR2 (`android-17.0.0_r2`, SDK `37.2`
/ `CINNAMON_BUN_2`) changes to aconfig.  Each subsection gives source citations
and current rollout status.

### 3.10.1  Integer Flags and Version-4 Storage

Through Android 16, every aconfig flag was boolean.  Android 17 added the
`flag_type` schema (`FLAG_TYPE_INTEGER = 2` in `aconfig.proto:70-76`), parser
gate (`RELEASE_ACONFIG_ENABLE_INT_FLAG`), and version-4 storage metadata.

Android 17 QPR2 completes the low-level v4 `int64` storage and codegen plumbing:

- **v4 binary layout:** `FlagValueHeader` (`flag_value.rs:30-39,184-218`) adds
  `num_int_flags` and `int_value_offset`, storing 8-byte little-endian `i64`
  values after the boolean array.  `FlagInfoHeader` (`flag_info.rs:30-39`) adds
  `num_int_flags` and `int_flag_offset`, while `FlagInfoList`
  (`flag_info.rs:247-251`) adds `int_nodes`.  `PackageTableNode`
  (`package_table.rs:100-112`) adds `int_start_index`.
- **Cross-language storage APIs:** `aconfig_storage_read_api/src/lib.rs:185-260`
  exposes `Int64FlagValueQueryCXX` and `get_int64_flag_value_cxx` over
  `cxx::bridge`.  `aconfig_storage_write_api/src/lib.rs:71-80` adds
  `set_int64_flag_value`.  Java's `FlagValueList.getInt64(int)`
  (`FlagValueList.java:41-49`) reads v4 files.
- **Typed code generation:** Java (`codegen/java.rs:277-283`, `long`,
  `CustomFeatureFlags.getGenericValue()`, `FakeFeatureFlagsImpl.setFlag(String,
  long)`), C++ (`codegen/cpp.rs:206-214`, `int64_t`, `std::atomic_int64_t`
  cache), and Rust (`codegen/rust.rs:147-152`, `i64`) all generate integer
  accessors.
- **Current rollout status:** `RELEASE_ACONFIG_PARSE_V4` is enabled in
  `trunk_staging`, while `RELEASE_ACONFIG_STORAGE_VERSION` remains `"2"` and
  `RELEASE_ACONFIG_ENABLE_INT_FLAG` stays `false`.  Higher-level Java wrappers
  (`AconfigPackage`, `AconfigPackageInternal`, `PlatformAconfigPackageInternal`)
  do not yet implement `getInt64FlagValue()`.

### 3.10.2  Flag Grouping

Android 17 QPR2 adds end-to-end build-time flag grouping (`PURPOSE_FLAG_GROUP`,
`group_declarations`, `--group-cache`, `--verify-groups`, and late-resolution
codegen across Java, C++, and Rust).  Runtime propagation and override guards
in `aconfigd` remain gated off by default behind
`com.android.aconfig.flags.enable_aconfig_flag_grouping`
(`build/make/tools/aconfig/aconfig_flags/flags.aconfig:52-58`), while `aflags`
ships group tree rendering and `--plain` output.  See section 3.9 for details.

### 3.10.3  Graduated Java and C++ Codegen Optimizations

Four build flags introduced in Android 17 launched and were removed in Android
17 QPR2, making their behaviors unconditional:

- **Read-only Java optimization** (`RELEASE_ACONFIG_OPTIMIZE_READ_ONLY_JAVA`
  removed): non-test `Flags.java` getters return read-only defaults directly,
  and `CustomFeatureFlags.isOptimizationEnabled()` returns `true` outside test
  mode (`Flags.java.template:55-56`, `CustomFeatureFlags.java.template:65-67`).
- **Java impl-interface removal**
  (`RELEASE_ACONFIG_DEFAULT_ALLOW_JAVA_IMPL_INTERFACE_REMOVAL` removed):
  `java_aconfig_library.go:111` enables removal by default unless a module sets
  `preserve_legacy_impl_interface: true`.
- **Minor-SDK checks and `@ChecksSdkIntAtLeast`**
  (`RELEASE_ACONFIG_SUPPORT_MINOR_SDK` and
  `RELEASE_ACONFIG_GENERATE_CHECKS_SDK_ANNOTATION` removed):
  `convert_finalized_flags/Android.bp:20` hardcodes `support_minor_sdk`, and
  exported/internal templates unconditionally emit `@ChecksSdkIntAtLeast`.

Additional QPR2 codegen updates:

- Java templates use `@android.annotation.Hide` instead of `/** @hide */`,
  drop `@AconfigFlagAccessor`, and omit `Flags.java` in single-exported-file
  mode (`codegen/java.rs:160-164`).
- `RELEASE_ACONFIG_FINALIZE_INTERNAL_MODE` (off by default,
  `codegen/java.rs:397-417`) can force finalized boolean flags to `ENABLED` and
  `READ_ONLY` in `production` mode.
- C++ splits test codegen into `cpp_test_source_file.template`
  (`codegen/cpp.rs:96-99`), Rust enables package fingerprinting unconditionally
  (`commands.rs:565-571`), and both add `get_flag_provider_for_internal_testing()`.
- `RELEASE_ACONFIG_CPP_LAZY_INIT` and `RELEASE_ACONFIG_OPTIMIZE_READ_WRITE_JAVA`
  are declared with `bool_value: false` under `build/release/flag_declarations/`,
  but their `--lazy-init` C++/Soong and read-write Java codegen changes were
  reverted before `android-17.0.0_r2`.

### 3.10.4  Finalized-Flag and Exported-Flag Pipeline

`all_aconfig_declarations` remains split into a module (running the
metalava / finalized-flags pipeline) and a singleton (emitting combined
artifacts), paired with `all_aconfig_declarations_extension` (section 3.6.10).
In Android 17 QPR2, `AllDeclarationsRule` adds `--verify-groups`
(`build/soong/aconfig/init.go:71,76`), `RELEASE_ACONFIG_FINALIZE_NON_API_FLAGS`
defaults to `true`, and `exported_java_aconfig_library` builds per-module
srcjars before merging them with `android.MergeZipsRule`
(`build/soong/aconfig/exported_java_aconfig_library.go:29-63`).

### 3.10.5  Runtime Daemon, Boot-Loop Counter, and aflags

The runtime daemon and CLI saw significant QPR2 cleanup and additions:

- **Unconditional daemon split:** `enable_aconfig_storage_daemon` was deleted,
  and runtime `enable_aconfigd_from_mainline` checks were removed.
  `aconfigd-system` always uses `/metadata/aconfig/platform_storage_records.pb`
  while `aconfigd-mainline` uses `/metadata/aconfig/mainline_storage_records.pb`.
  `enable_earlier_aconfigd` is `ENABLED` and `READ_ONLY` since `cp1a`.
- **Early-boot loop counter (scaffolded, off by default):** Gated behind
  `enable_boot_loop_detector` (`new_aconfig_storage.aconfig:77-83`),
  `check_and_increment_boot_count()` (`aconfigd.rs:678-712`) tracks boots in
  `/metadata/aconfig/flags/boot_count.pb`.  It resets on `build_fingerprint`
  changes and warns at `>= 3` (recovery action left blank), while
  `aconfigd.rc:40-41` removes `boot_count.pb` when `sys.boot_completed=1`.
- **OTA writeback:** `writeback_unstaged_ota_flags` (enabled in `cp4a`)
  preserves failed non-read-only OTA overrides in `/metadata/aconfig/flags/ota.pb`
  (`storage_files_manager.rs:452-467`).
- **Bootloader and kernel-cmdline sync:** `enable_bootloader_sync` (enabled
  `READ_ONLY` in `cp3a` and `cp4a`, `new_aconfig_storage.aconfig:52-58`) enables
  `StorageFilesManager::update_bootloader()`
  (`storage_files_manager.rs:606-666`).  When `kcmdline.loaded == "1"`, it syncs
  next-boot overrides for `com.android.kcmdline.rust_binder` to
  `kcmdline.binder` (`"rust"` or `"unset"`) for the next kernel boot.
- **`aflags` CLI:** `--format proto` is now unconditional
  (`aflags/src/main.rs:584-592`), and `aflags list` defaults to group tree view
  with `--plain` fallback.  Member overrides are rejected client-side, and
  `exec_to_invoke_aflags` (off by default) avoids shim output buffering.

### 3.10.6  Legacy Cleanup, DeviceConfig, and Release Configs

- **Legacy `FeatureFlagsService` removed:** Android 17 QPR2 deletes
  `com.android.server.flags.FeatureFlagsService` from `SystemServer`, along
  with `frameworks/base/services/flags/`, hidden `android.flags.*`, and
  `Context.FEATURE_FLAGS_SERVICE` (section 3.8.9).
- **`DeviceConfig` namespaces:** `DeviceConfig.java` adds `@Hide
  NAMESPACE_PERSONAL_CONTEXT = "personal_context"` (lines 433-434) and appends
  `"system_performance"` and `NAMESPACE_LATENCY_TRACKER` to `PUBLIC_NAMESPACES`
  (lines 651-655).
- **Release-config progression:** `cp3a` (`37.1`, SDK Extension `23`, `gnu++23`)
  and `cp4a` (`37.2`, SDK Extension `24`, `2026-12-05`) advance the release
  train.  `aosp_current` aliases `cp4a` (section 3.6.5).
- **Soong refinements:** `aconfig_declarations` gains `group_declarations`,
  internal-test `values`, configurable `srcs`, response files with
  `CpIfChanged`, and unique `<module>.aconfig.pb` cache names.
  `java_aconfig_library` auto-adds five shared libraries when
  `sdk_version != "none"`, and all codegen rules pass `--package ${package}`.

---

## 3.11  Try It

The following exercises walk through the complete aconfig workflow, from
declaring a flag to testing it in all states.

### 3.11.1  Exercise 1: Inspect Existing Flags

Explore the flags declared in the AOSP tree:

```bash
# Count all .aconfig declaration files
find . -name "*.aconfig" -type f | wc -l
# Expected: ~530 files (Android 17 QPR2)

# Examine a simple flag declaration
cat system/core/init/init.aconfig

# Examine a complex declaration with metadata
cat packages/modules/ConfigInfrastructure/framework/flags.aconfig

# Look at the Android.bp that wires up declarations
cat frameworks/base/android-sdk-flags/Android.bp
```

### 3.11.2  Exercise 2: Trace the Build Pipeline

Follow a single flag through the build system:

```bash
# Find all aconfig_declarations modules for a package
grep -r "aconfig_declarations {" \
    frameworks/base/android-sdk-flags/Android.bp

# Find the corresponding java_aconfig_library
grep -A5 "java_aconfig_library {" \
    frameworks/base/android-sdk-flags/Android.bp

# See which release configs set values for this package
find build/release/aconfig -name "*.textproto" \
    -exec grep -l "android.sdk" {} \;
```

### 3.11.3  Exercise 3: Examine Generated Code

After building, inspect the generated flag code:

```bash
# Build the flag library
m android.sdk.flags-aconfig-java

# Find the generated source jar
find out/soong/.intermediates -name "*.srcjar" \
    -path "*android.sdk.flags-aconfig-java*"

# Extract and examine
mkdir /tmp/flags-gen
cd /tmp/flags-gen
unzip <path-to-srcjar>
cat android/sdk/Flags.java
cat android/sdk/FeatureFlags.java
cat android/sdk/FeatureFlagsImpl.java
```

### 3.11.4  Exercise 4: Use the aconfig Tool Directly

The `aconfig` binary can be used standalone for exploration:

```bash
# Build the aconfig tool
m aconfig

# Create a test .aconfig file
cat > /tmp/test.aconfig << 'EOF'
package: "com.example.test"
container: "system"

flag {
    name: "my_test_flag"
    namespace: "test_namespace"
    description: "A test flag for learning"
    bug: "12345"
}

flag {
    name: "my_readonly_flag"
    namespace: "test_namespace"
    description: "A read-only test flag"
    bug: "12345"
    is_fixed_read_only: true
}
EOF

# Create a values override file
cat > /tmp/test.values << 'EOF'
flag_value {
    package: "com.example.test"
    name: "my_test_flag"
    state: ENABLED
    permission: READ_WRITE
}
flag_value {
    package: "com.example.test"
    name: "my_readonly_flag"
    state: ENABLED
    permission: READ_ONLY
}
EOF

# Create the cache
aconfig create-cache \
    --package com.example.test \
    --container system \
    --declarations /tmp/test.aconfig \
    --values /tmp/test.values \
    --cache /tmp/test-cache.pb

# Dump the cache in human-readable format
aconfig dump-cache \
    --cache /tmp/test-cache.pb \
    --format '{fully_qualified_name} state={state} \
              permission={permission}'

# Generate Java code (--package is required in Android 17 QPR2)
mkdir -p /tmp/java-out
aconfig create-java-lib \
    --package com.example.test \
    --cache /tmp/test-cache.pb \
    --mode production \
    --out /tmp/java-out

# Examine the generated code
find /tmp/java-out -name "*.java" -exec echo "=== {} ===" \; \
    -exec cat {} \;
```

### 3.11.5  Exercise 5: Query Flags with dump-cache

The `dump-cache` command supports rich formatting and filtering:

```bash
# Show all flags with their trace (which files set values)
aconfig dump-cache \
    --cache /tmp/test-cache.pb \
    --format '{fully_qualified_name} {trace}'

# Filter by permission
aconfig dump-cache \
    --cache /tmp/test-cache.pb \
    --filter 'permission:READ_WRITE' \
    --format '{name}: {state}'

# Filter by state
aconfig dump-cache \
    --cache /tmp/test-cache.pb \
    --filter 'state:ENABLED+permission:READ_ONLY' \
    --format '{fully_qualified_name}'

# Output as text protobuf
aconfig dump-cache \
    --cache /tmp/test-cache.pb \
    --format textproto
```

### 3.11.6  Exercise 6: Write Flag-Guarded Code

Create a simple module that uses aconfig flags.

**Step 1: Declare flags** (`my_module/flags.aconfig`):

```protobuf
package: "com.example.mymodule"
container: "system"

flag {
    name: "enable_new_algorithm"
    namespace: "performance"
    description: "Use the new O(n log n) algorithm"
    bug: "999999"
}

flag {
    name: "enable_caching"
    namespace: "performance"
    description: "Enable result caching"
    bug: "999998"
    is_fixed_read_only: true
}
```

**Step 2: Add build rules** (`my_module/Android.bp`):

```blueprint
aconfig_declarations {
    name: "my-module-flags",
    package: "com.example.mymodule",
    container: "system",
    srcs: ["flags.aconfig"],
}

java_aconfig_library {
    name: "my-module-flags-java",
    aconfig_declarations: "my-module-flags",
}

java_library {
    name: "my-module",
    srcs: ["src/**/*.java"],
    static_libs: ["my-module-flags-java"],
}
```

**Step 3: Use flags in code** (`my_module/src/.../MyProcessor.java`):

```java
import com.example.mymodule.Flags;

public class MyProcessor {
    public Result process(Input input) {
        if (Flags.enableNewAlgorithm()) {
            return newAlgorithm(input);
        } else {
            return legacyAlgorithm(input);
        }
    }

    private Result fetchResult(Key key) {
        if (Flags.enableCaching()) {
            Result cached = cache.get(key);
            if (cached != null) return cached;
        }
        Result result = computeResult(key);
        if (Flags.enableCaching()) {
            cache.put(key, result);
        }
        return result;
    }
}
```

### 3.11.7  Exercise 7: Write Flag Tests

Write tests covering both flag states:

```java
import static org.junit.Assert.*;

import android.platform.test.annotations.DisableFlags;
import android.platform.test.annotations.EnableFlags;
import android.platform.test.flag.junit.SetFlagsRule;
import com.example.mymodule.Flags;

import org.junit.Rule;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.junit.runners.JUnit4;

@RunWith(JUnit4.class)
public class MyProcessorTest {

    @Rule
    public final SetFlagsRule mSetFlagsRule = new SetFlagsRule();

    private final MyProcessor mProcessor = new MyProcessor();

    @Test
    @EnableFlags(Flags.FLAG_ENABLE_NEW_ALGORITHM)
    public void testNewAlgorithm() {
        Result result = mProcessor.process(testInput);
        // Verify new algorithm behavior
        assertEquals(expectedNewResult, result);
    }

    @Test
    @DisableFlags(Flags.FLAG_ENABLE_NEW_ALGORITHM)
    public void testLegacyAlgorithm() {
        Result result = mProcessor.process(testInput);
        // Verify legacy algorithm behavior
        assertEquals(expectedLegacyResult, result);
    }

    @Test
    @EnableFlags({
        Flags.FLAG_ENABLE_NEW_ALGORITHM,
        Flags.FLAG_ENABLE_CACHING
    })
    public void testNewAlgorithmWithCaching() {
        Result first = mProcessor.process(testInput);
        Result second = mProcessor.process(testInput);
        // Verify caching behavior
        assertSame(first, second);
    }
}
```

### 3.11.8  Exercise 8: Parameterized Flag Testing

Test all flag combinations:

```java
import android.platform.test.flag.junit.SetFlagsRule;
import android.platform.test.flag.junit.FlagsParameterization;
import com.example.mymodule.Flags;

import org.junit.Rule;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.junit.runners.Parameterized;

import java.util.List;

@RunWith(Parameterized.class)
public class MyProcessorParameterizedTest {

    @Parameterized.Parameters(name = "{0}")
    public static List<FlagsParameterization> getParams() {
        return FlagsParameterization.allCombinationsOf(
            Flags.FLAG_ENABLE_NEW_ALGORITHM,
            Flags.FLAG_ENABLE_CACHING
        );
        // Generates 4 combinations:
        // [new=T, cache=T], [new=T, cache=F],
        // [new=F, cache=T], [new=F, cache=F]
    }

    @Rule
    public final SetFlagsRule mSetFlagsRule;

    public MyProcessorParameterizedTest(
            FlagsParameterization flags) {
        mSetFlagsRule = new SetFlagsRule(flags);
    }

    @Test
    public void testProcessNeverCrashes() {
        MyProcessor processor = new MyProcessor();
        // This test runs 4 times, once per combination
        Result result = processor.process(testInput);
        assertNotNull(result);
    }
}
```

### 3.11.9  Exercise 9: Inspect Runtime Flag State on Device

Use device tools to examine and manipulate flags at runtime:

```bash
# List all aconfig flags (hierarchical group tree view by default)
adb shell aflags list

# List all flags as flat rows or Base64 protobuf
adb shell aflags list --plain
adb shell aflags list --format proto | head -c 80

# Filter by package
adb shell aflags list --plain | grep "com.android.init"

# Check a specific flag value
adb shell device_config get \
    core_experiments_team_internal \
    android.provider.flags.dump_improvements

# Override a read-write flag
adb shell aflags enable \
    android.provider.flags.dump_improvements

# Verify the override
adb shell aflags list --plain | grep dump_improvements

# Clear the override (the subcommand is "unset")
adb shell aflags unset \
    android.provider.flags.dump_improvements

# Inspect flag storage files
adb shell ls -la /metadata/aconfig/
adb shell ls -la /metadata/aconfig/maps/
adb shell ls -la /metadata/aconfig/flags/
adb shell ls -la /metadata/aconfig/boot/
```

### 3.11.10  Exercise 10: Create a C++ Flag Library

Integrate aconfig with a native module:

**Step 1: Declare flags** (`my_native/flags.aconfig`):

```protobuf
package: "com.example.mynative"
container: "system"

flag {
    name: "use_new_codec"
    namespace: "media"
    description: "Use the new hardware codec path"
    bug: "111111"
}
```

**Step 2: Build rules** (`my_native/Android.bp`):

```blueprint
aconfig_declarations {
    name: "my-native-flags",
    package: "com.example.mynative",
    container: "system",
    srcs: ["flags.aconfig"],
}

cc_aconfig_library {
    name: "my-native-flags-cc",
    aconfig_declarations: "my-native-flags",
}

cc_library {
    name: "my-native-lib",
    srcs: ["my_codec.cpp"],
    shared_libs: [
        "my-native-flags-cc",
        "libaconfig_storage_read_api_cc",
        "libbase",
        "liblog",
    ],
}
```

**Step 3: Use in C++ code** (`my_native/my_codec.cpp`):

```cpp
#include "com_example_mynative.h"

void processFrame(Frame& frame) {
    if (com::example::mynative::use_new_codec()) {
        newCodecPath(frame);
    } else {
        legacyCodecPath(frame);
    }
}
```

### 3.11.11  Exercise 11: Explore the Soong Build Integration

Trace how Soong processes aconfig modules:

```bash
# Look at the Soong module registration
cat build/soong/aconfig/init.go

# Examine the declarations module implementation
cat build/soong/aconfig/aconfig_declarations.go

# See how values flow from release config to declarations
grep -n "ReleaseAconfigValueSets" \
    build/soong/aconfig/aconfig_declarations.go

# Examine the codegen module types
cat build/soong/aconfig/codegen/init.go

# Look at the Java codegen integration
cat build/soong/aconfig/codegen/java_aconfig_library.go

# See the all_aconfig_declarations singleton
cat build/soong/aconfig/all_aconfig_declarations.go
```

### 3.11.12  Exercise 12: Examine the aconfig Proto Schema

Study the protobuf definitions that underpin the system:

```bash
# The main aconfig proto definition
cat build/make/tools/aconfig/aconfig_protos/protos/aconfig.proto

# The internal proto for finalized flags
cat build/make/tools/aconfig/aconfig_protos/protos/aconfig_internal.proto

# The storage metadata proto
cat build/make/tools/aconfig/aconfig_storage_file/protos/\
    aconfig_storage_metadata.proto
```

Key messages to understand:

| Message            | File             | Purpose                                    |
|--------------------|------------------|--------------------------------------------|
| `flag_declaration` | `aconfig.proto`  | Input: individual flag declaration          |
| `flag_declarations`| `aconfig.proto`  | Input: package-level declaration wrapper    |
| `flag_value`       | `aconfig.proto`  | Input: value override for a flag            |
| `flag_values`      | `aconfig.proto`  | Input: collection of value overrides        |
| `parsed_flag`      | `aconfig.proto`  | Output: fully resolved flag with trace      |
| `parsed_flags`     | `aconfig.proto`  | Output: collection of resolved flags        |
| `tracepoint`       | `aconfig.proto`  | Output: origin record for a flag value      |
| `finalized_flag`   | `aconfig_internal.proto` | Internal: API finalization record  |
| `storage_file_info`| `aconfig_storage_metadata.proto` | Storage file locations   |

---

## Summary

The aconfig feature flag system represents a fundamental shift in how Android
manages the gap between code development and feature availability.  Its key
contributions to the platform are:

**Build-time infrastructure:**

- The `.aconfig` declaration format provides a standardized, protobuf-backed
  schema for flag metadata (package, namespace, container, permission,
  purpose, integer types, and group links)
- The Soong module types (`aconfig_declarations`, `aconfig_values`,
  `aconfig_value_set`, `java_aconfig_library`, `cc_aconfig_library`,
  `rust_aconfig_library`) create a type-safe, dependency-tracked pipeline
  from declaration to usable library
- Release configurations (`cp3a`, `cp4a`, `trunk_staging`) select value sets
  and flag-group bindings without source edits

**Code generation:**

- The `aconfig` tool generates type-safe boolean and 64-bit integer accessor
  code in Java, C++, and Rust, eliminating string-based flag lookups
- Read-only Java optimization, impl-interface removal, minor-SDK checks, and
  late-resolution group lookups reduce generated overhead
- Four code generation modes (production, test, exported, force-read-only)
  serve different build contexts

**Runtime resolution:**

- The split `aconfigd-system` and `aconfigd-mainline` daemons serve
  memory-mapped storage files (including the v4 `int64` format) with zero-IPC
  reads and early-boot availability
- Legacy `FeatureFlagsService` is removed from `SystemServer`, while
  `DeviceConfig` remains available for Mainline Beta namespaces
- Read-write flags support server-side and local overrides via `aflags`
  (with hierarchical group views) without requiring OTA updates

**Testing:**

- The `SetFlagsRule`, `@EnableFlags` / `@DisableFlags` annotations, and
  `FlagsParameterization` provide comprehensive unit testing support
- Generated `FakeFeatureFlagsImpl` classes and native internal-testing
  providers enable isolated testing
- Test mode generation forces explicit flag configuration, preventing
  accidental dependencies on production defaults

These capabilities work together: trunk-stable development, type-safe
code generation, efficient runtime resolution, and comprehensive testing.
They address the fundamental challenge of shipping hundreds of features on a
continuous development cadence while the platform stays stable.

### Key Source Files

| Path | Description |
|------|-------------|
| `build/make/tools/aconfig/aconfig_protos/protos/aconfig.proto` | Flag declaration, grouping, integer type, and value protobuf schema |
| `build/make/tools/aconfig/aconfig_protos/src/lib.rs` | Flag verification and `verify_group_flags()` validation |
| `build/make/tools/aconfig/aconfig/src/commands.rs` | Core aconfig tool commands, group cache import, and storage creation |
| `build/make/tools/aconfig/aconfig/src/codegen/java.rs` | Java code generation (boolean, `long`, grouping, exported) |
| `build/make/tools/aconfig/aconfig/src/codegen/cpp.rs` | C++ code generation (boolean, `int64_t`, grouping) |
| `build/make/tools/aconfig/aconfig/src/codegen/rust.rs` | Rust code generation (boolean, `i64`, grouping) |
| `build/make/tools/aconfig/aconfig/src/codegen/mod.rs` | `CodegenMode` enum and shared group offset/fingerprint helpers |
| `build/make/tools/aconfig/aconfig/templates/Flags.java.template` | Java `Flags` class template |
| `build/make/tools/aconfig/aconfig/templates/FeatureFlags.java.template` | Java `FeatureFlags` interface template |
| `build/make/tools/aconfig/aconfig/templates/FeatureFlagsImpl.new_storage.java.template` | New storage `FeatureFlagsImpl` template (with group loading) |
| `build/make/tools/aconfig/aconfig/templates/FeatureFlagsImpl.legacy_flag.internal.java.template` | DeviceConfig (legacy) `FeatureFlagsImpl` template |
| `build/make/tools/aconfig/aconfig/templates/ExportedFlags.java.template` | Exported flags accessor template |
| `build/make/tools/aconfig/aconfig/templates/FeatureFlagsImpl.test_mode.java.template` | Test mode `FeatureFlagsImpl` template |
| `build/make/tools/aconfig/aconfig/templates/FakeFeatureFlagsImpl.java.template` | Test fake implementation template (`boolean` and `long`) |
| `build/make/tools/aconfig/aconfig/templates/CustomFeatureFlags.java.template` | Custom delegation wrapper template |
| `build/make/tools/aconfig/aconfig/templates/cpp_exported_header.template` | C++ header template |
| `build/make/tools/aconfig/aconfig/templates/cpp_source_file.template` | C++ production source template |
| `build/make/tools/aconfig/aconfig/templates/cpp_test_source_file.template` | C++ test source template (Android 17 QPR2) |
| `build/soong/aconfig/init.go` | Soong module registration and build rules (`--group-cache`, `--verify-groups`) |
| `build/soong/aconfig/aconfig_declarations.go` | `aconfig_declarations` module type (`group_declarations`) |
| `build/soong/aconfig/aconfig_values.go` | `aconfig_values` module type |
| `build/soong/aconfig/aconfig_value_set.go` | `aconfig_value_set` module type |
| `build/soong/aconfig/all_aconfig_declarations.go` | Module + singleton collecting all declarations |
| `build/soong/aconfig/all_aconfig_declarations_extension.go` | Extension module for extra API surfaces |
| `build/soong/aconfig/exported_java_aconfig_library.go` | Per-module exported srcjar + merge singleton |
| `build/soong/aconfig/codegen/init.go` | Codegen module registration and build rules |
| `build/soong/aconfig/codegen/java_aconfig_library.go` | `java_aconfig_library` module type |
| `build/soong/aconfig/codegen/cc_aconfig_library.go` | `cc_aconfig_library` module type |
| `build/soong/aconfig/codegen/rust_aconfig_library.go` | `rust_aconfig_library` module type |
| `build/soong/aconfig/codegen/aconfig_declarations_group.go` | Group module type |
| `build/make/tools/aconfig/aconfig_storage_file/src/lib.rs` | Storage file format, v4 constants, `StoredFlagType` |
| `build/make/tools/aconfig/aconfig_storage_file/src/flag_value.rs` | v4 `FlagValueHeader` and `int64` value offsets |
| `build/make/tools/aconfig/aconfig_storage_file/srcs/android/aconfig/storage/FlagValueList.java` | Java v4 `FlagValueList.getInt64()` reader |
| `build/make/tools/aconfig/aconfig_storage_read_api/src/lib.rs` | Storage read API and `cxx::bridge` (`get_int64_flag_value_cxx`) |
| `build/make/tools/aconfig/aconfig_storage_write_api/src/lib.rs` | Storage write API (`set_int64_flag_value`) |
| `build/make/tools/aconfig/convert_finalized_flags/src/lib.rs` | Finalized-flag SDK-level condition generation |
| `build/make/tools/aconfig/aconfig_storage_file/protos/aconfig_storage_metadata.proto` | Storage metadata proto |
| `build/make/tools/aconfig/aconfig_flags/flags.aconfig` | `enable_aconfig_flag_grouping` gate |
| `system/server_configurable_flags/aconfigd/aconfigd.rc` | `aconfigd-system` init service and `boot_count.pb` cleanup |
| `system/server_configurable_flags/aconfigd/src/aconfigd_commands.rs` | `aconfigd-system` command handlers (`platform_storage_records.pb`) |
| `system/server_configurable_flags/aconfigd/new_aconfig_storage.aconfig` | Daemon flags (`enable_boot_loop_detector`, `writeback_unstaged_ota_flags`, `enable_bootloader_sync`) |
| `packages/modules/ConfigInfrastructure/aconfigd/src/aconfigd.rs` | Platform storage init and `check_and_increment_boot_count()` |
| `packages/modules/ConfigInfrastructure/aconfigd/src/storage_files.rs` | Group cache (`.group.pb`) and `apply_grouping_overrides()` |
| `packages/modules/ConfigInfrastructure/aconfigd/src/storage_files_manager.rs` | `CannotOverrideMemberFlag` guard, OTA writeback, and `update_bootloader()` |
| `system/extras/kcmdlinectrl/kcmdline.aconfig` | Kernel-cmdline flag `com.android.kcmdline.rust_binder` synced by `aconfigd` |
| `packages/modules/ConfigInfrastructure/aconfigd/proto/aconfigd.proto` | `GroupMapping`, `BootLoopMetadata`, and socket query messages |
| `packages/modules/ConfigInfrastructure/aflags/src/main.rs` | Updatable `aflags` CLI (group tree view, `--plain`, `--format proto`) |
| `packages/modules/ConfigInfrastructure/aflags/proto/aflags.proto` | `FlagList` proto (`VALUE_PICKED_FROM_GROUP`, `FlagType`) |
| `build/make/tools/aconfig/aflags/src/main.rs` | Thin shim invoking updatable `aflags` (`exec_to_invoke_aflags`) |
| `packages/modules/ConfigInfrastructure/framework/java/android/provider/DeviceConfig.java` | `DeviceConfig` namespaces (`NAMESPACE_PERSONAL_CONTEXT`, `PUBLIC_NAMESPACES`) |
| `platform_testing/libraries/flag-helpers/junit/src_base/android/platform/test/flag/junit/SetFlagsRule.java` | Test rule for flag control |
| `platform_testing/libraries/annotations/src/android/platform/test/annotations/EnableFlags.java` | `@EnableFlags` annotation |
| `platform_testing/libraries/annotations/src/android/platform/test/annotations/DisableFlags.java` | `@DisableFlags` annotation |
| `frameworks/base/AconfigFlags.bp` | Framework flag library aggregation |
| `build/release/aconfig/cp4a/Android.bp` | Android 17 QPR2 (`cp4a`) release config value set |
| `build/release/release_configs/cp4a.textproto` | `cp4a` release configuration (`37.2`) |
