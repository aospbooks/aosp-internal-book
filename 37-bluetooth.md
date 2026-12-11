# Chapter 37: Bluetooth

Bluetooth is one of the most feature-rich subsystems in AOSP. It includes
classic Bluetooth (BR/EDR) and Bluetooth Low Energy (BLE). It also has dozens of
profiles, a full native HCI stack, and deep integration with the audio and
telephony frameworks. Android's Bluetooth implementation lives primarily in
`packages/modules/Bluetooth/`, shipped as an updatable APEX module
(`com.android.bt`).

This chapter traces every layer. It starts at the Java
framework API and goes down through the native Gabeldorsche/Fluoride stack.
It ends at the AIDL HAL that talks to the controller firmware.

---

## 37.1 Bluetooth Architecture

### 37.1.1 High-Level Overview

Android's Bluetooth stack is organized as a vertical set of layers. An
application at the top uses public SDK classes. Those classes delegate through
AIDL binder calls to a privileged system service. The service drives a native
C++/ Rust stack. This stack speaks HCI to the hardware through a vendor HAL.

```mermaid
graph TB
    subgraph APP_L["Application Layer"]
        APP["Third-Party App"]
    end

    subgraph FW_L["Framework API Layer"]
        BM["BluetoothManager"]
        BA["BluetoothAdapter"]
        BD["BluetoothDevice"]
        PROF["Profile Proxies<br/>(BluetoothA2dp, BluetoothHeadset,<br/>BluetoothGatt, ...)"]
        BM --> BA
        BA --> BD
        BA --> PROF
    end

    subgraph SVC_L["System Service Layer (Bluetooth APEX)"]
        BMS["BluetoothManagerService<br/>(BluetoothService.kt)"]
        AS["AdapterService"]
        PS["Profile Services<br/>(A2dpService, HeadsetService,<br/>GattService, ...)"]
        BMS --> AS
        AS --> PS
    end

    subgraph NAT_L["Native Stack Layer"]
        BTIF["BTIF (Bluetooth Interface)"]
        BTA["BTA (Bluetooth Application)"]
        STACK["Stack Core<br/>(L2CAP, SDP, SMP, GATT,<br/>AVDTP, AVRCP, RFCOMM)"]
        GD["Gabeldorsche (GD) Modules<br/>(HCI, ACL, Advertising,<br/>Scanning)"]
        STORAGE["Storage Module<br/>(system/storage/)"]
        BTIF --> BTA
        BTA --> STACK
        STACK --> GD
        STACK --> STORAGE
    end

    subgraph HAL_L["HAL Layer"]
        HAL["IBluetoothHci (AIDL HAL)"]
    end

    subgraph HW_L["Hardware"]
        CTRL["Bluetooth Controller<br/>(Firmware)"]
    end

    APP_L --> FW_L
    FW_L --> SVC_L
    SVC_L --> NAT_L
    NAT_L --> HAL_L
    HAL_L --> HW_L
```

### 37.1.2 BluetoothManager

`BluetoothManager` is the system service entry point for applications. It is
annotated as `@SystemService(Context.BLUETOOTH_SERVICE)`. It is obtained
through `Context.getSystemService()`.

Source: `packages/modules/Bluetooth/framework/java/android/bluetooth/BluetoothManager.java`

```java
@SystemService(Context.BLUETOOTH_SERVICE)
@RequiresFeature(PackageManager.FEATURE_BLUETOOTH)
public final class BluetoothManager {
    private final BluetoothAdapter mAdapter;
    private final Context mContext;

    /** @hide */
    public BluetoothManager(Context context) {
        mContext = context.createDeviceContext(Context.DEVICE_ID_DEFAULT);
        mAdapter = BluetoothAdapter.createAdapter(mContext);
    }

    @RequiresNoPermission
    public BluetoothAdapter getAdapter() {
        return mAdapter;
    }
    // ...
}
```

`BluetoothManager` provides three main capabilities:

1. **Adapter access** -- `getAdapter()` returns the singleton `BluetoothAdapter`
   for the local Bluetooth controller.
2. **GATT connection state** -- `getConnectionState()` and
   `getConnectedDevices()` report BLE GATT connection status.
3. **GATT server creation** -- `openGattServer()` instantiates a
   `BluetoothGattServer` for hosting local services.

### 37.1.3 BluetoothAdapter

`BluetoothAdapter` is the central API class for all Bluetooth
operations. It represents the local Bluetooth radio and is the starting point
for discovery, bonding, profile connections, and BLE operations.

Source: `packages/modules/Bluetooth/framework/java/android/bluetooth/BluetoothAdapter.java`

Key state constants define the adapter lifecycle:

```java
public static final int STATE_OFF = 10;
public static final int STATE_TURNING_ON = 11;
public static final int STATE_ON = 12;
public static final int STATE_TURNING_OFF = 13;
public static final int STATE_BLE_TURNING_ON = 14;   // @hide
public static final int STATE_BLE_ON = 15;            // @SystemApi
public static final int STATE_BLE_TURNING_OFF = 16;   // @hide
```

The adapter state machine has two levels of "on". `STATE_BLE_ON` enables only
the BLE subsystem (advertising, scanning). `STATE_ON` additionally
activates the classic BR/EDR transport and all profiles.

```mermaid
stateDiagram-v2
    [*] --> STATE_OFF
    STATE_OFF --> STATE_BLE_TURNING_ON : enable
    STATE_BLE_TURNING_ON --> STATE_BLE_ON : BLE ready
    STATE_BLE_ON --> STATE_TURNING_ON : profile startup
    STATE_TURNING_ON --> STATE_ON : all profiles ready
    STATE_ON --> STATE_TURNING_OFF : disable
    STATE_TURNING_OFF --> STATE_BLE_ON : profiles stopped
    STATE_BLE_ON --> STATE_BLE_TURNING_OFF : BLE shutdown
    STATE_BLE_TURNING_OFF --> STATE_OFF : complete
```

Key methods on `BluetoothAdapter`:

| Method | Purpose |
|--------|---------|
| `enable()` / `disable()` | Turn Bluetooth on/off (requires `BLUETOOTH_CONNECT`) |
| `startDiscovery()` | Begin scanning for nearby BR/EDR devices |
| `getBondedDevices()` | Return the set of paired devices |
| `getBluetoothLeScanner()` | Obtain the BLE scanner |
| `getBluetoothLeAdvertiser()` | Obtain the BLE advertiser |
| `listenUsingRfcommWithServiceRecord()` | Create an RFCOMM server socket |
| `listenUsingL2capChannel()` | Create an L2CAP CoC server socket |
| `getProfileProxy()` | Bind to a profile service (A2DP, HFP, etc.) |
| `getRemoteDevice()` | Create a `BluetoothDevice` from a MAC address |
| `nameForState()` | Convert state integer to human-readable string |

### 37.1.4 BluetoothManagerService and BluetoothService

On the system server side, `BluetoothService` (Kotlin) boots the Bluetooth
subsystem. It is a `SystemService` that creates a handler thread, constructs a
`BluetoothSupervisor`, and publishes the binder service.

Source: `packages/modules/Bluetooth/service/src/BluetoothService.kt`

```kotlin
class BluetoothService(context: Context) : SystemService(context) {
    private val looper = HandlerThread("BluetoothSystemServer").apply { start() }.looper

    private var supervisor: BluetoothSupervisor

    init {
        val bluetoothComponent = BluetoothComponent(context)
        supervisor =
            if (Flags.systemServerMigrateBmsToKotlin()) {
                BluetoothSupervisorNew(context, looper, bluetoothComponent)
            } else {
                BluetoothSupervisorLegacy(context, looper, bluetoothComponent)
            }
        // ...
    }

    override fun onStart() {
        publishBinderService(SERVICE_NAME, ServerBinder(looper, supervisor.api, context))
    }
}
```

A feature flag (`Flags.systemServerMigrateBmsToKotlin()`, aconfig
`system_server_migrate_bms_to_kotlin`) selects between the new and legacy
supervisor implementations while the Kotlin migration lands. `BluetoothComponent`
holds the resolved Bluetooth app package/component name and validates the device
configuration; user-restriction handling lives in the separate
`BluetoothRestriction` class, initialized alongside it.

`BluetoothManagerService` is the Java class that handles the heavy lifting.
It binds to the `AdapterService`. It also manages enable/disable state
transitions, crash recovery (up to 6 retries), airplane mode integration, and
user switching.

Source: `packages/modules/Bluetooth/service/src/com/android/server/bluetooth/BluetoothManagerService.java`

Key design features of `BluetoothManagerService`:

- **Crash recovery**: Tracks crash timestamps in `mCrashTimestamps`, restarts
  the service up to `MAX_ERROR_RESTART_RETRIES` (6) times with a
  `SERVICE_RESTART_DELAY` (`Duration.ofMillis(400)`) backoff, multiplied by the
  retry counter.
- **State management**: Uses `BluetoothAdapterState` (Kotlin flow-based) to
  track and wait on adapter state transitions with timeout support.
- **Handler messages**: All state transitions are serialized through
  `BluetoothHandler` messages like `MESSAGE_BLUETOOTH_SERVICE_CONNECTED`,
  `MESSAGE_BLUETOOTH_STATE_CHANGE`, `MESSAGE_TIMEOUT_BIND`.
- **Airplane mode**: Integrates with `AirplaneModeListener` and
  `SatelliteModeListener` for radio state management.

Source: `packages/modules/Bluetooth/service/src/AdapterState.kt`

```kotlin
class BluetoothAdapterState {
    private val _uiState = MutableSharedFlow<Int>(1)

    init { set(State.OFF) }

    fun set(s: Int) = runBlocking {
        _uiState.emit(s)
        if (!disableCacheForTesting) {
            IpcDataCache.invalidateCache(IPC_CACHE_MODULE_SYSTEM, GET_SYSTEM_STATE_API)
        }
    }

    fun get(): Int = _uiState.replayCache.get(0)

    suspend fun waitForState(timeout: Duration, vararg states: Int): Boolean =
        withTimeoutOrNull(timeout) {
            _uiState.filter { states.contains(it) }.first()
        } != null
}
```

### 37.1.5 AdapterService, ProfileManager, and Adapter Lifecycle

`AdapterService` is the Android `Service` running inside the Bluetooth APK
(`com.android.bluetooth`). It is the bridge between the Java world and the
native C++ stack. It manages the overall lifecycle of the Bluetooth stack and
delegates profile orchestration to `ProfileManager`.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/btservice/AdapterService.java`

In Android 17 QPR2, `ProfileManager` (Kotlin) extracts profile lifecycle tracking
and getters out of `AdapterService`:

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/btservice/ProfileManager.kt`

```kotlin
class ProfileManager {
    // Profiles go from Registered -> Started -> Running
    private val registered = mutableListOf<ProfileService>()
    private val started = hashMapOf<Int, ProfileService>()
    private val running = mutableListOf<ProfileService>()

    var scanController: ScanController? = null
        private set

    @get:JvmName("a2dp_DO_NOT_USE_FROM_JAVA")
    val a2dp: A2dpService?
        get() = findStarted<A2dpService>()

    fun getA2dp() = findStarted(A2dpService::class.java)
    // ...
}
```

`ProfileManager` exposes dual getters: nullable properties for Kotlin callers
and `Optional<T>` methods typed to each concrete service (for example,
`Optional<A2dpService>`) for Java callers (`ProfileManager.kt:315-318`).

Alongside `ProfileManager`, `ProfilePolicyManager`
(`packages/modules/Bluetooth/android/app/src/com/android/bluetooth/btservice/ProfilePolicyManager.kt:1-55`)
separates form-factor-agnostic profile connection policy management from
`AdapterService` (`AdapterService.java:354,4905`). Upon service discovery,
`initProfileConnectionPolicies()` (`ProfilePolicyManager.kt:61`) evaluates
discovered UUIDs, dual-mode audio preference, HAP support, and the LE Audio
allowlist. It then sets `CONNECTION_POLICY_ALLOWED` or
`CONNECTION_POLICY_FORBIDDEN` for each profile.

Two new `BluetoothAdapter` and `BluetoothDevice` lifecycle and telemetry hooks
also route through `AdapterService`:

- **Powered Off Finding suspend callbacks**: `AdapterSuspendCallback`
  (`framework/java/android/bluetooth/AdapterSuspendCallback.java:29-37`) delivers
  `onSuspended()` and `onResumed()` events. Callers register through
  `BluetoothAdapter.registerForAdapterSuspendCallbacks()`, gated by
  `powered_off_finding_callbacks` (`flags/framework.aconfig:21`).
- **Automotive RDI metadata**: `BluetoothDevice` adds write-only CarKit Remote
  Device Identification (RDI) setters, gated by `add_carkit_rdi_metadata_api`
  (`flags/framework.aconfig:37`). Methods such as `setCarManufacturerName()`,
  `setCarModelName()`, `setCarModelYear()`, and `setHeadUnitBuild()`
  (`BluetoothDevice.java:3487-3615`) store OEM vehicle telemetry.

### 37.1.6 The Bluetooth APEX Module

Since Android 12, the Bluetooth stack ships as an updatable mainline module in
an APEX container (`com.android.bt`). This allows Google to push Bluetooth
security patches and feature updates via Google Play system updates without a
full OTA.

Directory: `packages/modules/Bluetooth/apex/`

The APEX bundles:

- Framework JARs (the `android.bluetooth` package)
- The Bluetooth APK (`com.android.bluetooth`)
- The native shared libraries (the C++/Rust stack)
- Configuration files (`bt_did.conf`, etc.)
- The system service (`BluetoothService`)

### 37.1.7 Permissions Model

Android 12+ introduced granular Bluetooth permissions to replace the legacy
`BLUETOOTH` and `BLUETOOTH_ADMIN` permissions:

| Permission | Purpose |
|------------|---------|
| `BLUETOOTH_CONNECT` | Connect to bonded devices, access device info |
| `BLUETOOTH_SCAN` | Discover nearby devices (may derive location) |
| `BLUETOOTH_ADVERTISE` | Make the device visible to others |
| `BLUETOOTH_PRIVILEGED` | System-only privileged operations |

The framework API classes use custom annotations to enforce these:

```java
@RequiresBluetoothConnectPermission
@RequiresPermission(BLUETOOTH_CONNECT)
public Set<BluetoothDevice> getBondedDevices() { ... }
```

---

## 37.2 Bluetooth Stack

### 37.2.1 Stack Evolution: Fluoride to Gabeldorsche

Android's Bluetooth native stack has undergone a major architectural evolution:

**Fluoride** (pre-Android 13) was the original C++ Bluetooth stack, evolved from
Broadcom's BlueDroid. It used a monolithic design with tightly coupled layers
and global state.

**Gabeldorsche** (GD) is the modern replacement, designed with a modular
architecture. GD modules progressively replace Fluoride components from the
bottom up (HCI layer first, then ACL management, then profiles).

```mermaid
graph LR
    subgraph "Modern Stack (Gabeldorsche)"
        GD_HAL["GD hal/"]
        GD_HCI["GD hci/"]
        GD_CRYPTO["GD crypto_toolbox/"]
        GD_OS["GD os/"]
        GD_METRICS["GD metrics/"]
    end

    subgraph "Shared Native Modules"
        STORAGE["system/storage/"]
    end

    subgraph "Legacy Stack (Fluoride)"
        F_BTA["bta/ (BT Application)"]
        F_STACK["stack/ (Core Protocols)"]
        F_BTIF["btif/ (BT Interface)"]
        F_MAIN["main/ (Shim Layer)"]
    end

    GD_HAL --> GD_HCI
    GD_HCI --> F_MAIN
    F_MAIN --> F_BTA
    F_BTA --> F_STACK
    F_BTIF --> F_BTA
    F_STACK --> STORAGE
    F_BTIF --> STORAGE
```

The shim layer in `main/shim/` provides the bridge. Through it, Fluoride code can
call into GD modules for functionality that has been migrated.

### 37.2.2 Source Tree Layout

The native Bluetooth stack lives in `packages/modules/Bluetooth/system/`:

```
system/
  gd/           # Gabeldorsche -- the modern modular stack
    hal/         # HAL abstraction (AIDL/HIDL backends)
    hci/         # HCI layer, controller, ACL manager
    crypto_toolbox/  # Cryptographic primitives
    os/          # OS abstraction (handler, alarm, etc.)
    metrics/     # Bluetooth metrics collection
    packet/      # Packet serialization framework
  storage/      # Persistent device database (moved out of gd/)
  btif/          # Bluetooth Interface -- JNI bridge
    src/         # btif_core.cc, btif_dm.cc, btif_av.cc, ...
    avrcp/       # AVRCP target implementation
  bta/           # Bluetooth Application layer
    av/          # A2DP/AVRCP application layer
    dm/          # Device management
    gatt/        # GATT client/server application layer
    hf_client/   # HFP client
    hfp/         # HFP audio gateway
    hh/          # HID host
    hd/          # HID device
    le_audio/    # LE Audio
    pan/         # PAN profile
    sdp/         # Service Discovery Protocol
    sys/         # System manager
  stack/         # Core protocol implementations
    a2dp/        # A2DP codec handling
    acl/         # ACL connection management
    avct/        # AVCTP (AV Control Transport)
    avdt/        # AVDTP (AV Distribution Transport)
    avrc/        # AVRCP protocol
    bnep/        # Bluetooth Network Encapsulation Protocol
    btm/         # Bluetooth Manager (classic security)
    btu/         # Bluetooth Upper layer
    gatt/        # GATT protocol
    hid/         # HID protocol
    l2cap/       # L2CAP protocol
    pan/         # PAN protocol
    rfcomm/      # RFCOMM serial protocol
    sdp/         # SDP protocol
    smp/         # Security Manager Protocol (BLE)
    srvc/        # GATT-based services (DIS, etc.)
  audio_hal_interface/  # Audio HAL integration
    aidl/        # AIDL audio HAL client
  rust/          # Rust components
    src/         # bluetooth_rs crate: core, stack, sys, le_audio, pdl, types
    private_gatt/ # Rust GATT server (shares ATT channel with C++ via arbiter)
    macros/      # Procedural-macro support
  main/          # Stack initialization and shim layer
    shim/        # GD-to-Fluoride shim
  include/       # Public headers
  osi/           # OS Interface abstraction
  common/        # Common utilities
```

A sibling `packages/modules/Bluetooth/offload/` directory hosts the Rust audio
software offload crates for A2DP and LE Audio.

### 37.2.3 Gabeldorsche (GD) Module Details

The GD modules in `system/gd/` use a consistent design pattern: each module
defines abstract interfaces, with separate implementations for Android
(production) and host (testing).

#### GD HAL Module

The HAL module abstracts the transport between the stack and the controller. It
supports two backends: AIDL (modern) and HIDL (legacy).

Source: `packages/modules/Bluetooth/system/gd/hal/hci_backend.h`

```cpp
namespace bluetooth::hal {

class HciBackend {
public:
  static std::shared_ptr<HciBackend> CreateAidl();
  static std::shared_ptr<HciBackend> CreateAidl(const std::string& hci_instance_name);
  static std::shared_ptr<HciBackend> CreateHidl(::bluetooth::os::Handler*);

  virtual ~HciBackend() = default;
  virtual void initialize(std::shared_ptr<HciBackendCallbacks>) = 0;
  virtual void sendHciCommand(const std::vector<uint8_t>&) = 0;
  virtual void sendAclData(const std::vector<uint8_t>&) = 0;
  virtual void sendScoData(const std::vector<uint8_t>&) = 0;
  virtual void sendIsoData(const std::vector<uint8_t>&) = 0;
};

}  // namespace bluetooth::hal
```

The `HciHal` class (defined in `hci_hal.h`) wraps the backend and provides the
interface the rest of the stack uses:

Source: `packages/modules/Bluetooth/system/gd/hal/hci_hal.h`

```cpp
class HciHal {
public:
  virtual void registerIncomingPacketCallback(HciHalCallbacks* callback) = 0;
  virtual void unregisterIncomingPacketCallback() = 0;
  virtual void sendHciCommand(HciPacket command) = 0;
  virtual void sendAclData(HciPacket data) = 0;
  virtual void sendScoData(HciPacket data) = 0;
  virtual void sendIsoData(HciPacket data) = 0;
};
```

The callback interface mirrors the HAL:

```cpp
class HciHalCallbacks {
public:
  virtual void hciEventReceived(HciPacket event) = 0;
  virtual void aclDataReceived(HciPacket data) = 0;
  virtual void scoDataReceived(HciPacket data) = 0;
  virtual void isoDataReceived(HciPacket data) = 0;
  virtual void controllerNeedsReset() {}
};
```

#### GD HCI Module

The HCI module handles controller initialization, feature discovery, and
provides managers for various HCI subsystems.

Source: `packages/modules/Bluetooth/system/gd/hci/controller_impl.h`

`ControllerImpl` queries the controller's capabilities through HCI commands and
exposes them as boolean feature flags:

```cpp
class ControllerImpl : public Controller {
public:
  // Classic capabilities
  virtual bool SupportsSimplePairing() const override;
  virtual bool SupportsSecureConnections() const override;
  virtual bool SupportsRoleSwitch() const override;
  virtual bool SupportsSco() const override;

  // BLE capabilities
  virtual bool SupportsBle() const override;
  virtual bool SupportsBleExtendedAdvertising() const override;
  virtual bool SupportsBlePeriodicAdvertising() const override;
  virtual bool SupportsBle2mPhy() const override;
  virtual bool SupportsBleCodedPhy() const override;
  virtual bool SupportsBlePrivacy() const override;
  virtual bool SupportsBleConnectedIsochronousStreamCentral() const override;
  virtual bool SupportsBleIsochronousBroadcaster() const override;
  virtual bool SupportsBleChannelSounding() const override;

  // Buffer information
  virtual uint16_t GetAclPacketLength() const override;
  virtual uint16_t GetNumAclPacketBuffers() const override;
  virtual LeBufferSize GetLeBufferSize() const override;
  virtual LeBufferSize GetControllerIsoBufferSize() const override;
};
```

The LE event masks are version-gated to avoid setting unsupported bits:

```cpp
static constexpr uint64_t kLeEventMask53 = 0x00000007ffffffff;  // BT 5.3
static constexpr uint64_t kLeEventMask52 = 0x00000003ffffffff;  // BT 5.2
static constexpr uint64_t kLeEventMask51 = 0x0000000000ffffff;  // BT 5.1
static constexpr uint64_t kLeEventMask50 = 0x00000000000fffff;  // BT 5.0
```

The GD HCI module also provides specialized managers:

| Manager | Source | Purpose |
|---------|--------|---------|
| `LeAdvertisingManagerImpl` | `hci/le_advertising_manager_impl.h` | BLE advertising set management |
| `LeScanningManagerImpl` | `hci/le_scanning_manager_impl.h` | BLE scan management with filters |
| `AclManagerClassicImpl` | `hci/acl_manager/acl_manager_classic_impl.h` | Classic ACL connections |
| `AclManagerLeImpl` | `hci/acl_manager/acl_manager_le_impl.h` | BLE ACL connections |
| `LeAddressManager` | `hci/le_address_manager.h` | RPA rotation and address management |
| `DistanceMeasurementManagerImpl` | `hci/distance_measurement_manager_impl.h` | Channel sounding / ranging |

#### Storage Module

The storage module (now under `system/storage/`) persists bonding information,
device properties, and adapter configuration. It uses an INI-style config file
format stored on disk.

Source: `packages/modules/Bluetooth/system/storage/include/bluetooth/storage/storage_module.h`

The storage keys are defined as preprocessor macros:

Source: `packages/modules/Bluetooth/system/storage/include/bluetooth/storage/config_keys.h`

```cpp
#define BTIF_STORAGE_SECTION_ADAPTER "Adapter"
#define BTIF_STORAGE_KEY_ADDR_TYPE "AddrType"
#define BTIF_STORAGE_KEY_ADDRESS "Address"
#define BTIF_STORAGE_KEY_ALIAS "Aliase"
#define BTIF_STORAGE_KEY_DEV_CLASS "DevClass"
#define BTIF_STORAGE_KEY_DEV_TYPE "DevType"
#define BTIF_STORAGE_KEY_HFP_VERSION "HfpVersion"
#define BTIF_STORAGE_KEY_GATT_CLIENT_DB_HASH "GattClientDatabaseHash"
// ... many more
```

### 37.2.4 Rust Components

Android is progressively introducing Rust into the Bluetooth stack for memory
safety, and Android 17 reorganized those components. The Rust tree under
`packages/modules/Bluetooth/system/rust/` holds three pieces, alongside the
software offload crates under `packages/modules/Bluetooth/offload/`:

```
rust/
  src/          # bluetooth_rs crate: core, stack, sys, le_audio, pdl, types
  private_gatt/ # the Rust GATT server (moved out of src/ in 17)
  macros/       # procedural-macro support
```

#### The Rust GATT server (private_gatt)

The Rust GATT server shares the ATT bearer with the existing C++ GATT client.
In Android 17 it moved from `system/rust/src/` into its own crate at
`system/rust/private_gatt/`. Its global state was removed, so it no longer
relies on static singletons.

Source: `packages/modules/Bluetooth/system/rust/private_gatt/src/gatt.rs`

```rust
//! This module is a simple GATT server that shares the ATT channel with the
//! existing C++ GATT client. See go/private-gatt-in-platform for the design.

mod arbiter;
mod callbacks;
mod channel;
mod ffi;
mod ids;
#[cfg(test)]
mod mocks;
mod mtu;
mod opcode_types;
mod server;
```

The `arbiter` decides per connection which side (C++ or Rust) handles incoming
ATT traffic. The `IsolationManager` maps the advertising set (and hence the
transport) a connection arrived on to a Rust server. On those connections,
only server-side ATT opcodes (commands, requests, and confirmations, excluding
Exchange MTU Request) are intercepted. Everything else is forwarded to the
C++ stack. The `mtu` module implements ATT MTU exchange,
and `ffi` provides the C++ interop bindings (`stack/arbiter/acl_arbiter.h` on
the C++ side).

#### The Rust Core, Stack, and LE Audio modules

Android 17 QPR2 expands the `bluetooth_rs` crate (`system/rust/src/lib.rs`)
with `core`, `stack`, and `sys` modules alongside `le_audio`, `pdl`, and
`types`:

Source: `packages/modules/Bluetooth/system/rust/src/lib.rs`

```rust
pub mod core;
mod jni;
pub mod le_audio;
pub mod pdl;
mod runtime;
pub mod stack;
pub mod sys;
pub mod types;
mod utils;
```

The `core` module (`system/rust/src/core.rs`) defines trait-based GAP and GATT
interfaces so profiles can be mocked or tested in isolation. The `stack` module
(`system/rust/src/stack/mod.rs`) adapts the legacy C++ stack for GAP, GATT, and
L2CAP over `sys` FFI bindings.

The `le_audio` module houses the isochronous-transport managers. In Android 17
QPR2, it also adds the Rust LE Audio Broadcast Sink (`broadcast_sink.rs`),
audio HAL client (`audio_hal_client.rs`), and codec stream handler (`codec.rs`).
Each transport manager has three files: a `traits.rs` (interface), a
`manager.rs` (implementation), and an `ffi.rs` (`#[cxx::bridge]` to a C++ shim):

| Module | Source | Purpose |
|--------|--------|---------|
| ISO Manager | `system/rust/src/le_audio/iso_manager/` | Manage CIG/CIS (connected) and BIG/BIS (broadcast) isochronous groups and streams |
| Periodic Advertising Sync | `system/rust/src/le_audio/periodic_advertising_sync/` | Synchronize to periodic advertising trains (PAST/PA sync) and deliver BIGInfo reports |

Both managers are built on Tokio async primitives. `oneshot`/`mpsc`/`broadcast`
channels coordinate command completions and event streams. `Drop`
implementations on the Arc-wrapped resources trigger asynchronous teardown
(RAII).

Handle types (`CigId`, `CisId`, `BigHandle`, `SyncHandle`,
`IsoConnectionHandle`) are newtype wrappers that mask the controller's reserved
bits. Time values such as the periodic-advertising interval are modeled as
`std::time::Duration` rather than raw HCI 1.25 ms units. This dual-language
approach is an example of Android's incremental memory-safety strategy. New
transport managers are written in Rust and bridged to the C++ stack through
`cxx` shims. The whole stack is not rewritten at once.

### 37.2.5 BTIF: The JNI Bridge

The Bluetooth Interface layer (`btif/`) bridges the Java `AdapterService` and
the native C++ stack via JNI. Each profile has a corresponding `btif_*.cc` file.

Source: `packages/modules/Bluetooth/system/btif/src/`

Key BTIF files:

| File | Purpose |
|------|---------|
| `btif_core.cc` | Core initialization, enable/disable |
| `btif_dm.cc` | Device Management: discovery, bonding |
| `btif_av.cc` | A2DP audio/video |
| `btif_hf.cc` | Hands-Free Profile (audio gateway) |
| `btif_hh.cc` | HID Host |
| `btif_hd.cc` | HID Device |
| `btif_gatt.cc` | GATT operations |
| `btif_gatt_client.cc` | GATT client operations |
| `btif_gatt_server.cc` | GATT server operations |
| `btif_ble_scanner.cc` | BLE scanning |
| `btif_pan.cc` | Personal Area Networking |
| `btif_rc.cc` | AVRCP remote control |
| `btif_storage.cc` | Persistent storage (bonding data) |
| `btif_sock.cc` | RFCOMM/L2CAP socket management |
| `btif_le_audio.cc` | LE Audio |
| `btif_config.cc` | Configuration file management |
| `stack_manager.cc` | Stack initialization sequence |

`btif_core.cc` reads its configuration from the APEX:

```cpp
#if defined(__ANDROID__)
#define BTE_DID_CONF_FILE "/apex/com.android.bt/etc/bluetooth/bt_did.conf"
#endif
```

### 37.2.6 Stack Initialization Sequence

When `BluetoothManagerService` requests enable, the following sequence unfolds:

```mermaid
sequenceDiagram
    participant App as Application
    participant BMS as BluetoothManagerService
    participant AS as AdapterService
    participant SM as StackManager
    participant BTIF as btif_core
    participant GD as GD Modules
    participant HAL as IBluetoothHci

    App->>BMS: enable()
    BMS->>AS: bind to AdapterService
    AS->>SM: stack_init() / stack_enable()
    SM->>BTIF: btif_init_bluetooth()
    BTIF->>GD: Initialize GD modules
    GD->>HAL: initialize(callback)
    HAL-->>GD: initializationComplete(SUCCESS)
    GD-->>BTIF: Stack ready
    BTIF->>SM: Initialize L2CAP, SDP, SMP, GATT
    SM->>SM: Initialize BTA subsystem
    SM-->>AS: Stack started
    AS->>AS: Start profile services
    AS-->>BMS: STATE_ON
    BMS-->>App: ACTION_STATE_CHANGED(STATE_ON)
```

The stack initialization in `stack_manager.cc` follows a specific order:

Source: `packages/modules/Bluetooth/system/btif/src/stack_manager.cc`

```cpp
// Stack components are initialized in dependency order:
// 1. OSI (OS Interface) module
// 2. GD modules (HAL, HCI, Controller)
// 3. BTM (Bluetooth Manager)
// 4. L2CAP
// 5. SDP
// 6. SMP
// 7. GATT
// 8. GAP
// 9. PAN/BNEP (if enabled)
// 10. HID (if enabled)
// 11. BTA system manager
```

### 37.2.7 The Shim Layer

The shim layer (`main/shim/`) is a critical architectural component that allows
the legacy Fluoride code to gradually adopt GD modules. Instead of a big-bang
rewrite, each GD module provides a shim. The shim presents the same interface
that the Fluoride code expects. Internally, it delegates to the new
implementation.

Source: `packages/modules/Bluetooth/system/main/shim/`

This design enables incremental migration:

1. Write a new GD module with modern design
2. Create a shim that adapts the GD API to the legacy interface
3. Redirect the legacy code path through the shim
4. Eventually remove the shim when all consumers are migrated

The entry points used by the BTIF layer to access GD modules are centralized:

Source: `packages/modules/Bluetooth/system/main/shim/entry.h`

The ACL shim (`packages/modules/Bluetooth/system/main/shim/acl.cc:1366,1396,1577`)
also coordinates adapter suspend state under `adapter_suspend_mgmt`
(`packages/modules/Bluetooth/flags/adapter.aconfig:5`, `cp4a`
`ENABLED`/`READ_ONLY`). `shim::Acl::SetSystemSuspendState()` (`acl.cc:1577`)
tracks `pimpl_->system_suspend_` and releases `pimpl_->wakeup_wakelock_` on
resume. While suspended, `OnConnectRequest()` (`acl.cc:1366`) and
`OnLeConnectSuccess()` (`acl.cc:1396`) acquire `wakeup_wakelock_` for
`kWakelockTimeoutMsSysprop` milliseconds. In the framework,
`BluetoothUtils.isAdapterSuspendSupported()` (`BluetoothUtils.java:537-548`)
checks `Flags.adapterSuspendMgmt()` and the `bluetooth.power.suspend.*` system
properties.

### 37.2.8 Floss: The Linux Bluetooth Stack

AOSP also includes **Floss** (`packages/modules/Bluetooth/floss/`), a Linux-
oriented Bluetooth stack that reuses the same native code but targets desktop
Linux environments instead of Android. Floss replaces BlueZ for ChromeOS and
other Google platforms, sharing the same codebase while using D-Bus instead of
Binder for IPC.

---

## 37.3 Bluetooth Profiles

Bluetooth profiles define the procedures and data formats for specific use
cases. AOSP implements profiles in three layers: Java service classes (in the
Bluetooth APK), BTA (Bluetooth Application) handlers in C++, and protocol-level
code in the stack.

### 37.3.1 Profile Architecture

Each profile follows a consistent pattern:

```mermaid
graph TB
    subgraph "Java Layer"
        PROXY["BluetoothXxx<br/>(Framework Proxy)"]
        SERVICE["XxxService<br/>(Bluetooth APK)"]
        NATIVE["XxxNativeInterface<br/>(JNI Bridge)"]
    end

    subgraph "Native Layer"
        BTIF_X["btif_xxx.cc"]
        BTA_X["bta/xxx/"]
        STACK_X["stack/xxx/"]
    end

    PROXY -->|"AIDL Binder"| SERVICE
    SERVICE --> NATIVE
    NATIVE -->|"JNI"| BTIF_X
    BTIF_X --> BTA_X
    BTA_X --> STACK_X
```

Profile services in the Bluetooth APK:

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/`

```
a2dp/          -- A2dpService, A2dpStateMachine
a2dpsink/      -- A2dpSinkService (receiver role)
avrcp/         -- AvrcpTargetService
avrcpcontroller/ -- AvrcpControllerService
bas/           -- BatteryService
bass_client/   -- BassClientService (broadcast audio)
broadcastsink/ -- BroadcastSinkService (LE Audio Broadcast Sink)
btservice/     -- AdapterService, ProfileManager, ProfileService base
call_audio/    -- CallAudioServer, BluetoothCallingConnectionService
ccp/           -- CcpClientService (Call Control Profile client)
csip/          -- CsipSetCoordinatorService
gatt/          -- GattService
hap/           -- HapClientService (Hearing Access)
hearingaid/    -- HearingAidService
hfp/           -- HeadsetService (HFP Audio Gateway)
hfpclient/     -- HeadsetClientService
hid/           -- HidHostService, HidDeviceService
le_audio/      -- LeAudioService (Unicast Client), LeAudioPeripheralService (acceptor)
le_scan/       -- Scanning
map/           -- BluetoothMapService
mapclient/     -- MapClientService
mcp/           -- Media Control Profile
opp/           -- OPP (Object Push)
pan/           -- PanService
pbap/          -- PBAP server
pbapclient/    -- PbapClientService
sap/           -- SIM Access Profile
sdp/           -- SDP service
tbs/           -- Telephone Bearer Service
vc/            -- Volume Control
```

### 37.3.2 A2DP -- Advanced Audio Distribution Profile

A2DP enables high-quality audio streaming from a source (typically a phone) to
a sink (headphones, speakers). It uses AVDTP (Audio/Video Distribution
Transport Protocol) for stream management.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/a2dp/A2dpService.java`

```java
public class A2dpService extends ConnectableProfile {
    private final A2dpNativeInterface mNativeInterface;
    private final A2dpCodecConfig mA2dpCodecConfig;
    private final AudioManager mAudioManager;
    private final int mMaxConnectedAudioDevices;

    private BluetoothDevice mActiveDevice;
    private final ConcurrentMap<BluetoothDevice, A2dpStateMachine> mStateMachines =
            new ConcurrentHashMap<>();

    private static final int MAX_A2DP_STATE_MACHINES = 50;
    private final boolean mA2dpOffloadEnabled;
}
```

Key A2DP architecture points:

- **State machines**: Each connected device gets its own `A2dpStateMachine`
  instance (up to `MAX_A2DP_STATE_MACHINES = 50`).
- **Active device**: Only one device at a time is the active audio sink
  (`mActiveDevice`), protected by `mActiveSwitchingGuard`.
- **Codec negotiation**: `A2dpCodecConfig` manages codec selection and
  configuration (see Section 37.7).
- **Offload support**: `mA2dpOffloadEnabled` indicates whether the SoC handles
  encoding in hardware.

#### A2DP State Machine

Each remote A2DP device is managed by an `A2dpStateMachine` instance. The
comment at the top of the source file documents the complete state diagram:

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/a2dp/A2dpStateMachine.java`

```java
// Bluetooth A2DP StateMachine. There is one instance per remote device.
//  - "Disconnected" and "Connected" are steady states.
//  - "Connecting" and "Disconnecting" are transient states until the
//     connection / disconnection is completed.
//
//                        (Disconnected)
//                           |       ^
//                   CONNECT |       | DISCONNECTED
//                           V       |
//                 (Connecting)<--->(Disconnecting)
//                           |       ^
//                 CONNECTED |       | DISCONNECT
//                           V       |
//                          (Connected)
// NOTES:
//  - If state machine is in "Connecting" state and the remote device sends
//    DISCONNECT request, the state machine transitions to "Disconnecting" state.
//  - Similarly, if the state machine is in "Disconnecting" state and the remote
//    device sends CONNECT request, the state machine transitions to "Connecting"
//    state.
```

```java
final class A2dpStateMachine extends StateMachine {
    static final int MESSAGE_CONNECT = 1;
    static final int MESSAGE_DISCONNECT = 2;
    static final int MESSAGE_CONNECTION_STATE_CHANGED = 101;
    private static final int MESSAGE_CONNECT_TIMEOUT = 201;

    @VisibleForTesting static final Duration CONNECT_TIMEOUT = Duration.ofSeconds(30);

    private final Disconnected mDisconnected;
    private final Connecting mConnecting;
    private final Disconnecting mDisconnecting;
    private final Connected mConnected;
    private final boolean mA2dpOffloadEnabled;
}
```

```mermaid
stateDiagram-v2
    [*] --> Disconnected
    Disconnected --> Connecting : CONNECT
    Connecting --> Connected : CONNECTED
    Connecting --> Disconnected : TIMEOUT/REJECT
    Connecting --> Disconnecting : DISCONNECT from remote
    Connected --> Disconnecting : DISCONNECT
    Disconnecting --> Disconnected : DISCONNECTED
    Disconnecting --> Connecting : CONNECT from remote
```

#### A2DP Protocol Stack

A2DP uses AVDTP (Audio/Video Distribution Transport Protocol) for signaling
and media transport, which itself runs over L2CAP:

```mermaid
graph TB
    subgraph "A2DP Protocol Stack"
        A2DP_APP["A2DP Application"]
        AVDTP_SIG["AVDTP Signaling"]
        AVDTP_MEDIA["AVDTP Media Transport"]
        L2CAP_SIG["L2CAP (Signaling Channel)"]
        L2CAP_MEDIA["L2CAP (Media Channel)"]
        ACL["ACL"]
    end

    A2DP_APP --> AVDTP_SIG
    A2DP_APP --> AVDTP_MEDIA
    AVDTP_SIG --> L2CAP_SIG
    AVDTP_MEDIA --> L2CAP_MEDIA
    L2CAP_SIG --> ACL
    L2CAP_MEDIA --> ACL
```

The native A2DP and AVDTP implementations:

* Source: `packages/modules/Bluetooth/system/stack/a2dp/` (codec handling)
* Source: `packages/modules/Bluetooth/system/stack/avdt/` (AVDTP protocol)
* Source: `packages/modules/Bluetooth/system/bta/av/` (A2DP application layer)

### 37.3.3 HFP -- Hands-Free Profile

HFP enables hands-free phone calls over Bluetooth, typically used in car kits
and headsets. Android implements the Audio Gateway (AG) role.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/hfp/HeadsetService.java`

The `HeadsetStateMachine` manages per-device connection state. Unlike A2DP,
HFP has additional states for SCO audio connection management:

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/hfp/HeadsetStateMachine.java`

```java
class HeadsetStateMachine extends StateMachine {
    static final int CONNECT = 1;
    static final int DISCONNECT = 2;
    static final int CONNECT_AUDIO = 3;
    static final int DISCONNECT_AUDIO = 4;
    static final int VOICE_RECOGNITION_START = 5;
    static final int VOICE_RECOGNITION_STOP = 6;
    static final int INTENT_SCO_VOLUME_CHANGED = 7;
    static final int CALL_STATE_CHANGED = 9;
    static final int DEVICE_STATE_CHANGED = 10;
    static final int SEND_CLCC_RESPONSE = 11;

    private static final int MAX_RETRY_DISCONNECT_AUDIO = 3;

    // State machine states (7 states vs A2DP's 4)
    private final Disconnected mDisconnected = new Disconnected();
    private final Connecting mConnecting = new Connecting();
    private final Disconnecting mDisconnecting = new Disconnecting();
    private final Connected mConnected = new Connected();
    private final AudioOn mAudioOn = new AudioOn();
    private final AudioConnecting mAudioConnecting = new AudioConnecting();
    private final AudioDisconnecting mAudioDisconnecting = new AudioDisconnecting();
}
```

The HFP state machine has 7 states, reflecting the dual nature of HFP
connections (service-level connection + audio connection):

```mermaid
stateDiagram-v2
    [*] --> Disconnected
    Disconnected --> Connecting : CONNECT
    Connecting --> Connected : CONNECTED
    Connecting --> Disconnected : TIMEOUT
    Connected --> Disconnecting : DISCONNECT
    Connected --> AudioConnecting : CONNECT_AUDIO
    AudioConnecting --> AudioOn : AUDIO_CONNECTED
    AudioConnecting --> Connected : AUDIO_TIMEOUT
    AudioOn --> AudioDisconnecting : DISCONNECT_AUDIO
    AudioDisconnecting --> Connected : AUDIO_DISCONNECTED
    Disconnecting --> Disconnected : DISCONNECTED
```

Key HFP features:

- **AT command processing**: Phone status, call control, DTMF, caller ID
- **SCO audio connection management**: Separate from the service-level ACL
  connection
- **Wideband speech**: mSBC (16 kHz) and LC3 (32 kHz) codec support
- **Phone state synchronization**: Call state, signal strength, battery level,
  roaming status
- **In-band ring tone**: Ring audio played through the headset
- **Voice recognition activation**: Trigger voice assistant from headset button
- **CLCC responses**: Current List of Calls, reported via AT+CLCC

The HFP native interface is in `btif_hf.cc`, which implements the AG role
callbacks. HFP uses RFCOMM for the AT command channel and SCO for the audio
channel.

#### HFP Audio Codecs

| Codec | Sample Rate | Bandwidth | Quality |
|-------|------------|-----------|---------|
| CVSD | 8 kHz | 64 kbps | Narrowband (mandatory) |
| mSBC | 16 kHz | 64 kbps | Wideband (HFP 1.6+) |
| LC3 | 32 kHz | Variable | Super wideband (HFP 1.9+) |

### 37.3.4 AVRCP -- Audio/Video Remote Control Profile

AVRCP allows remote control of media playback. Android implements both the
Target (TG) and Controller (CT) roles.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/avrcp/AvrcpTargetService.java`

```java
public class AvrcpTargetService extends ProfileService {
    // Integrates with Android's MediaSession framework
    // to relay now-playing info, play status, and media
    // player list to connected controllers (car head units)
}
```

AVRCP Target features:

- Now-playing metadata (title, artist, album, duration)
- Play status (playing, paused, position)
- Player application settings (repeat, shuffle)
- Media player browsing
- Cover art (BIP -- Basic Imaging Profile)
- Volume synchronization (absolute volume)

The controller side (`AvrcpControllerService`) connects to remote targets and
relays media information back to the Android media framework.

#### MediaAudioServer sink architecture

Under `media_audio_server` (`packages/modules/Bluetooth/flags/media_audio.aconfig:5`,
`cp4a` `ENABLED`/`READ_ONLY`), `MediaAudioServer`
(`packages/modules/Bluetooth/android/app/src/com/android/bluetooth/media_audio/sink/MediaAudioServer.kt:51`)
centralizes Bluetooth media sink state across AVRCP Controller, MCP Client, and
A2DP Sink. It tracks each remote peer as a `MediaAudioDevice`
(`MediaAudioServer.kt:87,238-249`) and serializes commands on a single-thread
executor. It also requests `AudioManager` audio focus and presents one unified
`MediaSession` through `BluetoothMediaBrowserService`.

In `AvrcpControllerStateMachine`
(`packages/modules/Bluetooth/android/app/src/com/android/bluetooth/avrcpcontroller/AvrcpControllerStateMachine.java:135,171-172,509`),
`Connected.enter()` checks `Flags.mediaAudioServer()`. When enabled, it
registers an `AvrcpControllerMediaSource` with `MediaAudioServer` instead of
calling `BluetoothMediaBrowserService.onBrowseNodeChanged()`, and leaves
active-device ownership with `MediaAudioServer` on `ACTIVE_DEVICE_CHANGE`
(`AvrcpControllerStateMachine.java:533-536`).

### 37.3.5 Profile Identifiers

The `BluetoothProfile` interface defines numeric identifiers for every
supported profile:

Source: `packages/modules/Bluetooth/framework/java/android/bluetooth/BluetoothProfile.java`

```java
public interface BluetoothProfile {
    int STATE_DISCONNECTED = 0;
    int STATE_CONNECTING = 1;
    int STATE_CONNECTED = 2;
    int STATE_DISCONNECTING = 3;

    int HEADSET = 1;                    // HFP
    int A2DP = 2;                       // A2DP Source
    @Deprecated int HEALTH = 3;         // HDP (removed)
    @SystemApi int HID_HOST = 4;        // HID Host
    @SystemApi int PAN = 5;             // PAN
    // ... PBAP, GATT, GATT_SERVER, MAP, SAP, A2DP_SINK,
    // AVRCP_CONTROLLER, AVRCP, HID_DEVICE, OPP, HEADSET_CLIENT,
    // HEARING_AID, LE_AUDIO (22), LE_AUDIO_BROADCAST (26), VOLUME_CONTROL,
    // CSIP_SET_COORDINATOR, LE_CALL_CONTROL, HAP_CLIENT, BATTERY, etc.
    int LE_AUDIO_PERIPHERAL = 33;       // LE Audio acceptor (Android 17)
    int LE_AUDIO_BROADCAST_SINK = 37;   // LE Audio Broadcast Sink (Android 17 QPR2)
    @Hide int CCP_CLIENT = 38;          // Call Control Profile client (Android 17 QPR2)
}
```

All profile state transitions are broadcast via `Intent` with extras
`EXTRA_STATE` (new state) and `EXTRA_PREVIOUS_STATE` (old state), allowing
applications to monitor profile connection changes.

### 37.3.6 HID -- Human Interface Device

HID supports Bluetooth keyboards, mice, game controllers, and other input
devices. AOSP implements both roles:

- **HID Host** (`HidHostService`): Receives input from remote HID devices
- **HID Device** (`HidDeviceService`): Makes the Android device act as a HID
  peripheral (e.g., a virtual keyboard)

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/hid/HidHostService.java`

HID uses the L2CAP protocol with two channels:

- **Control channel** (PSM 0x0011): For HID control commands
- **Interrupt channel** (PSM 0x0013): For input reports

The native implementation in `stack/hid/` handles HID descriptor parsing, report
mode management, and the low-level L2CAP connections.

### 37.3.7 PAN -- Personal Area Networking

PAN enables IP networking over Bluetooth. Android supports both PANU (Personal
Area Network User) and NAP (Network Access Point) roles.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/pan/PanService.java`

```java
public class PanService extends ConnectableProfile {
    private static final int BLUETOOTH_MAX_PAN_CONNECTIONS = 5;

    final ConcurrentHashMap<BluetoothDevice, BluetoothPanDevice> mPanDevices =
            new ConcurrentHashMap<>();
    private final PanNativeInterface mNativeInterface;
    private final TetheringManager mTetheringManager;
}
```

PAN uses BNEP (Bluetooth Network Encapsulation Protocol) over L2CAP to
transport Ethernet frames. The `BluetoothTetheringNetworkFactory` integrates
with Android's connectivity framework to provide Bluetooth tethering.

Key PAN architecture points:

- Up to 5 simultaneous PAN connections (`BLUETOOTH_MAX_PAN_CONNECTIONS`)
- Integration with `TetheringManager` for Android tethering
- `PanNativeInterface` bridges to `btif_pan.cc` via JNI
- BNEP protocol encapsulates Ethernet frames over L2CAP

The stack enforces PAN support at compile time:

Source: `packages/modules/Bluetooth/system/btif/src/stack_manager.cc`

```cpp
static_assert(BTA_PAN_INCLUDED,
              "#define BTA_PAN_INCLUDED preprocessor compilation flag is unsupported"
              "  Pan profile is always included in the bluetooth stack"
              "*** Conditional Compilation Directive error");
static_assert(PAN_SUPPORTS_ROLE_NAP,
              "#define PAN_SUPPORTS_ROLE_NAP preprocessor compilation flag is unsupported"
              "  Pan profile always supports network access point in the bluetooth stack"
              "*** Conditional Compilation Directive error");
static_assert(PAN_SUPPORTS_ROLE_PANU,
              "#define PAN_SUPPORTS_ROLE_PANU preprocessor compilation flag is "
              "unsupported"
              "  Pan profile always supports user as a client in the bluetooth stack"
              "*** Conditional Compilation Directive error");
```

#### PAN Protocol Stack

```mermaid
graph TB
    subgraph "PAN Protocol Stack"
        IP["IP / TCP / UDP"]
        BNEP["BNEP<br/>(Bluetooth Network Encapsulation)"]
        L2CAP_PAN["L2CAP"]
        ACL_PAN["ACL"]
    end

    IP --> BNEP
    BNEP --> L2CAP_PAN
    L2CAP_PAN --> ACL_PAN
```

### 37.3.8 Core Protocol Stack

Before diving into the remaining profiles, it is useful to understand the core
protocol layers that all profiles share.

#### L2CAP (Logical Link Control and Adaptation Protocol)

L2CAP is the fundamental multiplexing layer for Bluetooth. All higher-level
protocols and profiles run over L2CAP channels identified by Protocol/Service
Multiplexer (PSM) values.

Source: `packages/modules/Bluetooth/system/stack/l2cap/`

```
l2c_main.cc          -- L2CAP initialization and main loop
l2c_api.cc           -- L2CAP API (connect, disconnect, write)
l2c_csm.cc           -- Channel State Machine
l2c_link.cc          -- ACL link management
l2c_ble.cc           -- BLE-specific L2CAP
l2c_ble_conn_params.cc -- BLE connection parameter management
l2c_fcr.cc           -- Flow Control and Retransmission modes
l2c_int.h            -- Internal definitions
```

Key L2CAP PSM assignments:

| PSM | Protocol |
|-----|----------|
| 0x0001 | SDP |
| 0x0003 | RFCOMM |
| 0x000F | BNEP |
| 0x0011 | HID Control |
| 0x0013 | HID Interrupt |
| 0x0017 | AVCTP (AVRCP) |
| 0x0019 | AVDTP (A2DP) |
| 0x001B | AVCTP Browse |
| 0x001F | ATT (GATT/BLE) |
| 0x0027 | EATT (`BT_PSM_EATT`) |

LE credit-based connection-oriented channels (LE CoC) have no fixed PSM here;
they use dynamically allocated LE PSMs.

#### RFCOMM

RFCOMM emulates serial port connections over L2CAP. It provides a simple
stream-oriented interface used by profiles like HFP, SPP, and OPP.

Source: `packages/modules/Bluetooth/system/stack/rfcomm/`

#### SDP (Service Discovery Protocol)

SDP enables devices to discover what services are available on a remote device.
Each profile registers an SDP record describing its capabilities.

Source: `packages/modules/Bluetooth/system/stack/sdp/`

### 37.3.9 GATT -- Generic Attribute Profile

GATT is the foundation of BLE communication. It defines a client/server model
where devices expose services containing characteristics (data values) and
descriptors (metadata).

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/gatt/GattService.java`

```java
public class GattService extends ProfileService {
    // Manages GATT client connections
    // Handles GATT server registrations
    // Coordinates BLE advertising (AdvertiseManager)
    // Provides distance measurement
}
```

BLE scanning is not part of `GattService`: it is owned by `ScanController` in
the `le_scan` package
(`android/app/src/com/android/bluetooth/le_scan/ScanController.kt`), which
`ProfileManager` tracks and `AdapterService` initializes. GATT is covered in
detail in Section 37.4 (BLE).

### 37.3.10 MAP -- Message Access Profile

MAP enables access to messages (SMS, MMS, email) on a remote device. This is
commonly used by car head units to display phone messages.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/map/`

MAP uses OBEX (Object Exchange) over RFCOMM or L2CAP for message transfer,
with a Message Notification Service (MNS) for push updates when new messages
arrive.

### 37.3.11 PBAP -- Phone Book Access Profile

PBAP allows a remote device to access the phone book. Car head units use this
to sync contacts for hands-free calling and caller ID display.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/pbapclient/PbapClientService.java`

PBAP transfers vCard-formatted contact data over OBEX, supporting features like
photo transfer and search.

Both PBAP and MAP delegate vCard serialization and parsing to `frameworks/opt/vcard/`
(see Chapter 27, Section 27.15.3). On the PBAP server side,
`BluetoothPbapVcardManager`
(`packages/modules/Bluetooth/android/app/src/com/android/bluetooth/pbap/BluetoothPbapVcardManager.java:338-339`)
and `BluetoothPbapUtils.createFilteredVCardComposer()`
(`BluetoothPbapUtils.java:129-174`) build outbound vCard 2.1 and 3.0 records
through `VCardComposer` (`frameworks/opt/vcard/java/com/android/vcard/VCardComposer.java`).
On the client side, `PbapPhonebook`
(`packages/modules/Bluetooth/android/app/src/com/android/bluetooth/pbapclient/obex/PbapPhonebook.java:96-102`)
and MAP's `BmessageParser`
(`packages/modules/Bluetooth/android/app/src/com/android/bluetooth/mapclient/obex/BmessageParser.java:391-403`)
instantiate `VCardParser` (`VCardParser_V21` and `VCardParser_V30`,
`frameworks/opt/vcard/java/com/android/vcard/VCardParser.java`) to decode incoming
contact entries.

### 37.3.12 OPP -- Object Push Profile

OPP provides simple file transfer capabilities ("Bluetooth share"). It is the
simplest OBEX-based profile, supporting push and pull of files.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/opp/`

### 37.3.13 LE Audio Profiles

LE Audio is a profile family introduced in Bluetooth 5.2. Historically AOSP
implemented only the *Unicast Client* (central/initiator) side, where the phone
drives earbuds and hearing aids. Android 17 added the *Peripheral* (acceptor)
side as well. In this role the phone itself acts as an LE Audio sink and source
for a peer host. Section 37.3.14 covers that role.

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/le_audio/LeAudioService.java`

LE Audio includes:

- **BAP** (Basic Audio Profile): Core audio streaming over LE
- **LC3** codec: Mandatory high-quality low-complexity codec
- **CIS** (Connected Isochronous Streams): Point-to-point audio
- **BIS** (Broadcast Isochronous Streams): One-to-many audio
- **CSIP** (Coordinated Set): Group management for multi-device setups
  (e.g., left/right earbuds)
- **VCP** (Volume Control): Distributed volume management
- **MCP** (Media Control): Media control for LE Audio devices
- **TBS** (Telephone Bearer Service): Call control for LE Audio
- **HAP** (Hearing Access Profile): Hearing aid support
- **BASS** (Broadcast Audio Scan Service): Broadcast audio discovery
- **Broadcast Sink** (`BluetoothLeBroadcastSink`, `LE_AUDIO_BROADCAST_SINK = 37`):
  Rust-backed broadcast audio reception (see Section 37.8.1)
- **CCP Client** (`CcpClientService`, `CCP_CLIENT = 38`): TBS/GTBS bearer
  control scaffolded for integration with `CallAudioServer` (see Section 37.8.3)

Android 17 QPR2 also expands the LE Audio native control path in three areas:

- **ISO Parameter Update (IPU)**: `LeAudioDeviceGroup::IsIpuEnabled()`
  (`system/bta/le_audio/device_groups.cc:3313-3320`) gates warm CIG/CIS
  reconfiguration via `SuspendStream()` without tearing down the group. It
  requires `core_ipu_support` (`flags/leaudio.aconfig:237`) and the
  `ipu_enabled` sysprop.
- **High Data Throughput (HDT) control path**: When
  `leaudio_hdt_control_path_improvements` (`flags/leaudio.aconfig:272`) is set,
  `packages/modules/Bluetooth/system/stack/btm/btm_ble.cc:508-560` queries
  `LE_READ_MAXIMUM_DATA_LENGTH_V2` and sends `LeSetDataLengthV2Builder` for HDT
  or GFSK PHYs.
- **Object Transfer Profile (`OtpClient`)**: `OtpClient`
  (`system/bta/otp/otp_client.h:50`) and `SharedL2capChannel`
  (`system/bta/otp/otp_l2cap_channel.h:38`) implement OTS object discovery and
  L2CAP CoC transfer for MCP media metadata. This path is gated by
  `leaudio_peripheral_otp_features` (`flags/leaudio.aconfig:189`).
- **Auracast discovery entrypoints (`leaudio_auracast_entrypoints_feature`)**:
  When `leaudio_auracast_entrypoints_feature` (`flags/leaudio.aconfig:369`,
  `cp4a` `ENABLED`/`READ_ONLY`) is enabled, `BassClientService`
  (`BassClientService.java:793-797`) starts `AuracastDiscoveryManager`
  (`packages/modules/Bluetooth/android/app/src/com/android/bluetooth/auracast/AuracastDiscoveryManager.kt:50-55`).
  `AuracastDiscoveryManager` schedules BLE scans on system events such as
  screen unlock and posts notifications for discovered Auracast streams.
- **Auracast live-mic coexistence (`leaudio_auracast_live_mic_feature`)**:
  When `leaudio_auracast_live_mic_feature` (`flags/leaudio.aconfig:416`, `cp4a`
  `ENABLED`/`READ_ONLY`) is enabled, `LeAudioService.handleRecordingModeChange()`
  (`LeAudioService.java:951`) calls `hasExternalRecording()`
  (`LeAudioService.java:931-947`) instead of checking `!configs.isEmpty()`.
  This filters out an active live-mic broadcast's own `AudioRecord` session so
  it does not trigger a unicast handover. Separately, `isAuracastMicBroadcast()`
  (`LeAudioService.java:976-978`) keeps deactivated mic broadcasts alive when
  no unicast group is active.

```mermaid
graph TB
    subgraph "LE Audio Profile Stack"
        BAP["BAP<br/>(Basic Audio Profile)"]
        CIS["CIS<br/>(Connected Isochronous)"]
        BIS["BIS<br/>(Broadcast Isochronous)"]
        CSIP["CSIP<br/>(Coordinated Sets)"]
        VCP["VCP<br/>(Volume Control)"]
        MCP["MCP<br/>(Media Control)"]
        TBS["TBS<br/>(Telephone Bearer)"]
        HAP["HAP<br/>(Hearing Access)"]
        BASS["BASS<br/>(Broadcast Audio Scan)"]
        LC3["LC3 Codec"]
    end

    BAP --> CIS
    BAP --> BIS
    BAP --> LC3
    CSIP --> BAP
    VCP --> BAP
    MCP --> BAP
    TBS --> BAP
    HAP --> BAP
    BASS --> BIS
```

### 37.3.14 LE Audio Peripheral (BAP Acceptor) Role

Through Android 16, AOSP's LE Audio implementation was a *Unicast Client*. The
phone acts as the BAP *Initiator* and *Audio Source/Sink Client* and drives
earbuds and hearing aids. Android 17 adds the complementary *Peripheral* role,
where the phone is the BAP *Acceptor* (server). A peer host (for example a PC,
a car head unit, or a smart display) connects to the phone. The host discovers
the phone's Published Audio Capabilities and streams audio to or from it. The phone
becomes an LE Audio speaker, microphone, or both.

The peripheral stack is a separate, self-contained implementation under
`packages/modules/Bluetooth/system/bta/le_audio/server/`, with its own
framework profile (`BluetoothProfile.LE_AUDIO_PERIPHERAL = 33`).

#### Native server: LeAudioServer

The native entry point is the `LeAudioServer` interface, whose static methods
the JNI layer calls. The implementation, `LeAudioServerImpl`, composes the
GATT-level audio services and the ASE machinery.

Source: `packages/modules/Bluetooth/system/bta/include/bta_le_audio_server_api.h`

```cpp
class LeAudioServer {
public:
  static void Initialize(le_audio::LeAudioServerCallbacks* callbacks,
                         std::unique_ptr<LeAudioServerDependencies> dependencies);
  static void Cleanup(void);
  static LeAudioServer* Get(void);
  static void DebugDump(int fd);
  static void ConfirmStreamStartRequest(const RawAddress& peer_address, bool allowed);
  static void StopStream(const RawAddress& peer_address, uint8_t stream_id);
};
```

The server is assembled from injectable factories (`LeAudioServerDependencies`),
which keeps the components testable in isolation:

```cpp
struct LeAudioServerDependencies {
  std::function<std::shared_ptr<LeAudioServerConfigManager>()> config_manager_factory;
  std::function<std::shared_ptr<Pacs>()> pacs_factory;
  std::function<std::shared_ptr<Ascs>()> ascs_factory;
  std::function<std::shared_ptr<AseManager>(std::shared_ptr<Ascs>)> ase_manager_factory;
  std::function<audio::le_audio::IPeripheralAudioSessionFactory*()>
          peripheral_audio_session_factory;
  std::function<audio::le_audio::IPeripheralAudioProviderFactory*()>
          peripheral_audio_provider_factory;
};
```

`LeAudioServerImpl` implements both `Pacs::Callbacks` and `AseManager::Callbacks`:

Source: `packages/modules/Bluetooth/system/bta/le_audio/server/server.cc`

```cpp
class LeAudioServerImpl : public LeAudioServer,
                          public Pacs::Callbacks,
                          public AseManager::Callbacks {
  // Initialize() registers the PACS and ASCS GATT services, builds the
  // ASE manager, starts the peripheral audio sessions, and begins
  // advertising the LE Audio services via the GD advertising-manager shim.
};
```

#### The GATT services and ASE machinery

The acceptor role is built from the BAP server-side GATT services and a set of
per-endpoint state machines:

| Component | Source | Role |
|-----------|--------|------|
| PACS | `system/bta/le_audio/pacs/pacs.h` | Published Audio Capabilities Service: exposes sink/source codec capabilities, audio locations, and supported/available audio contexts to the client |
| ASCS | `system/bta/le_audio/ascs/ascs.h` | Audio Stream Control Service: receives the client's ASE Control Point writes (Config Codec, Config QoS, Enable, Release, Update Metadata) |
| ASE Manager | `system/bta/le_audio/ascs/ase_manager.h` | Owns one ASE state machine per Audio Stream Endpoint and drives codec/QoS negotiation |
| ASE state machine | `system/bta/le_audio/ascs/ase_state_machine.h` | Per-ASE BAP state machine (IDLE, CODEC_CONFIGURED, QOS_CONFIGURED, ENABLING, STREAMING, DISABLING, RELEASING) |
| Config manager | `system/bta/le_audio/server/le_audio_server_config_manager.h` | Translates Audio HAL capabilities into PAC records and decides the ISO data path (software vs. offload) |
| Peripheral Audio HAL client | `system/bta/le_audio/audio_hal_client/peripheral_audio_hal_client.h` | `PeripheralAudioHalDecoder` (ISO to speaker) and `PeripheralAudioHalEncoder` (mic to ISO) |

The per-ASE state machine follows the BAP/ASCS Audio Stream Endpoint lifecycle:

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> CodecConfigured : CONFIG_CODEC
    CodecConfigured --> QosConfigured : CONFIG_QOS
    QosConfigured --> Enabling : ENABLE
    Enabling --> Streaming : RECEIVER_START_READY
    Streaming --> Disabling : DISABLE
    Disabling --> QosConfigured : RECEIVER_STOP_READY
    QosConfigured --> Releasing : RELEASE
    Streaming --> Releasing : RELEASE
    Releasing --> Idle : released
    CodecConfigured --> Idle : RELEASE
```

#### Framework profile

On the Java/Kotlin side the role is exposed as a profile service. Unlike the
heavyweight Unicast `LeAudioService`, the peripheral service is a thin
orchestrator that delegates policy to a dedicated manager.

| Class | Source | Role |
|-------|--------|------|
| `BluetoothLeAudioPeripheral` | `framework/java/android/bluetooth/BluetoothLeAudioPeripheral.java` | `@SystemApi` profile proxy (guarded by `Flags.FLAG_LEAUDIO_PERIPHERAL_FEATURE`) |
| `LeAudioPeripheralService` | `android/app/src/com/android/bluetooth/le_audio/LeAudioPeripheralService.kt` | `ProfileService` for `LE_AUDIO_PERIPHERAL`; owns the policy manager and native interface |
| `PeripheralPolicyManager` | `android/app/src/com/android/bluetooth/le_audio/PeripheralPolicyManager.kt` | Arbitrates stream requests, tracks the active sink/source device and per-peer stream state |
| `LeAudioPeripheralNativeInterface` | `android/app/src/com/android/bluetooth/le_audio/LeAudioPeripheralNativeInterface.kt` | JNI bridge to the native `LeAudioServer` |
| `LeAudioPeripheralServiceBinder` | `android/app/src/com/android/bluetooth/le_audio/LeAudioPeripheralServiceBinder.kt` | Permission-checked binder (`BLUETOOTH_CONNECT`, `BLUETOOTH_PRIVILEGED`) |

`AdapterService` reports peripheral devices through the standard active-device
plumbing: Android 17 extended `getActiveDevices()` to handle the
`LE_AUDIO_PERIPHERAL` profile.

#### Stream-start request flow

A stream is initiated by the *remote* host (the client), not the phone, so the
acceptor's job is to admit or reject the request. The decision crosses from the
native ASCS up to the policy manager and back:

```mermaid
sequenceDiagram
    participant Peer as Remote Host (Client)
    participant Ascs as ASCS / ASE Manager
    participant Server as LeAudioServerImpl
    participant Policy as PeripheralPolicyManager
    participant Native as LeAudioServer (native)

    Peer->>Ascs: ASE Control Point: Enable
    Ascs->>Server: OnAseEnableRequest()
    Server->>Policy: OnStreamStartRequest(address, requests)
    Policy->>Policy: Arbitrate vs. active device
    Policy->>Native: confirmStreamStartRequest(device, allowed)
    Native->>Ascs: ConfirmAseEnableRequest()
    Ascs->>Ascs: ASE: Enabling to Streaming
    Ascs-->>Server: OnStreamStarted()
    Server-->>Policy: OnStreamStarted (JNI callback)
```

The isochronous transport for these streams runs through the native ISO
manager. Where the Rust path is used, it runs through the Rust ISO/periodic-sync
managers that Section 37.2.4 describes. Call control and media control for the
peripheral are handled by dedicated CCP (`system/bta/ccp/ccp_client.cc`) and
MCP (`system/bta/mcp/mcp_client.cc`) clients. Section 37.8 covers the
software offload LC3 peripheral decoder and `CcpClientService`.

---

## 37.4 BLE (Bluetooth Low Energy)

### 37.4.1 BLE Architecture in AOSP

Bluetooth Low Energy operates on its own set of channels (37, 38, 39 for
advertising; 0-36 for data). It has a fundamentally different connection model
from classic Bluetooth. In AOSP, BLE functionality spans three major areas:
advertising, scanning, and GATT client/server operations.

```mermaid
graph TB
    subgraph "Application"
        APP_ADV["Advertiser App"]
        APP_SCAN["Scanner App"]
        APP_GATT_C["GATT Client App"]
        APP_GATT_S["GATT Server App"]
    end

    subgraph "Framework"
        BLE_ADV["BluetoothLeAdvertiser"]
        BLE_SCAN["BluetoothLeScanner"]
        GATT_C["BluetoothGatt"]
        GATT_S["BluetoothGattServer"]
    end

    subgraph "Bluetooth Service"
        GATT_SVC["GattService"]
        ADV_MGR["AdvertiseManager"]
        SCAN_CTRL["ScanController<br/>(le_scan)"]
    end

    subgraph "Native Stack"
        BTIF_GATT["btif_gatt*.cc<br/>btif_ble_scanner.cc"]
        GD_ADV["LeAdvertisingManagerImpl"]
        GD_SCAN["LeScanningManagerImpl"]
        GD_ACL["AclManagerLeImpl"]
        STACK_GATT["stack/gatt/"]
        RUST_GATT["rust/private_gatt/<br/>(Rust GATT server)"]
    end

    APP_ADV --> BLE_ADV --> GATT_SVC
    APP_SCAN --> BLE_SCAN --> SCAN_CTRL
    APP_GATT_C --> GATT_C --> GATT_SVC
    APP_GATT_S --> GATT_S --> GATT_SVC
    GATT_SVC --> ADV_MGR
    GATT_SVC --> BTIF_GATT
    ADV_MGR --> BTIF_GATT
    SCAN_CTRL --> BTIF_GATT
    BTIF_GATT --> GD_ADV
    BTIF_GATT --> GD_SCAN
    BTIF_GATT --> STACK_GATT
    STACK_GATT --> RUST_GATT
    GD_ADV --> GD_ACL
    GD_SCAN --> GD_ACL
```

### 37.4.2 BLE Advertising

BLE advertising makes a device discoverable to nearby scanners. AOSP supports
both legacy advertising (31-byte PDU) and extended advertising. Extended
advertising uses fragments of up to 251 bytes (`kLeMaximumFragmentLength`).
These fragments count toward a maximum GAP data length of 255 bytes
(`kLeMaximumGapDataLength`), across multiple advertising sets.

Source: `packages/modules/Bluetooth/system/gd/hci/le_advertising_manager_impl.h`

```cpp
class LeAdvertisingManagerImpl : public LeAdvertisingManager {
public:
  static constexpr AdvertiserId kInvalidId = 0xFF;
  static constexpr uint16_t kLeMaximumLegacyAdvertisingDataLength = 31;
  static constexpr uint16_t kLeMaximumFragmentLength = 251;
  static constexpr uint16_t kLeMaximumGapDataLength = 255;

  void ExtendedCreateAdvertiser(
      uint8_t client_id, int reg_id, const AdvertisingConfig config,
      common::Callback<void(Address, AddressType)> scan_callback,
      common::Callback<void(ErrorCode, uint8_t, uint8_t)> set_terminated_callback,
      uint16_t duration, uint8_t max_extended_advertising_events,
      os::Handler* handler) override;

  void RegisterAdvertiser(
      common::ContextualOnceCallback<void(uint8_t, AdvertisingStatus)>
          callback) override;
  // ...
};
```

The advertising lifecycle:

```mermaid
sequenceDiagram
    participant App
    participant Framework as BluetoothLeAdvertiser
    participant GattSvc as GattService
    participant AdvMgr as LeAdvertisingManagerImpl
    participant HCI as HCI Layer

    App->>Framework: startAdvertising(settings, data, callback)
    Framework->>GattSvc: startAdvertisingSet(params, data, ...)
    GattSvc->>AdvMgr: RegisterAdvertiser()
    AdvMgr-->>GattSvc: advertiser_id
    GattSvc->>AdvMgr: ExtendedCreateAdvertiser(config)
    AdvMgr->>HCI: LE Set Advertising Parameters
    AdvMgr->>HCI: LE Set Advertising Data
    AdvMgr->>HCI: LE Set Scan Response Data
    AdvMgr->>HCI: LE Set Advertising Enable
    HCI-->>AdvMgr: Command Complete
    AdvMgr-->>GattSvc: Advertising started
    GattSvc-->>App: onStartSuccess(settingsInEffect)
```

Advertising parameters include:

| Parameter | Description |
|-----------|-------------|
| Advertising interval | Min/max time between advertisements (20 ms - 10.24 s) |
| Advertising type | Connectable, scannable, non-connectable, directed |
| TX power level | Transmission power (-127 to +20 dBm) |
| Primary PHY | 1M, Coded (for extended range) |
| Secondary PHY | 1M, 2M, Coded |
| Advertising SID | Set identifier for extended advertising |
| Own address type | Public, random, RPA |

### 37.4.3 BLE Scanning

BLE scanning discovers nearby advertising devices. AOSP provides sophisticated
filtering capabilities to reduce power consumption.

Source: `packages/modules/Bluetooth/system/gd/hci/le_scanning_manager_impl.h`

```cpp
class LeScanningManagerImpl : public LeScanningManager {
public:
  static constexpr uint8_t kMaxAppNum = 32;

  void RegisterScanner(const Uuid app_uuid) override;
  void Scan(bool start) override;
  void SetScanParameters(LeScanType scan_type, ...) override;
  void SetScanFilterPolicy(LeScanningFilterPolicy filter_policy) override;

  // Hardware-accelerated scan filtering
  void ScanFilterEnable(bool enable) override;
  void ScanFilterParameterSetup(ApcfAction action, uint8_t filter_index,
      AdvertisingFilterParameter advertising_filter_parameter) override;
  void ScanFilterAdd(uint8_t filter_index,
      std::vector<AdvertisingPacketContentFilterCommand> filters) override;

  // Batch scanning for power efficiency
  void BatchScanConfigStorage(uint8_t batch_scan_full_max,
      uint8_t batch_scan_truncated_max,
      uint8_t batch_scan_notify_threshold, ScannerId scanner_id) override;
  void BatchScanEnable(BatchScanMode scan_mode, ...) override;
};
```

AOSP scan modes trade off latency vs. power consumption:

| Scan Mode | Behavior |
|-----------|----------|
| `SCAN_MODE_LOW_POWER` | Scan window ~512 ms every ~5120 ms |
| `SCAN_MODE_BALANCED` | Scan window ~1024 ms every ~4096 ms |
| `SCAN_MODE_LOW_LATENCY` | Continuous scanning |
| `SCAN_MODE_OPPORTUNISTIC` | No own scan; piggyback on other scans |

Scan filter types (APCF -- Android Platform Content Filtering):

```mermaid
graph TB
    SF["Scan Filters"]
    SF --> NAME["Device Name"]
    SF --> ADDR["Device Address"]
    SF --> UUID["Service UUID"]
    SF --> SOLICIT["Solicitation UUID"]
    SF --> SD["Service Data"]
    SF --> MD["Manufacturer Data"]
    SF --> TRANSPORT["Transport Block"]
```

Hardware scan filtering (APCF) offloads filter matching to the Bluetooth
controller, allowing the host processor to sleep while the controller watches
for matching advertisements.

### 37.4.4 GATT Client

The GATT client discovers and interacts with services on remote BLE devices.

Key operations:

1. **Service discovery**: `discoverServices()` enumerates all services,
   characteristics, and descriptors on the remote device
2. **Read/Write**: Read or write characteristic and descriptor values
3. **Notifications/Indications**: Subscribe to value change notifications
4. **MTU negotiation**: Request a larger ATT MTU for efficiency

The GATT protocol stack in native code:

Source: `packages/modules/Bluetooth/system/stack/gatt/`

```
gatt_main.cc   -- GATT module initialization
gatt_api.cc    -- Public API (GATTS_*, GATTC_* functions)
gatt_cl.cc     -- GATT client procedures
gatt_sr.cc     -- GATT server procedures
gatt_db.cc     -- Service database management
gatt_auth.cc   -- Authentication handling
gatt_utils.cc  -- Utility functions
gatt_attr.cc   -- Attribute handling
att_protocol.cc -- ATT protocol PDU handling
```

```mermaid
sequenceDiagram
    participant App
    participant BG as BluetoothGatt
    participant GS as GattService
    participant Stack as stack/gatt

    App->>BG: connectGatt(device, autoConnect, callback)
    BG->>GS: clientConnect(address, ...)
    GS->>Stack: GATTC_Open()
    Stack-->>GS: onConnected(conn_id)
    GS-->>App: onConnectionStateChange(CONNECTED)

    App->>BG: discoverServices()
    BG->>GS: discoverServices(conn_id)
    GS->>Stack: GATTC_Discover(conn_id)
    Stack-->>GS: onSearchComplete(services)
    GS-->>App: onServicesDiscovered(status)

    App->>BG: readCharacteristic(char)
    BG->>GS: readCharacteristic(conn_id, handle)
    GS->>Stack: GATTC_Read(conn_id, handle)
    Stack-->>GS: onReadComplete(value)
    GS-->>App: onCharacteristicRead(char, value)
```

#### GATT Database Preloading and Server-Cache Split

Android 17 QPR2 adds `BluetoothAdapter.preloadGattDatabase()`
(`BluetoothAdapter.java:5550-5595`) for `@SystemApi` callers. Callers supply a
`BluetoothGattDatabase` and receive a 16-byte Database Hash over
`IBluetoothGatt.preloadGattDatabase()` (`android/app/aidl/android/bluetooth/IBluetoothGatt.aidl:122`) and
`IBluetoothGattDatabaseCallback` (`android/app/aidl/android/bluetooth/IBluetoothGattDatabaseCallback.aidl:23-26`).
This lets the stack skip initial service discovery when the remote hash matches.
The API is gated by `preload_gatt_database` (`flags/gap.aconfig:31`).

In the native BTA layer, service discovery state is split out of per-client
`tBTA_GATTC_CLCB` channels into the shared server cache block `tBTA_GATTC_SERV`
(`system/bta/gatt/bta_gattc_int.h:139-203`). Multiple client channels for the
same remote server now share one `pending_discovery` builder and state machine.

### 37.4.5 GATT Server

The GATT server hosts local services that remote devices can discover and
interact with. Applications use `BluetoothManager.openGattServer()` to create
a server instance.

Source: `packages/modules/Bluetooth/framework/java/android/bluetooth/BluetoothManager.java`

```java
public BluetoothGattServer openGattServer(
        Context context, BluetoothGattServerCallback callback,
        int transport, boolean eattSupport) {
    IBluetoothGatt iGatt = mAdapter.getBluetoothGatt();
    if (iGatt == null) return null;
    BluetoothGattServer mGattServer = new BluetoothGattServer(iGatt, transport, mAdapter);
    Boolean regStatus = mGattServer.registerCallback(callback, eattSupport);
    return regStatus ? mGattServer : null;
}
```

GATT server operations:

- Add services with characteristics and descriptors
- Handle read/write requests from remote clients
- Send notifications/indications to subscribed clients
- Manage multiple simultaneous client connections

The Rust GATT server (`system/rust/private_gatt/src/gatt.rs`) uses an arbiter to
share the ATT bearer with the C++ implementation, enabling both to coexist on
the same connection. Android 17 moved this server into its own `private_gatt`
crate and removed its static global state.

### 37.4.6 BLE Connection Management

BLE connections use the LE ACL manager in the GD stack:

Source: `packages/modules/Bluetooth/system/gd/hci/acl_manager/`

```
acl_manager_le.h              -- LE ACL manager interface
acl_manager_le_impl.cc        -- LE ACL connection implementation
acl_connection.cc              -- ACL connection base class
acl_scheduler.cc               -- Connection scheduling
```

Connection parameters managed by the stack:

- **Connection interval**: How often the devices communicate (7.5 ms - 4 s)
- **Peripheral latency**: Number of connection events a peripheral can skip
- **Supervision timeout**: Time before a lost connection is declared
- **Connection PHY**: 1M, 2M (faster), or Coded (longer range)

On the service side, `LeConnectionManager`
(`android/app/src/com/android/bluetooth/gatt/LeConnectionManager.kt:37`) extracts
PHY updates, LE connection parameter and subrate updates, and RSSI reading and
caching out of `GattService`. However, `clientConnect()` remains in
`GattService.java:845-877`.
Applications can also pass `BluetoothGattConnectionSettings`
(`framework/java/android/bluetooth/BluetoothGattConnectionSettings.java:42-104`),
gated by `rssi_threshold_for_le_conn` (`flags/gap.aconfig:137`). It adds
`getRssiThresholdDbm()` and `getPathlossThresholdDb()` so the stack triggers
connections only within configured RSSI or pathloss bounds.

### 37.4.7 LE Address Privacy

BLE uses Resolvable Private Addresses (RPAs) to prevent tracking. The
`LeAddressManager` in GD handles RPA rotation:

Source: `packages/modules/Bluetooth/system/gd/hci/le_address_manager.h`

RPAs are generated from an Identity Resolving Key (IRK) and a random number,
then rotated periodically (typically every 15 minutes). Only devices that
possess the IRK can resolve the RPA back to the device's identity.

```mermaid
graph TB
    subgraph "RPA Generation"
        IRK["Identity Resolving Key<br/>(128-bit, shared during bonding)"]
        RAND["Random Number<br/>(24-bit prand)"]
        HASH["hash = AES-128(IRK, prand)"]
        RPA["RPA = prand || hash[0:23]"]
    end

    IRK --> HASH
    RAND --> HASH
    HASH --> RPA

    subgraph "RPA Resolution"
        RPA2["Received RPA"]
        EXTRACT["Extract prand from RPA"]
        HASH2["computed_hash = AES-128(IRK, prand)"]
        COMPARE["Compare hash portions"]
        RESULT["Identity Confirmed"]
    end

    RPA2 --> EXTRACT
    EXTRACT --> HASH2
    HASH2 --> COMPARE
    COMPARE --> RESULT
```

Address types in BLE:

| Type | Description |
|------|-------------|
| Public | Fixed IEEE 802 address (like classic BT) |
| Random Static | Random address, fixed for a power cycle |
| Random Private Resolvable | Rotated periodically, resolvable with IRK |
| Random Private Non-Resolvable | Rotated periodically, cannot be resolved |

The native code in `stack/btm/btm_ble_int.h` provides the low-level BLE
management functions:

Source: `packages/modules/Bluetooth/system/stack/btm/btm_ble_int.h`

```cpp
void btm_ble_init(void);
void btm_ble_free();
void btm_ble_connected(const RawAddress& bda, uint16_t handle,
                       uint8_t enc_mode, uint8_t role,
                       tBLE_ADDR_TYPE addr_type,
                       bool can_read_discoverable_characteristics);
BtmDevice* btm_ble_resolve_random_addr(const RawAddress& random_bda);
void btm_ble_batchscan_init(void);
void btm_ble_adv_filter_init(void);
```

### 37.4.8 BLE Framework API Classes

The BLE framework API is organized in the `android.bluetooth.le` package:

Source: `packages/modules/Bluetooth/framework/java/android/bluetooth/le/`

| Class | Purpose |
|-------|---------|
| `BluetoothLeScanner` | Start/stop BLE scans |
| `BluetoothLeAdvertiser` | Start/stop BLE advertising |
| `ScanSettings` | Configure scan parameters (mode, callback type) |
| `ScanFilter` | Filter scan results (name, UUID, address, etc.) |
| `ScanResult` | Represents a discovered BLE device |
| `ScanRecord` | Parsed advertising data |
| `ScanCallback` | Callback for scan events |
| `AdvertiseSettings` | Configure legacy advertising parameters |
| `AdvertisingSetParameters` | Configure extended advertising parameters |
| `AdvertiseData` | Advertising payload data |
| `AdvertiseCallback` | Callback for advertising events |
| `PeriodicAdvertisingParameters` | Configure periodic advertising |
| `PeriodicAdvertisingCallback` | Callback for periodic advertising sync |
| `PeriodicAdvertisingReport` | Data received from a periodic advertising sync |
| `DistanceMeasurementManager` | Channel sounding / ranging |
| `ChannelSoundingParams` | Parameters for distance measurement |

### 37.4.9 EATT (Enhanced ATT)

Bluetooth 5.2 introduced Enhanced ATT, which allows multiple ATT bearers over
a single LE connection. This enables parallel GATT operations without head-of-
line blocking.

Source: `packages/modules/Bluetooth/system/stack/eatt/`

EATT uses L2CAP Credit-Based Flow Control (CoC) channels, with each channel
acting as an independent ATT bearer. The `eattSupport` parameter in
`BluetoothManager.openGattServer()` controls whether the server uses EATT
for notifications.

### 37.4.10 Channel Sounding and Distance Measurement

Bluetooth 6.0 introduced *Channel Sounding* (CS), a ranging technique that
measures the distance between two LE devices. It uses phase-based and
round-trip timing measurements across many radio channels. AOSP exposes it through a
*distance measurement* API that can fall back to RSSI-based estimation when the
controller does not support CS. Android 17 built this feature out
substantially: it tightened the security model, added power/RSSI reporting in
results, and migrated the service-side glue to Kotlin.

The host capability is gated on a controller feature bit:

Source: `packages/modules/Bluetooth/system/gd/hci/controller.h`

```cpp
virtual bool SupportsBleChannelSounding() const = 0;
```

#### Native distance measurement manager

The native engine is `DistanceMeasurementManager` in the GD HCI layer. It
supports three methods and drives the CS HCI command sequence.

Source: `packages/modules/Bluetooth/system/gd/hci/distance_measurement_manager.h`

```cpp
enum DistanceMeasurementMethod {
  METHOD_AUTO,   // pick the best available method
  METHOD_RSSI,   // RSSI + TX power estimation
  METHOD_CS,     // Channel Sounding
};

void StartDistanceMeasurement(int32_t app_uid, const Address& address,
                              uint16_t connection_handle, hci::Role local_hci_role,
                              uint16_t interval, DistanceMeasurementMethod method,
                              DistanceMeasurementSightType sight_type,
                              DistanceMeasurementLocationType location_type);
void StopDistanceMeasurement(const Address& address, uint16_t connection_handle,
                             DistanceMeasurementMethod method);
```

For a CS session the implementation
(`distance_measurement_manager_impl.cc`) walks a per-connection state machine
that issues the LE Channel Sounding HCI commands in order:

```mermaid
sequenceDiagram
    participant App
    participant DMM as DistanceMeasurementManager
    participant HCI as HCI / Controller

    App->>DMM: StartDistanceMeasurement(METHOD_CS)
    DMM->>HCI: LE CS Read Remote Supported Capabilities
    DMM->>HCI: LE CS Set Default Settings
    DMM->>HCI: LE CS Create Config
    Note over DMM,HCI: WAIT_FOR_SECURITY_ENABLED
    DMM->>HCI: LE CS Security Enable
    HCI-->>DMM: LE CS Security Enable Complete
    DMM->>HCI: LE CS Set Procedure Parameters
    DMM->>HCI: LE CS Procedure Enable
    HCI-->>DMM: CS subevent results
    DMM-->>App: OnDistanceMeasurementResult(...)
```

A result carries far more than a raw distance. The callback reports these
values:

- Distance and error in centimeters
- Azimuth/altitude angles
- Delay spread
- A confidence level
- A Normalized Attack Detector Metric (NADM) attack level
- Relative velocity
- The remote TX power and reflector RSSI (new in Android 17)

#### Security enforcement for ranging

Channel Sounding can leak proximity information. For this reason Android 17
added the `enforce_security_for_ranging` flag that requires an *encrypted, LE Secure
Connections* link before a session can start. The flag is defined alongside the
power/RSSI result flag in the ranging aconfig:

Source: `packages/modules/Bluetooth/flags/ranging.aconfig`

When the flag is set, the service-side manager's `checkLinkRequirements()`
rejects the session in two cases. It rejects the session unless the device is
bonded with the Secure Connections pairing algorithm. It also rejects the
session unless the LE link is currently encrypted with AES and a 16-byte key:

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/gatt/DistanceMeasurementManager.java`

In the native stack the same guarantee is enforced over the air. The state
machine sends `LE CS Security Enable` and waits for its completion. Only then
does it issue `LE CS Procedure Enable`, so ranging never runs on an unencrypted
link.

#### Transient Application Key (TAK) Encryption

Android 17 QPR2 adds an optional Transient Application Key (TAK) path for
Channel Sounding without persistent bonding. It is **disabled by default** on
the Generic Ranging side because certification is pending:

- **Bluetooth TAK APIs**: `BluetoothDevice` adds `@SystemApi`
  `startTakSession()` and `getTakStatus()`, returning `TakStatus`
  (`BluetoothDevice.java:4103-4149`, `TakStatus.java:42-44`). The feature is
  gated by `encryption_using_transient_application_key`
  (`flags/pairing.aconfig:300`).
- **Ranging and RAS validation**: `DistanceMeasurementManager.checkLinkRequirements()`
  (`DistanceMeasurementManager.java:340-344`) accepts `TAK_STATE_ENCRYPTED`
  when `enforce_security_for_ranging` is active. Native
  `packages/modules/Bluetooth/system/bta/ras/ras_server.cc:807-818` checks
  `BTM_IsTakEncrypted()` before requiring a standard bonded LTK.
- **UWB Generic Ranging handshake**: On the responder, `TakServer.TakServerConfig`
  (`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/tak/TakServer.java:488-494`)
  generates `mTakKey` and `mTakInitiatorAuthToken`, which `OobResponderProtocol`
  (`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/oob/OobResponderProtocol.java:219-236`)
  transmits over OOB to the initiator. `TakServer` (`TakServer.java:54, 210-275`)
  hosts only an L2CAP CoC server socket. Over L2CAP CoC, `TakClient`
  (`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/tak/TakClient.java:60, 292-347`)
  sends `mInitiatorAuthToken` and receives a `0x01` ACK, and both sides call
  `startTakSession()` locally. When a peer is `BOND_BONDED`, `TakClient`
  (`TakClient.java:550-564`) unconditionally uses GATT and skips TAK. Overall,
  `TakUtils.isBleCsTakEnabled()`
  (`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/tak/TakUtils.java:147`)
  gates the TAK flow with `ranging_ble_cs_tak_bug_fix_updates_26_q_4`
  (`packages/modules/Uwb/ranging/flags/ranging_flags.aconfig:52`) and
  `<bool name="ble_cs_tak_enabled">false</bool>`
  (`packages/modules/Uwb/service/ServiceUwbResources/res/values/config.xml:343`),
  which disables the flow by default.

#### End-to-end TAK Channel Sounding flow across UWB Generic Ranging and Bluetooth

```mermaid
flowchart LR
    GR["RangingService<br/>(ble_cs_tak_enabled=false default)"] -->|"OOB key + token"| TC["TakClient<br/>(L2CAP CoC; GATT if bonded)"]
    GR -->|"OOB key + token"| TS["TakServer<br/>(L2CAP CoC server)"]
    TC <-->|"auth token / 0x01 ACK"| TS
    TC -->|"startTakSession()"| BT["BluetoothDevice<br/>(TAK API)"]
    TS -->|"startTakSession()"| BT
    BT --> BTM["BTM / BTA Security<br/>(Transient Link Key)"]
    BTM --> RAS["RAS Server / Client +<br/>DistanceMeasurementManager"]
    RAS -->|"CS results"| GR
```

#### Open-Source Channel Sounding Algorithm Library

Android 17 QPR2 adds `libbluetooth_ranging_algorithm`
(`hardware/interfaces/bluetooth/ranging/aidl/algorithm/Android.bp:5-23`), a
standalone C++ static library for vendor HAL implementations. The entry class
`ChannelSoundingAlgorithm` (`bluetooth_channel_sounding_algorithm.h:35-70`)
supports both AIDL V1 (`ChannelSoudingRawData`) and AIDL V2
(`ChannelSoundingProcedureData`) inputs.

It implements high-resolution **MUSIC** (Multiple Signal Classification) and
**Zero-Padded IFFT (ZP-IFFT)** distance estimation with Doppler compensation and
multi-antenna path support. System properties under `persist.bluetooth.cs.*`
(`bluetooth_channel_sounding_algorithm.cc:287-320`) control runtime algorithm
selection and thresholds.

#### Framework and service surface

The public API lives in `android.bluetooth.le`:

| Class | Source | Purpose |
|-------|--------|---------|
| `DistanceMeasurementManager` | `framework/java/android/bluetooth/le/DistanceMeasurementManager.java` | Start a session, query supported methods |
| `DistanceMeasurementParams` | `.../le/DistanceMeasurementParams.java` | Device, duration, frequency, method id, CS params |
| `ChannelSoundingParams` | `.../le/ChannelSoundingParams.java` | Sight type, location type, CS security level (1-4) |
| `DistanceMeasurementResult` | `.../le/DistanceMeasurementResult.java` | Distance, angles, NADM, velocity, TX power, RSSI |
| `DistanceMeasurementSession` | `.../le/DistanceMeasurementSession.java` | Session handle with `Callback` (onStarted/onResult/onStopped) |
| `DistanceMeasurementMethod` | `.../le/DistanceMeasurementMethod.java` | Describes a method (AUTO/RSSI/CHANNEL_SOUNDING) |

The service side sits inside `GattService`. Android 17 converted its native
glue to Kotlin: `DistanceMeasurementNativeInterface.kt` (JNI calls),
`DistanceMeasurementNativeCallback.kt` (native to framework callbacks), and
`DistanceMeasurementBinder.kt` (the IPC entry point), all under
`packages/modules/Bluetooth/android/app/src/com/android/bluetooth/gatt/`.

---

## 37.5 Bluetooth HAL

### 37.5.1 HAL Interface Design

The Bluetooth HAL provides a clean boundary between the vendor-specific
controller firmware and the generic AOSP Bluetooth stack. The interface operates
at the HCI (Host Controller Interface) level, dealing only in HCI packets.

Source: `hardware/interfaces/bluetooth/aidl/android/hardware/bluetooth/IBluetoothHci.aidl`

```java
@VintfStability
interface IBluetoothHci {
    void close();
    void initialize(in IBluetoothHciCallbacks callback);
    void sendAclData(in byte[] data);
    void sendHciCommand(in byte[] command);
    void sendIsoData(in byte[] data);
    void sendScoData(in byte[] data);
}
```

The interface is deliberately minimal -- six methods that cover the complete HCI
transport:

| Method | HCI Packet Type | Direction |
|--------|----------------|-----------|
| `sendHciCommand()` | Command (0x01) | Host -> Controller |
| `sendAclData()` | ACL Data (0x02) | Host -> Controller |
| `sendScoData()` | SCO Data (0x03) | Host -> Controller |
| `sendIsoData()` | ISO Data (0x05) | Host -> Controller |
| `initialize()` | Setup | Host -> Controller |
| `close()` | Teardown | Host -> Controller |

### 37.5.2 HAL Callbacks

The callback interface handles packets from the controller to the host:

Source: `hardware/interfaces/bluetooth/aidl/android/hardware/bluetooth/IBluetoothHciCallbacks.aidl`

```java
@VintfStability
interface IBluetoothHciCallbacks {
    void aclDataReceived(in byte[] data);
    void hciEventReceived(in byte[] event);
    void initializationComplete(in Status status);
    void isoDataReceived(in byte[] data);
    void scoDataReceived(in byte[] data);
}
```

### 37.5.3 HAL Status Codes

Source: `hardware/interfaces/bluetooth/aidl/android/hardware/bluetooth/Status.aidl`

```java
@VintfStability
@Backing(type="int")
enum Status {
    SUCCESS,
    ALREADY_INITIALIZED,
    UNABLE_TO_OPEN_INTERFACE,
    HARDWARE_INITIALIZATION_ERROR,
    UNKNOWN,
}
```

### 37.5.4 AIDL Backend Implementation

The GD stack connects to the HAL via the AIDL backend:

Source: `packages/modules/Bluetooth/system/gd/hal/hci_backend_aidl.cc`

```cpp
class AidlHci : public HciBackend {
public:
  AidlHci(const char* service_name) {
    ::ndk::SpAIBinder binder(AServiceManager_waitForService(service_name));
    hci_ = aidl::android::hardware::bluetooth::IBluetoothHci::fromBinder(binder);

    // Set up death recipient to detect HAL crashes
    death_recipient_ = ::ndk::ScopedAIBinder_DeathRecipient(
        AIBinder_DeathRecipient_new([](void*) {
          log::error("The Bluetooth HAL service died.");
          log::fatal("The Bluetooth HAL died.");
        }));
    AIBinder_linkToDeath(hci_->asBinder().get(), death_recipient_.get(), this);
  }
  // ...
};
```

The AIDL service name used to connect to the HAL:

```cpp
static constexpr char kBluetoothAidlHalInterfaceName[] =
    "android.hardware.bluetooth.IBluetoothHci";
```

The `AidlHciCallbacks` class bridges HAL callbacks into the GD stack:

```cpp
class AidlHciCallbacks : public BnBluetoothHciCallbacks {
public:
  AidlHciCallbacks(std::shared_ptr<HciBackendCallbacks> callbacks)
      : callbacks_(callbacks) {}

  ::ndk::ScopedAStatus initializationComplete(AidlStatus status) override {
    log::assert_that(status == AidlStatus::SUCCESS, "...");
    callbacks_->initializationComplete();
    return ::ndk::ScopedAStatus::ok();
  }

  ::ndk::ScopedAStatus hciEventReceived(const std::vector<uint8_t>& packet) override {
    callbacks_->hciEventReceived(packet);
    return ::ndk::ScopedAStatus::ok();
  }
  // ... aclDataReceived, scoDataReceived, isoDataReceived
};
```

### 37.5.5 HCI Packet Flow

The complete packet flow through the stack:

```mermaid
graph LR
    subgraph "Host (Android)"
        APP["Profile Code"]
        L2CAP["L2CAP"]
        HCI_LAYER["HCI Layer (GD)"]
        HAL_IMPL["HciHal Implementation"]
        AIDL["AIDL Backend"]
    end

    subgraph "Controller"
        FW["Bluetooth Firmware"]
    end

    APP -->|"L2CAP SDU"| L2CAP
    L2CAP -->|"ACL Fragment"| HCI_LAYER
    HCI_LAYER -->|"HCI Packet"| HAL_IMPL
    HAL_IMPL -->|"sendAclData()"| AIDL
    AIDL -->|"Binder IPC"| FW

    FW -->|"Binder IPC"| AIDL
    AIDL -->|"aclDataReceived()"| HAL_IMPL
    HAL_IMPL -->|"HCI Event/Data"| HCI_LAYER
    HCI_LAYER -->|"ACL Fragment"| L2CAP
    L2CAP -->|"L2CAP SDU"| APP
```

### 37.5.6 Bluetooth Audio HAL

In addition to the HCI HAL, Bluetooth audio uses a separate Audio HAL interface
for streaming audio data. This is particularly important for A2DP and LE Audio.

Source: `hardware/interfaces/bluetooth/audio/aidl/`

The Bluetooth Audio HAL supports multiple session types:

- A2DP software encoding/decoding
- A2DP hardware offload encoding/decoding
- LE Audio software encoding/decoding
- LE Audio hardware offload
- LE Audio broadcast
- HFP software encoding/decoding

The audio data flows through a Fast Message Queue (FMQ) shared between the
Bluetooth stack and the Audio HAL. This avoids the overhead of Binder IPC for
bulk audio data transfer.

### 37.5.7 Snoop Logger

The HAL layer includes a snoop logger that captures all HCI traffic for
debugging:

Source: `packages/modules/Bluetooth/system/gd/hal/snoop_logger.h`

Snoop logging modes (configured via developer options):

| Mode | Constant (string value) | Description |
|------|-------------------------|-------------|
| Disabled | `SnoopLogger::kBtSnoopLogModeDisabled` ("disabled") | No logging |
| Filtered | `SnoopLogger::kBtSnoopLogModeFiltered` ("filtered") | Log headers only, strip data |
| Full | `SnoopLogger::kBtSnoopLogModeFull` ("full") | Complete packet capture |
| Kernel | `SnoopLogger::kBtSnoopLogModeKernel` ("kernel") | Capture via the kernel monitor |

The snoop log is written in BTSnoop format, compatible with Wireshark for
analysis.

### 37.5.8 Rust Bluetooth HAL (libbluetooth_hal_rust)

Android 17 QPR2 introduces `libbluetooth_hal_rust`
(`hardware/interfaces/bluetooth/bluetooth_hal/rust/src/lib.rs:19-41`), an
asynchronous Rust implementation of the Bluetooth HAL. It is gated by the
`com.android.bluetooth.bluetooth_hal.flags.bluetooth_hal_rust` vendor flag
(`hardware/interfaces/bluetooth/bluetooth_hal/flags/bluetooth_hal.aconfig:12-16`).

Key components of the crate:

- **`RouterActor` (`router/actor.rs:43-65`)**: Tokio event loop managing
  transports, command serialization (`HciCommandQueue`), HAL state updates, and
  HCI monitors.
- **`OffloadHciProxy` (`hci/offload_proxy.rs:75-119`)**: Bridges
  `bluetooth_offload_hal::HciHal` to the async `BluetoothHci` client for audio
  offload sessions.
- **H4 framing and recovery**: `H4Packetizer` (`transport/packetizer.rs:44`)
  parses H4 streams with `HciPacketRescuer` (`transport/hci_packet_rescuer.rs:42`)
  for malformed-packet recovery.
- **Kernel timers and transports**: `TimerFd` (`system/timer.rs:57`) and
  `TimerManager` (`system/timer.rs:231`) use `CLOCK_BOOTTIME_ALARM` to survive
  system suspend, alongside UART H4 and RootCanal (`transport/root_canal.rs`)
  backends.

### 37.5.9 Multi-Transport Bluetooth HAL

The Bluetooth HAL adds multi-transport routing behind
`bluetooth_hal_multi_transport`
(`hardware/interfaces/bluetooth/bluetooth_hal/flags/bluetooth_hal.aconfig:5`,
`cp4a` `ENABLED`/`READ_ONLY`).

In `HciRouterAsync::SendToTransport()`
(`hardware/interfaces/bluetooth/bluetooth_hal/hci_router_async.cc:465-486`),
when `bluetooth_hal_multi_transport` is enabled, the router inspects
`packet.GetTransport()`. It routes `TransportType::kDefault` to
`TransportFactory::GetMainTransport()` and other destination types to
`TransportFactory::GetTransport(dest_type)`, initializing inactive transports
on demand via `transport->Initialize(transport_callback_)`.

`TransportFactory`
(`hardware/interfaces/bluetooth/bluetooth_hal/include/public/bluetooth_hal/transport/transport_factory.h:130,136-138`)
holds active `TransportInstance` objects in a `transports_` map keyed by
`TransportType`. When `bluetooth_hal_multi_transport` is false, it falls back
to the legacy `main_transport_` pointer (`transport_factory.h:136`).

---

## 37.6 Pairing and Bonding

### 37.6.1 Pairing vs. Bonding

**Pairing** is the process of establishing a temporary security relationship
between two devices. It involves authentication and key generation.

**Bonding** extends pairing by storing the generated keys persistently, so
devices can reconnect securely without re-pairing.

### 37.6.2 Security Manager Protocol (SMP)

SMP handles the pairing process for BLE connections. The implementation is in
the `stack/smp/` directory.

Source: `packages/modules/Bluetooth/system/stack/smp/smp_int.h`

#### Association Models

SMP defines multiple pairing methods based on the I/O capabilities of each
device:

```cpp
typedef enum : uint8_t {
  /* Legacy mode */
  SMP_MODEL_ENCRYPTION_ONLY = 0,        /* Just Works */
  SMP_MODEL_PASSKEY = 1,                /* Passkey Entry (input) */
  SMP_MODEL_OOB = 2,                    /* Out of Band */
  SMP_MODEL_KEY_NOTIF = 3,              /* Passkey Entry (display) */
  /* Secure Connections mode */
  SMP_MODEL_SEC_CONN_JUSTWORKS = 4,     /* Just Works (SC) */
  SMP_MODEL_SEC_CONN_NUM_COMP = 5,      /* Numeric Comparison */
  SMP_MODEL_SEC_CONN_PASSKEY_ENT = 6,   /* Passkey Entry (SC) */
  SMP_MODEL_SEC_CONN_PASSKEY_DISP = 7,  /* Passkey Display (SC) */
  SMP_MODEL_SEC_CONN_OOB = 8,           /* OOB (SC) */
  SMP_MODEL_OUT_OF_RANGE = 9,
} tSMP_ASSO_MODEL;
```

The association model is selected based on the I/O capability exchange:

```mermaid
graph TB
    START["I/O Capability Exchange"]
    START --> SC{"Secure Connections<br/>supported?"}
    SC -->|"No"| LEGACY["Legacy Pairing"]
    SC -->|"Yes"| SECURE["Secure Connections"]

    LEGACY --> L_OOB{"OOB data<br/>available?"}
    L_OOB -->|"Yes"| L_OOB_MODEL["OOB"]
    L_OOB -->|"No"| L_IO{"I/O Capabilities"}
    L_IO -->|"NoInput/NoOutput"| L_JW["Just Works<br/>(No MITM protection)"]
    L_IO -->|"Display + Keyboard"| L_PK["Passkey Entry"]
    L_IO -->|"Display only"| L_DISP["Passkey Display"]
    L_IO -->|"Keyboard only"| L_KB["Passkey Input"]

    SECURE --> S_OOB{"OOB data<br/>available?"}
    S_OOB -->|"Yes"| S_OOB_MODEL["OOB (SC)"]
    S_OOB -->|"No"| S_IO{"I/O Capabilities"}
    S_IO -->|"NoInput/NoOutput"| S_JW["Just Works (SC)<br/>(No MITM protection)"]
    S_IO -->|"Both have Display+Keyboard"| S_NC["Numeric Comparison<br/>(6-digit number)"]
    S_IO -->|"One has Display, other Keyboard"| S_PK["Passkey Entry (SC)"]
```

#### SMP State Machine

Source: `packages/modules/Bluetooth/system/stack/smp/smp_main.cc`

The SMP state machine has 17 states:

```cpp
const char* const smp_state_name[] = {
    "SMP_STATE_IDLE",
    "SMP_STATE_WAIT_APP_RSP",
    "SMP_STATE_SEC_REQ_PENDING",
    "SMP_STATE_PAIR_REQ_RSP",
    "SMP_STATE_WAIT_CONFIRM",
    "SMP_STATE_CONFIRM",
    "SMP_STATE_RAND",
    "SMP_STATE_PUBLIC_KEY_EXCH",
    "SMP_STATE_SEC_CONN_PHS1_START",
    "SMP_STATE_WAIT_COMMITMENT",
    "SMP_STATE_WAIT_NONCE",
    "SMP_STATE_SEC_CONN_PHS2_START",
    "SMP_STATE_WAIT_DHK_CHECK",
    "SMP_STATE_DHK_CHECK",
    "SMP_STATE_ENCRYPTION_PENDING",
    "SMP_STATE_BOND_PENDING",
    "SMP_STATE_CREATE_LOCAL_SEC_CONN_OOB_DATA",
    "SMP_STATE_MAX"
};
```

And 41 events that drive transitions:

```cpp
const char* const smp_event_name[] = {
    "PAIRING_REQ_EVT",
    "PAIRING_RSP_EVT",
    "CONFIRM_EVT",
    "RAND_EVT",
    "PAIRING_FAILED_EVT",
    "ENC_INFO_EVT",
    "CENTRAL_ID_EVT",
    "ID_INFO_EVT",
    "ID_ADDR_EVT",
    "SIGN_INFO_EVT",
    "SECURITY_REQ_EVT",
    "PAIR_PUBLIC_KEY_EVT",
    "PAIR_DHKEY_CHECK_EVT",
    "PAIR_KEYPRESS_NOTIFICATION_EVT",
    "PAIR_COMMITMENT_EVT",
    // ... and more
};
```

#### SMP Commands (OTA Opcodes)

```cpp
typedef enum : uint8_t {
  SMP_OPCODE_PAIRING_REQ      = 0x01,
  SMP_OPCODE_PAIRING_RSP      = 0x02,
  SMP_OPCODE_CONFIRM           = 0x03,
  SMP_OPCODE_RAND              = 0x04,
  SMP_OPCODE_PAIRING_FAILED    = 0x05,
  SMP_OPCODE_ENCRYPT_INFO      = 0x06,
  SMP_OPCODE_CENTRAL_ID        = 0x07,
  SMP_OPCODE_IDENTITY_INFO     = 0x08,
  SMP_OPCODE_ID_ADDR           = 0x09,
  // ...
} tSMP_OPCODE;
```

### 37.6.3 Secure Connections Pairing Flow

Secure Connections (introduced in Bluetooth 4.2) uses ECDH (Elliptic Curve
Diffie-Hellman) for key exchange, providing protection against passive
eavesdropping.

```mermaid
sequenceDiagram
    participant I as Initiator
    participant R as Responder

    Note over I,R: Phase 1: Feature Exchange
    I->>R: Pairing Request (IO Cap, Auth Req, Key Size)
    R->>I: Pairing Response (IO Cap, Auth Req, Key Size)

    Note over I,R: Phase 2: Authentication (SC)
    I->>R: Public Key (PKa)
    R->>I: Public Key (PKb)
    Note over I,R: Both compute DHKey = P256(SKx, PKy)

    alt Numeric Comparison
        I->>R: Commitment (Ca = f4(PKax, PKbx, Na, 0))
        R->>I: Commitment (Cb = f4(PKbx, PKax, Nb, 0))
        I->>R: Nonce (Na)
        R->>I: Nonce (Nb)
        Note over I,R: Both display 6-digit number<br/>Va = Vb = g2(PKax, PKbx, Na, Nb)
        Note over I,R: User confirms match
    else Passkey Entry
        Note over I,R: 20 rounds of commitment exchange<br/>using passkey bits
    else Just Works
        Note over I,R: Same as Numeric Comparison<br/>but no user verification
    end

    Note over I,R: Phase 2: Key Confirmation
    I->>R: DHKey Check (Ea)
    R->>I: DHKey Check (Eb)

    Note over I,R: Phase 3: Key Distribution
    I->>R: Encryption Info (LTK)
    I->>R: Central ID (EDIV, Rand)
    I->>R: Identity Info (IRK)
    I->>R: Identity Address
    R->>I: Identity Info (IRK)
    R->>I: Identity Address
```

### 37.6.4 Key Distribution

SMP distributes several types of keys during bonding:

| Key | Purpose |
|-----|---------|
| **LTK** (Long Term Key) | Encrypts future connections |
| **IRK** (Identity Resolving Key) | Resolves Resolvable Private Addresses |
| **CSRK** (Connection Signature Resolving Key) | Signs unencrypted data |
| **Link Key** (BR/EDR) | Cross-transport key derivation |

Source: `packages/modules/Bluetooth/system/stack/smp/smp_act.cc`

```cpp
const tSMP_ACT smp_distribute_act[] = {
    smp_generate_ltk,        /* SMP_SEC_KEY_TYPE_ENC  */
    smp_send_id_info,        /* SMP_SEC_KEY_TYPE_ID   */
    smp_generate_csrk,       /* SMP_SEC_KEY_TYPE_CSRK */
    smp_set_derive_link_key  /* SMP_SEC_KEY_TYPE_LK   */
};
```

### 37.6.5 Classic Bluetooth Pairing

Classic Bluetooth uses a different pairing mechanism managed by the Bluetooth
Manager (BTM) layer in `stack/btm/`. The Secure Simple Pairing (SSP) protocol
supports:

1. **Numeric Comparison**: Both devices display a 6-digit number; user confirms
   they match
2. **Passkey Entry**: User enters a passkey displayed on one device into the
   other
3. **Just Works**: Automatic pairing with no user interaction (no MITM
   protection)
4. **Out of Band (OOB)**: Key exchange via an alternate channel (NFC, QR code)

### 37.6.6 Bond State Management

The Device Manager (`btif_dm.cc`) coordinates the pairing process between the
Java layer and the native stack:

Source: `packages/modules/Bluetooth/system/btif/src/btif_dm.cc`

Bond state transitions are broadcast to applications:

```mermaid
stateDiagram-v2
    [*] --> BOND_NONE
    BOND_NONE --> BOND_BONDING : createBond
    BOND_BONDING --> BOND_BONDED : pairing success
    BOND_BONDING --> BOND_NONE : pairing failed/cancelled
    BOND_BONDED --> BOND_NONE : removeBond
```

Android 17 QPR2 adds transport-scoped bond tracking behind
`manage_bonds_by_transport` (`flags/pairing.aconfig:180`). When enabled,
`BondStateMachine.clearPermissionsAndPolicies(device, transport)`
(`BondStateMachine.java:1212-1215`) clears policies only for the unbonded
transport. `ACTION_BOND_STATE_CHANGED` also carries `BluetoothDevice.EXTRA_TRANSPORT`
(`BluetoothDevice.java:285-290`) to identify the affected transport (`TRANSPORT_BREDR`,
`TRANSPORT_LE`, or `TRANSPORT_AUTO`).

Two `flags/pairing.aconfig` flags (`cp4a` `ENABLED`/`READ_ONLY`) also refine
transport selection and OOB reporting during pairing:

- **Inquiry-informed transport selection (`pairing_transport_selection`)**:
  Gated by `pairing_transport_selection` (`flags/pairing.aconfig:99`),
  `BTM_UseLeLink()` (`system/stack/btm/btm_ble.cc:136-168`) and
  `BTM_ReadDevInfo()` (`system/stack/btm/btm_ble.cc:364-369`) read inquiry
  records (`BTM_InqDbRead()`) when a device type is unknown or dual-mode. For
  dual-mode peers, `BTM_UseLeLink()` checks `inq_result_type`, verifies
  `BTM_BLE_ADV_IND_EVT` connectability for LE, and falls back to
  `last_inq_result_transport`.
- **OOB pairing variant reporting (`add_oob_pairing_variant`)**: When
  `add_oob_pairing_variant` (`flags/pairing.aconfig:160`) is enabled,
  `btif_dm.cc` (`system/btif/src/btif_dm.cc:4016,4124,4693,4754`) assigns
  `PairingVariant::OOB` alongside the active `PairingAlgorithm` (`SC`, `SSP`,
  or `LE_LEGACY`). It then passes `pairing_cb.pairing_type` to
  `bond_state_changed()`.

### 37.6.7 Key Storage

Bonding keys are stored persistently in the Bluetooth config file
(`/data/misc/bluedroid/bt_config.conf` or through the storage module).

Source: `packages/modules/Bluetooth/system/storage/`

The storage module manages:

- Per-device sections identified by Bluetooth address
- Key material (LTK, IRK, CSRK, Link Key)
- Device properties (name, class, type, features)
- Profile-specific data (GATT cache, HFP version, AVRCP features)

Key storage uses the `BluetoothKeystoreService` for secure key management:

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/btservice/bluetoothKeystore/BluetoothKeystoreService.java`

The storage keys are defined in a centralized header:

Source: `packages/modules/Bluetooth/system/storage/include/bluetooth/storage/config_keys.h`

```cpp
#define BTIF_STORAGE_SECTION_ADAPTER "Adapter"
#define BTIF_STORAGE_KEY_ADDR_TYPE "AddrType"
#define BTIF_STORAGE_KEY_ADDRESS "Address"
#define BTIF_STORAGE_KEY_ALIAS "Aliase"
#define BTIF_STORAGE_KEY_DEV_CLASS "DevClass"
#define BTIF_STORAGE_KEY_DEV_TYPE "DevType"
#define BTIF_STORAGE_KEY_HFP_VERSION "HfpVersion"
#define BTIF_STORAGE_KEY_GATT_CLIENT_DB_HASH "GattClientDatabaseHash"
#define BTIF_STORAGE_KEY_GATT_CLIENT_SUPPORTED "GattClientSupportedFeatures"
#define BTIF_STORAGE_KEY_HID_DESCRIPTOR "HidDescriptor"
// ... many more per-profile keys
```

The config file uses a simple INI-style format where each bonded device has
its own section:

```ini
[Adapter]
Address = AA:BB:CC:DD:EE:FF
DiscoveryTimeout = 120

[11:22:33:44:55:66]
Name = MyHeadphones
DevClass = 240404
DevType = 1
AddrType = 0
Aliase = User-Friendly Name
LinkKey = 0123456789abcdef0123456789abcdef
LinkKeyType = 4
PinLength = 0
HfpVersion = 263
AvrcpControllerVersion = 259
GattClientSupportedFeatures = 03
```

### 37.6.8 Cross-Transport Key Derivation

Bluetooth 4.2 introduced Cross-Transport Key Derivation (CTKD). With CTKD, a
device that bonds over one transport (LE or BR/EDR) can automatically derive
keys for the other transport. This means a single pairing operation can secure
both classic and BLE connections.

The SMP state machine handles CTKD via the `SMP_SEC_KEY_TYPE_LK` key type.
It uses the `smp_set_derive_link_key` action to generate a BR/EDR Link Key from
the LE LTK.

### 37.6.9 Security Levels

Bluetooth defines multiple security levels:

| Level | Name | Authentication | Encryption | Requirements |
|-------|------|----------------|------------|--------------|
| 1 | No Security | No | No | None |
| 2 | Unauthenticated | No | Yes | Encryption only |
| 3 | Authenticated | Yes | Yes | MITM protection |
| 4 | Authenticated (SC) | Yes | Yes | Secure Connections + MITM |

Services can specify their required security level. For example, a payment
service would require Level 4, while a generic data service might accept
Level 2.

---

## 37.7 Bluetooth Audio

### 37.7.1 Audio Architecture Overview

Bluetooth audio in AOSP involves three major subsystems. These are the
Bluetooth stack (codec negotiation, stream management), the Audio HAL (audio
data path), and AudioFlinger (Android's audio server).

```mermaid
graph TB
    subgraph "Audio Framework"
        AF["AudioFlinger"]
        AP["AudioPolicyService"]
    end

    subgraph "Bluetooth Audio HAL"
        BT_AHAL["BluetoothAudioProvider<br/>(AIDL Audio HAL)"]
        FMQ["Fast Message Queue<br/>(Shared Memory)"]
    end

    subgraph "Bluetooth Stack"
        A2DP_ENC["A2DP Encoding<br/>(a2dp_encoding.h)"]
        CODEC["Codec Selection<br/>(a2dp_codec_config.cc)"]
        AVDTP_L["AVDTP Layer"]
        L2CAP_A["L2CAP"]
    end

    subgraph "Offload Path (Optional)"
        DSP["Audio DSP"]
    end

    AF -->|"PCM Audio"| BT_AHAL
    BT_AHAL -->|"PCM via FMQ"| A2DP_ENC
    BT_AHAL -.->|"Offload"| DSP
    A2DP_ENC -->|"Encoded Audio"| AVDTP_L
    AVDTP_L --> L2CAP_A
    CODEC --> A2DP_ENC
    AP --> AF
    DSP -.->|"Encoded Audio"| L2CAP_A
```

### 37.7.2 A2DP Codec Negotiation

A2DP codec selection is a multi-step process involving capability exchange,
user preferences, and hardware support.

Source: `packages/modules/Bluetooth/system/stack/a2dp/a2dp_codec_config.cc`

The codec framework supports both standard and vendor-specific codecs:

```cpp
#include "stack/include/a2dp_aac.h"
#include "stack/include/a2dp_sbc.h"
#include "stack/include/a2dp_vendor.h"
#include "stack/include/a2dp_vendor_aptx_constants.h"
#include "stack/include/a2dp_vendor_aptx_hd_constants.h"
#include "stack/include/a2dp_vendor_ldac_constants.h"
// ...

#if !defined(EXCLUDE_NONSTANDARD_CODECS)
#include "stack/include/a2dp_vendor_aptx.h"
#include "stack/include/a2dp_vendor_aptx_hd.h"
#include "stack/include/a2dp_vendor_ldac.h"
#include "stack/include/a2dp_vendor_lhdcv5.h"
#include "stack/include/a2dp_vendor_opus.h"
#endif
```

Codec identification from OTA capabilities:

```cpp
std::optional<CodecId> ParseCodecId(uint8_t const media_codec_capabilities[]) {
  tA2DP_CODEC_TYPE codec_type = A2DP_GetCodecType(media_codec_capabilities);
  switch (codec_type) {
    case A2DP_MEDIA_CT_SBC:
      return CodecId::SBC;
    case A2DP_MEDIA_CT_AAC:
      return CodecId::AAC;
    case A2DP_MEDIA_CT_NON_A2DP: {
      uint32_t vendor_id = A2DP_VendorCodecGetVendorId(media_codec_capabilities);
      uint16_t codec_id = A2DP_VendorCodecGetCodecId(media_codec_capabilities);
      return static_cast<CodecId>(
          VendorCodecId(static_cast<uint16_t>(vendor_id), codec_id));
    }
    default: return std::nullopt;
  }
}
```

### 37.7.3 Supported A2DP Codecs

| Codec | Type | Bitrate | Features |
|-------|------|---------|----------|
| **SBC** | Mandatory | 198-345 kbps | Universal compatibility |
| **AAC** | Standard | Up to 320 kbps | Better quality at same bitrate as SBC |
| **aptX** | Vendor (Qualcomm) | 352 kbps | Low latency, better quality |
| **aptX HD** | Vendor (Qualcomm) | 576 kbps | 24-bit high-resolution audio |
| **LDAC** | Vendor (Sony) | 330/660/990 kbps | Highest quality, adaptive bitrate |
| **Opus** | Vendor | Variable | Open-source, versatile |
| **LC3** | Standard (LE Audio) | Variable | New standard for LE Audio |

Each codec has its own source files:

Source: `packages/modules/Bluetooth/system/stack/a2dp/`

```
a2dp_sbc.cc                  -- SBC codec handling
a2dp_sbc_encoder.cc          -- SBC encoding
a2dp_aac.cc                  -- AAC codec handling
a2dp_aac_encoder.cc          -- AAC encoding
a2dp_vendor_aptx.cc          -- aptX codec handling
a2dp_vendor_aptx_encoder.cc  -- aptX encoding
a2dp_vendor_aptx_hd.cc       -- aptX HD codec handling
a2dp_vendor_aptx_hd_encoder.cc -- aptX HD encoding
a2dp_vendor_ldac.cc          -- LDAC codec handling
a2dp_vendor_ldac_encoder.cc  -- LDAC encoding
a2dp_vendor_opus.cc          -- Opus codec handling
a2dp_vendor_opus_encoder.cc  -- Opus encoding
```

### 37.7.4 Codec Negotiation Flow

```mermaid
sequenceDiagram
    participant SRC as Source (Phone)
    participant SNK as Sink (Headphones)
    participant HAL as Audio HAL

    Note over SRC,SNK: AVDTP Signaling
    SRC->>SNK: Discover (get SEPs)
    SNK-->>SRC: SEP list with capabilities

    SRC->>HAL: get_a2dp_configuration(remote_seps, user_prefs)
    HAL-->>SRC: Best codec configuration

    SRC->>SNK: Set Configuration (selected codec)
    SNK-->>SRC: Accept

    SRC->>SNK: Open Stream
    SNK-->>SRC: Accept

    SRC->>SNK: Start Stream
    SNK-->>SRC: Accept

    Note over SRC,SNK: Audio Streaming
    SRC->>SNK: Media Packets (encoded audio)
```

The Audio HAL participates in codec selection through the provider interface:

Source: `packages/modules/Bluetooth/system/audio_hal_interface/a2dp_encoding.h`

```cpp
namespace bluetooth::audio::a2dp::provider {

// Query the codec selection from the audio HAL.
// The HAL picks the best audio configuration based on remote SEPs.
std::optional<a2dp_configuration> get_a2dp_configuration(
    RawAddress peer_address,
    std::vector<a2dp_remote_capabilities> const& remote_seps,
    btav_a2dp_codec_config_t const& user_preferences,
    std::optional<::bluetooth::a2dp::CodecId> user_preferred_codec_id,
    bool is_source);

// Query the codec parameters from the audio HAL.
tA2DP_STATUS parse_a2dp_configuration(
    ::bluetooth::a2dp::CodecId codec_id,
    const uint8_t* codec_info,
    btav_a2dp_codec_config_t* codec_parameters,
    std::vector<uint8_t>* vendor_specific_parameters);

}  // namespace provider
```

### 37.7.5 Software vs. Hardware Offload Encoding

AOSP supports two audio data paths:

**Software Encoding**: PCM audio flows from AudioFlinger through the Bluetooth
Audio HAL's FMQ to the Bluetooth stack. The stack encodes it with a software
codec (SBC, AAC, LDAC, etc.) and sends the encoded data over L2CAP.

**Hardware Offload**: PCM audio is routed directly from the audio DSP to the
Bluetooth controller's hardware encoder. It bypasses the host CPU. This reduces
power consumption and latency.

Source: `packages/modules/Bluetooth/system/audio_hal_interface/a2dp_encoding.h`

```cpp
// Check if new bluetooth_audio is running with offloading encoders
bool is_hal_offloading();

// Initialize BluetoothAudio HAL: openProvider
bool init(bluetooth::common::MessageLoopThread* message_loop,
          StreamCallbacks const* stream_callbacks, bool offload_enabled);
```

The `StreamCallbacks` interface manages the audio lifecycle:

```cpp
class StreamCallbacks {
public:
  virtual Status StartStream(bool low_latency) const { return Status::FAILURE; }
  virtual Status SuspendStream() const { return Status::FAILURE; }
  virtual Status StopStream() const { return SuspendStream(); }
  virtual Status SetLatencyMode(bool low_latency) const { return Status::FAILURE; }
};
```

### 37.7.6 Audio HAL AIDL Interface

The Bluetooth Audio HAL uses AIDL interfaces for communication:

Source: `packages/modules/Bluetooth/system/audio_hal_interface/aidl/`

```
client_interface_aidl.h          -- Client interface to Audio HAL
client_interface_aidl.cc         -- Implementation
bluetooth_audio_port_impl.h     -- Audio port implementation
bluetooth_audio_port_impl.cc    -- Port callbacks
a2dp/                            -- A2DP-specific audio handling
le_audio_software_aidl.h        -- LE Audio software encoding
le_audio_software_aidl.cc       -- Implementation
hfp_client_interface_aidl.h     -- HFP audio interface
hfp_client_interface_aidl.cc    -- Implementation
hearing_aid_software_encoding_aidl.h -- Hearing aid audio
```

### 37.7.7 Audio Routing Integration

When a Bluetooth audio device is connected, the audio policy service routes
audio to it. `A2dpService` registers with the `AudioManager` for device
callbacks:

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/a2dp/A2dpService.java`

```java
public class A2dpService extends ConnectableProfile {
    private final AudioManager mAudioManager;
    private final AudioManagerAudioDeviceCallback mAudioManagerAudioDeviceCallback =
            new AudioManagerAudioDeviceCallback();

    // The active device is the one currently receiving audio
    @GuardedBy("mStateMachines")
    private BluetoothDevice mActiveDevice;
}
```

The complete audio routing chain:

```mermaid
graph LR
    subgraph "Audio Source"
        MEDIA["Media Player"]
    end

    subgraph "Audio Framework"
        AT["AudioTrack"]
        AF["AudioFlinger"]
        APS["AudioPolicyService"]
    end

    subgraph "Bluetooth Audio HAL"
        PROVIDER["IBluetoothAudioProvider"]
        PORT["IBluetoothAudioPort"]
    end

    subgraph "Bluetooth Stack"
        A2DP["A2DP Encoder"]
        AVDTP["AVDTP"]
    end

    subgraph "Transport"
        L2CAP["L2CAP"]
        HCI["HCI ACL"]
    end

    MEDIA --> AT
    AT --> AF
    APS -->|"Route to BT"| AF
    AF --> PROVIDER
    PROVIDER -->|"FMQ (PCM)"| PORT
    PORT --> A2DP
    A2DP -->|"Encoded frames"| AVDTP
    AVDTP --> L2CAP
    L2CAP --> HCI
```

### 37.7.8 LE Audio

LE Audio represents a generational leap in Bluetooth audio, introducing:

- **LC3 codec**: Mandatory codec with better quality than SBC at half the
  bitrate
- **Multi-stream audio**: Independent streams to left/right earbuds
- **Broadcast audio**: Auracast -- one source, many listeners
- **Isochronous channels**: Guaranteed timing for audio delivery

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/le_audio/LeAudioService.java`

LE Audio uses Connected Isochronous Streams (CIS) for point-to-point audio and
Broadcast Isochronous Streams (BIS) for one-to-many broadcast. Android 17 QPR2
adds the Rust LE Audio Broadcast Sink (`BluetoothLeBroadcastSink`), software
offload LC3 decoding, and warm CIG/CIS reconfiguration via IPU (`core_ipu_support`).
Section 37.8 covers the Broadcast Sink and offload LC3 decoder.

The native audio interfaces for LE Audio:

Source: `packages/modules/Bluetooth/system/audio_hal_interface/`

```
le_audio_software.h          -- LE Audio software encoding interface
le_audio_software.cc         -- Implementation
le_audio_software_aidl.h     -- AIDL-based implementation
le_audio_software_aidl.cc    -- Implementation
```

### 37.7.9 HFP Audio

HFP audio uses SCO (Synchronous Connection-Oriented) links for voice calls.
The HFP client interface manages the audio connection:

Source: `packages/modules/Bluetooth/system/audio_hal_interface/hfp_client_interface.h`

HFP audio supports:

- **CVSD**: Narrowband codec (8 kHz, mandatory)
- **mSBC**: Wideband codec (16 kHz, optional but widely supported)
- **LC3**: Super wideband codec (32 kHz, new in Bluetooth 5.3)

#### SCO vs. ISO for Voice

Classic HFP uses SCO links for bidirectional voice audio. SCO provides:

- Fixed 64 kbps bandwidth
- Guaranteed periodic time slots
- Low latency (~10 ms)

LE Audio uses ISO (Isochronous) channels instead, which provide:

- Variable bandwidth
- Better error resilience
- Support for multiple streams
- Broadcast capability

In Android 17 the audio framework, not the Bluetooth stack, decides when the
HFP SCO link comes up. The HFP profile (`HeadsetService` and `HeadsetStateMachine`)
consults `HeadsetSystemInterface.isScoManagedByAudioEnabled()`. When it is
set, the profile defers SCO audio start to the audio framework's
communication-device routing. The profile does not drive the start itself. The framework side of that handoff -- the deprecated
`startBluetoothSco()` path, `setCommunicationDevice()`, and the audio HAL
`IBluetooth.setScoConfig()` call -- is covered in Chapter 15, Section 15.12.

On the sink side, Android 17 QPR2 adds `CallAudioServer` and `CcpClientService`.
`CallAudioServer` provides the arbitration scaffold for HFP Hands-Free and LE
Audio CCP/TMAP call sources. However, `CcpClientService` does not yet register a
`CallSource` with it (see Section 37.8.3).

### 37.7.10 Audio Latency and Quality

Bluetooth audio involves inherent latency from encoding, buffering, and
wireless transmission. AOSP provides mechanisms to minimize this:

Source: `packages/modules/Bluetooth/system/audio_hal_interface/a2dp_encoding.h`

```cpp
// Set low latency buffer mode allowed or disallowed
void set_audio_low_latency_mode_allowed(bool allowed);
```

Typical latency ranges:

| Transport | Codec | Typical Latency |
|-----------|-------|----------------|
| A2DP | SBC | 150-250 ms |
| A2DP | aptX Low Latency | 40-80 ms |
| A2DP | AAC | 100-200 ms |
| LE Audio | LC3 | 20-40 ms |
| HFP | mSBC | 30-50 ms |

The Dynamic Audio Buffer feature (DAB) allows runtime adjustment of buffer
sizes:

Source: `packages/modules/Bluetooth/system/gd/hci/controller_impl.h`

```cpp
virtual uint32_t GetDabSupportedCodecs() const override;
virtual const std::array<DynamicAudioBufferCodecCapability, 32>&
    GetDabCodecCapabilities() const override;
virtual void SetDabAudioBufferTime(uint16_t buffer_time_ms) override;
```

### 37.7.11 Codec Extensibility

AOSP supports hardware-defined codec extensions through the Audio HAL provider:

Source: `packages/modules/Bluetooth/system/audio_hal_interface/aidl/provider_info.h`

This allows SoC vendors to add proprietary codecs without modifying the
Bluetooth stack. The provider reports its supported codecs. During codec
negotiation, the stack queries the provider to find out if a hardware-
accelerated codec is available for the connected device.

---

## 37.8 Broadcast Sink, Software Offload LC3, and CCP Coexistence

Android 17 QPR2 adds three audio subsystems in `packages/modules/Bluetooth`.
They are a Rust LE Audio Broadcast Sink, a software offload LC3 decoder, and a
unified calling server for HFP and LE Audio CCP coexistence.

### 37.8.1 Rust LE Audio Broadcast Sink

`BluetoothLeBroadcastSink` (`framework/java/android/bluetooth/BluetoothLeBroadcastSink.java:75-77`,
profile `BluetoothProfile.LE_AUDIO_BROADCAST_SINK = 37`) exposes the Broadcast Sink
role as a `@SystemApi` profile. It is gated by `leaudio_broadcast_sink_feature`
(`flags/leaudio.aconfig:229`). Applications use it to scan for broadcast
sources, sync to Periodic Advertisements (PA), and join Broadcast Isochronous
Groups (BIG).

In the Bluetooth APK, `BroadcastSinkService`
(`android/app/src/com/android/bluetooth/broadcastsink/BroadcastSinkService.kt:81-86`)
coordinates `ScanController`, `AudioManager`, and `LeAudioBroadcastSinkNativeInterface`.
Native JNI dispatch calls into the Rust broadcast sink module:

Source: `packages/modules/Bluetooth/system/rust/src/le_audio/broadcast_sink.rs`

- **`Worker` (`broadcast_sink/worker.rs:119`)**: Receives JNI commands over an
  `mpsc` channel and drives per-broadcast state machines.
- **`StateMachine` (`broadcast_sink/state_machine.rs:215`)**: Orchestrates PA
  synchronization (`periodic_advertising_sync`), BAP BASE/metadata parsing, and
  BIG synchronization (`iso_manager`).
- **`SinkAudioHalClientImpl` (`audio_hal_client/sink.rs`)**: Streams decoded
  or offloaded broadcast audio toward the Audio HAL client layer.

### 37.8.2 Software Offload LC3 Peripheral Decoder

The software offload library (`packages/modules/Bluetooth/offload/`) adds an
LC3 decoder alongside its existing encoder for peripheral RX ISO streams:

Source: `packages/modules/Bluetooth/offload/leaudio/audio/lc3.rs`

`Lc3Decoder` (`lc3.rs:153-214`) wraps `liblc3` decoder instances behind the
`Decode` trait and outputs interleaved `f32` PCM samples. In
`offload/leaudio/audio/client.rs:181-226`, `DataDirection::OUTPUT` stream start
and stop requests are gated by
`com.android.bluetooth.swoffload.swoffload_peripheral_decoding_feature`
(`offload/flags/offload.aconfig:5-9`).

#### Bidirectional Audio HAL software offload

In `hardware/interfaces/bluetooth/audio/`, `leaudio_bidirectional_sw_offload`
(`hardware/interfaces/bluetooth/audio/flags/btaudiohal.aconfig:26`, `cp4a`
`ENABLED`/`READ_ONLY`) enables bidirectional Opus Hi-Res and LC3 software
offload in the AIDL session helpers:

- **Bidirectional stream setup**: `resolveOffloadAudioConfiguration()`
  (`hardware/interfaces/bluetooth/audio/utils/aidl_session/BluetoothAudioSession.cpp:374`)
  supports both LC3 (`kPropertyLc3SwOffload`) and Opus Hi-Res, instantiating TX
  (`sw_offload_tx_streams_`) or RX (`sw_offload_rx_streams_`) software offload
  streams by session direction.
- **RX readiness, PCM read, and teardown**: `IsSessionReady()`
  (`BluetoothAudioSession.cpp:779-784`) gates LE Audio decoding datapaths on
  `LeAudioSwOffloadInstance::is_using_rx_swoffload_`. `InReadPcmData()`
  (`BluetoothAudioSession.cpp:1104-1121`) reads decoded PCM frames from
  `sw_offload_rx_streams_`, and `LeAudioSwOffloadInstance::releaseSwOffload()`
  (`BluetoothAudioSession.cpp:1459-1467`) releases the RX stream on close.
- **LC3 datapath selection**: `PopulateDatapath()`
  (`hardware/interfaces/bluetooth/audio/utils/aidl_session/BluetoothLeAudioAseConfigurationSettingProvider.cpp:718-725`)
  selects `kIsoDataPathHciLinkFeedback` for `CodecLocation::ADSP` LC3 streams
  when `leaudio_bidirectional_sw_offload` and `kPropertyLc3SwOffload` are active.

### 37.8.3 CCP Client and CallAudioServer HFP/CCP Coexistence

`CcpClientService` (`android/app/src/com/android/bluetooth/ccp/CcpClientService.kt:31-44`,
profile `@Hide BluetoothProfile.CCP_CLIENT = 38`) implements the Call Control
Profile client for Telephone Bearer Service (TBS/GTBS) bearers. `CcpClientService.isEnabled()`
(`CcpClientService.kt:222-225`) requires both `leaudio_ccp_integration`
(`flags/leaudio.aconfig:519`) and system property
`bluetooth.profile.tmap.call_terminal.enabled` (default `false`). The service is
backed by `CcpClientStateMachine` and native `system/bta/ccp/ccp_client.cc`.

To arbitrate between Classic HFP Hands-Free and LE Audio CCP/TMAP call sources
on dual-mode devices, Android 17 QPR2 introduces `CallAudioServer`:

Source: `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/call_audio/sink/CallAudioServer.kt`

`CallAudioServer` (`CallAudioServer.kt:44-65`, gated by `call_audio_server` in
`flags/call_audio.aconfig:5`) runs a coroutine-serialized `CallSource` registry
that owns `BluetoothCallingConnectionService`
(`BluetoothCallingConnectionService.java:55-64`). Each remote device maps to a
`CallAudioDevice` (`CallAudioDevice.kt:175-179`), which tracks `CCP_CLIENT` and
`HFP_HF` sources and prefers `CCP_CLIENT` over `HFP_HF` when updating Telecom.
In Android 17 QPR2, only `HeadsetClientStateMachine`
(`HeadsetClientStateMachine.java:883, 2856-2859`) registers an `HFP_HF`
`CallSource`. `CcpClientService` and `CcpClientStateMachine` do not yet
instantiate or register a `CCP_CLIENT` `CallSource`, so only the arbitration
scaffold exists.

#### CallAudioServer HFP and CCP arbitration flow

```mermaid
flowchart LR
    HFP["HeadsetClientStateMachine<br/>(CallSource.Protocol.HFP_HF)"] -->|"registerCallSource()"| CAS["CallAudioServer<br/>(call_audio_server)"]
    CCP["CcpClientService / TBS<br/>(CcpClientStateMachine)"] -.->|"CCP_CLIENT CallSource<br/>not yet wired"| CAS
    CAS --> CAD["CallAudioDevice<br/>(Prefer CCP_CLIENT over HFP_HF)"]
    CAD --> BCCS["BluetoothCallingConnectionService<br/>(Telecom ConnectionService)"]
```

---

## 37.9 Try It

This section provides practical exercises for exploring the Bluetooth stack.

### 37.9.1 Inspecting Bluetooth State via ADB

Check the current Bluetooth adapter state:

```bash
# Check if Bluetooth is enabled
adb shell settings get global bluetooth_on

# Get the Bluetooth adapter address
adb shell settings get secure bluetooth_address

# Dump Bluetooth service state
adb shell dumpsys bluetooth_manager

# Dump detailed adapter service information
adb shell dumpsys bluetooth_manager AdapterService
```

### 37.9.2 Capturing HCI Logs

Enable full HCI snoop logging for analysis:

```bash
# Enable HCI snoop log via developer options
adb shell setprop persist.bluetooth.btsnooplogmode full

# Restart Bluetooth to apply
adb shell cmd bluetooth_manager disable
adb shell cmd bluetooth_manager enable

# Pull the snoop log
adb pull /data/misc/bluetooth/logs/btsnoop_hci.log

# Open in Wireshark
wireshark btsnoop_hci.log
```

### 37.9.3 Listing Bonded Devices

Use the `bt_config.conf` file to inspect stored bonding information:

```bash
# View the Bluetooth config file (requires root)
adb root
adb shell cat /data/misc/bluedroid/bt_config.conf
```

The config file uses INI format with per-device sections:

```ini
[Adapter]
Address = AA:BB:CC:DD:EE:FF
DiscoveryTimeout = 120

[11:22:33:44:55:66]
Name = MyHeadphones
DevClass = 240404
DevType = 1
AddrType = 0
LinkKey = 0123456789abcdef0123456789abcdef
LinkKeyType = 4
```

### 37.9.4 Exploring Profile Connections

Query active Bluetooth profile connections:

```bash
# List connected A2DP devices
adb shell dumpsys bluetooth_manager A2dpService

# List connected HFP devices
adb shell dumpsys bluetooth_manager HeadsetService

# List GATT connections
adb shell dumpsys bluetooth_manager GattService
```

### 37.9.5 BLE Scanning from the Command Line

AOSP does not ship the BlueZ command-line tools (`btmgmt`, `bluetoothctl`);
inspect BLE scanning through `cmd bluetooth_manager` and logcat instead:

```bash
# Start a scan from an app (e.g. via BluetoothLeScanner), then
# observe logcat for scan activity:
adb logcat -s BtGatt.ScanManager
```

### 37.9.6 Monitoring Bluetooth Events

Watch Bluetooth state changes and profile events in real time:

```bash
# Filter logcat for Bluetooth events
adb logcat -s BluetoothAdapter BluetoothManagerService \
    BluetoothService AdapterService bt_btif_core

# Monitor SMP pairing
adb logcat -s smp bt_btif_dm

# Monitor A2DP codec selection
adb logcat -s bluetooth-a2dp bt_btif_av

# Monitor GATT operations
adb logcat -s BtGatt
```

### 37.9.7 Building and Testing Bluetooth Changes

Build just the Bluetooth module:

```bash
# Build the Bluetooth APEX
m com.android.bt

# Build only the native stack
m libbt-stack

# Build and run Bluetooth unit tests
atest --host bluetooth_test_gd_unit
atest BluetoothInstrumentationTests
```

### 37.9.8 Using the Bluetooth Shell Command

The Bluetooth service exposes a shell interface for testing:

```bash
# Access the Bluetooth shell
adb shell cmd bluetooth_manager

# Example commands:
adb shell cmd bluetooth_manager enable
adb shell cmd bluetooth_manager disable
adb shell cmd bluetooth_manager wait-for-state:STATE_ON
```

### 37.9.9 Analyzing A2DP Codec Configuration

Inspect the current A2DP codec configuration:

```bash
# Dump A2DP codec status
adb shell dumpsys bluetooth_manager A2dpService | grep -i codec

# Check codec offload support
adb shell getprop persist.bluetooth.a2dp_offload.disabled
adb shell getprop ro.bluetooth.a2dp_offload.supported
```

### 37.9.10 Writing a Simple BLE Scanner

A minimal BLE scanning application:

```java
public class BleScanActivity extends Activity {
    private BluetoothLeScanner scanner;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        BluetoothManager btManager =
            (BluetoothManager) getSystemService(Context.BLUETOOTH_SERVICE);
        BluetoothAdapter adapter = btManager.getAdapter();
        scanner = adapter.getBluetoothLeScanner();

        ScanSettings settings = new ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build();

        // Filter for a specific service UUID
        ScanFilter filter = new ScanFilter.Builder()
            .setServiceUuid(ParcelUuid.fromString(
                "0000180d-0000-1000-8000-00805f9b34fb")) // Heart Rate
            .build();

        scanner.startScan(
            List.of(filter), settings, new ScanCallback() {
                @Override
                public void onScanResult(int callbackType, ScanResult result) {
                    BluetoothDevice device = result.getDevice();
                    int rssi = result.getRssi();
                    Log.d("BLE", "Found: " + device + " RSSI: " + rssi);
                }
            });
    }
}
```

### 37.9.11 Writing a GATT Server

A minimal GATT server that exposes a custom service:

```java
public class GattServerActivity extends Activity {
    private BluetoothGattServer gattServer;

    // Custom service and characteristic UUIDs
    private static final UUID SERVICE_UUID =
        UUID.fromString("12345678-1234-1234-1234-123456789abc");
    private static final UUID CHAR_UUID =
        UUID.fromString("12345678-1234-1234-1234-123456789abd");

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        BluetoothManager btManager =
            (BluetoothManager) getSystemService(Context.BLUETOOTH_SERVICE);

        gattServer = btManager.openGattServer(this,
            new BluetoothGattServerCallback() {
                @Override
                public void onConnectionStateChange(
                        BluetoothDevice device, int status, int newState) {
                    Log.d("GATT", "Connection state: " + newState);
                }

                @Override
                public void onCharacteristicReadRequest(
                        BluetoothDevice device, int requestId, int offset,
                        BluetoothGattCharacteristic characteristic) {
                    gattServer.sendResponse(device, requestId,
                        BluetoothGatt.GATT_SUCCESS, 0,
                        "Hello BLE".getBytes());
                }
            });

        // Create service
        BluetoothGattService service = new BluetoothGattService(
            SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY);

        // Create characteristic
        BluetoothGattCharacteristic characteristic =
            new BluetoothGattCharacteristic(CHAR_UUID,
                BluetoothGattCharacteristic.PROPERTY_READ,
                BluetoothGattCharacteristic.PERMISSION_READ);
        service.addCharacteristic(characteristic);

        gattServer.addService(service);
    }
}
```

### 37.9.12 Experimenting with Pandora and Headless PTS (libpts)

AOSP includes the Pandora Bluetooth testing framework (`packages/modules/Bluetooth/tests/pandora/`,
shared protos in `external/pandora/`). Pandora provides a gRPC interface for
automated conformance testing.

Android 17 QPR2 adds `tools/libpts` (`tools/libpts/README.md`) to run Bluetooth
SIG PTS in headless Wine without Xvfb. `libpts` binds Wine COM ports to
Rootcanal sockets (`libpts/hci.py`) and talks TCP JSON IPC to a 32-bit Windows
server (`server/main.cc`). Tradefed runs these Mobly suites through
`PtsBotMoblyTest`
(`tools/tradefederation/core/test_framework/com/android/tradefed/testtype/pandora/PtsBotMoblyTest.java:38`).

### 37.9.13 Tracing the Full Stack

To trace a Bluetooth operation from Java to HCI, enable logging at each layer:

```bash
# Framework layer
adb shell setprop log.tag.BluetoothAdapter VERBOSE

# Service layer
adb shell setprop log.tag.BluetoothManagerService VERBOSE
adb shell setprop log.tag.AdapterService VERBOSE

# Profile layer
adb shell setprop log.tag.A2dpService VERBOSE
adb shell setprop log.tag.HeadsetService VERBOSE

# Native layer
adb shell setprop persist.bluetooth.btsnooplogmode full

# Collect all logs
adb logcat -b all > bluetooth_trace.log
```

### 37.9.14 Understanding the Bluetooth Config File

Inspect and understand the persistent Bluetooth configuration:

```bash
# Location of the config file
adb root
adb shell ls -la /data/misc/bluedroid/bt_config.conf

# Count the number of bonded devices
adb shell grep -c '^\[' /data/misc/bluedroid/bt_config.conf

# List bonded device addresses
adb shell grep '^\[.*:.*:.*\]' /data/misc/bluedroid/bt_config.conf
```

### 37.9.15 Debugging Pairing Issues

When Bluetooth pairing fails, use these debugging techniques:

```bash
# Watch SMP events in real-time
adb logcat -s smp bt_btif_dm bt_smp | grep -E "SMP_STATE|smp_sm_event|pairing"

# Check the HCI snoop log for pairing packets:
# 1. Enable full snoop logging
adb shell setprop persist.bluetooth.btsnooplogmode full
# 2. Reproduce the pairing
# 3. Pull and analyze the log
adb pull /data/misc/bluetooth/logs/btsnoop_hci.log
# 4. Open in Wireshark, filter: "btsmp"
```

Common pairing failure reasons:

- **Timeout** (30 seconds): One device did not respond in time
- **Authentication failure**: Passkey mismatch or user rejection
- **Encryption failure**: Key generation or exchange error
- **Repeated attempts**: Too many failed attempts, device is temporarily blocked

### 37.9.16 Monitoring LE Audio

LE Audio introduces new concepts that can be debugged with specific filters:

```bash
# Monitor LE Audio service
adb logcat -s LeAudioService LeAudioStateMachine

# Monitor broadcast audio and broadcast sink (Android 17 QPR2)
adb logcat -s LeAudioBroadcast BassClientService BroadcastSinkService

# Monitor volume control
adb logcat -s VolumeControlService

# Monitor coordinated sets
adb logcat -s CsipSetCoordinatorService

# Monitor the LE Audio Peripheral (acceptor) role (Android 17)
adb logcat -s LeAudioPeripheralService PeripheralPolicyManager

# Monitor CCP Client and CallAudioServer coexistence (Android 17 QPR2)
adb logcat -s CcpClientService CallAudioServer

# Monitor Channel Sounding / distance measurement (Android 17)
adb logcat -s DistanceMeasurementManager DistanceMeasurementNativeCallback
```

### 37.9.17 Bluetooth System Properties

Key system properties that control Bluetooth behavior:

```bash
# Check all Bluetooth-related properties
adb shell getprop | grep -i bluetooth

# Important properties:
adb shell getprop persist.bluetooth.btsnooplogmode     # Snoop log mode
adb shell getprop persist.bluetooth.a2dp_offload.disabled  # A2DP offload
adb shell getprop ro.bluetooth.a2dp_offload.supported  # Offload support
adb shell getprop bluetooth.profile.a2dp.source.enabled # A2DP source
adb shell getprop bluetooth.profile.hfp.ag.enabled     # HFP AG
adb shell getprop bluetooth.profile.gatt.enabled       # GATT
```

### 37.9.18 Custom Profile Development

To implement a custom Bluetooth profile in an application:

1. **For classic Bluetooth**: Use RFCOMM server sockets:

```java
BluetoothAdapter adapter = BluetoothAdapter.getDefaultAdapter();
UUID MY_UUID = UUID.fromString("fa87c0d0-afac-11de-8a39-0800200c9a66");
BluetoothServerSocket serverSocket =
    adapter.listenUsingRfcommWithServiceRecord("MyService", MY_UUID);

// Accept connections in a background thread
BluetoothSocket socket = serverSocket.accept();
InputStream in = socket.getInputStream();
OutputStream out = socket.getOutputStream();
// ... handle data
```

2. **For BLE**: Use GATT server/client (see Sections 37.9.10 and 37.9.11)

3. **For L2CAP CoC** (Connection-oriented Channels):

```java
// Server side
BluetoothServerSocket l2capServer =
    adapter.listenUsingL2capChannel();
int psm = l2capServer.getPsm(); // Dynamic PSM assigned

// Client side
BluetoothSocket l2capClient =
    device.createL2capChannel(psm);
l2capClient.connect();
```

### 37.9.19 Rootcanal: The Virtual Bluetooth Controller

AOSP includes Rootcanal, a virtual Bluetooth controller for testing on
emulators. Rootcanal simulates a Bluetooth controller without requiring real
hardware, allowing developers to test Bluetooth functionality on the Android
Emulator.

The GD HAL has a specific Rootcanal backend:

Source: `packages/modules/Bluetooth/system/gd/hal/hci_hal_impl_host_rootcanal.cc`

```bash
# Run the host unit tests (the host build links the Rootcanal HAL backend)
atest --host bluetooth_test_gd_unit
```

---

## Summary

Android's Bluetooth subsystem is a multi-layered, multi-language stack. It
spans from the framework SDK (`BluetoothManager`, `BluetoothAdapter`) through
the system service (`BluetoothManagerService`, `AdapterService`, `ProfileManager`),
down through the native Gabeldorsche/Fluoride C++/Rust stack. At the bottom is
the AIDL HAL that interfaces with the Bluetooth controller firmware.

Key architectural highlights:

- **Updatable APEX module**: The entire Bluetooth stack ships as `com.android.bt`,
  updatable via Google Play system updates independently of full OTA updates.
- **Gabeldorsche migration**: The native stack is progressively modernizing from
  the legacy Fluoride (Broadcom-derived) architecture to the modular
  Gabeldorsche design. Storage moved to `system/storage/`, while
  `ProfileManager.kt` and `LeConnectionManager.kt` modularize the service layer.
- **Rust integration**: Memory-safe components coexist with C++ through `cxx`
  FFI bridges. Alongside `private_gatt`, `bluetooth_rs` houses `core`, `stack`,
  ISO/PA sync, and Android 17 QPR2's Broadcast Sink (`broadcast_sink.rs`). The
  `offload` crate adds `Lc3Decoder`, and `libbluetooth_hal_rust` adds an async
  Rust HAL behind `bluetooth_hal_rust`.
- **AIDL HAL**: The Bluetooth HAL operates at the HCI level. It provides a clean
  vendor abstraction with six methods (`initialize`, `close`, plus four
  send methods for HCI command, ACL, SCO, and ISO packets).
- **Rich profile support**: Over 25 Bluetooth profiles are implemented, from
  classic A2DP/HFP to modern LE Audio with BAP, CSIP, VCP, MCP, and TBS. Android
  17 added the LE Audio Peripheral role, and QPR2 adds `BluetoothLeBroadcastSink`,
  `CcpClientService`, `CallAudioServer` HFP/CCP coexistence, IPU, HDT, and
  `OtpClient`.
- **Ranging**: Channel Sounding adds `libbluetooth_ranging_algorithm` (MUSIC and
  ZP-IFFT) and optional TAK encryption (`startTakSession()` / `TakClient`,
  disabled by default via `ble_cs_tak_enabled=false`).
- **Hardware and software offload**: Audio encoding can be offloaded to the
  SoC's DSP via FMQ, or decoded in software via `offload/leaudio/audio/lc3.rs`
  and `BluetoothAudioSession.cpp` (`leaudio_bidirectional_sw_offload`).
- **Multi-transport and sink unification**: `bluetooth_hal_multi_transport`
  routes HCI packets across multiple `TransportFactory` instances,
  `MediaAudioServer` unifies Bluetooth media sink sessions, and
  `ProfilePolicyManager` modularizes profile connection policy setup.
- **Comprehensive security and testing**: SMP pairs with a 17-state state
  machine, CTKD, RPA privacy, and transport-scoped bonds (`manage_bonds_by_transport`).
  `tools/libpts` automates Bluetooth SIG PTS runs in headless Wine.

The Bluetooth codebase demonstrates many AOSP patterns. These include binder
IPC between framework and service and JNI bridging to native code. They also
include state machines for protocol management (A2DP has 4 states; HFP has 7;
SMP has 17). The last pattern is HAL abstraction for hardware portability. Understanding this
stack provides insight into how Android manages complex, real-time wireless protocols within its security and permission
framework.

### Key Source Paths

| Component | Path |
|-----------|------|
| Framework API | `packages/modules/Bluetooth/framework/java/android/bluetooth/` |
| BLE API | `packages/modules/Bluetooth/framework/java/android/bluetooth/le/` |
| System Service | `packages/modules/Bluetooth/service/src/` |
| Bluetooth APK | `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/` |
| AdapterService & ProfileManager | `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/btservice/` |
| Profile Services | `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/{a2dp,hfp,gatt,...}/` |
| vCard Serialization (PBAP/MAP) | `frameworks/opt/vcard/java/com/android/vcard/` |
| Broadcast Sink, Auracast & Media/Call Audio | `packages/modules/Bluetooth/android/app/src/com/android/bluetooth/{broadcastsink,auracast,media_audio,ccp,call_audio}/` |
| Gabeldorsche (GD) | `packages/modules/Bluetooth/system/gd/` |
| GD HAL | `packages/modules/Bluetooth/system/gd/hal/` |
| GD HCI | `packages/modules/Bluetooth/system/gd/hci/` |
| Storage Module | `packages/modules/Bluetooth/system/storage/` |
| BTIF (JNI Bridge) | `packages/modules/Bluetooth/system/btif/` |
| BTA (App Layer) | `packages/modules/Bluetooth/system/bta/` |
| Stack Core | `packages/modules/Bluetooth/system/stack/` |
| L2CAP | `packages/modules/Bluetooth/system/stack/l2cap/` |
| SMP | `packages/modules/Bluetooth/system/stack/smp/` |
| GATT | `packages/modules/Bluetooth/system/stack/gatt/` |
| A2DP Codecs | `packages/modules/Bluetooth/system/stack/a2dp/` |
| Rust GATT server | `packages/modules/Bluetooth/system/rust/private_gatt/` |
| Rust Core / Stack / LE Audio | `packages/modules/Bluetooth/system/rust/src/` |
| Software Offload (LC3) | `packages/modules/Bluetooth/offload/leaudio/audio/lc3.rs` |
| LE Audio Peripheral (native) | `packages/modules/Bluetooth/system/bta/le_audio/server/` |
| Distance Measurement (CS) | `packages/modules/Bluetooth/system/gd/hci/distance_measurement_manager.h` |
| CS Algorithm Library | `hardware/interfaces/bluetooth/ranging/aidl/algorithm/` |
| Rust Bluetooth HAL | `hardware/interfaces/bluetooth/bluetooth_hal/rust/` |
| Multi-Transport Bluetooth HAL | `hardware/interfaces/bluetooth/bluetooth_hal/hci_router_async.cc` |
| Audio HAL Interface | `packages/modules/Bluetooth/system/audio_hal_interface/` |
| Bluetooth AIDL HAL | `hardware/interfaces/bluetooth/aidl/` |
| Bluetooth Audio HAL | `hardware/interfaces/bluetooth/audio/aidl/` |
| APEX Configuration | `packages/modules/Bluetooth/apex/` |
| Floss (Linux) | `packages/modules/Bluetooth/floss/` |
| Pandora & Headless PTS Testing | `packages/modules/Bluetooth/tests/pandora/`, `tools/libpts/` |

### Further Reading

The Bluetooth specification itself is freely available from the Bluetooth SIG
at https://www.bluetooth.com/specifications/specs/. Key specification documents
relevant to AOSP:

- **Core Specification 6.0**: The foundational Bluetooth specification
  defining the radio, baseband, L2CAP, SDP, GAP, and GATT protocols. It also
  defines the Channel Sounding feature that AOSP's distance-measurement API
  builds on.
- **A2DP 1.4**: Advanced Audio Distribution Profile specification, defining
  audio streaming procedures and SBC codec requirements.
- **HFP 1.9**: Hands-Free Profile specification with LC3 super wideband
  audio support.
- **AVRCP 1.6.2**: Audio/Video Remote Control Profile with browsing and
  cover art support.
- **LE Audio (BAP, CSIP, VCP, etc.)**: The family of specifications for
  next-generation Bluetooth audio over LE transport.

Within AOSP, the Bluetooth team maintains documentation in:

- `packages/modules/Bluetooth/system/doc/` -- Native stack design documents
- `packages/modules/Bluetooth/system/gd/docs/` -- Gabeldorsche design docs
- `packages/modules/Bluetooth/system/gd/README.md` -- GD overview
