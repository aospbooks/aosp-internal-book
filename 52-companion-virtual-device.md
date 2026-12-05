# Chapter 52: CompanionDeviceManager and Virtual Devices

Android's CompanionDeviceManager (CDM) and VirtualDeviceManager (VDM) form a
layered infrastructure. It lets phones pair with external hardware --
smartwatches, tablets, automotive head-units, PCs, even AR glasses -- and present
them as first-class computing surfaces. CDM manages the lifecycle of device
associations, presence detection, secure transport channels, and cross-device
data synchronization. VDM is built on top of CDM associations. It lets a remote
companion device host virtual displays, virtual input devices, virtual sensors,
virtual cameras, and virtual audio pipelines. In effect, it projects an entire
Android experience onto external hardware.

This chapter walks through the full server-side implementation of both systems.
It starts at the initial BLE/Bluetooth discovery handshake. It ends at a running
virtual display with injected touch events and re-routed audio streams.

All source paths are relative to the AOSP source tree root.

---

## 52.1 CompanionDeviceManager Architecture

### 52.1.1 Service Overview

The server-side entry point is `CompanionDeviceManagerService`, located at:

```
frameworks/base/services/companion/java/com/android/server/companion/
    CompanionDeviceManagerService.java
```

This file serves as the orchestrator. It does not
implement all functionality itself. Instead it delegates to a set of specialized
processors and managers. Each one lives in its own sub-package:

| Sub-package        | Key Class                          | Responsibility                                |
|--------------------|------------------------------------|-----------------------------------------------|
| `association/`     | `AssociationRequestsProcessor`     | Handle incoming association requests          |
| `association/`     | `AssociationStore`                 | CRUD for association records                  |
| `association/`     | `DisassociationProcessor`          | Disassociation and role cleanup               |
| `devicepresence/`  | `DevicePresenceProcessor`          | BLE/BT presence monitoring                    |
| `transport/`       | `CompanionTransportManager`        | Attach/detach data transports                 |
| `securechannel/`   | `SecureChannel`                    | UKEY2-based encrypted channel                 |
| `datatransfer/`    | `SystemDataTransferProcessor`      | Permission sync across devices                |
| `datatransfer/contextsync/` | `CrossDeviceSyncController` | Call metadata sync                       |
| `datatransfer/continuity/`  | `TaskContinuityManagerService` | Task handoff between devices            |
| `datasync/`        | `DataSyncProcessor`                | Generic metadata synchronization              |
| `actionrequest/`   | `ActionRequestProcessor`           | App-driven action requests                    |
| `devicetrust/`     | `TrustPairingInitiatorProcessor`, `TrustResumptionProcessor` | Trust pairing, BLE OOB, and resumption (Android 17 QPR2) |
| `powerexemption/`  | `CompanionExemptionProcessor`      | Power and auto-revoke exemptions (Android 17) |
| `datatransfer/crossdevicesync/` | `CrossDeviceSyncServiceImpl` | Cross-device settings sync (Android 17 QPR2) |
| `virtual/`         | `VirtualDeviceManagerService`      | Virtual device creation & management          |

The `devicetrust/` and `powerexemption/` packages arrived in
Android 17 and are covered in section 52.7. In Android 17 QPR2, `devicetrust/`
replaces the commented-out legacy `TrustedDeviceProcessor` with trust pairing
and session resumption processors. The `actionrequest/` package
already shipped in Android 16 and gained more result constants in 17.
`CompanionDeviceManagerService` also holds a top-level `BackupRestoreProcessor`
that backs up and restores associations across device migration. In QPR2, it
wires `CrossDeviceSyncService` (behind `Flags.startCdmSyncService()`) and
`CompanionMessageProcessor` (behind `Flags.messageReceiver()`).

The class diagram below shows how `CompanionDeviceManagerService` coordinates
its delegates:

#### CompanionDeviceManagerService Architecture and Delegates

```mermaid
classDiagram
    class CompanionDeviceManagerService {
        -AssociationStore mAssociationStore
        -AssociationRequestsProcessor mAssociationRequestsProcessor
        -DisassociationProcessor mDisassociationProcessor
        -DevicePresenceProcessor mDevicePresenceProcessor
        -CompanionTransportManager mTransportManager
        -SystemDataTransferProcessor mSystemDataTransferProcessor
        -DataSyncProcessor mDataSyncProcessor
        -ActionRequestProcessor mActionRequestProcessor
        -TrustPairingInitiatorProcessor mTrustPairingInitiatorProcessor
        -TrustPairingResponderProcessor mTrustPairingResponderProcessor
        -TrustResumptionProcessor mTrustResumptionProcessor
        -CrossDeviceSyncService mCrossDeviceSyncService
        -CompanionMessageProcessor mMessageProcessor
        -CompanionExemptionProcessor mCompanionExemptionProcessor
        -BackupRestoreProcessor mBackupRestoreProcessor
        +associate()
        +disassociate()
        +attachSystemDataTransport()
        +detachSystemDataTransport()
        +sendMessage()
        +enableSystemDataSync()
        +requestAction()
    }

    class AssociationStore {
        -Map~Integer,AssociationInfo~ mIdToAssociationMap
        -AssociationDiskStore mDiskStore
        +addAssociation()
        +updateAssociation()
        +removeAssociation()
        +getAssociations()
    }

    class CompanionTransportManager {
        -SparseArray~Transport~ mTransports
        +attachSystemDataTransport()
        +detachSystemDataTransport()
        +sendMessage()
    }

    class DevicePresenceProcessor {
        +onBleCompanionDeviceFound()
        +onBluetoothCompanionDeviceConnected()
        +processSelfManagedDevicePresenceEvent()
    }

    CompanionDeviceManagerService --> AssociationStore
    CompanionDeviceManagerService --> CompanionTransportManager
    CompanionDeviceManagerService --> DevicePresenceProcessor
    CompanionDeviceManagerService --> AssociationRequestsProcessor
    CompanionDeviceManagerService --> DisassociationProcessor
    AssociationRequestsProcessor --> AssociationStore
    DisassociationProcessor --> AssociationStore
    DisassociationProcessor --> CompanionTransportManager
```

The processor fields are declared together in `CompanionDeviceManagerService`
(see `frameworks/base/services/companion/java/com/android/server/companion/CompanionDeviceManagerService.java`,
lines 165-194). They are wired up in the constructor (lines 195-286). Each
processor receives the shared `AssociationStore` and `CompanionTransportManager`.
So all of them observe the same association set and transport channels.

### 52.1.2 Permission Model

CDM enforces a strict permission model. The key permissions are declared as
static imports at the top of `CompanionDeviceManagerService.java`:

```java
import static android.Manifest.permission.ACCESS_COMPANION_INFO;
import static android.Manifest.permission.ACCESS_COMPANION_MESSAGE_PCC;
import static android.Manifest.permission.ASSOCIATE_COMPANION_DEVICES;
import static android.Manifest.permission.BLUETOOTH_CONNECT;
import static android.Manifest.permission.DELIVER_COMPANION_MESSAGES;
import static android.Manifest.permission.MANAGE_COMPANION_DEVICES;
import static android.Manifest.permission.REQUEST_COMPANION_SELF_MANAGED;
import static android.Manifest.permission.REQUEST_OBSERVE_COMPANION_DEVICE_PRESENCE;
import static android.Manifest.permission.USE_COMPANION_TRANSPORTS;
```

Source:
`frameworks/base/services/companion/java/com/android/server/companion/CompanionDeviceManagerService.java`, lines 20-28.

These map to distinct capabilities:

- **ASSOCIATE_COMPANION_DEVICES** -- required to create any new association.
- **REQUEST_COMPANION_SELF_MANAGED** -- required for self-managed associations
  (where the app manages transport rather than relying on MAC-address-based
  presence).

- **REQUEST_OBSERVE_COMPANION_DEVICE_PRESENCE** -- required to register for
  presence callbacks (BLE/BT notifications when the companion device appears
  or disappears).

- **USE_COMPANION_TRANSPORTS** -- required to attach a system data transport
  (file descriptor) for cross-device messaging.

- **DELIVER_COMPANION_MESSAGES** -- required to send messages through CDM
  transports.

- **MANAGE_COMPANION_DEVICES** -- system-level permission for shell commands
  and administrative operations.

- **ACCESS_COMPANION_INFO** -- required to query companion information for
  other users.

- **ACCESS_COMPANION_MESSAGE_PCC** -- added in Android 17; gates access to the
  Private Compute Core message path used by trusted-device and AI-agent flows.

### 52.1.3 Boot Sequence

`CompanionDeviceManagerService` is a `SystemService` that participates in the
standard server boot lifecycle. The `CompanionTransportManager`,
`SystemDataTransferProcessor`, and the other processors are constructed in the
service constructor. During `onStart()`, the service:

1. Reads persisted association data from disk via `AssociationStore.refreshCache()`
   and drops any revoked associations.
2. Reads the UUID-observation store and publishes the binder and local services.

`onBootPhase()` then does the phase-dependent work:

1. At `PHASE_SYSTEM_SERVICES_READY`, registers the `PackageMonitor` that tracks
   package removals and changes.
2. At `PHASE_BOOT_COMPLETED`, CDM initializes `DevicePresenceProcessor` to monitor
   BLE/BT connections and schedules `InactiveAssociationsRemovalService`. In Android
   17 QPR2, the older `CrossDeviceSyncController.onBootCompleted()` call is
   commented out while context sync moves to a dedicated service. Instead, CDM
   starts `CrossDeviceSyncService` when `Flags.startCdmSyncService()` is set, and
   initializes `CompanionMessageServiceCatalog`, `CompanionMessageServiceMonitor`,
   and `CompanionMessageProcessor` when `Flags.messageReceiver()` is set
   (`CompanionDeviceManagerService.java`, lines 312-328).

The association data is stored in Device Encrypted (DE) storage. So it is
available before the user unlocks the device. This is explicit in the
`AssociationStore.refreshCache()` implementation:

```java
// The data is stored in DE directories, so we can read the data for all users now
// (which would not be possible if the data was stored to CE directories).
Map<Integer, Associations> userToAssociationsMap =
        mDiskStore.readAssociationsByUsers(userIds);
```

Source:
`frameworks/base/services/companion/java/com/android/server/companion/association/AssociationStore.java`, lines 177-180 (inside `refreshCache()` at line 164).

### 52.1.4 The Inner Binder Stub

The actual IPC endpoint is an inner class `CompanionDeviceManagerImpl` inside
`CompanionDeviceManagerService`. This class extends `ICompanionDeviceManager.Stub`
and routes each Binder call to the appropriate processor. For example, the
`associate()` call:

1. Validates the caller's identity and permissions.
2. Delegates to `AssociationRequestsProcessor.processNewAssociationRequest()`.

Similarly, `disassociate()` routes to `DisassociationProcessor.disassociate()`.

The service also publishes internal APIs via
`CompanionDeviceManagerServiceInternal`, which other system services can access
via `LocalServices`:

```
frameworks/base/services/companion/java/com/android/server/companion/
    CompanionDeviceManagerServiceInternal.java
```

### 52.1.5 Shell Command Interface

For debugging and testing, CDM exposes shell commands via:

```
frameworks/base/services/companion/java/com/android/server/companion/
    CompanionDeviceShellCommand.java
```

This enables operations like:

```bash
adb shell cmd companiondevice list 0
adb shell cmd companiondevice associate 0 com.example.app \
    --mac-address AA:BB:CC:DD:EE:FF
adb shell cmd companiondevice disassociate 0 com.example.app \
    --mac-address AA:BB:CC:DD:EE:FF
```

### 52.1.6 Reactive Message Dispatch (CompanionMessageService)

`CompanionMessageService` lets companion apps receive CDM messages reactively without holding a persistent binding (`frameworks/base/core/java/android/companion/CompanionMessageService.java`, lines 64-110). `android.companion.message_receiver` (`ENABLED`, `READ_ONLY` in `cp4a`) gates this feature.

Companion apps extend `CompanionMessageService` (annotated `@SystemApi`) and declare `BIND_COMPANION_MESSAGE_SERVICE` in their manifest. They register an intent filter for `CompanionMessageService.SERVICE_INTERFACE` (`"android.companion.CompanionMessageService"`) and a `receiving_message_type` metadata entry. When CDM binds through `ICompanionMessageService` (`ICompanionMessageService.aidl`, line 23), `CompanionMessageServiceProxy` dispatches `onMessageReceived()` on the main thread.

At `PHASE_BOOT_COMPLETED`, `CompanionDeviceManagerService` initializes the message receiver stack when `Flags.messageReceiver()` is true (`CompanionDeviceManagerService.java`, lines 322-327):

- **`CompanionMessageServiceCatalog`** indexes exported `CompanionMessageService` components per permitted message type (`MESSAGE_ONEWAY_PCC`, gated by `ACCESS_COMPANION_MESSAGE_PCC`).
- **`CompanionMessageServiceMonitor`** tracks package installations, removals, and updates to keep the catalog current.
- **`CompanionMessageProcessor`** (`CompanionMessageProcessor.java`, lines 50-215) registers `IOnMessageReceivedListener` callbacks on `CompanionTransportManager` for each permitted type.

    When a message arrives, `deliverMessage()` resolves the association user ID and binds on demand through `CompanionMessageServiceConnector`. The connector caches `(userId, ComponentName)` bindings and auto-disconnects after 5 seconds (`AUTO_DISCONNECT_TIMEOUT_MS`).

`CompanionDeviceManagerService` also evicts cached connectors in `onUserStopped()` (line 366) and `onPackageRemoveOrDataClearedInternal()` (line 393).

---

## 52.2 Device Association and Discovery

### 52.2.1 Association Data Model

Every companion device relationship is represented by an `AssociationInfo` object.
The `AssociationInfo.Builder` reveals its fields (from
`AssociationRequestsProcessor.createAssociation()`):

```java
final AssociationInfo association =
        new AssociationInfo.Builder(id, userId, packageName)
                .setDeviceMacAddress(macAddress)
                .setDisplayName(displayName)
                .setDeviceProfile(deviceProfile)
                .setAssociatedDevice(associatedDevice)
                .setSelfManaged(selfManaged)
                .setNotifyOnDeviceNearby(false)
                .setRevoked(false)
                .setPending(false)
                .setTimeApproved(timestamp)
                .setLastTimeConnected(Long.MAX_VALUE)
                .setSystemDataSyncFlags(0)
                .setTransportFlags(transportFlags)
                .setDeviceIcon(deviceIcon)
                .setDeviceId(null)
                .setAssociationToken(UUID.randomUUID())
                .setPackagesToNotify(null)
                .setMetadata(new PersistableBundle())
                .setExtraPermissions(extraPermissions)
                .setRemoteAiAgentSupported(isRemoteAiAgentSupported)
                .setPackageCertificateDigest(certDigest)
                .build();
```

Source:
`frameworks/base/services/companion/java/com/android/server/companion/association/AssociationRequestsProcessor.java`, lines 350-372.

`setExtraPermissions()` carries an optional set of permissions tied to the
association. `setAssociationToken()` and `setPackageCertificateDigest()` bind an
association token and app signing digest. `setRemoteAiAgentSupported()` came from
`AssociationRequest.isRemoteAiAgentSupported()` in Android 17. In Android 17 QPR2,
`ComputerControlCdmMonitor` instead checks `AssociationInfo.isTrusted()` and
`TRUST_TYPE_SCREEN_AUTOMATION` in `getTrustTypes()`.

Key fields:

| Field                  | Purpose                                                       |
|------------------------|---------------------------------------------------------------|
| `id`                   | Unique integer identifier, monotonically increasing           |
| `userId`               | The Android user who owns this association                    |
| `packageName`          | The companion app's package name                              |
| `deviceMacAddress`     | MAC address for hardware-based presence detection             |
| `displayName`          | Human-readable name for the companion device                  |
| `deviceProfile`        | Role-based profile (watch, glasses, app streaming, etc.)      |
| `selfManaged`          | If true, the app manages transport; no MAC-based monitoring   |
| `revoked`              | If true, the association is pending final cleanup              |
| `systemDataSyncFlags`  | Bitmask controlling what system data is synced                |
| `transportFlags`       | Flags controlling transport behavior                          |
| `deviceId`             | Optional `DeviceId` with custom ID and MAC                    |
| `associationToken`     | Android 17 QPR2: unique `UUID` token identifying this association |
| `packageCertificateDigest` | Android 17 QPR2: SHA-256 signing certificate digest of the companion app |
| `trusted`              | Android 17 QPR2: whether trust pairing completed (`isTrusted()`) |
| `trustTypes`           | Android 17 QPR2: enabled `@TrustType` values for this association |
| `requestedTrustTypes`  | Android 17 QPR2: trust types requested during trust pairing   |
| `attestationLevel`     | Android 17 QPR2: remote device `@AttestationLevel`            |
| `extraPermissions`     | Android 17: extra permissions associated with the device      |
| `remoteAiAgentSupported` | Android 17: legacy remote AI agent flag (superseded in QPR2 by `isTrusted()` + `TRUST_TYPE_SCREEN_AUTOMATION`) |

### 52.2.2 Device Profiles

Device profiles determine what permissions and roles are granted to the
companion app. The profiles with required user confirmation are defined in
`AssociationRequestsProcessor`:

```java
private static final Set<String> DEVICE_PROFILES_WITH_REQUIRED_CONFIRMATION = new ArraySet<>(
        Arrays.asList(
                AssociationRequest.DEVICE_PROFILE_APP_STREAMING,
                AssociationRequest.DEVICE_PROFILE_NEARBY_DEVICE_STREAMING));
```

Source:
`frameworks/base/services/companion/java/com/android/server/companion/association/AssociationRequestsProcessor.java`, lines 144-147.

The full set of device profiles includes:

- **DEVICE_PROFILE_WATCH** -- smartwatch companion
- **DEVICE_PROFILE_GLASSES** -- AR/VR glasses
- **DEVICE_PROFILE_APP_STREAMING** -- remote display/app streaming
- **DEVICE_PROFILE_NEARBY_DEVICE_STREAMING** -- nearby device projection.
  In Android 17 QPR2, `PermissionController` adds `MANAGE_DISPLAYS` (behind
  `manageDisplaysRolePermission`) and `CAPTURE_SECURE_VIDEO_OUTPUT` (behind
  `grantSecureVideoOutputToNearbyStreaming`) to this role
  (`packages/modules/Permission/PermissionController/res/xml/roles.xml`,
  lines 1385-1402).
- **DEVICE_PROFILE_AUTOMOTIVE_PROJECTION** -- car head-unit projection
- **DEVICE_PROFILE_COMPUTER** -- desktop/laptop companion
- **DEVICE_PROFILE_WEARABLE_SENSING** -- wearable health/sensor devices
- **DEVICE_PROFILE_VIRTUAL_DEVICE** -- limited virtual-device role
  (`android.app.role.COMPANION_DEVICE_VIRTUAL_DEVICE`)
- **DEVICE_PROFILE_FITNESS_TRACKER** -- fitness band / tracker
  companion (flag `FLAG_BAND_DEVICE_PROFILE`)
- **DEVICE_PROFILE_MEDICAL** -- medical device companion (flag
  `FLAG_ENABLE_MEDICAL_PROFILE`)

The last two are flag-gated profiles present in both Android 16 and 17. They
stay behind their aconfig flags. They are not a 17 addition. Both are declared in
`frameworks/base/core/java/android/companion/AssociationRequest.java`.
Each is guarded by a `@FlaggedApi` annotation that points at an aconfig flag in
`frameworks/base/core/java/android/companion/flags.aconfig`.

`DEVICE_PROFILE_FITNESS_TRACKER` maps to the role string
`android.app.role.COMPANION_DEVICE_FITNESS_TRACKER`, and `DEVICE_PROFILE_MEDICAL`
maps to `android.app.role.COMPANION_DEVICE_MEDICAL`.

Each profile maps to an Android Role. When an association is created, the
companion app is automatically granted the corresponding role (if it does not
already hold it):

```java
addRoleHolderForAssociation(mContext, association, success -> {
    if (success) {
        Slog.i(TAG, "Added " + deviceProfile + " role to userId="
                + association.getUserId() + ", packageName="
                + association.getPackageName());
        mAssociationStore.addAssociation(association);
        sendCallbackAndFinish(association, callback, resultReceiver);
    } else {
        Slog.e(TAG, "Failed to add u" + association.getUserId()
                + "\\" + association.getPackageName()
                + " to the list of " + deviceProfile + " holders.");
        sendCallbackAndFinish(null, callback, resultReceiver);
    }
});
```

Source:
`AssociationRequestsProcessor.java`, lines 390-403.

The role-to-permission mapping for each profile lives in
`frameworks/base/services/companion/java/com/android/server/companion/utils/RolesUtils.java`.
The two Android 17 profiles are handled differently there.
`DEVICE_PROFILE_FITNESS_TRACKER` is a *role alias*. A `ROLE_ALIASES` map points
it at `DEVICE_PROFILE_WATCH`. So a fitness tracker reuses the watch role and its
permission set (notifications, phone, call logs, SMS, contacts, calendar, nearby
devices, media output). It does not define a separate role.

`DEVICE_PROFILE_MEDICAL` is its own role with a narrower set in
`PROFILE_PERMISSION_SETS`: post-notifications, nearby devices, schedule-exact-alarm,
and bypass-Do-Not-Disturb. This reflects that a medical companion needs to deliver
time-critical alerts. It does not need the broad messaging access a watch gets.

### 52.2.3 The Association Flow

The association process has two variants: the **full flow** (with UI) and
the **No-UI flow** (for self-managed associations). The `AssociationRequestsProcessor`
Javadoc explains both:

```mermaid
sequenceDiagram
    participant App as Companion App
    participant CDM as CompanionDeviceManagerService
    participant ARP as AssociationRequestsProcessor
    participant UI as CompanionAssociationActivity
    participant Store as AssociationStore

    App->>CDM: associate(AssociationRequest, callback)
    CDM->>ARP: processNewAssociationRequest()
    ARP->>ARP: enforcePermissions()

    alt Self-managed, no confirmation needed
        ARP->>Store: addAssociation()
        ARP->>App: callback.onAssociationCreated()
    else Requires user confirmation
        ARP->>App: callback.onAssociationPending(PendingIntent)
        App->>UI: Launch PendingIntent
        UI->>UI: BLE/WiFi/BT Discovery
        UI->>UI: User selects device
        UI->>ARP: ResultReceiver(APPROVED, macAddress)
        ARP->>ARP: enforcePermissions() again
        ARP->>Store: addAssociation()
        ARP->>App: callback.onAssociationCreated()
    end
```

The full flow implementation in `processNewAssociationRequest()`:

```java
public void processNewAssociationRequest(@NonNull AssociationRequest request,
        @NonNull String packageName, @UserIdInt int userId,
        @NonNull IAssociationRequestCallback callback) {
    // 1. Enforce permissions and other requirements.
    enforcePermissionForCreatingAssociation(mContext, request, packageUid);
    enforceUsesCompanionDeviceFeature(mContext, userId, packageName);

    // 2a. Check if association can be created without launching UI
    if (request.isSelfManaged() && !request.isForceConfirmation()
            && !DEVICE_PROFILES_WITH_REQUIRED_CONFIRMATION.contains(request.getDeviceProfile())
            && !willAddRoleHolder(request, packageName, userId)) {
        createAssociationAndNotifyApplication(request, packageName, userId,
                /* macAddress */ null, callback, /* resultReceiver */ null);
        return;
    }
    // ...
    // 2b. Build a PendingIntent for launching the confirmation UI
    request.setSkipPrompt(mayAssociateWithoutPrompt(packageName, userId));
    // ...
}
```

Source:
`AssociationRequestsProcessor.java`, lines 171-249. The permission helpers
`enforcePermissionForCreatingAssociation` and `enforceUsesCompanionDeviceFeature`
are static imports from `com.android.server.companion.utils.PermissionsUtils`
and `PackageUtils`. This refactor was introduced in Android 17.

### 52.2.4 Rate Limiting

The No-UI association path has built-in rate limiting to prevent abuse:

```java
private static final int ASSOCIATE_WITHOUT_PROMPT_MAX_PER_TIME_WINDOW = 5;
private static final long ASSOCIATE_WITHOUT_PROMPT_WINDOW_MS = 60 * 60 * 1000; // 60 min
```

The `mayAssociateWithoutPrompt()` method checks how many associations the
package has created within the last 60 minutes. Once the count reaches 5
(the check is `>=`), the prompt is enforced:

```java
if (++recent >= ASSOCIATE_WITHOUT_PROMPT_MAX_PER_TIME_WINDOW) {
    Slog.w(TAG, "Too many associations: " + packageName + " already "
            + "associated " + recent + " devices within the last "
            + ASSOCIATE_WITHOUT_PROMPT_WINDOW_MS + "ms");
    return false;
}
```

Source:
`AssociationRequestsProcessor.java`, lines 534-555 (the constants are declared at
lines 140-141).

### 52.2.5 AssociationStore -- Persistence and Change Notification

The `AssociationStore` is the central CRUD interface for association records.
It maintains an in-memory cache (`mIdToAssociationMap`) backed by disk storage
via `AssociationDiskStore`.

```
frameworks/base/services/companion/java/com/android/server/companion/association/
    AssociationStore.java
    AssociationDiskStore.java
    Associations.java
```

The store supports two types of change listeners:

1. **Local listeners** (`OnChangeListener`) -- used by other server-side
   components (DevicePresenceProcessor, TransportManager, etc.).

2. **Remote listeners** (`IOnAssociationsChangedListener`) -- used by apps
   via Binder.

Change types are enumerated:

```java
public static final int CHANGE_TYPE_ADDED = 0;
public static final int CHANGE_TYPE_REMOVED = 1;
public static final int CHANGE_TYPE_UPDATED_ADDRESS_CHANGED = 2;
public static final int CHANGE_TYPE_UPDATED_ADDRESS_UNCHANGED = 3;
public static final int CHANGE_TYPE_UPDATED_DATA_SYNC_TYPES = 4;
```

Source:
`AssociationStore.java`, lines 77-81. Android 17 adds
`CHANGE_TYPE_UPDATED_DATA_SYNC_TYPES`, fired when the per-association system
data sync flags change (see `DataSyncProcessor` in section 52.3.6).

The notification logic distinguishes between address-changing and non-changing
updates. Remote listeners are only notified for significant changes (add,
remove, address change) -- not for minor config tweaks:

```java
// Do NOT notify when UPDATED_ADDRESS_UNCHANGED, which means a minor tweak in
// association's configs, which "listeners" won't (and shouldn't) be able to see.
if (changeType != CHANGE_TYPE_UPDATED_ADDRESS_UNCHANGED) {
    mRemoteListeners.broadcast((listener, callbackUserId) -> { ... });
}
```

Source:
`AssociationStore.java`, lines 601-608.

Write operations are dispatched to a single-threaded executor to avoid blocking
the caller:

```java
private void writeCacheToDisk(@UserIdInt int userId) {
    mExecutor.execute(() -> {
        Associations associations = new Associations();
        synchronized (mLock) {
            associations.setMaxId(mMaxId);
            associations.setAssociations(
                    CollectionUtils.filter(mIdToAssociationMap.values().stream().toList(),
                            a -> a.getUserId() == userId));
        }
        mDiskStore.writeAssociationsForUser(userId, associations);
    });
}
```

Source:
`AssociationStore.java`, lines 325-336.

### 52.2.6 Disassociation

The `DisassociationProcessor` handles both user-initiated disassociation (via
the API) and automatic cleanup of idle self-managed associations.

```
frameworks/base/services/companion/java/com/android/server/companion/association/
    DisassociationProcessor.java
```

Disassociation reasons are tracked for debugging:

```java
public static final String REASON_REVOKED = "revoked";
public static final String REASON_SELF_IDLE = "self-idle";
public static final String REASON_SHELL = "shell";
public static final String REASON_LEGACY = "legacy";
public static final String REASON_API = "api";
public static final String REASON_PKG_DATA_CLEARED = "pkg-data-cleared";
```

Source:
`DisassociationProcessor.java`, lines 71-76.

A critical design aspect: if the companion app process is in the foreground
when disassociation is triggered, the actual removal is deferred. The
association is marked as "revoked" and an `OnUidImportanceListener` is
registered. When the process moves to the background, the cleanup completes.
Deferral applies in two cases. In the first, the association holds a device
profile whose role no other association uses. In the second, a profile-less
association carries extra permissions:

```java
if (packageProcessImportance <= IMPORTANCE_FOREGROUND
        && ((deviceProfile != null && !isRoleInUseByOtherAssociations)
                || (deviceProfile == null
                    && !CollectionUtils.isEmpty(association.getExtraPermissions())))) {
    // Need to remove the app from the list of role holders, but the process is
    // visible to the user at the moment, so we'll need to do it later.
    // ... (log elided)
    mAssociationStore.updateAssociation(id, a -> (new AssociationInfo.Builder(a))
            .setRevoked(true)
            .build());
    startListening();
    return;
}
```

Source:
`DisassociationProcessor.java`, lines 160-174.

Self-managed associations are automatically removed after 90 days of inactivity:

```java
private static final long ASSOCIATION_REMOVAL_TIME_WINDOW_DEFAULT = DAYS.toMillis(90);
```

Source:
`DisassociationProcessor.java`, line 82.

The `InactiveAssociationsRemovalService` (a `JobService`) periodically invokes
`removeIdleSelfManagedAssociations()` to clean up stale entries.

### 52.2.7 Device Presence Monitoring

The `DevicePresenceProcessor` tracks whether companion devices are nearby or
connected:

```
frameworks/base/services/companion/java/com/android/server/companion/devicepresence/
    DevicePresenceProcessor.java
    BleDeviceProcessor.java
    BluetoothDeviceProcessor.java
    CompanionAppBinder.java
    CompanionServiceConnector.java
    ObservableUuid.java
    ObservableUuidStore.java
```

The processor handles multiple presence event types:

```java
EVENT_BLE_APPEARED
EVENT_BLE_DISAPPEARED
EVENT_BT_CONNECTED
EVENT_BT_DISCONNECTED
EVENT_SELF_MANAGED_APPEARED
EVENT_SELF_MANAGED_DISAPPEARED
EVENT_SELF_MANAGED_NEARBY
EVENT_SELF_MANAGED_NOT_NEARBY
EVENT_ASSOCIATION_REMOVED
```

When a companion device appears (via BLE scan or BT connection),
`DevicePresenceProcessor` can bind to the companion app's
`CompanionDeviceService`. This binding is managed by `CompanionAppBinder`
and `CompanionServiceConnector`, which handle the lifecycle of the
service connection across device presence changes.

```mermaid
stateDiagram-v2
    [*] --> Disconnected
    Disconnected --> BLE_Appeared : BLE scan match
    Disconnected --> BT_Connected : Bluetooth connected
    BLE_Appeared --> Present : onDevicePresent
    BT_Connected --> Present : onDevicePresent
    Present --> AppBound : bindCompanionApp
    AppBound --> Present : App process dies
    Present --> Disconnected : disappeared
    AppBound --> Disconnected : disappeared
    Disconnected --> SelfManaged_Appeared : processSelfManagedDevicePresenceEvent
    SelfManaged_Appeared --> Present : onDevicePresent
```

---

## 52.3 Data Transfer and Context Sync

### 52.3.1 Transport Architecture

The transport subsystem provides a bidirectional message channel between a local
Android device and its companion. The architecture is layered:

```
frameworks/base/services/companion/java/com/android/server/companion/transport/
    Transport.java              -- abstract base class
    RawTransport.java           -- unencrypted transport
    SecureTransport.java        -- UKEY2-encrypted transport
    CompanionTransportManager.java  -- lifecycle manager
    CryptoManager.java          -- cryptographic utilities
```

```mermaid
classDiagram
    class Transport {
        <<abstract>>
        #int mAssociationId
        #ParcelFileDescriptor mFd
        #InputStream mRemoteIn
        #OutputStream mRemoteOut
        +start()*
        +stop()*
        +sendMessage(int, byte[]) Future
        #handleMessage(int, int, byte[])
    }

    class RawTransport {
        +start()
        +stop()
        #sendMessage(int, int, byte[])
    }

    class SecureTransport {
        -SecureChannel mSecureChannel
        +start()
        +stop()
        #sendMessage(int, int, byte[])
    }

    class CompanionTransportManager {
        -SparseArray~Transport~ mTransports
        +attachSystemDataTransport()
        +detachSystemDataTransport()
        +sendMessage()
    }

    Transport <|-- RawTransport
    Transport <|-- SecureTransport
    CompanionTransportManager o-- Transport
```

### 52.3.2 Transport Protocol

The `Transport` base class defines a message protocol with a 12-byte header:

```java
protected static final int HEADER_LENGTH = 12;
```

Messages are classified by their top byte:

```java
private static boolean isRequest(int message) {
    return (message & 0xFF000000) == 0x63000000;
}

private static boolean isResponse(int message) {
    return (message & 0xFF000000) == 0x33000000;
}

private static boolean isOneway(int message) {
    return (message & 0xFF000000) == 0x43000000;
}
```

Source:
`Transport.java`, lines 133-143 (`HEADER_LENGTH = 12` is declared at line 77).

This classification determines message handling:

- **Request messages** (`0x63xxxxxx`) -- wait for a response from the remote.
  The sender gets a `CompletableFuture<byte[]>` that resolves when the response
  arrives.

- **Oneway messages** (`0x43xxxxxx`) -- fire-and-forget; the future resolves
  immediately upon sending.

- **Response messages** (`0x33xxxxxx`) -- complete a pending request's future.

The standard message types include:

```java
static final int MESSAGE_RESPONSE_SUCCESS = 0x33838567; // !SUC
static final int MESSAGE_RESPONSE_FAILURE = 0x33706573; // !FAI
```

And from `CompanionDeviceManager`:

| Constant                               | Type    | Purpose                            |
|----------------------------------------|---------|------------------------------------|
| `MESSAGE_REQUEST_PING`                 | Request | Connectivity check                 |
| `MESSAGE_REQUEST_PERMISSION_RESTORE`   | Request | Permission sync payload            |
| `MESSAGE_REQUEST_CONTEXT_SYNC`         | Request | Call metadata sync                 |
| `MESSAGE_REQUEST_REMOTE_AUTHENTICATION`| Request | Remote authentication exchange     |
| `MESSAGE_REQUEST_METADATA_UPDATE`      | Request | Metadata update                    |
| `MESSAGE_ONEWAY_PING`                 | Oneway  | Lightweight ping                   |
| `MESSAGE_ONEWAY_FROM_WEARABLE`        | Oneway  | Wearable-originated data           |
| `MESSAGE_ONEWAY_TO_WEARABLE`          | Oneway  | Data destined for wearable         |
| `MESSAGE_ONEWAY_TASK_CONTINUITY`      | Oneway  | Task handoff data                  |

The message handling pipeline in `Transport.handleMessage()`:

```java
protected final void handleMessage(int message, int sequence, @NonNull byte[] data)
        throws IOException {
    if (isOneway(message)) {
        processOneway(message, data);
    } else if (isRequest(message)) {
        try {
            processRequest(message, sequence, data);
        } catch (IOException e) {
            Slog.w(TAG, "Failed to respond to 0x" + Integer.toHexString(message), e);
        }
    } else if (isResponse(message)) {
        processResponse(message, sequence, data);
    } else {
        Slog.w(TAG, "Unknown message 0x" + Integer.toHexString(message));
    }
}
```

Source:
`Transport.java`, lines 335-356.

### 52.3.3 Transport Lifecycle

The `CompanionTransportManager` manages the lifecycle of transports per
association:

```java
/** Association id -> Transport */
@GuardedBy("mTransports")
private final SparseArray<Transport> mTransports = new SparseArray<>();
```

When a companion app calls `attachSystemDataTransport()`, the manager creates
the appropriate transport type based on build type and configuration:

```java
private Transport createTransport(AssociationInfo association,
        ParcelFileDescriptor fd, byte[] preSharedKey, int flags) {
    // If device is debug build, use hardcoded test key for authentication
    if (Build.isDebuggable()) {
        final byte[] testKey = "CDM".getBytes(StandardCharsets.UTF_8);
        return new SecureTransport(associationId, fd, mContext, testKey, null, 0);
    }

    // If either device is not Android, then use app-specific pre-shared key
    if (preSharedKey != null) {
        return new SecureTransport(associationId, fd, mContext, preSharedKey, null, 0);
    }

    // If none of the above applies, then use secure channel with attestation verification
    return new SecureTransport(associationId, fd, mContext, flags);
}
```

Source:
`CompanionTransportManager.java`, lines 322-356.

The transport type selection follows a priority:

```mermaid
flowchart TD
    A[attachSystemDataTransport] --> B{Override set?}
    B -->|type=2| C[SecureTransport forced]
    B -->|type=1| D[RawTransport forced]
    B -->|No| E{Debug build?}
    E -->|Yes| F[SecureTransport with test key 'CDM']
    E -->|No| G{PSK provided?}
    G -->|Yes| H[SecureTransport with PSK]
    G -->|No| I[SecureTransport with attestation]
```

The manager also supports three categories of listeners:

1. **Message listeners** (`IOnMessageReceivedListener`) -- per message type.
2. **Event listeners** (`IOnTransportEventListener`) -- per association.
3. **Transports-changed listeners** (`IOnTransportsChangedListener`) -- for
   any transport attach/detach.

### 52.3.4 Secure Channel (UKEY2)

The `SecureChannel` class implements the encrypted communication layer using
Google's UKEY2 protocol:

```
frameworks/base/services/companion/java/com/android/server/companion/securechannel/
    Attestation.java
    SecureChannel.java
    AttestationVerifier.java
    AttestationVerificationException.java
    KeyStoreUtils.java
    SecureChannelException.java
```

The channel establishes security in three phases:

```mermaid
sequenceDiagram
    participant I as Initiator
    participant R as Responder

    Note over I,R: Phase 1: UKEY2 Handshake
    I->>R: HANDSHAKE_INIT (Client Init)
    R->>I: HANDSHAKE_INIT (Server Init)
    I->>R: HANDSHAKE_FINISH (Client Finish)
    Note over I,R: D2DConnectionContextV1 established

    Note over I,R: Phase 2: Authentication
    alt Pre-Shared Key
        I->>R: PRE_SHARED_KEY (hashed token)
        R->>I: PRE_SHARED_KEY (hashed token)
        Note over I,R: Verify hashes match
    else Attestation
        I->>R: ATTESTATION (certificate chain)
        R->>I: ATTESTATION (certificate chain)
        I->>R: AVF_RESULT (verification result)
        R->>I: AVF_RESULT (verification result)
    end

    Note over I,R: Phase 3: Secure Messaging
    I->>R: SECURE_MESSAGE (encrypted)
    R->>I: SECURE_MESSAGE (encrypted)
```

The message types are encoded as 2-byte values:

```java
private enum MessageType {
    HANDSHAKE_INIT(0x4849),     // HI
    HANDSHAKE_FINISH(0x4846),   // HF
    PRE_SHARED_KEY(0x504b),     // PK
    ATTESTATION(0x4154),        // AT
    ATTESTATION_V2(0x4155),     // AT2
    ATTESTATION_RESULT(0x5652), // VR
    SECURE_MESSAGE(0x534d),     // SM
    UNKNOWN(0);                 // X
}
```

Source:
`SecureChannel.java`, lines 788-797.

The channel handles a potential collision where both sides try to initiate
simultaneously. The resolution uses byte-level comparison of the Client Init
messages:

```java
// if received message is "larger" than the sent message, then reset the handshake context.
if (compareByteArray(mClientInit, handshakeMessage) < 0) {
    Slog.d(TAG, "Assigned: Responder");
    mHandshakeContext = null;
    return handshakeMessage;
} else {
    Slog.d(TAG, "Assigned: Initiator; Discarding received Client Init");
    // ...
}
```

Source:
`SecureChannel.java`, lines 416-437.

Pre-shared key authentication constructs a role-specific token by hashing the
role name concatenated with the key:

```java
private byte[] constructToken(D2DHandshakeContext.Role role, byte[] authValue)
        throws GeneralSecurityException {
    MessageDigest hash = MessageDigest.getInstance("SHA-256");
    String roleName = role == Role.INITIATOR ? "Initiator" : "Responder";
    byte[] roleUtf8 = roleName.getBytes(StandardCharsets.UTF_8);
    int tokenLength = roleUtf8.length + authValue.length;
    return hash.digest(ByteBuffer.allocate(tokenLength)
            .put(roleUtf8)
            .put(authValue)
            .array());
}
```

Source:
`SecureChannel.java`, lines 616-626.

#### Protocol Versioning (V2/V3) and Talisman Attestation

`SecureTransport.secureChannelVersion()` (`SecureTransport.java`, lines 44-58) selects the `SecureChannel` protocol version from two `cp4a`-enabled (`READ_ONLY`) flags in `android.companion`:

- **V1:** Selected when `forward_compatible_secure_channel` is disabled.
- **V2:** Selected when `forward_compatible_secure_channel` is enabled, but `use_talisman_attestation` is disabled or `TrustTokenManager.canVerifyTokens()` returns false.
- **V3:** Selected when both `forward_compatible_secure_channel` and `use_talisman_attestation` are enabled and `TrustTokenManager.canVerifyTokens()` returns true.

Because V1 peers reject non-V1 header versions, V2 and V3 channels start by sending `V1` in the 6-byte header (`SecureChannel.java`, lines 430-435). The responder piggybacks its actual version in the first byte of `HANDSHAKE_INIT` (`SecureChannel.java`, lines 537-550 and 736-745). Once the channel sees `mPeerVersion >= V2`, it writes `mVersion` in subsequent message headers.

When both peers negotiate V3, `exchangeAttestation()` sends `MessageType.ATTESTATION_V2` (`0x4155`) carrying a `TrustToken` (`Attestation.TYPE_TRUST_TOKEN`) from `TrustTokenManager` (`SecureChannel.java`, lines 655-662). If `TrustTokenManager` is unavailable, `AttestationVerifier.generateAttestation()` falls back to AVF (`AttestationVerifier.java`, lines 221-236). Otherwise, `AttestationVerifier.verifyTrustToken()` validates the token, challenge response, and system-package ownership (`AttestationVerifier.java`, lines 181-208).

### 52.3.5 Permission Sync

The `SystemDataTransferProcessor` manages the synchronization of runtime
permissions between paired devices:

```
frameworks/base/services/companion/java/com/android/server/companion/datatransfer/
    SystemDataTransferProcessor.java
    SystemDataTransferRequestStore.java
```

The permission sync flow:

```mermaid
sequenceDiagram
    participant App as Companion App
    participant CDM as CDM Service
    participant SDTP as SystemDataTransferProcessor
    participant PC as PermissionControllerManager
    participant Transport as CompanionTransportManager
    participant Remote as Remote Device

    App->>CDM: buildPermissionTransferUserConsentIntent()
    CDM->>SDTP: buildPermissionTransferUserConsentIntent()
    SDTP-->>App: PendingIntent for consent UI

    App->>App: Launch consent UI
    App->>CDM: User consents
    CDM->>SDTP: startSystemDataTransfer()

    SDTP->>SDTP: Verify user consent
    SDTP->>PC: getRuntimePermissionBackup()
    PC-->>SDTP: backup bytes
    SDTP->>Transport: requestPermissionRestore(associationId, backup)
    Transport->>Remote: MESSAGE_REQUEST_PERMISSION_RESTORE
    Remote-->>Transport: MESSAGE_RESPONSE_SUCCESS
    Transport-->>SDTP: Future completes
```

The processor registers a message listener for incoming permission restore
requests:

```java
mTransportManager.addListener(MESSAGE_REQUEST_PERMISSION_RESTORE, messageListener);
```

When a permission restore message arrives on the receiving device, it applies
the permissions:

```java
private void onReceivePermissionRestore(byte[] message) {
    if (!Build.isDebuggable() && !mContext.getPackageManager().hasSystemFeature(
            FEATURE_WATCH)) {
        Slog.e(LOG_TAG, "Permissions restore is only available on watch.");
        return;
    }
    mPermissionControllerManager.stageAndApplyRuntimePermissionsBackup(
            message, user);
}
```

Source:
`SystemDataTransferProcessor.java`, lines 273-290.

Note the current restriction: permission restore is only available on watch
devices in production builds. This is a security measure to prevent unauthorized
permission escalation.

### 52.3.6 Metadata Synchronization (DataSync)

The `DataSyncProcessor` (copyright 2025) enables device metadata synchronization
between paired devices. Unlike permission sync (which transfers runtime
permissions), metadata sync exchanges arbitrary feature-keyed `PersistableBundle`
data:

```
frameworks/base/services/companion/java/com/android/server/companion/datasync/
    DataSyncProcessor.java
    LocalMetadataStore.java
```

The processor registers two listeners at construction time:

```java
public DataSyncProcessor(
        AssociationStore associationStore,
        LocalMetadataStore localMetadataStore,
        CompanionTransportManager transportManager) {
    // ...
    mTransportManager.addListener(MESSAGE_REQUEST_METADATA_UPDATE,
            new IOnMessageReceivedListener.Stub() {
                @Override
                public void onMessageReceived(int associationId, byte[] data) {
                    onReceiveMetadataUpdate(associationId, data);
                }
            });
    mTransportManager.addListener(
            new IOnTransportsChangedListener.Stub() {
                @Override
                public void onTransportsChanged(List<AssociationInfo> associations) {
                    broadcastMetadata(associations);
                }
            });
}
```

Source:
`DataSyncProcessor.java`, lines 62-86.

When a transport connects, the processor automatically broadcasts the local
device's metadata to all newly connected associations. The metadata is grouped
by user ID to ensure privacy:

```java
private void broadcastMetadata(List<AssociationInfo> associations) {
    SparseArray<List<AssociationInfo>> newAssociations = new SparseArray<>();
    synchronized (mAssociationsWithTransport) {
        // Isolate newly attached associations and group by user.
        for (AssociationInfo association : associations) {
            if (!mAssociationsWithTransport.contains(association.getId())) {
                int userId = association.getUserId();
                // ... add association to newAssociations.get(userId) ...
            }
        }
        // Update the set of associations with transport.
        mAssociationsWithTransport.clear();
        for (AssociationInfo association : associations) {
            mAssociationsWithTransport.add(association.getId());
        }
    }
    for (int i = 0; i < newAssociations.size(); i++) {
        sendMetadataUpdate(newAssociations.keyAt(i), newAssociations.valueAt(i));
    }
}
```

Source:
`DataSyncProcessor.java`, lines 183-209. (Android 17 rewrote this method to use
an explicit `SparseArray` grouping rather than the older stream-based collector.)

When metadata is received from a remote device, the payload is parsed and handed
to `setRemoteMetadata()`, which adds a timestamp and updates the association
record:

```java
private void onReceiveMetadataUpdate(int associationId, byte[] data) {
    PersistableBundle metadata;
    try {
        metadata = PersistableBundle.readFromStream(new ByteArrayInputStream(data));
    } catch (IOException e) {
        throw new RuntimeException("Failed to parse received metadata", e);
    }
    setRemoteMetadata(associationId, metadata);
}
```

Source:
`DataSyncProcessor.java`, lines 211-222. `setRemoteMetadata()` stamps the bundle
with `AssociationInfo.METADATA_TIMESTAMP` (line 149) before calling
`mAssociationStore.updateAssociation()`.

In Android 17 the `LocalMetadataStore` was reduced to a thin subclass of a shared
`PersistableBundleStore` helper in the `utils/` package. It only supplies the log
tag and the on-disk file name:

```java
public class LocalMetadataStore extends PersistableBundleStore {

    private static final String TAG = "CDM_LocalMetadataStore";
    // A binary file w/o file extension
    private static final String FILE_NAME = "cdm_local_metadata";

    public String getTag() { return TAG; }
    public String getFileName() { return FILE_NAME; }
}
```

Source:
`LocalMetadataStore.java` (a small file). The cache-first read,
disk timeout, and per-user `SparseArray` caching now live in
`frameworks/base/services/companion/java/com/android/server/companion/utils/PersistableBundleStore.java`,
which both `LocalMetadataStore` and other CDM stores reuse.

The metadata sync architecture:

```mermaid
sequenceDiagram
    participant App as Local App
    participant DSP as DataSyncProcessor
    participant LMS as LocalMetadataStore
    participant TM as TransportManager
    participant Remote as Remote Device

    Note over App,Remote: Setting local metadata
    App->>DSP: setLocalMetadata(userId, feature, bundle)
    DSP->>LMS: Update cache and write to disk
    DSP->>TM: sendMessage(METADATA_UPDATE, data, associationIds)
    TM->>Remote: MESSAGE_REQUEST_METADATA_UPDATE

    Note over App,Remote: Receiving remote metadata
    Remote->>TM: MESSAGE_REQUEST_METADATA_UPDATE
    TM->>DSP: onReceiveMetadataUpdate(associationId, data)
    DSP->>DSP: Add timestamp to metadata
    DSP->>DSP: Update AssociationInfo.metadata
```

### 52.3.7 Cross-Device Call Sync

The `CrossDeviceSyncController` enables call metadata to be synchronized
between paired devices. In Android 17 QPR2, `CompanionDeviceManagerService`
comments out `mCrossDeviceSyncController` (`CompanionDeviceManagerService.java`,
lines 180, 273-275, and 316-317) while context sync transitions to a dedicated
system service. The controller implementation remains in the tree:

```
frameworks/base/services/companion/java/com/android/server/companion/datatransfer/contextsync/
    CrossDeviceSyncController.java
    CallMetadataSyncData.java
    CallMetadataSyncConnectionService.java
    CallMetadataSyncInCallService.java
    CrossDeviceCall.java
    CrossDeviceSyncControllerCallback.java
```

The controller manages:

- **Phone account registration** -- creating virtual phone accounts for
  remote devices.

- **Call metadata exchange** -- syncing call state, caller info, and
  facilitator data via `MESSAGE_REQUEST_CONTEXT_SYNC`.

- **Bidirectional call control** -- allowing either device to answer, reject,
  or end calls.

### 52.3.8 Task Continuity

The `TaskContinuityManagerService` enables seamless task handoff between paired
devices. It also hosts the rebuilt Universal Clipboard controller in Android 17 QPR2:

```
frameworks/base/services/companion/java/com/android/server/companion/datatransfer/continuity/
    TaskContinuityManagerService.java
    FeatureController.java
    MultiUserResourceCache.java
    connectivity/        -- SystemDataTransportMessenger
    handoff/             -- HandoffController, handlers, messages/, settings/, tasks/
    internal/            -- TaskContinuityManagerServiceInternal
    messages/            -- Proto, TaskContinuityMessage
    shell/               -- TaskContinuityShellCommand, HandoffShellCommand
    universalclipboard/  -- 18-file UniversalClipboardController subsystem
```

The service is a plain `SystemService`. Its handoff state is kept in a `HandoffControllerCache`, while clipboard state is kept in a `MultiUserResourceCache<UniversalClipboardController>`:

```java
public final class TaskContinuityManagerService extends SystemService {

    private final HandoffControllerCache mHandoffControllerCache;
    private final MultiUserResourceCache<UniversalClipboardController>
            mUniversalClipboardControllerCache;
    private UniversalClipboardSettingsManager mUniversalClipboardSettingsManager;
    private HandoffPreferenceStore mHandoffPreferenceStore;
    private HandoffSettingsManager mHandoffSettingsManager;
    private TaskContinuityManagerServiceImpl mTaskContinuityManagerServiceImpl;
    private ClipboardManagerInternal mClipboardManagerInternal;
    // ...
}
```

Source:
`TaskContinuityManagerService.java`, lines 39-51. Android 17 replaced the older
single-instance `InboundHandoffRequestController`/`OutboundHandoffRequestController`
fields with per-association handlers owned by each `HandoffController`.

In `onStart()` the service publishes a binder service under
`Context.TASK_CONTINUITY_SERVICE` and provides APIs for:

- **Registering remote task listeners** (requires `READ_REMOTE_TASKS`, enforced
  via `@EnforcePermission(READ_REMOTE_TASKS)` on the inner stub).

- **Requesting task handoff** (requires `REQUEST_TASK_HANDOFF`).

Task continuity messages flow through the CDM transport using
`MESSAGE_ONEWAY_TASK_CONTINUITY`. The concrete message types live under
`handoff/messages/`. They include `HandoffRequestMessage` / `HandoffRequestResultMessage`
(request/response for a task transfer) and `HandoffActivityDataMessage` (the activity
payload to resume). They also include `TaskStackBroadcastMessage` (remote task-stack
synchronization) and `RemoteTaskInfo` (a single remote task descriptor). The
per-association request flow is driven by `InboundHandoffRequestHandler` and
`OutboundHandoffRequestHandler` in `handoff/`.

#### Task Subscription Management

Each `HandoffController` (`handoff/HandoffController.java`, lines 39, 58, 83, 123) owns a `TaskSubscriptionManager` (`handoff/tasks/TaskSubscriptionManager.java`, lines 37-139). `TaskSubscriptionManager` tracks per-association `SubscriptionType` entries in `mSubscriptions` and sends `TaskStackSubscriptionUpdateMessage` frames over `SystemDataTransportMessenger`. When `HandoffController.onEnabled()` runs, it calls `sendSubscriptionToAll()`, which currently requests `SubscriptionType.HANDOFF_ELIGIBLE_ONLY` (`HandoffController.java`, line 123). When `onDisabled()` runs, it calls `disableSubscriptionToAll()` to send `SubscriptionType.NONE`, and `onAssociationsChanged()` prunes stale associations.

#### Universal Clipboard (QPR2 Rebuild)

Android 17 QPR2 replaces the retired `UniversalClipboardService` with an 18-file `UniversalClipboardController` subsystem under `datatransfer/continuity/universalclipboard/`. `TaskContinuityManagerService` (`TaskContinuityManagerService.java`, lines 33-114) wires this subsystem behind `android.companion.universal_clipboard`, which is `ENABLED` (`READ_ONLY`) in `cp4a`.

At `PHASE_SYSTEM_SERVICES_READY`, `TaskContinuityManagerService` registers a `ClipboardManagerInternal.PrimaryClipListener` that forwards `onPrimaryClipChanged()` and `onPrimaryClipAccessed()` to the user's `UniversalClipboardController`. On `onUserUnlocked()`, `UniversalClipboardSettingsManager` (`universalclipboard/settings/UniversalClipboardSettingsManager.java`, lines 40-50) checks `DataLeakPrevention.UNIVERSAL_CLIPBOARD` via `DevicePolicyManager` before enabling or disabling the controller. On `onUserStopped()`, `TaskContinuityManagerService` evicts the user's controller from `mUniversalClipboardControllerCache`.

`UniversalClipboardController` (`UniversalClipboardController.java`, lines 47-71) extends `FeatureController` and sends clip updates over `SystemDataTransportMessenger` using `CompanionDeviceManager.FLAG_UNIVERSAL_CLIPBOARD`:

- **`ClipDataEncoder`** (`ClipDataEncoder.java`, lines 34-115) serializes `ClipData.Item` text and HTML, and marks decoded remote clips with `setIsRemoteClipboard(true)`.
- **`OutgoingClipDataTransferManager` and `IncomingClipDataTransferManager`** (`universalclipboard/transfer/`) handle item-by-item clip requests and responses between connected associations.
- **`TimeoutManager`** (`TimeoutManager.java`, lines 25-46) cancels stalled transfers after 15 seconds (`TRANSFER_TIMEOUT_IN_SECOND = 15`).
- **`UniversalClipboardFileProvider`** (`UniversalClipboardFileProvider.java`, lines 37-149) serves cached clip files read-only from user CE storage under `universal_clipboard/`.

### 52.3.9 The Handoff Activity API

Section 52.3.8 covers the service that moves a task between devices; this section
covers the surface an app actually implements. *Handoff* -- the user-facing name for
task continuity, new in Android 17 -- is opt-in **per activity**. An activity declares
that its state can travel to another device with `Activity.setHandoffEnabled()`, and
supplies that state when the system asks for it through
`onHandoffActivityDataRequested()`:

```java
// frameworks/base/core/java/android/app/Activity.java
@FlaggedApi(android.companion.Flags.FLAG_TASK_CONTINUITY)        // line 7770
public final boolean isHandoffEnabled() { ... }                 // line 7771

@FlaggedApi(android.companion.Flags.FLAG_TASK_CONTINUITY)        // line 7788
public final void setHandoffEnabled(                            // line 7789
        boolean handoffEnabled, @Nullable HandoffActivityParams params) { ... }

// Called by the system (never the app directly) to capture resumable state.
public HandoffActivityData onHandoffActivityDataRequested(      // line 10240
        @NonNull HandoffActivityDataRequestInfo requestInfo) { ... }
```

The whole API is gated by the `task_continuity` aconfig flag
(`frameworks/base/core/java/android/companion/flags.aconfig:69`, namespace `companion`,
exported as `android.companion.Flags.FLAG_TASK_CONTINUITY`). A second gate is the matching
`CompanionDeviceManager.FLAG_TASK_CONTINUITY = 1 << 1`
(`CompanionDeviceManager.java:233`) data-sync capability. This capability authorizes the
transport to carry handoff payloads between two associated devices. There is no handoff without a
CDM association first: the feature rides the same secure CDM channel described in
Sections 52.3.1-52.3.4.

Both endpoints are *real, user-owned devices* -- a phone and a tablet, or a phone and a
Chromebook -- that were paired through CompanionDeviceManager (Section 52.2). This is
unrelated to the virtual displays of Sections 52.4-52.6, where a single device drives a
projected surface. In a handoff, each device runs its own copy of the app. Only a
compact descriptor crosses the link. It tells the receiver how to recreate the activity
(Section 52.3.11).

`HandoffActivityDataRequestInfo.isActiveRequest()` tells the activity *why* it is being
asked. The system issues two kinds of request (see Section 52.3.10):

- a **cached** request (`isActiveRequest() == false`) taken pre-emptively when the
  activity stops, so a snapshot is already on hand the instant a nearby device asks; and
- an **active** request (`isActiveRequest() == true`) issued at the moment of an actual
  handoff, to capture the freshest state.

### 52.3.10 End-to-End Handoff Flow

The plumbing spans the app's `ActivityThread`, WindowManager's
`ActivityTaskManagerService`, the `TaskContinuityManagerService`, and the CDM transport
on both devices.

*Handoff data flow across two paired devices*

```mermaid
sequenceDiagram
    participant APP as Sender activity
    participant AT as ActivityThread
    participant ATMS as ActivityTaskManagerService
    participant SND as TaskContinuity sender
    participant CDM as CDM secure transport
    participant RCV as TaskContinuity receiver
    participant UI as Launcher / taskbar

    Note over APP: opted in via setHandoffEnabled
    SND->>ATMS: requestHandoffTaskData
    ATMS->>AT: REQUEST_HANDOFF_ACTIVITY_DATA
    AT->>APP: onHandoffActivityDataRequested
    Note over APP: cached on stop path, active on this request
    APP-->>AT: HandoffActivityData
    AT-->>ATMS: reportHandoffActivityData
    ATMS-->>SND: IHandoffTaskDataReceiver callback
    SND->>CDM: MESSAGE_ONEWAY_TASK_CONTINUITY
    CDM->>RCV: HandoffActivityDataMessage
    RCV->>UI: RemoteTask via listener
    UI->>RCV: requestHandoff
    RCV->>CDM: HandoffRequestMessage
    CDM->>SND: deliver request
    SND-->>RCV: latest HandoffActivityData
    RCV->>UI: launch ComponentName or fallbackUri
```

On the **sender**, `ActivityThread` calls back into the activity from two places:

- In `callActivityOnSaveInstanceState()` (invoked from `performStopActivityInner()`
  on the stop path), it pre-caches a snapshot. This step is guarded by
  `android.companion.Flags.taskContinuity() && r.activity.isHandoffEnabled()`.
  The snapshot is
  `r.handoffActivityData = r.activity.onHandoffActivityDataRequested(requestInfo)` with
  `isActiveRequest=false` (`ActivityThread.java:6982`-6990). The cached data is
  attached to the `StopInfo` via `setHandoffActivityData()` at
  `ActivityThread.java:6437`.
- When a live handoff is requested, it handles the `REQUEST_HANDOFF_ACTIVITY_DATA`
  message (H-message id 173, `ActivityThread.java:2683`). It calls
  `onHandoffActivityDataRequested(...)` with `isActiveRequest=true`
  (`ActivityThread.java:4846`). It returns the result through
  `ActivityTaskManager.reportHandoffActivityData(requestToken, data)`
  (`ActivityThread.java:4859`).

The request originates in WindowManager.
`ActivityTaskManagerService.requestHandoffTaskData(int taskId, IHandoffTaskDataReceiver receiver)`
(`ActivityTaskManagerService.java:3973`) fans the request to the task's top activity.
It then waits for the activity to report back through the `IHandoffTaskDataReceiver`
oneway callback. The wait has a timeout (see the constant at line 489). The per-activity enablement bit
itself is set through `ActivityClientController.setHandoffEnabled()`
(`ActivityClientController.java:366`) and stored on the `ActivityRecord`.

From there the `TaskContinuityManagerService` serializes the `HandoffActivityData` into a
`HandoffActivityDataMessage` and ships it over the CDM transport as
`MESSAGE_ONEWAY_TASK_CONTINUITY` (`0x43678884`, `CompanionDeviceManager.java:361`). On the
**receiver**, the service rebuilds the remote task and notifies registered listeners. The
device's launcher/taskbar surfaces it as a task available from a nearby device. When the
user taps it, the receiver calls `requestHandoff(...)`. The sender returns its latest
`HandoffActivityData`. The receiver then either deep-links into the same app or opens the
web fallback (Section 52.3.11).

AOSP ships the framework and the system service, but not the launcher tile that lists
nearby-device tasks. That surface is part of the system launcher/shell. The launcher/shell
consumes remote tasks through the listener API of `TaskContinuityManager`.

### 52.3.11 App-to-App, App-to-Web, and the Public Manager API

`HandoffActivityData` (`frameworks/base/core/java/android/app/HandoffActivityData.java:48`)
carries everything the receiver needs and supports two delivery modes:

- **App-to-app**: built from a `ComponentName` (`getComponentName()`, line 112) plus a
  `PersistableBundle` of extras. The receiver deep-links straight into the same native app
  when it is installed.
- **App-to-web**: `HandoffActivityData.createWebHandoff(Uri)` (line 61) produces a data
  object that resolves to a URL instead. Any app-to-app payload can also carry a fallback
  URI (`setFallbackUri()`), used when the component cannot be launched on the receiver.

Whether a missing app blocks the handoff is controlled by
`HandoffActivityParams.isAllowHandoffWithoutPackageInstalled()`
(`HandoffActivityParams.java:98`). When it is set, the handoff proceeds to the web fallback
even when the target app is absent on the other device.

**What data a handoff can carry.** `HandoffActivityData` is a small, fully serializable
descriptor, not a bulk state transfer. Its entire payload is three fields
(`HandoffActivityData.java:50`-52). They are an optional `ComponentName` (the activity to
relaunch), an optional fallback `Uri`, and a `PersistableBundle` of extras (`getExtras()`,
empty by default).

The extras are deliberately a `PersistableBundle` rather than a full
`Bundle`. So only the types a `PersistableBundle` can serialize travel across the link:
`boolean`, `int`, `long`, `double`, `String`, their arrays, and nested `PersistableBundle`s.
Parcelables, `Binder` handles, bitmaps, and file descriptors cannot be placed in it.

The framework also requires the extras to be device-portable. The Builder's `setExtras()`
javadoc (`HandoffActivityData.java:214`) warns about this. It says the extras "must be safe to
pass to another device, and thus should not reference any device-specific information such as
file paths."

Anything heavier than primitive state -- a half-edited document, a decoded media buffer, an
authenticated session -- is not shipped inside the handoff. The receiving activity is
expected to reconstruct it from the component plus extras. For example, it can re-fetch it
from the user's account or cloud. On the wire the descriptor is wrapped in a
`HandoffActivityDataMessage`. This message also carries the `packageSignatureDigests` of
the sending app, so the receiver can confirm it is launching the same app rather than a
look-alike.

Apps and launchers that want to *observe and trigger* handoffs use the
`TaskContinuityManager` system service (`@SystemService(Context.TASK_CONTINUITY_SERVICE)`,
`TaskContinuityManager.java:46`):

- `registerRemoteTaskListener(...)` / `unregisterRemoteTaskListener(...)` to receive the
  set of `RemoteTask` descriptors advertised by paired devices. Each `RemoteTask` exposes
  `getTaskId()`, `getCompanionDeviceAssociationId()`, `getLabel()`, `getIcon()`, and
  `isHandoffEnabled()`.
- `requestHandoff(...)` to pull a task onto this device.

Dedicated permissions guard these calls. They are enforced on the AIDL stub
(`ITaskContinuityManager.aidl`). The permissions are `READ_REMOTE_TASKS` (list remote tasks, line 29),
`REQUEST_TASK_HANDOFF` (pull a task, line 35), `MODIFY_HANDOFF_SETTINGS`
(`setHandoffForDeviceEnabled`, line 39), and `READ_HANDOFF_SETTINGS` (line 42).

Results and availability come back through the `HANDOFF_REQUEST_RESULT_*` and
`HANDOFF_AVAILABILITY_STATUS_*` constants on `TaskContinuityManager`
(`TaskContinuityManager.java:59`-103). For example, the result is
`HANDOFF_AVAILABILITY_STATUS_UNSUPPORTED_HARDWARE` when the device lacks the radios. It is
`HANDOFF_REQUEST_RESULT_FAILURE_TIMEOUT` when the sender never reported its data.

---

## 52.4 VirtualDeviceManager

### 52.4.1 Service Architecture

The `VirtualDeviceManagerService` is the system service that manages virtual
devices. It lives alongside CDM but serves a different purpose. CDM
manages the _association_ with companion hardware. VDM manages the _virtual
representation_ of that hardware within the Android framework.

```
frameworks/base/services/companion/java/com/android/server/companion/virtual/
    VirtualDeviceManagerService.java
    VirtualDeviceImpl.java
    VirtualDeviceShellCommand.java
    GenericWindowPolicyController.java
    InputController.java
    SensorController.java
    CameraAccessController.java
    VirtualDeviceLog.java
    PermissionUtils.java
    ViewConfigurationController.java
    audio/
    camera/
    computercontrol/   -- Computer Control sessions (covered in section 52.8)
```

The service architecture:

```mermaid
classDiagram
    class VirtualDeviceManagerService {
        -SparseArray~VirtualDeviceImpl~ mVirtualDevices
        -CameraAccessController mCameraAccessController
        -VirtualDeviceLog mVirtualDeviceLog
        +createVirtualDevice()
        +getVirtualDeviceIds()
        +isValidVirtualDeviceId()
        +getDevicePolicy()
    }

    class VirtualDeviceImpl {
        -InputController mInputController
        -SensorController mSensorController
        -CameraAccessController mCameraAccessController
        -VirtualAudioController mVirtualAudioController
        -VirtualCameraController mVirtualCameraController
        -SparseArray~VirtualDisplayWrapper~ mVirtualDisplays
        -VirtualDeviceParams mParams
        +createVirtualDisplay()
        +createVirtualKeyboard()
        +createVirtualTouchscreen()
        +createVirtualMouse()
        +sendSensorEvent()
    }

    class GenericWindowPolicyController {
        -ArraySet~ComponentName~ mActivityPolicyExemptions
        -boolean mActivityLaunchAllowedByDefault
        +canActivityBeLaunched()
        +canContainActivity()
        +onTopActivityChanged()
        +onRunningAppsChanged()
    }

    VirtualDeviceManagerService "1" *-- "*" VirtualDeviceImpl
    VirtualDeviceImpl *-- InputController
    VirtualDeviceImpl *-- SensorController
    VirtualDeviceImpl *-- CameraAccessController
    VirtualDeviceImpl *-- VirtualAudioController
    VirtualDeviceImpl *-- GenericWindowPolicyController
```

### 52.4.2 Virtual Device Creation

Creating a virtual device requires an existing CDM association. The
`VirtualDeviceManagerService` validates this relationship during creation.

The service exposes its Binder interface via an inner `LocalService` class and
a public Binder stub. The creation flow:

```mermaid
sequenceDiagram
    participant App as Streaming App
    participant VDM as VirtualDeviceManagerService
    participant CDM as CompanionDeviceManager
    participant Store as AssociationStore
    participant Impl as VirtualDeviceImpl

    App->>VDM: createVirtualDevice(associationId, params)
    VDM->>CDM: Validate association
    CDM->>Store: getAssociationById(associationId)
    Store-->>CDM: AssociationInfo
    CDM-->>VDM: Association valid

    VDM->>VDM: Allocate deviceId
    VDM->>Impl: new VirtualDeviceImpl(...)
    Impl->>Impl: Initialize InputController
    Impl->>Impl: Initialize SensorController
    Impl->>Impl: Initialize CameraAccessController
    Impl->>Impl: linkToDeath(appToken)

    VDM->>VDM: mVirtualDevices.put(deviceId, impl)
    VDM-->>App: IVirtualDevice binder
```

### 52.4.3 VirtualDeviceImpl -- The Device Instance

`VirtualDeviceImpl` is the concrete implementation
of a single virtual device. It extends `IVirtualDevice.Stub` and implements
`IBinder.DeathRecipient` to auto-cleanup when the owning app dies.

The constructor initializes all subsystem controllers:

```java
VirtualDeviceImpl(
        @NonNull Context context,
        @Nullable AssociationInfo associationInfo,
        @NonNull VirtualDeviceManagerService service,
        @NonNull VirtualDeviceLog virtualDeviceLog,
        @NonNull IBinder token,
        @NonNull AttributionSource attributionSource,
        int deviceId,
        @DeviceProfile int deviceProfile,
        @Nullable CameraAccessController cameraAccessController,
        @NonNull PendingTrampolineCallback pendingTrampolineCallback,
        @NonNull IVirtualDeviceActivityListener activityListener,
        @Nullable IVirtualDeviceSoundEffectListener soundEffectListener,
        @NonNull VirtualDeviceParams params) {
```

Source:
`VirtualDeviceImpl.java`, lines 489-502. In Android 17 `associationInfo` is now
`@Nullable`. A virtual device can be created without a CDM association under the
right permissions. A `@DeviceProfile int deviceProfile` parameter was also added in Android 17.

Key initialization details:

1. **Default display flags** for all virtual displays on this device:

    ```java
    private static final int DEFAULT_VIRTUAL_DISPLAY_FLAGS =
            DisplayManager.VIRTUAL_DISPLAY_FLAG_TOUCH_FEEDBACK_DISABLED
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_DESTROY_CONTENT_ON_REMOVAL
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_SUPPORTS_TOUCH
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_FOCUS;
    ```

    Source:
    `VirtualDeviceImpl.java`, lines 176-180.

2. **Persistent device ID** is derived from the CDM association:

    ```java
    static String createPersistentDeviceId(int associationId) {
        return PERSISTENT_ID_PREFIX_CDM_ASSOCIATION + associationId;
    }
    ```

    Source:
    `VirtualDeviceImpl.java`, lines 680-682.

3. **Device policies** are copied from `VirtualDeviceParams`:

    ```java
    mDevicePolicies = params.getDevicePolicies();
    ```

    These policies control behavior across multiple dimensions:

    - `POLICY_TYPE_ACTIVITY` -- which activities can launch
    - `POLICY_TYPE_AUDIO` -- audio routing behavior
    - `POLICY_TYPE_CAMERA` -- camera access policy
    - `POLICY_TYPE_CLIPBOARD` -- clipboard isolation
    - `POLICY_TYPE_RECENTS` -- whether tasks appear in recents
    - `POLICY_TYPE_BLOCKED_ACTIVITY` -- explicitly blocked activities

In `VirtualDeviceImpl` (`VirtualDeviceImpl.java`, lines 675-678), the constructor passes `mDeviceProfile` to `VirtualDevice` when `Flags.publicDeviceProfile()` (`ENABLED`, `READ_ONLY` in `cp4a`) is true. Callers read that profile via `VirtualDevice.getDeviceProfile()` (`VirtualDevice.java`, lines 174-178).

`VirtualDeviceManagerService.createVirtualDevice()` also runs two `cp3a`-enabled (`ENABLED`, `READ_ONLY`) permission grants when creating a device:

- **Owner self-permissions (`virtual_device_owner_self_permissions`):** `grantSelfPermissions()` (`VirtualDeviceManagerService.java`, lines 925-928 and 954-1007) pre-grants `CAMERA` and `RECORD_AUDIO` on `persistentDeviceId` to the owner package.

    This applies only when the corresponding `POLICY_TYPE_CAMERA` or `POLICY_TYPE_AUDIO` policy is `DEVICE_POLICY_CUSTOM` and the package requests the permission.

- **Device-ID propagation and audio roles (`vdm_propagate_device_id_to_attribution_context`):** `grantRolesDeviceAwareAudioPermissions()` (`VirtualDeviceManagerService.java`, lines 930-933 and 1009-1070) grants virtual-device `RECORD_AUDIO` to eligible `SYSTEM_AUDIO_ROLES` holders.

    On the client side, `ContextImpl` (`ContextImpl.java`, lines 4087-4093) copies `nextAttributionSource.getDeviceId()` into `mDeviceId` when no explicit device ID is set.

### 52.4.4 Device Policy Engine

The `VirtualDeviceParams` defines two policy modes:

- `DEVICE_POLICY_DEFAULT` -- framework default behavior applies.
- `DEVICE_POLICY_CUSTOM` -- the app specifies an allowlist or blocklist.

For activity launching, the policy is enforced by the
`GenericWindowPolicyController`. The VDM owner can dynamically update policies:

```java
void setActivityLaunchDefaultAllowed(boolean activityLaunchDefaultAllowed) {
    synchronized (mGenericWindowPolicyControllerLock) {
        if (mActivityLaunchAllowedByDefault != activityLaunchDefaultAllowed) {
            mActivityPolicyExemptions.clear();
            mActivityPolicyPackageExemptions.clear();
        }
        mActivityLaunchAllowedByDefault = activityLaunchDefaultAllowed;
    }
}
```

### 52.4.5 Activity Listening and Intent Interception

The `VirtualDeviceImpl` sets up a `GwpcActivityListener` that bridges
between the `GenericWindowPolicyController`'s callbacks and the client app:

```java
private class GwpcActivityListener implements GenericWindowPolicyController.ActivityListener {

    @Override
    public void onTopActivityChanged(int displayId, @NonNull ComponentName topActivity,
            @UserIdInt int userId) {
        try {
            mActivityListener.onTopActivityChanged(displayId, topActivity, userId);
        } catch (RemoteException e) {
            Slog.w(TAG, "Unable to call mActivityListener for display: " + displayId, e);
        }
    }

    @Override
    public void onDisplayEmpty(int displayId) {
        try {
            mActivityListener.onDisplayEmpty(displayId);
        } catch (RemoteException e) {
            Slog.w(TAG, "Unable to call mActivityListener for display: " + displayId, e);
        }
    }
    // ...
}
```

Source:
`VirtualDeviceImpl.java`, lines 310-330.

The intent interception mechanism allows the VDM owner to intercept specific
intents launched on virtual displays:

```java
@GuardedBy("mIntentInterceptors")
private final Map<IBinder, IntentFilter> mIntentInterceptors = new ArrayMap<>();
```

When an activity launch matches a registered filter, the launch is aborted.
Then the `IVirtualDeviceIntentInterceptor` callback fires with a sanitized
intent. For privacy, the intent contains only the action and data:

```java
IVirtualDeviceIntentInterceptor.Stub.asInterface(interceptor.getKey())
        .onIntentIntercepted(
                new Intent(intent.getAction(), intent.getData()));
```

Source:
`VirtualDeviceImpl.java`, lines 423-425.

### 52.4.6 Running Apps Tracking

The `GwpcActivityListener.onRunningAppsChanged()` callback maintains a
per-display and aggregate set of running UID/package pairs:

```java
@GuardedBy("mVirtualDeviceLock")
private final SparseArray<ArraySet<Pair<Integer, String>>> mRunningUidPackagePairsPerDisplay =
        new SparseArray<>();
@GuardedBy("mVirtualDeviceLock")
private ArraySet<Pair<Integer, String>> mAllRunningUidPackagePairs = new ArraySet<>();
```

Source:
`VirtualDeviceImpl.java`, lines 281-284.

When the set changes, it notifies multiple subsystems:

```java
mService.onRunningAppsChanged(
        mDeviceId, mOwnerPackageName, runningUids, newAllRunningUidPackagePairs);
if (mVirtualAudioController != null) {
    mVirtualAudioController.onRunningAppsChanged(runningUids);
}
if (mCameraAccessController != null) {
    mCameraAccessController.blockCameraAccessIfNeeded(runningUids);
}
```

Source:
`VirtualDeviceImpl.java`, lines 467-474.

In Android 17 QPR2, `VirtualDeviceManagerService.LocalService.isDeviceIdAssociationValid()`
(`VirtualDeviceManagerService.java`, lines 1469-1495) checks UID ownership for
virtual devices. A UID is valid if `ActivityTaskManagerInternal.isUidForegroundForDevice()`
reports a foreground non-toast window on that device. It is also valid for the
virtual device owner UID, or when `Flags.computerControlFromServiceBindings()`
matches an active service binding or content-provider link.

Under `android.companion.virtualdevice.flags.vdm_app_ops` (`ENABLED`, `READ_ONLY` in `cp4a`), VDM also enforces per-device AppOps restrictions across running UIDs. `VirtualDeviceImpl.setAppOpsRestricted()` (`VirtualDeviceImpl.java`, lines 1576-1603) updates `mRestrictedAppOps` and triggers `VirtualDeviceManagerService.updateRestrictedAppOpsForUids()` (`VirtualDeviceManagerService.java`, lines 523-555). That method aggregates restricted ops across active virtual devices hosting each UID, then notifies `AppOpsManagerInternal.notifyAppOpsChangedForUid()`. `VirtualDeviceManagerService` re-evaluates those ops on device close (lines 489-491) and exposes `isAppOpRestricted()` and `setAppOpsRestricted()` on `LocalService` (lines 1719-1740). `AppOpsManager` queries `isAppOpRestricted()`, while `ComputerControlSessionImpl.updatePrivacyState()` (`ComputerControlSessionImpl.java`, lines 1396-1406) calls `setAppOpsRestricted()` to restrict privacy-sensitive ops.

### 52.4.7 Power Management

Virtual devices have their own power state, independent of the physical device.
The implementation handles lockdown (when the physical device is locked) and
explicit wake/sleep requests:

```java
void onLockdownChanged(boolean lockdownActive) {
    synchronized (mPowerLock) {
        if (lockdownActive != mLockdownActive) {
            mLockdownActive = lockdownActive;
            if (mLockdownActive) {
                goToSleepInternal(PowerManager.GO_TO_SLEEP_REASON_DISPLAY_GROUPS_TURNED_OFF);
            } else if (mRequestedToBeAwake) {
                wakeUpInternal(PowerManager.WAKE_REASON_DISPLAY_GROUP_TURNED_ON,
                        "android.server.companion.virtual:LOCKDOWN_ENDED");
            }
        }
    }
}
```

Source:
`VirtualDeviceImpl.java`, lines 647-659.

The `LOCK_STATE_ALWAYS_UNLOCKED` option requires the
`ADD_ALWAYS_UNLOCKED_DISPLAY` permission and sets the
`VIRTUAL_DISPLAY_FLAG_ALWAYS_UNLOCKED` flag on all displays.

### 52.4.8 Mirror Displays

VDM supports mirror displays for screen sharing use cases. Creating mirror
displays requires specific device profiles and permissions:

```java
private static final List<Integer> DEVICE_PROFILES_ALLOWING_MIRROR_DISPLAYS = List.of(
        VirtualDevice.DEVICE_PROFILE_APP_STREAMING);
```

Source:
`VirtualDeviceImpl.java`, lines 184-185. (In Android 17 the list is keyed by the
integer `VirtualDevice.DEVICE_PROFILE_*` constants rather than the string
`AssociationRequest.DEVICE_PROFILE_*` names.)

After Android Baklava, the `ADD_MIRROR_DISPLAY` permission is required instead
of relying on the app streaming role:

```java
@ChangeId
@EnabledAfter(targetSdkVersion = Build.VERSION_CODES.BAKLAVA)
public static final long CHECK_ADD_MIRROR_DISPLAY_PERMISSION = 378605160L;
```

Source:
`VirtualDeviceImpl.java`, lines 172-174.

Android 17 QPR2 adds `VirtualDisplayConfig.MirroringDisplayConfig` behind `support_single_app_mirroring` (`ENABLED`, `READ_ONLY` in `cp4a`). Callers attach it with `VirtualDisplayConfig.Builder.setMirroringDisplayConfig()` (`VirtualDisplayConfig.java`, lines 587-600), which requires `DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR`.

- **Single-app mirroring:** `MirroringDisplayConfig.Builder.setTaskToMirror(ActivityOptions.LaunchCookie)` (lines 1009-1012) mirrors a single task started with that cookie.

    If the task is missing at display creation, creation returns `null`; if backgrounded later, the display renders black until visible.

- **Overlay layer exclusion:** `MirroringDisplayConfig.Builder.setCaptureLayersBelow(WindowId)` (lines 1039-1047) excludes the specified `TYPE_APPLICATION_OVERLAY` window and all Z-order layers above it.

    That window must belong to the virtual device owner UID and stay attached, or recording falls back to the full display hierarchy.

### 52.4.9 Death Handling and Cleanup

Since `VirtualDeviceImpl` implements `IBinder.DeathRecipient`, it is notified
when the owning app process dies:

```java
try {
    token.linkToDeath(this, 0);
} catch (RemoteException e) {
    throw e.rethrowFromSystemServer();
}
```

Source:
`VirtualDeviceImpl.java`, lines 615-619.

When the death callback fires, the device performs a comprehensive cleanup.
It closes all virtual displays and releases all input devices. It stops the audio
controller and removes sensors. It also closes camera injection sessions and
unregisters from the device map of the service.

---

## 52.5 Virtual Device Subsystems

### 52.5.1 InputController

The `InputController` manages the lifecycle of virtual input devices on a
virtual device:

```
frameworks/base/services/companion/java/com/android/server/companion/virtual/
    InputController.java
```

It creates and tracks virtual input devices via `InputManagerInternal`:

```java
final class InputController {
    @GuardedBy("mLock")
    private final ArrayMap<IBinder, VirtualInputDevice> mInputDevices = new ArrayMap<>();

    private final InputManagerInternal mInputManagerInternal;
    private final InputManager mInputManager;
    private final WindowManager mWindowManager;
```

Source:
`InputController.java`, lines 55-65.

The controller supports seven types of virtual input devices:

| Method                      | Device Type              | Metrics Counter Key                                      |
|-----------------------------|--------------------------|----------------------------------------------------------|
| `createDpad()`              | Virtual D-pad            | `virtual_devices.value_virtual_dpad_created_count`       |
| `createKeyboard()`          | Virtual Keyboard         | `virtual_devices.value_virtual_keyboard_created_count`   |
| `createMouse()`             | Virtual Mouse            | `virtual_devices.value_virtual_mouse_created_count`      |
| `createTouchscreen()`       | Virtual Touchscreen      | `virtual_devices.value_virtual_touchscreen_created_count`|
| `createNavigationTouchpad()`| Navigation Touchpad      | `virtual_devices.value_virtual_navigationtouchpad_created_count` |
| `createStylus()`            | Virtual Stylus           | `virtual_devices.value_virtual_stylus_created_count`     |
| `createRotaryEncoder()`     | Rotary Encoder           | `virtual_devices.value_virtual_rotary_created_count`     |

Each creation follows the same pattern:

```java
IVirtualKeyboard createKeyboard(@NonNull IBinder token, @NonNull VirtualKeyboardConfig config)
        throws RemoteException {
    IVirtualKeyboard device = mInputManagerInternal.createVirtualKeyboard(token, config);
    Counter.logIncrementWithUid("virtual_devices.value_virtual_keyboard_created_count",
            mAttributionSource.getUid());
    addDevice(token, device.getInputDeviceId(), config);
    return device;
}
```

Source:
`InputController.java`, lines 102-109.

The `close()` method iterates over all tracked devices and closes them via
`InputManagerInternal`:

```java
void close() {
    mInputManager.unregisterInputDeviceListener(mInputDeviceListener);
    synchronized (mLock) {
        final Iterator<Map.Entry<IBinder, VirtualInputDevice>> iterator =
                mInputDevices.entrySet().iterator();
        while (iterator.hasNext()) {
            final Map.Entry<IBinder, VirtualInputDevice> entry = iterator.next();
            final IBinder token = entry.getKey();
            iterator.remove();
            mInputManagerInternal.closeVirtualInputDevice(token);
        }
    }
}
```

Source:
`InputController.java`, lines 79-91.

Additional display-level settings are managed through the controller:

```java
void setShowPointerIcon(boolean visible, int displayId);
void setMouseScalingEnabled(boolean enabled, int displayId);
void setDisplayEligibilityForPointerCapture(boolean isEligible, int displayId);
void setDisplayImePolicy(int displayId, @WindowManager.DisplayImePolicy int policy);
```

Android 17 ships a concrete consumer of this virtual-input machinery as a
platform app. `packages/apps/VirtualGamepad/` is a platform-signed Jetpack
Compose app that draws an on-screen gamepad and synthesizes gamepad input for a
game running on the same display. The app does not go through a `VirtualDevice`.
It talks to the input stack directly through the hidden
`InputManager.createVirtualGamepad(VirtualGamepadConfig)` entry point. This is an
`@hide` platform API guarded by `INJECT_EVENTS`, and only platform-signed apps can
use it (declared in `frameworks/base/core/java/android/hardware/input/InputManager.java`).
It backs onto the same `createVirtual*` device family that this section describes.

The `LocalGamepadBackend` of the app builds the `VirtualGamepadConfig` with the
`displayId` of the activity as `associatedDisplayId`. It then pushes
`VirtualGamepadMotionEvent` and `VirtualKeyEvent` objects through the returned
`VirtualGamepad` handle (see
`packages/apps/VirtualGamepad/java/com/android/virtualgamepad/backend/LocalGamepadBackend.kt`).
The app holds `INJECT_EVENTS` and `ASSOCIATE_INPUT_DEVICE_TO_DISPLAY`, and
finishes itself when a physical gamepad is connected. It is a thin client of the
virtual-input APIs covered here, not a separate subsystem.

In Android 17 QPR2, `InputManager` adds a sibling `VirtualTouchpad` API for
multi-touch trackpad emulation (`frameworks/base/core/java/android/hardware/input/VirtualTouchpad.java`).
Callers create it via `InputManager.createVirtualTouchpad(VirtualTouchpadConfig)`
(`InputManager.java`, lines 1299-1304), gated by
`com.android.hardware.input.enable_virtual_touchpad_api` (`input_framework.aconfig`,
lines 295-300). A separate flag, `virtual_touchpad_system_api` (lines 310-315),
controls `@SystemApi` exposure.

Unlike `VirtualTouchscreen`, `VirtualTouchpad` (`VirtualTouchpad.java`, lines 41-65) is a `@Hide` `Closeable` wrapper around `IVirtualTouchpad` (`IVirtualTouchpad.aidl`, lines 28-54). It represents a separate trackpad surface that drives an on-screen pointer or multi-touch gestures. `sendTouchEvents(VirtualTouchEvent[])` requires all events in a batch to share one timestamp so `IVirtualTouchpad` processes an atomic multi-touch frame. `sendButtonEvent(VirtualTouchpadButtonEvent)` and `close()` forward over the `@RequiresNoPermission` `IVirtualTouchpad` binder handle. `InputManagerService.createVirtualTouchpadInternal()` (`InputManagerService.java`,
lines 2110-2118) delegates to `VirtualInputDeviceController.createVirtualTouchpad()`
(`VirtualInputDeviceController.java`, lines 214-228 and 1141-1236).

### 52.5.2 SensorController

The `SensorController` manages virtual sensors that can feed sensor data from
a companion device into the Android sensor framework:

```
frameworks/base/services/companion/java/com/android/server/companion/virtual/
    SensorController.java
```

The controller creates "runtime sensors" via `SensorManagerInternal`:

```java
final int handle = mSensorManagerInternal.createRuntimeSensor(mVirtualDeviceId,
        config.getType(), config.getName(),
        config.getVendor() == null ? "" : config.getVendor(), config.getMaximumRange(),
        config.getResolution(), config.getPower(), config.getMinDelay(),
        config.getMaxDelay(), config.getFlags(), mRuntimeSensorCallback);
```

Source:
`SensorController.java`, lines 132-136.

Each sensor is tracked by two data structures:

```java
@GuardedBy("mLock")
private final ArrayMap<IBinder, SensorDescriptor> mSensorDescriptors = new ArrayMap<>();

@GuardedBy("mLock")
private SparseArray<VirtualSensor> mVirtualSensors = new SparseArray<>();
```

The `SensorDescriptor` is a simple value class:

```java
static final class SensorDescriptor {
    private final int mHandle;
    private final int mType;
    private final String mName;
}
```

Source:
`SensorController.java`, lines 356-365.

Sending sensor events goes through the native sensor infrastructure:

```java
boolean sendSensorEvent(@NonNull IBinder token, @NonNull VirtualSensorEvent event) {
    synchronized (mLock) {
        final SensorDescriptor sensorDescriptor = mSensorDescriptors.get(token);
        return mSensorManagerInternal.sendSensorEvent(
                sensorDescriptor.getHandle(), sensorDescriptor.getType(),
                event.getTimestampNanos(), event.getValues());
    }
}
```

Source:
`SensorController.java`, lines 157-169.

The controller also supports sensor additional info (e.g., calibration data):

```java
boolean sendSensorAdditionalInfo(@NonNull IBinder token,
        @NonNull VirtualSensorAdditionalInfo info) {
    // Wraps additional info in FRAME_BEGIN / data / FRAME_END
    mSensorManagerInternal.sendSensorAdditionalInfo(
            sensorDescriptor.getHandle(), SensorAdditionalInfo.TYPE_FRAME_BEGIN, ...);
    for (int i = 0; i < info.getValues().size(); ++i) {
        mSensorManagerInternal.sendSensorAdditionalInfo(
                sensorDescriptor.getHandle(), info.getType(), /* serial= */ i, ...);
    }
    mSensorManagerInternal.sendSensorAdditionalInfo(
            sensorDescriptor.getHandle(), SensorAdditionalInfo.TYPE_FRAME_END, ...);
}
```

Source:
`SensorController.java`, lines 171-200.

The `RuntimeSensorCallbackWrapper` bridges framework sensor configuration
requests back to the VDM client:

```java
private final class RuntimeSensorCallbackWrapper
        implements SensorManagerInternal.RuntimeSensorCallback {

    @Override
    public int onConfigurationChanged(int handle, boolean enabled,
            int samplingPeriodMicros, int batchReportLatencyMicros) {
        VirtualSensor sensor = mVdmInternal.getVirtualSensor(mVirtualDeviceId, handle);
        mCallback.onConfigurationChanged(sensor, enabled, samplingPeriodMicros,
                batchReportLatencyMicros);
        return OK;
    }
}
```

Source:
`SensorController.java`, lines 247-281.

Direct sensor channels are also supported, allowing high-rate sensor data to
be shared via shared memory:

```java
@Override
public int onDirectChannelCreated(ParcelFileDescriptor fd) {
    SharedMemory sharedMemory = SharedMemory.fromFileDescriptor(fd);
    final int channelHandle = sNextDirectChannelHandle.getAndIncrement();
    mCallback.onDirectChannelCreated(channelHandle, sharedMemory);
    return channelHandle;
}
```

Source:
`SensorController.java`, lines 284-307.

#### Virtual Sensor Event Pipeline

```mermaid
flowchart LR
    subgraph "Companion Device"
        HW[Physical Sensor]
        App[Companion App]
    end

    subgraph "Android Framework"
        VDM[VirtualDeviceImpl]
        SC[SensorController]
        SMI[SensorManagerInternal]
        SF[SensorFramework Native]
        ClientApp[Client App on Virtual Display]
    end

    HW --> App
    App -->|sendSensorEvent| VDM
    VDM --> SC
    SC -->|createRuntimeSensor| SMI
    SC -->|sendSensorEvent| SMI
    SMI --> SF
    SF --> ClientApp
```

### 52.5.3 CameraAccessController

The `CameraAccessController` enforces camera access policies for apps running
on virtual displays. It blocks camera access using the camera injection
framework:

```
frameworks/base/services/companion/java/com/android/server/companion/virtual/
    CameraAccessController.java
```

The controller extends `CameraManager.AvailabilityCallback`:

```java
final class CameraAccessController extends CameraManager.AvailabilityCallback
        implements AutoCloseable {
```

Source:
`CameraAccessController.java`, lines 45-46.

It uses a reference-counting mechanism for observers:

```java
public void startObservingIfNeeded() {
    synchronized (mObserverLock) {
        if (mObserverCount == 0) {
            mCameraManager.registerAvailabilityCallback(mContext.getMainExecutor(), this);
        }
        mObserverCount++;
    }
}
```

Source:
`CameraAccessController.java`, lines 129-136.

When a camera is opened (`onCameraOpened`), the controller checks if the
opening app is running on any virtual device:

```java
@Override
public void onCameraOpened(@NonNull String cameraId, @NonNull String packageName) {
    synchronized (mLock) {
        // ...
        if (mVirtualDeviceManagerInternal != null
                && mVirtualDeviceManagerInternal.isAppRunningOnAnyVirtualDevice(appUid)) {
            startBlocking(packageName, cameraId);
            return;
        }
        // Track for future blocking if app moves to virtual display
        OpenCameraInfo openCameraInfo = new OpenCameraInfo(packageName, packageUids);
        mAppsToBlockOnVirtualDevice.put(cameraId, openCameraInfo);
    }
}
```

Source:
`CameraAccessController.java`, lines 204-246.

Blocking is implemented through camera injection -- injecting a non-existent
external camera ID, which effectively disconnects the app from the real camera:

```java
private void startBlocking(String packageName, String cameraId) {
    mCameraManager.injectCamera(packageName, cameraId, /* externalCamId */ "",
            mContext.getMainExecutor(),
            new CameraInjectionSession.InjectionStatusCallback() {
                @Override
                public void onInjectionSucceeded(@NonNull CameraInjectionSession session) {
                    CameraAccessController.this.onInjectionSucceeded(cameraId, packageName,
                            session);
                }
                @Override
                public void onInjectionError(@NonNull int errorCode) {
                    CameraAccessController.this.onInjectionError(cameraId, packageName,
                            errorCode);
                }
            });
}
```

Source:
`CameraAccessController.java`, lines 270-296.

The `ERROR_INJECTION_UNSUPPORTED` error is expected and means the camera was
successfully blocked (no external camera to map to). A callback notifies the
VDM owner:

```java
if (errorCode != ERROR_INJECTION_UNSUPPORTED) {
    Slog.e(TAG, "Unexpected injection error code:" + errorCode);
    return;
}
synchronized (mLock) {
    InjectionSessionData data = mPackageToSessionData.get(packageName);
    if (data != null) {
        mBlockedCallback.onCameraAccessBlocked(data.appUid);
    }
}
```

Source:
`CameraAccessController.java`, lines 318-332.

```mermaid
flowchart TD
    A[App opens camera] --> B{"Running on<br/>virtual device?"}
    B -->|Yes| C[injectCamera with empty externalCamId]
    B -->|No| D[Track in mAppsToBlockOnVirtualDevice]
    D --> E{"App moves to<br/>virtual display?"}
    E -->|Yes| C
    E -->|No| F[Normal camera access]
    C --> G[ERROR_INJECTION_UNSUPPORTED]
    G --> H[onCameraAccessBlocked callback]
    C --> I[onInjectionSucceeded]
    I --> J[Store CameraInjectionSession]
```

#### Virtual Camera Support and Session APIs

Alongside `CameraAccessController`, `VirtualDeviceImpl` exposes `VirtualCameraController` (`virtual/camera/VirtualCameraController.java`) for injecting virtual camera feeds into apps. Four `cp4a`-enabled (`ENABLED`, `READ_ONLY`) flags in `android.companion.virtualdevice.flags` extend `VirtualCamera` in Android 17 QPR2:

- **`virtual_camera_support_api`:** Gates `VirtualDeviceManager.isVirtualCameraSupported()` (`VirtualDeviceManager.java`, lines 707-710) and the support check in `createVirtualCamera()` (line 1397).

    `VirtualCamera.isSupported()` (`VirtualCamera.java`, lines 84-136) requires `PackageManager.FEATURE_CAMERA_ANY` and checks `HardwareBuffer.isSupported()` at 640x480 for `YCBCR_420_888` or fallback `RGBA_8888`.

- **`virtual_camera_close_session`:** Gates `VirtualCamera.closeSessionOnError()` (`VirtualCamera.java`, lines 161-168), which delegates through `VirtualCameraController.closeVirtualCameraSession()` to close the active session with `ERROR_CAMERA_DEVICE`.

- **`virtual_camera_notify_error`:** Gates `VirtualCamera.notifyRequestError()` (`VirtualCamera.java`, lines 177-184), routing through `VirtualCameraController.notifyCameraRequestError()` to trigger `CameraCaptureSession.CaptureCallback.onCaptureFailed`.

- **`virtual_camera_custom_session_params`:** Enables `kCustomBlobVendorTag` vendor-tag registration in the native virtual camera HAL (`VirtualCameraProvider.cc`, lines 93-114; `VirtualCameraDevice.cc`, lines 482-485 and 552-555).

    This lets `VirtualCameraSessionConfig.getSessionParameters()` (`VirtualCameraSessionConfig.java`, lines 46-93) deliver custom session parameters to the virtual camera owner.

### 52.5.4 VirtualAudioController

The `VirtualAudioController` manages audio routing for apps running on virtual
displays:

```
frameworks/base/services/companion/java/com/android/server/companion/virtual/audio/
    VirtualAudioController.java
    AudioPlaybackDetector.java
    AudioRecordingDetector.java
```

The controller implements both audio playback and recording callbacks:

```java
public final class VirtualAudioController
        implements AudioPlaybackCallback, AudioRecordingCallback {
```

Source:
`VirtualAudioController.java`, line 52.

The key challenge is avoiding audio leaks during transitions. When an app moves
to or from a virtual display, its audio must be re-routed without any sound
leaking through the physical speaker. The controller uses a delay mechanism:

```java
private static final int UPDATE_REROUTING_APPS_DELAY_MS = 2000;

public void onRunningAppsChanged(@NonNull ArraySet<Integer> runningUids) {
    synchronized (mLock) {
        // ...
        // Do not change rerouted applications while any application is playing
        if (!mPlayingAppUids.isEmpty()) {
            Slog.i(TAG, "Audio is playing, do not change rerouted apps");
            return;
        }

        // An application previously playing audio was removed from the display.
        if (!oldPlayingAppUids.isEmpty()) {
            Slog.i(TAG, "The last playing app removed, delay change rerouted apps");
            mHandler.postDelayed(mUpdateAudioRoutingRunnable, UPDATE_REROUTING_APPS_DELAY_MS);
            return;
        }
    }

    notifyAppsNeedingAudioRoutingChanged();
}
```

Source:
`VirtualAudioController.java`, lines 131-177 (`UPDATE_REROUTING_APPS_DELAY_MS`
is declared at line 54).

The routing notification sends the list of UIDs that need audio re-routing
to the client via `IAudioRoutingCallback`:

```java
private void notifyAppsNeedingAudioRoutingChanged() {
    int[] runningUids;
    synchronized (mLock) {
        runningUids = new int[mRunningAppUids.size()];
        for (int i = 0; i < mRunningAppUids.size(); i++) {
            runningUids[i] = mRunningAppUids.valueAt(i);
        }
    }
    synchronized (mCallbackLock) {
        if (mRoutingCallback != null) {
            mRoutingCallback.onAppsNeedingAudioRoutingChanged(runningUids);
        }
    }
}
```

Source:
`VirtualAudioController.java`, lines 233-255.

The controller also forwards playback and recording configuration changes
to the client via `IAudioConfigChangedCallback`:

```java
@Override
public void onPlaybackConfigChanged(List<AudioPlaybackConfiguration> configs) {
    updatePlayingApplications(configs);
    List<AudioPlaybackConfiguration> audioPlaybackConfigurations;
    synchronized (mLock) {
        audioPlaybackConfigurations = findPlaybackConfigurations(configs, mRunningAppUids);
    }
    synchronized (mCallbackLock) {
        if (mConfigChangedCallback != null) {
            mConfigChangedCallback.onPlaybackConfigChanged(audioPlaybackConfigurations);
        }
    }
}
```

Source:
`VirtualAudioController.java`, lines 180-197.

```mermaid
sequenceDiagram
    participant FW as Audio Framework
    participant VAC as VirtualAudioController
    participant App as VDM Owner App
    participant Remote as Companion Device

    FW->>VAC: onRunningAppsChanged(uids)
    VAC->>VAC: Update mRunningAppUids
    alt Audio playing
        VAC->>VAC: Delay rerouting by 2s
    else No audio playing
        VAC->>App: onAppsNeedingAudioRoutingChanged(uids)
        App->>App: Configure AudioMix
        App->>Remote: Stream audio data
    end

    FW->>VAC: onPlaybackConfigChanged(configs)
    VAC->>VAC: Filter by mRunningAppUids
    VAC->>App: onPlaybackConfigChanged(filtered)

    FW->>VAC: onRecordingConfigChanged(configs)
    VAC->>VAC: Filter by mRunningAppUids
    VAC->>App: onRecordingConfigChanged(filtered)
```

---

## 52.6 Virtual Device and Display Integration

### 52.6.1 Virtual Display Creation

Virtual displays are created through `VirtualDeviceImpl` and wrapped in a
`VirtualDisplayWrapper` that tracks the associated
`GenericWindowPolicyController`:

```java
@GuardedBy("mVirtualDeviceLock")
private final SparseArray<VirtualDisplayWrapper> mVirtualDisplays = new SparseArray<>();
```

The display creation process:

1. The VDM owner calls `createVirtualDisplay()` on their `IVirtualDevice`.
2. `VirtualDeviceImpl` constructs a `VirtualDisplayConfig` with the base flags
   plus any additional flags from the request.

3. A new `GenericWindowPolicyController` is created for this display.
4. The display is created via `DisplayManagerGlobal`.
5. The policy controller is registered with the display via
   `setDisplayId()`.

The default flags ensure the virtual display:

- Does **not** provide touch feedback (haptics).
- Destroys content when the display is removed.
- Supports touch input.
- Has its own focus (independent of the default display).

### 52.6.2 GenericWindowPolicyController -- Activity Policy Enforcement

The `GenericWindowPolicyController` is the gatekeeper that decides which
activities can launch on a virtual display. It extends
`DisplayWindowPolicyController` and is consulted by WindowManager for every
activity launch:

```
frameworks/base/services/companion/java/com/android/server/companion/virtual/
    GenericWindowPolicyController.java
```

The policy enforcement chain for `canContainActivity()`:

```mermaid
flowchart TD
    A[canContainActivity called] --> C{"Secure or local-only display?"}
    C -->|No| D{Has FLAG_CAN_DISPLAY_ON_REMOTE_DEVICES?}
    D -->|No| BLOCK2[Block: Requires canDisplayOnRemoteDevices=true]
    D -->|Yes| E{User allowed?}
    C -->|Yes| E
    E -->|No| BLOCK3[Block: User not allowed]
    E -->|Yes| F{Is BlockedAppStreamingActivity?}
    F -->|Yes| ALLOW1[Allow: Error dialog always allowed]
    F -->|No| G{Matches display category?}
    G -->|No| BLOCK4[Block: Category mismatch]
    G -->|Yes| H{Allowed by activity policy?}
    H -->|No| BLOCK5[Block: Activity policy violation]
    H -->|Yes| I{Is cross-task navigation?}
    I -->|No| ALLOW2[Allow]
    I -->|Yes| J{Cross-task nav allowed?}
    J -->|No| BLOCK6[Block: Cross-task navigation blocked]
    J -->|Yes| ALLOW2
```

Implementation:

```java
@Override
public boolean canContainActivity(@NonNull ActivityInfo activityInfo,
        @WindowConfiguration.WindowingMode int windowingMode, int launchingFromDisplayId,
        boolean isNewTask) {
    if (!mIsSecureDisplay && (activityInfo.flags & FLAG_CAN_DISPLAY_ON_REMOTE_DEVICES) == 0
            && !mLocalDeviceOnly) {
        logActivityLaunchBlocked("Display requires android:canDisplayOnRemoteDevices=true");
        return false;
    }
    final UserHandle activityUser =
            UserHandle.getUserHandleForUid(activityInfo.applicationInfo.uid);
    if (!activityUser.isSystem() && !mAllowedUsers.contains(activityUser)) {
        return false;
    }
    // ...
    if (!isAllowedByPolicy(activityComponent)) {
        return false;
    }
    if (isNewTask && launchingFromDisplayId != DEFAULT_DISPLAY
            && !isAllowedByPolicy(mCrossTaskNavigationAllowedByDefault,
                    mCrossTaskNavigationExemptions, activityComponent)) {
        return false;
    }
    return true;
}
```

Source:
`GenericWindowPolicyController.java`, lines 316-356. In Android 17 the
`FLAG_CAN_DISPLAY_ON_REMOTE_DEVICES` gate is skipped for displays created with the
new `mLocalDeviceOnly` flag (local virtual displays that never leave the host).
In Android 17, the standalone mirror-display short-circuit was also dropped from this
method.

The policy logic is an XOR pattern:

```java
private boolean isAllowedByPolicy(ComponentName component) {
    synchronized (mGenericWindowPolicyControllerLock) {
        if (mActivityPolicyExemptions.contains(component)
                || mActivityPolicyPackageExemptions.contains(component.getPackageName())) {
            return !mActivityLaunchAllowedByDefault;
        }
        return mActivityLaunchAllowedByDefault;
    }
}
```

Source:
`GenericWindowPolicyController.java`, lines 493-501.

When `mActivityLaunchAllowedByDefault` is `true`, the exemptions list acts as
a **blocklist**. When `false`, the exemptions act as an **allowlist**.

### 52.6.3 Secure Window Handling

When a window with `FLAG_SECURE` appears on a virtual display, the policy
controller notifies the VDM owner and optionally blocks the window:

```java
@Override
public boolean keepActivityOnWindowFlagsChanged(ActivityInfo activityInfo, int windowFlags,
        int systemWindowFlags) {
    final int displayId = waitAndGetDisplayId();
    if (displayId != INVALID_DISPLAY) {
        final ComponentName componentName = activityInfo.getComponentName();
        // ... track per-component window flags via mWindowFlagsTracker ...
        if (Objects.equals(componentName, topComponentName)) {
            detectSecureWindowStatusChange(windowFlags, currentWindowFlags, componentName,
                    activityInfo.applicationInfo.uid, displayId);
        }
    }

    if (!CompatChanges.isChangeEnabled(ALLOW_SECURE_ACTIVITY_DISPLAY_ON_REMOTE_DEVICE,
            activityInfo.packageName,
            UserHandle.getUserHandleForUid(activityInfo.applicationInfo.uid))) {
        if (isSecureContent(windowFlags)
                || (systemWindowFlags & SYSTEM_FLAG_HIDE_NON_SYSTEM_OVERLAY_WINDOWS) != 0) {
            notifyActivityBlocked(activityInfo, /* intentSender= */ null);
            return false;
        }
    }
    return true;
}
```

Source:
`GenericWindowPolicyController.java`, lines 365-399. Android 17 refactored the
secure-window bookkeeping into a per-component `mWindowFlagsTracker` and a
`detectSecureWindowStatusChange()` helper. This helper now fires the
`onSecureWindowShown`/`onSecureWindowHidden` activity-listener callbacks. The
`ALLOW_SECURE_ACTIVITY_DISPLAY_ON_REMOTE_DEVICE` compatibility change is declared
at line 126.

The `ALLOW_SECURE_ACTIVITY_DISPLAY_ON_REMOTE_DEVICE` compatibility change
(ID `201712607`) is `@EnabledSince` Tiramisu. For apps that target Tiramisu or
later it is on by default, so their `FLAG_SECURE` windows are *allowed* on
virtual displays. Apps targeting below T have the change disabled and hit the
blocking branch above, which rejects their secure windows.

### 52.6.4 Display Categories

Virtual displays can be tagged with categories, and activities can declare
required display categories. The matching logic:

```java
private boolean activityMatchesDisplayCategory(ActivityInfo activityInfo) {
    if (mDisplayCategories.isEmpty()) {
        return activityInfo.requiredDisplayCategory == null;
    }
    return activityInfo.requiredDisplayCategory != null
                && mDisplayCategories.contains(activityInfo.requiredDisplayCategory);
}
```

Source:
`GenericWindowPolicyController.java`, lines 473-479.

This enables specialized displays (e.g., a "AUTOMOTIVE" category display
that only shows automotive-flagged activities).

### 52.6.5 Recents Integration

The `showTasksInHostDeviceRecents` parameter controls whether activities
running on virtual displays appear in the host device's recent apps:

```java
@Override
public boolean canShowTasksInHostDeviceRecents() {
    synchronized (mGenericWindowPolicyControllerLock) {
        return mShowTasksInHostDeviceRecents;
    }
}
```

Source:
`GenericWindowPolicyController.java`, lines 447-451.

This can be dynamically updated:

```java
public void setShowInHostDeviceRecents(boolean showInHostDeviceRecents) {
    synchronized (mGenericWindowPolicyControllerLock) {
        mShowTasksInHostDeviceRecents = showInHostDeviceRecents;
    }
}
```

### 52.6.6 Custom Home Activity

Virtual displays can specify a custom home activity component:

```java
@Override
public @Nullable ComponentName getCustomHomeComponent() {
    return mCustomHomeComponent;
}
```

Source:
`GenericWindowPolicyController.java`, lines 454-456.

This is applicable only to displays that support home activities (created with
the relevant virtual display flags). If null, the system-default secondary
home activity is used.

### 52.6.7 App Streaming Architecture

Putting it all together, app streaming from a phone to a companion device
follows this architecture:

```mermaid
flowchart TB
    subgraph Phone[Phone - Source Device]
        CDM_S[CompanionDeviceManagerService]
        VDM_S[VirtualDeviceManagerService]
        VDI[VirtualDeviceImpl]
        GWPC[GenericWindowPolicyController]
        IC[InputController]
        AC[VirtualAudioController]
        CAC[CameraAccessController]
        SC[SensorController]
        DM[DisplayManager]
        WM[WindowManager]
        SF[SurfaceFlinger]

        CDM_S -->|Association| VDM_S
        VDM_S -->|Creates| VDI
        VDI -->|Creates| IC
        VDI -->|Creates| AC
        VDI -->|Creates| CAC
        VDI -->|Creates| SC
        VDI -->|Creates Display| DM
        DM -->|Policy| GWPC
        WM -->|Checks| GWPC
        DM --> SF
    end

    subgraph Companion[Companion Device]
        StreamApp[Streaming App Client]
        Input[Input Events]
        Audio[Audio Output]
        Display[Display Surface]
        Sensors[Physical Sensors]
    end

    StreamApp -->|attachTransport| CDM_S
    SF -->|Frame buffer| StreamApp
    StreamApp -->|Encoded frames| Display
    Input -->|Touch/Key events| StreamApp
    StreamApp -->|injectInputEvent| IC
    AC -->|Audio data| StreamApp
    StreamApp -->|Audio| Audio
    Sensors -->|Sensor data| StreamApp
    StreamApp -->|sendSensorEvent| SC
```

### 52.6.8 The Complete Lifecycle

The complete lifecycle of a virtual device session:

```mermaid
sequenceDiagram
    participant App as Streaming App
    participant CDM as CompanionDeviceManager
    participant VDM as VirtualDeviceManager
    participant VDI as VirtualDeviceImpl
    participant DM as DisplayManager
    participant WM as WindowManager

    Note over App,WM: Phase 1: Association
    App->>CDM: associate(APP_STREAMING profile)
    CDM-->>App: AssociationInfo

    Note over App,WM: Phase 2: Transport
    App->>CDM: attachSystemDataTransport(fd)
    CDM->>CDM: Create SecureTransport

    Note over App,WM: Phase 3: Virtual Device
    App->>VDM: createVirtualDevice(associationId, params)
    VDM->>VDI: new VirtualDeviceImpl(...)
    VDI->>VDI: Init InputController, SensorController, etc.
    VDM-->>App: IVirtualDevice

    Note over App,WM: Phase 4: Virtual Display
    App->>VDI: createVirtualDisplay(config)
    VDI->>VDI: Create GenericWindowPolicyController
    VDI->>DM: createVirtualDisplay()
    DM->>WM: Register display with policy controller
    DM-->>App: VirtualDisplay

    Note over App,WM: Phase 5: Input Devices
    App->>VDI: createVirtualTouchscreen(config)
    VDI->>VDI: InputController.createTouchscreen()

    Note over App,WM: Phase 6: Audio
    App->>VDI: createVirtualAudioDevice(routingCallback)
    VDI->>VDI: VirtualAudioController.startListening()

    Note over App,WM: Phase 7: Runtime
    App->>VDI: Inject touch events, sensor events
    WM->>VDI: Activity lifecycle callbacks
    VDI->>App: onTopActivityChanged, onRunningAppsChanged

    Note over App,WM: Phase 8: Cleanup
    App->>VDI: close()
    VDI->>VDI: Release all resources
    VDI->>DM: Remove virtual displays
    VDI->>VDM: Unregister device
```

---

## 52.7 New CDM Subsystems in Android 17

This section walks three sibling packages under
`frameworks/base/services/companion/java/com/android/server/companion/`, all wired
into `CompanionDeviceManagerService` next to the existing processors. The
`devicetrust/` and `powerexemption/` packages are new in Android 17. The
`actionrequest/` package already shipped in Android 16 and is grouped here for
context (it got more result constants in 17). All three share the same
`AssociationStore`, so they see the same association set. Only
`devicetrust/` also hooks into `CompanionTransportManager`. The `actionrequest/`
package works through `CompanionAppBinder` and `DevicePresenceProcessor`, and
`powerexemption/` through `PowerExemptionManager` and
`ActivityTaskManagerInternal`.

### 52.7.1 Action Requests

The `actionrequest/` package lets a companion app ask its paired devices to
activate or deactivate a stateful capability and report back the result. The
`ActionRequestProcessor` implements the `requestAction -> notifyActionRequestResult`
loop and tracks which actions are currently active per association:

```
frameworks/base/services/companion/java/com/android/server/companion/actionrequest/
    ActionRequestProcessor.java
```

The supported actions are a small fixed set, declared as `STATEFUL_ACTIONS`:

```java
import static android.companion.ActionRequest.REQUEST_NEARBY_ADVERTISING;
import static android.companion.ActionRequest.REQUEST_NEARBY_SCANNING;
import static android.companion.ActionRequest.REQUEST_TRANSPORT;
// ...
private static final Set<Integer> STATEFUL_ACTIONS = Set.of(
        REQUEST_NEARBY_SCANNING,
        REQUEST_NEARBY_ADVERTISING,
        REQUEST_TRANSPORT);
```

Source:
`ActionRequestProcessor.java`, lines 84-88.

`requestAction()` validates the action against `STATEFUL_ACTIONS`, then dispatches
to each named association (skipping any that no longer exist). The companion app
later reports `RESULT_ACTIVATED`, `RESULT_DEACTIVATED`, or
`RESULT_FAILED_TO_ACTIVATE` through `processActionResult()`. This call updates the
processor's per-association state and fans the result out to registered
`IOnActionResultListener` callbacks:

```java
public void requestAction(@NonNull ActionRequest request,
        @NonNull String serviceName, int[] associationIds) {
    // ...
    if (!STATEFUL_ACTIONS.contains(action)) {
        Slog.w(TAG, "Action " + action + " is not a supported action.");
        return;
    }
    Binder.withCleanCallingIdentity(() -> {
        for (int id : associationIds) {
            final AssociationInfo association = mAssociationStore.getAssociationById(id);
            if (association == null) { continue; }
            handleActionRequest(association, request, serviceName);
        }
    });
}
```

Source:
`ActionRequestProcessor.java`, lines 188-220. `CompanionDeviceManagerService`
exposes this as `requestAction()` and `setRequestActionAllowList()` on the Binder
interface (see `CompanionDeviceManagerService.java`, lines 858 and 883).

### 52.7.2 Trust Pairing, Resumption, and Cross-Device Trust

In Android 17, the `devicetrust/` package started with `TrustedDeviceProcessor`
and `TrustedDeviceStore` for pre-shared-key exchange. In Android 17 QPR2,
`CompanionDeviceManagerService` comments out `mTrustedDeviceProcessor`
(`CompanionDeviceManagerService.java`, lines 183 and 257-261) and replaces it
with the `trust_pairing` pipeline:

```
frameworks/base/services/companion/java/com/android/server/companion/devicetrust/
    TrustPairingInitiatorProcessor.java        -- initiator PIN + consent flow
    TrustPairingResponderProcessor.java        -- responder verification flow
    BluetoothOobPairingInitiatorProcessor.java -- BLE OOB key exchange + bonding
    BluetoothOobPairingResponderProcessor.java -- responder BLE OOB handling
    TrustResumptionProcessor.java              -- HKDF session key resumption
    TrustKeyStore.java                         -- persisted session keys (cdm_trust_keys)
    TrustPairingConstants.java                 -- trust pairing message flags
```

Gated by `android.companion.flags.trust_pairing`
(`frameworks/base/core/java/android/companion/flags.aconfig`, lines 207-213),
apps call `CompanionDeviceManager.requestDeviceTrustPairing()`
(`CompanionDeviceManager.java`, lines 2292-2313). The call takes an association ID,
an optional `OutOfBandPairingRequest`, an array of `@TrustType` values, an
executor, and a `TrustPairingCallback`.

Three trust types (`CompanionDeviceManager.java`, lines 260-300) replace coarser
flags such as `remoteAiAgentSupported`:

- **`TRUST_TYPE_SCREEN_AUTOMATION` (0)** -- authorizes screen automation agents
  (checked by `ComputerControlCdmMonitor`).
- **`TRUST_TYPE_PROACTIVE_ASSISTANCE` (1)** -- authorizes proactive screen
  assistance.
- **`TRUST_TYPE_CROSS_DEVICE_AUTHENTICATION` (2)** -- authorizes proximity
  unlock and authentication flows.

`TrustPairingInitiatorProcessor` (`TrustPairingInitiatorProcessor.java`, lines
315-494) verifies an attached `SecureTransport`, generates a random nonce, and
computes a PIN via `CryptoUtils.generatePinCode()`. It sends
`TRUST_PAIRING_MSG_INIT` over `MESSAGE_REQUEST_TRUST_PAIRING` and opens a local
confirmation `IntentSender`. Once both sides approve, it stores the UKEY2 session
key in `TrustKeyStore` (`TrustKeyStore.java`, lines 70-75).

When `OutOfBandPairingRequest` requests BLE Out-of-Band (OOB) pairing,
`BluetoothOobPairingInitiatorProcessor` (`BluetoothOobPairingInitiatorProcessor.java`,
lines 227-348) generates local LE OOB data (`BluetoothAdapter.generateLocalOobData`).
It exchanges `TRUST_PAIRING_MSG_OOB_REQ` and `TRUST_PAIRING_MSG_OOB_RSP` over the
CDM transport, then calls `BluetoothDevice.createBondOutOfBand()`.

On future reconnects, `TrustResumptionProcessor` (`TrustResumptionProcessor.java`,
lines 94-253) listens for connected transports on trusted associations. It
requests transport activation (`ActionRequest.REQUEST_TRANSPORT`) and exchanges
HKDF resumption tokens (`"resume"` salt over `oldSessionUnique || newSessionUnique`)
on `MESSAGE_REQUEST_TRUST_RESUMPTION`. When both peers verify, it rotates the
stored `TrustKeyStore` key for forward secrecy.

These trust-pairing primitives feed the scaffolded `@Hide`
`CrossDeviceTrustManager` (`frameworks/base/core/java/android/app/trust/crossdevice/CrossDeviceTrustManager.java`,
lines 40-90), gated by `android.security.Flags.FLAG_ENABLE_CROSS_DEVICE_UNLOCK`.
In `system_server`, `CrossDeviceTrustManagerService`
(`frameworks/base/services/core/java/com/android/server/trust/crossdevice/primary/CrossDeviceTrustManagerService.java`,
lines 39-113) exposes `enroll()` and `unenroll()` checks, while
`CrossDeviceTrustAgentService` (`TrustAgentService` subclass with
`DEBUG_ENABLE_TRUST = false`) and `CrossDeviceTrustMessenger`
(`MESSAGE_ONEWAY_CROSS_DEVICE_TRUST`) remain scaffolded for unlock conditions.

#### CDM Trust Pairing, BLE OOB, and Cross-Device Trust Flow

```mermaid
flowchart LR
    App["Companion App"] -->|"requestDeviceTrustPairing()"| TPI["TrustPairingInitiatorProcessor"]
    TPI -->|"MESSAGE_REQUEST_TRUST_PAIRING"| TPR["Remote TrustPairingResponderProcessor"]
    TPI -->|"session key"| TKS["TrustKeyStore<br/>(cdm_trust_keys)"]
    TPI -->|"TRUST_TYPE_* + setTrusted"| AS["AssociationStore<br/>(AssociationInfo)"]
    TPI -->|"BLE OOB requested"| OOB["BluetoothOobPairingInitiatorProcessor"]
    OOB -->|"createBondOutOfBand()"| BT["Bluetooth LE Bond"]
    TKS -->|"reconnect HKDF check"| TRP["TrustResumptionProcessor"]
    AS -.->|"CDM listeners + MESSAGE_ONEWAY_CROSS_DEVICE_TRUST"| CTA["CrossDeviceTrustAgentService<br/>+ CrossDeviceTrustMessenger (scaffolded)"]
    CTM["CrossDeviceTrustManager"] -->|"enroll() / unenroll() stubs"| CDT["CrossDeviceTrustManagerService<br/>(scaffolded)"]
```

### 52.7.3 Power Exemptions

The `powerexemption/` package consolidates the power and background-execution
exemptions that companion apps receive while a device is associated. Previously
scattered, these are now managed by `CompanionExemptionProcessor`:

```
frameworks/base/services/companion/java/com/android/server/companion/powerexemption/
    CompanionExemptionProcessor.java
    CompanionExemptionStore.java
```

The processor listens for association changes and, when a companion device is
present, places the app on the power-save permanent allowlist via
`PowerExemptionManager`. When the device disconnects or the association is
removed, the exemption is withdrawn:

```java
public void exemptPackage(int userId, String packageName, boolean hasPresentDevices) {
    // ... resolve PackageInfo, then run as system ...
}
```

Source:
`CompanionExemptionProcessor.java`, line 127. The processor also keeps the
companion app exempt from permission auto-revoke
(`updateAutoRevokeExemptions()`, line 213) and updates the
`ActivityTaskManagerInternal` view of associations (`updateAtm()`, line 107).
`CompanionDeviceManagerService` drives these on user unlock and package events
(see `CompanionDeviceManagerService.java`, lines 340, 360, 392, and 403).

### 52.7.4 Backup and Restore of Associations

A top-level `BackupRestoreProcessor` lets associations survive a device migration
or a backup-and-restore cycle. It serializes the association disk store and the
system-data-transfer request store into a versioned payload. It reconstitutes
them on restore. It holds "pending" associations until the owning app is
reinstalled:

```java
class BackupRestoreProcessor {
    private static final int BACKUP_AND_RESTORE_VERSION = 0;

    byte[] getBackupPayload(int userId) { /* ... */ }
    void applyRestoredPayload(byte[] payload, int userId) { /* ... */ }
    public void restorePendingAssociations(int userId, String packageName) { /* ... */ }
}
```

Source:
`BackupRestoreProcessor.java`, lines 48-209. When a package is added,
`CompanionDeviceManagerService` calls
`mBackupRestoreProcessor.restorePendingAssociations(userId, packageName)` to finish
binding any associations that were waiting for that app
(`CompanionDeviceManagerService.java`, line 408).

### 52.7.5 Health Connect Data Types

Android 17 also adds new Health Connect record types such as
`MenstrualCyclePhaseRecord`. These are not part of CompanionDeviceManager or
VirtualDeviceManager. They live entirely in the Health Connect (HealthFitness)
mainline module under
`packages/modules/HealthFitness/framework/java/android/health/connect/datatypes/MenstrualCyclePhaseRecord.java`,
with the server-side helper at
`packages/modules/HealthFitness/service/java/com/android/server/healthconnect/fitness/recordhelpers/MenstrualCyclePhaseRecordHelper.java`.
A companion app (for example a wearable) reaches that data through the normal
Health Connect permission and API surface, not through a CDM transport. For that reason, the
Health Connect material covers it, not this chapter.

---

## 52.8 Computer Control Sessions

The `virtual/computercontrol/` package is the largest new addition to VDM in
Android 17. It implements **Computer Control**. This is a controlled, on-device automation
surface. An approved agent drives a virtual display, injects input, and reads back
UI state. In Android 17 QPR2, remote automation eligibility relies on
`AssociationInfo.isTrusted()` with `TRUST_TYPE_SCREEN_AUTOMATION` rather than the
legacy `remoteAiAgentSupported` flag. This access is under explicit user consent and
package allowlists.

```
frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/
    ComputerControlSessionProcessor.java   -- session lifecycle orchestrator
    ComputerControlSessionImpl.java        -- a single active session
    ComputerControlSessionRequest.java
    ComputerControlPackageManager.java     -- interactor and target package validation
    ComputerControlConsentController.java  -- per-agent consent + AppInteractionAccess migration
    allowlist/ComputerControlAllowlistController.java -- AllowlistManager or DeviceConfig lists
    AutomatedPackagesRepository.java       -- which packages an agent may automate
    ComputerControlAccessibilityProxy.java -- system-owned AccessibilityDisplayProxy
    ComputerControlCdmMonitor.java         -- CDM monitor for TRUST_TYPE_SCREEN_AUTOMATION
    ComputerControlPeripheralNotificationController.java -- cross-device peripheral notifications
    ComputerControlCrossDeviceHostController.java -- host-side cross-device payload relay
    ComputerControlPowerSynchronizer.java  -- display wake/sleep coordination
    ComputerControlInteractionPolicy.java  -- local and remote interaction policy hooks
    ComputerControlAudioCapture.java
    ComputerControlAudioInjector.java
    ComputerControlStatsController.java
    InteractiveMirrorImpl.java
    SessionLifecycle.java
    PausableTimer.java
```

(The legacy `ComputerControlDataStore.java` lives under
`frameworks/base/services/core/java/com/android/server/companion/virtual/computercontrol/`.)

### 52.8.1 Service Integration

`VirtualDeviceManagerService` owns a `ComputerControlSessionProcessor`, an
`IComputerControlConsentManager`, and an `AutomatedPackagesRepository`, all
created at construction time:

```java
private final ComputerControlSessionProcessor mComputerControlSessionProcessor;
private final IComputerControlConsentManager mComputerControlConsentManager;
private final AutomatedPackagesRepository mAutomatedPackagesRepository;
// ...
mComputerControlSessionProcessor =
        new ComputerControlSessionProcessor(context, mLocalService,
                (token, attributionSource, params) ->
                        new VirtualDeviceManager.VirtualDevice(context,
                                mImpl.createLocalVirtualDevice(
                                        token, attributionSource, params,
                                        VirtualDevice.DEVICE_PROFILE_COMPUTER_CONTROL)));
```

Source:
`VirtualDeviceManagerService.java`, lines 191-193 and 255-266. The processor is
registered for monitoring (`monitor()`) and initialized (`initialize()`) during
the service's boot phases (lines 324 and 366).

### 52.8.2 Requesting a Session

A client requests automation through the VDM Binder interface, which forwards to
`processNewSessionRequest()`. In Android 17 QPR2, `ComputerControlSessionProcessor`
enforces target version `>= 5` when `Flags.computerControlSupportV5()` and
`Flags.computerControlRequireV5()` are both active (`flags.aconfig`, lines 162
and 230). It validates the caller's `ACCESS_COMPUTER_CONTROL` permission, and
verifies optional cross-device auth tokens (target version `>= 6`) via
`AuthenticationPolicyManager.parseCrossDeviceAuthenticationRequest()`:

```java
public void processNewSessionRequest(@NonNull ComputerControlSessionRequest request) {
    if (Flags.computerControlSupportV5()
            && Flags.computerControlRequireV5()
            && request.params().getTargetComputerControlVersion() < 5) {
        dispatchSessionCreationFailed(request, ComputerControlSession.ERROR_UNKNOWN);
        return;
    }
    validateRequest(request);
    startHandlerThreadIfNeeded();
    // ...
}
```

Source:
`ComputerControlSessionProcessor.java`, lines 438-494. Availability is gated by
`isComputerControlAvailable()` (line 684), which is reached from
`VirtualDeviceManagerService.java`, line 1126.

#### Computer Control Session Architecture

```mermaid
flowchart TD
    Client["Agent app<br/>(ACCESS_COMPUTER_CONTROL)"] -->|requestSession| VDMS[VirtualDeviceManagerService]
    ConsentMgr["Consent caller<br/>(IComputerControlConsentManager)"] -->|set/getUserConsent| VDMS
    VDMS -->|processNewSessionRequest| CCP[ComputerControlSessionProcessor]
    CCP -->|"validateRequest()"| CPM[ComputerControlPackageManager]
    CPM -->|"allowlist + denylist"| ALC[ComputerControlAllowlistController]
    CCP -->|"consent check"| CCtrl[ComputerControlConsentController]
    CCtrl -->|"consent storage"| ConsentStore["AppInteractionAccessServiceInterface<br/>or ComputerControlDataStore"]
    CCP -->|createSession| Session[ComputerControlSessionImpl]
    Session -->|"system_server owns"| VD[VirtualDeviceImpl]
    Session -->|"system_server owns"| A11y[ComputerControlAccessibilityProxy]
    VD -->|virtual display + input| Target["Automated app<br/>on virtual display"]
```

### 52.8.3 Allowlists and Consent Migration

`ComputerControlPackageManager` delegates allowlist checks to
`allowlist/ComputerControlAllowlistController`. Behind
`Flags.computerControlAllowlistFromAllowlistManager()` (`flags.aconfig`, line
152), `AllowlistManagerBackend` replaces `DeviceConfig` strings with system
`AllowlistManager` lists (`ALLOWLIST_ID_COMPUTER_CONTROL_INTERACTOR`,
`ALLOWLIST_ID_COMPUTER_CONTROL`, and `ALLOWLIST_ID_COMPUTER_CONTROL_DENIED_TARGETS`).

`ComputerControlConsentController` manages per-agent, per-target user consent.
When `appInteractionAccessControlEnabled()` and
`Flags.computerControlConsentMigration()` (`flags.aconfig`, line 372) are
enabled, it delegates consent storage to `AppInteractionAccessServiceInterface`
instead of the legacy `ComputerControlDataStore`. Before creating or querying
targets, `ComputerControlSessionProcessor` checks:

```java
public boolean isPackageApprovedToRunAutomation(@NonNull String packageName, int userId);
public boolean isPackageTargetableForAutomation(@NonNull String targetPackage,
        int userId, int callingUid, @NonNull String callingPackageName);
```

Source:
`ComputerControlSessionProcessor.java`, lines 792-840. Callers must satisfy
`ComputerControlUtils.hasComputerControlAccessPermission()` and
`ACCESS_COMPUTER_CONTROL` unless they hold `MANAGE_COMPUTER_CONTROL_CONSENT` or
are a super-agent.

### 52.8.4 Session Lifecycle, Async Execution, and System Ownership

In Android 17 QPR2, `ComputerControlSessionImpl` moves input APIs (`tap`,
`swipe`, `longPress`, `performAction`, `insertText`) to an async model. The
same model covers `startShortcut` (`computer_control_start_shortcut`) and
`handOverApplications` (`ComputerControlSessionImpl.java`, lines 1023-1152;
`insertText` at lines 1441-1446).
Each method returns `ICancellationSignal` and reports via
`IInteractionResultReceiver`. Every call runs through `performAsyncInteraction()`
(lines 2461-2560), which checks local policy, wakes the display, checks remote
policy, and serializes one `AsyncInteraction` at a time.
`requestScreenshot(IInteractionResultReceiver)` (lines 1588-1641) enforces the
same policy pipeline.

`VirtualDpad` has been removed from `ComputerControlSessionImpl`. For
`ACTION_GO_BACK`, `sendBackEvent()` injects `KeyEvent.KEYCODE_BACK` directly via
`InputManagerGlobal.getInstance().injectInputEvent()` (lines 2240-2250).

Two ownership changes harden virtual display and accessibility access in QPR2:

- **System-owned `VirtualDevice` and accessibility proxy:**
  `ComputerControlSessionImpl` creates its `VirtualDevice` using
  `AttributionSource.myAttributionSource()` (`system_server`, passing the agent in
  `setClientAttributionSource()`, lines 722 and 737-740). It also registers a
  system-owned `ComputerControlAccessibilityProxy` (`AccessibilityDisplayProxy`,
  lines 809-810). Because `system_server` owns the display,
  `DisplayLaunchPermissionChecker.isCallerAllowedToLaunchOnDisplay()`
  (`frameworks/base/services/core/java/com/android/server/wm/DisplayLaunchPermissionChecker.java`,
  lines 206-220) queries
  `VirtualDeviceManagerInternal.getComputerControlSessionOwnerForDisplay()` so the
  original agent UID (or `initiatorUid` for `startShortcut`) can launch apps.

- **Cross-device peripheral notifications:** When
  `Flags.computerControlCrossDeviceNotifications()` is enabled
  (`ComputerControlSessionProcessor.java`, lines 270-294),
  `ComputerControlCdmMonitor` watches `TRUST_TYPE_SCREEN_AUTOMATION`
  associations. On the host, `ComputerControlCrossDeviceHostController`
  (lines 57-111) sends session-state payloads via
  `ComputerControlCdmMonitor.sendPayload()`. `ComputerControlCdmMonitor`
  (lines 57-59 and 196-223) sends or queues outbound payloads over
  `MESSAGE_ONEWAY_COMPUTER_CONTROL_CROSS_DEVICE_PAYLOAD`, bounded to
  `MAX_PENDING_MESSAGES` (`20`) and `MESSAGE_TTL_MS` (`3600000L`). On the
  peripheral side, `ComputerControlPeripheralNotificationController` (lines
  64-150) parses incoming payloads and tracks local notifications
  (`MAX_PENDING_NOTIFICATIONS = 20`, `ENTRY_TTL_MS = 3600000L`).

Sessions close on user intent (`closeSessionByUserIntent()`,
`ComputerControlSessionProcessor.java`, line 936). When `Flags.vdmAppOps()` is
enabled, `ComputerControlSessionImpl` skips creating per-session
`VirtualAudioDevice` capture/injection pipelines (lines 792-804). Otherwise it
attaches `ComputerControlAudioCapture` and `ComputerControlAudioInjector`, while
`InteractiveMirrorImpl` provides the interactive mirror surface.

---

## 52.9 The CrossDeviceSync Service

Everything covered in sections 52.1 through 52.8 lives inside `system_server`.
In Android 17, `CrossDeviceSync` shipped outside the framework as a standalone
privileged application under `packages/services/CrossDeviceSync/`. In Android 17
QPR2, that implementation moved **into `system_server`** under CDM:

```
frameworks/base/services/companion/java/com/android/server/companion/datatransfer/crossdevicesync/
```

`packages/services/CrossDeviceSync/` now retains only `aconfig.flags` and
`Android.bp` (documented in `packages/services/CrossDeviceSync/README.md`).
Inside `system_server`, `CompanionDeviceManagerService` owns a
`CrossDeviceSyncServiceImpl` instance and starts it when
`android.companion.flags.start_cdm_sync_service` (`Flags.startCdmSyncService()`)
is enabled. Its job remains syncing feature state (such as airplane mode and
contextual modes) between paired devices over the CDM secure transport.

### 52.9.1 Service Hosting and Feature Gating

`CrossDeviceSyncServiceImpl` implements `CrossDeviceSyncService` inside the
`services.companion` module rather than as an `android_app` APK:

```java
mCrossDeviceSyncService = new CrossDeviceSyncServiceImpl(getContext());
// ... in onBootPhase(PHASE_BOOT_COMPLETED):
if (Flags.startCdmSyncService()) {
    mCrossDeviceSyncService.onCreate();
    LocalServices.addService(CrossDeviceSyncService.class, mCrossDeviceSyncService);
}
```

Source:
`CompanionDeviceManagerService.java`, lines 277 and 318-321. Because the service
now runs in `system_server`, it no longer needs its own `AndroidManifest.xml` or
`BootReceiver` (`packages/services/CrossDeviceSync/aconfig.flags` still defines
`com.android.crossdevicesync.flags.start_sync_service_on_boot`).

### 52.9.2 CrossDeviceSyncServiceImpl and the Component Graph

`CrossDeviceSyncServiceImpl.onCreate()` resolves dependencies from
`CrossDeviceSyncServiceInjectorImpl` and schedules `initialize()` after a 5-second
`INIT_DELAY_MS` boot delay to avoid startup contention:

```java
mNetworkManager.init();
mMetadataPublisher.init();
mNotificationHelper.init();
for (var entry : mFeatureManagerSuppliers.entrySet()) {
    FeatureManager featureManager = entry.getValue().get();
    featureManager.init();
    mFeatureManagers.add(featureManager);
}
```

Source:
`frameworks/base/services/companion/java/com/android/server/companion/datatransfer/crossdevicesync/services/CrossDeviceSyncServiceImpl.java`,
lines 48 and 74-105 (teardown is in `onDestroy()`, lines 108-118).

`CrossDeviceSyncServiceInjectorImpl` wires the graph (using Device Encrypted
storage under `Environment.getDataSystemDeDirectory(UserHandle.USER_SYSTEM)` for
`cross_device_sync_prefs`):

| Component | Role | CDM hook (covered in) |
|-----------|------|------------------------|
| `NetworkManager` | Tracks associations/transports/presence, owns per-feature "networks" | associations + transport + presence (52.2, 52.3) |
| `Messenger` | Reliable batched message delivery over the transport | `CompanionDeviceManager.sendMessage` (52.3.2) |
| `CompanionActionController` | Asks the companion app to scan/advertise/attach transport | action requests (52.7.1) |
| `Advertiser` / `Scanner` | Drive `REQUEST_NEARBY_ADVERTISING` / `REQUEST_NEARBY_SCANNING` | action requests (52.7.1) |
| `MetadataPublisher` | Writes per-user CDM metadata for discovery | DataSync metadata (52.3.6) |
| `FeatureManager` (x2) | Per-feature sync logic on top of the network | n/a (sync plugin) |
| `SharedDataStore` | Eventually-consistent, Submerge-backed per-feature store | n/a (sync store) |

Source:
`frameworks/base/services/companion/java/com/android/server/companion/datatransfer/crossdevicesync/services/CrossDeviceSyncServiceInjectorImpl.java`,
lines 90-211.

### 52.9.3 Riding on the CDM Transport

Even inside `system_server`, every collaborator talks through
`CompanionDeviceManagerProxyImpl`, a testable wrapper around
`android.companion.CompanionDeviceManager`. Its method surface matches the CDM
APIs covered earlier in this chapter: `getAllAssociations`,
`addOnAssociationsChangedListener`, `addOnTransportsChangedListener`,
`setOnDevicePresenceEventListener`, `sendMessage` /
`addOnMessageReceivedListener`, `requestAction` / `setOnActionResultListener`,
and `setLocalMetadata` / `getLocalMetadata`.

Source:
`frameworks/base/services/companion/java/com/android/server/companion/datatransfer/crossdevicesync/common/CompanionDeviceManagerProxyImpl.java`,
lines 34-115.

`NetworkManagerImpl.init()` seeds itself with current associations, subscribes
to association and transport updates, and registers the messenger listener:

```java
processAssociationsAndMessagesLocked(
        mCompanionDeviceManager.getAllAssociations(UserHandle.USER_ALL));
mCompanionDeviceManager.addOnAssociationsChangedListener(
        mMainExecutor, mOnAssociationsChanged, UserHandle.USER_ALL);
mCompanionDeviceManager.addOnTransportsChangedListener(
        mMainExecutor, mOnTransportChanged);
mMessenger.init();
mMessenger.registerMessageListener(mMainExecutor, mOnMessage);
mCompanionActionController.init();
```

Source:
`frameworks/base/services/companion/java/com/android/server/companion/datatransfer/crossdevicesync/network/NetworkManagerImpl.java`,
lines 137-153.

The actual bytes travel on `CompanionDeviceManager.MESSAGE_ONEWAY_CROSS_DEVICE_SYNC`:

```java
mCompanionDeviceManager.addOnMessageReceivedListener(
        mMainExecutor,
        CompanionDeviceManager.MESSAGE_ONEWAY_CROSS_DEVICE_SYNC,
        mMessageListener);
// ... and on the send path:
mCompanionDeviceManager.sendMessage(
        CompanionDeviceManager.MESSAGE_ONEWAY_CROSS_DEVICE_SYNC,
        encodedMessage,
        new int[] {associationId});
```

Source:
`frameworks/base/services/companion/java/com/android/server/companion/datatransfer/crossdevicesync/network/messenger/MessengerImpl.java`,
lines 109-112 and 664-667. `CompanionDeviceManager` defines that constant as
`MESSAGE_ONEWAY_CROSS_DEVICE_SYNC = 0x43676883` (the `+CDS` tag) in
`frameworks/base/core/java/android/companion/CompanionDeviceManager.java`,
line 530. Its top byte `0x43` marks it as a oneway message under section 52.3.2.

Because the underlying CDM message is fire-and-forget, `MessengerImpl` batches
outbound messages and ACKs into `BatchedMessage`. It retries on a timer and drops
duplicates by remote instance ID. Timeouts (`RETRY_DELAY_MS`,
`WAITING_FOR_TRANSPORT_TIMEOUT`, `WAITING_FOR_ACK_TIMEOUT`) are declared at
`MessengerImpl.java`, lines 59-61.

Before a transport attaches, `CompanionActionControllerImpl` issues
`REQUEST_TRANSPORT`, `REQUEST_NEARBY_SCANNING`, and `REQUEST_NEARBY_ADVERTISING`
action requests (section 52.7.1) using `SERVICE_NAME = "cross_device_sync"`:

```java
mCompanionDeviceManager.requestAction(
        new ActionRequest.Builder(
                        ActionRequest.REQUEST_TRANSPORT, ActionRequest.OP_DEACTIVATE)
                .build(),
        SERVICE_NAME,
        associationIds);
```

Source:
`frameworks/base/services/companion/java/com/android/server/companion/datatransfer/crossdevicesync/network/companion/CompanionActionControllerImpl.java`,
lines 51 and 113-131.

#### CrossDeviceSync End-to-End Flow in system_server

```mermaid
flowchart LR
    subgraph CDS["CrossDeviceSync (system_server, crossdevicesync/)"]
        FM["FeatureManager<br/>(airplane mode / contextual mode)"]
        SDS["SharedDataStore<br/>(Submerge, SQLite)"]
        NM[NetworkManager]
        MSG[Messenger]
        CAC[CompanionActionController]
        PROXY[CompanionDeviceManagerProxy]
    end

    subgraph CDM["CompanionDeviceManagerService (sections 52.1-52.3)"]
        CDMS[CompanionDeviceManagerService]
        TM[CompanionTransportManager]
        ST["SecureTransport<br/>(UKEY2)"]
    end

    Remote["Paired device<br/>(e.g. wearable)"]

    FM -->|"local state change"| SDS
    SDS -->|"sendMessage(networkId, assoc, bytes)"| MSG
    CAC -->|"requestAction(REQUEST_TRANSPORT)"| PROXY
    MSG -->|"MESSAGE_ONEWAY_CROSS_DEVICE_SYNC"| PROXY
    NM -->|"association / transport / presence listeners"| PROXY
    PROXY -->|"CompanionDeviceManager API"| CDMS
    CDMS --> TM
    TM --> ST
    ST <-->|"encrypted bytes"| Remote
    PROXY -.->|"onMessageReceived (inbound)"| MSG
    MSG -.->|"deliver to network"| SDS
```

### 52.9.4 Feature Managers and the Shared Data Store

The sync logic is split into two `FeatureManager` plugins registered in
`CrossDeviceSyncServiceInjectorImpl`:

- `AirplaneModeSyncManager` (`"ApmSyncManager"`) -- mirrors airplane mode between
  phone and watch.

- `ContextualModeSyncManager` (`"CtxModeSyncManager"`) -- syncs contextual
  modes per user.

Source:
`CrossDeviceSyncServiceInjectorImpl.java`, lines 189-211.

Each feature creates a named `Network` on `NetworkManager` and stores state in a
`SharedDataStore` (`SharedDataStore.java`, lines 30-37). `SubmergeSharedDataStore`
layers *Submerge* over a per-feature SQLite database (`cross_device_sync_global_db`,
`CrossDeviceSyncServiceInjectorImpl.java`, line 80). `AirplaneModeSyncManager`
keys off `CompanionDeviceManager.FEATURE_CROSS_DEVICE_SYNC` and
`CompanionDeviceManager.FLAG_AIRPLANE_MODE` (`AirplaneModeSyncManager.java`,
lines 20-21) to match `DataSyncProcessor` (section 52.3.6). `MetadataPublisher`
publishes per-user discovery flags via `setLocalMetadata` / `getLocalMetadata`
(`MetadataPublisher.java`, lines 20-37).

### 52.9.5 Debug Surface

Because `CrossDeviceSyncServiceImpl` now runs inside CDM,
`CompanionDeviceManagerService` delegates `crossdevicesync` commands and dumpsys
to it. This applies when `Flags.startCdmSyncService()` is enabled
(`CompanionDeviceManagerService.java`, lines 1185-1189 and 1210-1212):

```bash
adb shell cmd companiondevice crossdevicesync reset notifications
```

`CrossDeviceSyncServiceImpl.handleShellCommand()` forwards debuggable builds to
`CrossDeviceSyncServiceShellCommand`, while `dump()` prints `NetworkManager`,
`MetadataPublisher`, and per-feature state (`CrossDeviceSyncServiceImpl.java`,
lines 121-144; `CrossDeviceSyncServiceShellCommand.java`, lines 33-60).

---

## 52.10 Generic Ranging and UWB Updates (Android 17 QPR2)

Companion and cross-device flows rely on proximity signals from Generic Ranging
(`android.ranging`) and UWB inside `packages/modules/Uwb/`. Android 17 QPR2 adds
Fused Location Provider (FLP) ranging and Transient Application Key (TAK) setup
for BLE Channel Sounding. It also adds IEEE 802.15.4ab capabilities, FiRa 4.0
DL-TDoA elevation, and privileged UCI diagnostics.

### 52.10.1 FLP LocationAdapter

`LocationAdapter` (`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/location/LocationAdapter.java`,
lines 52-431) adds Fused Location Provider (FLP) as a ranging technology behind
`com.android.ranging.flags.ranging_location_enabled`
(`packages/modules/Uwb/ranging/flags/ranging_flags.aconfig`, lines 61-67). It
subscribes to `LocationManager` updates, enforces `DISALLOW_SHARE_LOCATION` user
restrictions, and attributes usage through `LocationAppOpsBlamer`. When both coordinates arrive, `computeAndDeliverRangingData()` (lines 342-395)
computes relative East-North-Up distance and bearing. It delivers those
measurements as `RangingData` to the fusion engine.

### 52.10.2 BLE Channel Sounding TAK (Off by Default)

To run BLE Channel Sounding without persistent Bluetooth bonding, Android 17 QPR2
adds `TakClient` (`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/tak/TakClient.java`,
line 60) and `TakServer` (`TakServer.java`, line 54). This flow is gated by
`com.android.ranging.flags.ranging_ble_cs_tak_bug_fix_updates_26_q_4`
(`ranging_flags.aconfig`, lines 51-59) and Bluetooth's
`encryption_using_transient_application_key`. Both endpoints open an on-demand
BLE L2CAP Connection-oriented Channel (falling back to GATT when bonded) to
exchange TAK credentials.

BLE Channel Sounding TAK ships **disabled by default** because certification is
still pending.
`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/DeviceConfigFacade.java`
(lines 109-113) reads `<bool name="ble_cs_tak_enabled">false</bool>` from
`packages/modules/Uwb/service/ServiceUwbResources/res/values/config.xml`, line 343.

#### Generic Ranging FLP and BLE CS TAK Paths

```mermaid
flowchart LR
    RM["RangingServiceManager"] --> RS["RangingSession<br/>(Base / OOB Sessions)"]
    RS -->|"ranging_location_enabled"| LOC["LocationAdapter<br/>(FLP geodetic to ENU)"]
    RS -->|"BLE CS OOB"| TAK["TakClient / TakServer<br/>(ble_cs_tak_enabled=false)"]
    TAK -->|"L2CAP CoC / GATT"| BT["BluetoothDevice TAK<br/>(transient link key)"]
    RS -->|"UWB technology"| UWB["UwbAdapter /<br/>UwbCapabilitiesAdapter"]
    UWB -->|"ranging_stack_updates_26_q_4"| NBA["Uwb4abCapabilities +<br/>UwbAnchorLocation"]
```

### 52.10.3 IEEE 802.15.4ab, FiRa 4.0 DL-TDoA, HUS/CBR, and UCI Passthrough

The UWB subsystem adds six protocol, timing, and diagnostic capabilities in Android 17 QPR2:

- **IEEE 802.15.4ab Narrow-Band Assisted (NBA):** `Uwb4abCapabilities`
  (`packages/modules/Uwb/ranging/framework/java/android/ranging/uwb/Uwb4abCapabilities.java`,
  lines 35-90) is gated by `ranging_stack_updates_26_q_4`. It exposes supported
  interleaved and non-interleaved `4abNbMms` ranging modes and PHY parameter
  sets.

- **FiRa 4.0 DL-TDoA floor elevation:** `UwbAnchorLocation.UwbFloorElevation`
  (`packages/modules/Uwb/ranging/service/java/com/android/server/ranging/uwb/UwbAnchorLocation.java`,
  lines 46-120) parses floor sign, floor number, and height above floor. It reads
  both WGS-84 and relative anchor frames alongside `DlTdoaPacketParser.java`
  (lines 80 and 342).

- **Privileged UCI passthrough mode:** `com.android.uwb.flags.uci_passthrough_mode`
  (`packages/modules/Uwb/flags/uwb_flags.aconfig`, lines 52-60) gates
  diagnostic passthrough. It controls `UwbServiceCore.setUciPassthroughMode()`
  (`UwbServiceCore.java`, lines 1681-1695),
  `NativeUwbManager.setUciPassthroughMode()` (line 648), and the `UwbShellCommand`
  toggle (line 3217).

- **FiRa HUS and Contention-Based Ranging:** `UwbShellCommand.java` (lines 297,
  404-405, and 442) adds shell support for these modes. `FiraDecoder.java`
  (lines 613-623) and `FiraEncoder.java` (lines 247 and 483) wire
  `HYBRID_SCHEDULED_RANGING` and `CONTENTION_BASED_RANGING`.

- **UWB `TimesyncConfig`:** `ranging_stack_updates_26_q_4` (enabled in `trunk_staging`) gates `TimesyncConfig` (`packages/modules/Uwb/framework/java/android/uwb/timesync/TimesyncConfig.java`, lines 31-36), a `@SystemApi` `Parcelable`.

    `UwbManager.getTimesyncConfig()` (`UwbManager.java`, lines 1371-1380) returns `isTimesyncSupported()` and `isTimesyncAccuracyVerified()` from overlay configs for CCC and Aliro pre-ranging sync.

- **Data transfer phase config:** `com.android.uwb.flags.data_transfer_phase_config` (`ENABLED`, `READ_ONLY` in `cp4a`) gates `RangingSession.setDataTransferPhaseConfig()` (`RangingSession.java`, lines 987-1000).

    Requiring `UWB_PRIVILEGED`, it configures FiRa 2.0 data transfer phases through `UwbSessionManager` and `NativeUwbManager` (`UwbSessionManager.java`, line 1765).

### 52.10.4 Sensor Fusion and Odometry Deferred to 27Q2

External sensor fusion and odometry interfaces (`Odometry`, `Pose`,
`SensorFusionService`, and `OemFusionEngine`) were staged in the ranging tree,
then deferred out of the 26Q4 release train. `SensorFusionService`
(`packages/modules/Uwb/ranging/framework/java/android/ranging/sensorfusion/SensorFusionService.java`,
line 87) and its `RangingData` extensions are gated by
`com.android.ranging.flags.ranging_stack_updates_27_q_2`
(`ranging_flags.aconfig`, lines 69-75).

---

## 52.11 Nearby Powered Off Finding and D2D Scaffolding

In `packages/modules/Connectivity/nearby/`, Android 17 QPR2 adds power-state
coordination for Find Hub Powered Off Finding and declares a scaffolded flag for
future device-to-device (D2D) connectivity.

### 52.11.1 PowerStateManager and CachedEidManager

`NearbyService` (`packages/modules/Connectivity/nearby/service/java/com/android/server/nearby/NearbyService.java`,
lines 72-77 and 137-146) instantiates `PowerStateManager` and `CachedEidManager`
when `com.android.nearby.flags.powered_off_finding_callbacks`
(`packages/modules/Connectivity/common/nearby_flags.aconfig`, line 13) and the
system property `bluetooth.finder.offload_callback.enabled` are both true.

`PowerStateManager` (`packages/modules/Connectivity/nearby/service/java/com/android/server/nearby/managers/PowerStateManager.java`,
lines 38-200) registers a Bluetooth `AdapterSuspendCallback` and an
`Intent.ACTION_SHUTDOWN` receiver. `NearbyService` (`NearbyService.java`, lines
235-240) gates them on `bluetooth.finder.offload_suspend.enabled` and
`bluetooth.finder.offload_shutdown.enabled`. On adapter suspend or shutdown, `triggerFindingOffload()` (lines 174-190)
retrieves ephemeral IDs from `CachedEidManager.getValidEids()`. It sends them to
the Bluetooth finder HAL via `BluetoothFinderManager.sendEids()` and schedules
suspend-alarm refreshes. On
resume, `onResumed()` leaves suspend mode and refreshes EIDs from the client
app.

### 52.11.2 Scaffolded D2D Connectivity Flag

`packages/modules/Connectivity/nearby/flags/d2d_connectivity.aconfig` (lines
4-10) defines the exported flag `android.bettertogether.flags.enable_d2d_connectivity_service`.
In Android 17 QPR2, this flag is scaffolded only; no runtime D2D connectivity
service implementation in `nearby/` reads it yet.

---

## 52.12 Try It

### 52.12.1 Inspect Companion Device Associations

List all associations for user 0:

```bash
adb shell cmd companiondevice list 0
```

The command prints a leading `Max ID:` line followed by each association's
`AssociationInfo.toString()`, which uses the `m`-prefixed field names and
`Date`-formatted timestamps. Sample output (a single association, wrapped here
for readability):

```
Max ID: 1
Association{mId=1,
  mUserId=0,
  mPackageName='com.google.android.gms',
  mDeviceMacAddress=aa:bb:cc:dd:ee:ff,
  mDisplayName='Pixel Watch',
  mDeviceProfile='android.app.role.COMPANION_DEVICE_WATCH',
  mSelfManaged=false,
  mAssociatedDevice=null,
  mNotifyOnDeviceNearby=true,
  mRevoked=false,
  mPending=false,
  mTrusted=false,
  mTimeApprovedMs=Sat Mar 09 16:40:00 GMT 2024,
  mLastTimeConnectedMs=Sun Mar 10 20:26:40 GMT 2024,
  mSystemDataSyncFlags=0,
  mTransportFlags=0,
  mDeviceId=null,
  mAssociationTokenSuffix=...1a2b,
  mPackagesToNotify=[],
  mMetadata=PersistableBundle[{}],
  mTimeMetadataSentMs=Thu Jan 01 00:00:00 GMT 1970,
  mExtraPermissions=null,
  mRemoteAiAgentSupported=false,
  mPackageCertificateDigest=null,
  mTrustTypes=[],
  mRequestedTrustTypes=[],
  mAttestationLevel=0}
```

### 52.12.2 Create a Test Association via Shell

Create a self-managed association for testing. The user ID and package name are
positional arguments, and each option takes an explicit value:

```bash
adb shell cmd companiondevice associate 0 com.example.myapp \
    --self-managed true \
    --profile android.app.role.COMPANION_DEVICE_APP_STREAMING
```

There is no display-name option; the shell command hardcodes the display name
(`"fakeDisplayName"` in `CompanionDeviceShellCommand.java`).

### 52.12.3 Inspect Virtual Devices

CDM and VDM are two separate dumpable services. For CDM state, use the
`companiondevice` service. This is the name that `CompanionDeviceManagerService`
publishes via `Context.COMPANION_DEVICE_SERVICE`:

```bash
adb shell dumpsys companiondevice
```

This outputs the CDM state:

- Associations (`AssociationStore`)
- Device presence (`DevicePresenceProcessor`)
- Companion app bindings (`CompanionAppBinder`)
- Active transports (`CompanionTransportManager`)
- System data transfer requests (`SystemDataTransferRequestStore`)

Virtual devices, their displays, input devices, and sensor controllers are
dumped by `VirtualDeviceManagerService` under the `virtualdevice` service
name (`Context.VIRTUAL_DEVICE_SERVICE`):

```bash
adb shell dumpsys virtualdevice
```

### 52.12.4 Using the VirtualDeviceManager API

To create a virtual device programmatically, an app needs:

1. A CDM association with an appropriate device profile.
2. The `CREATE_VIRTUAL_DEVICE` permission -- declared with
   `protectionLevel="internal|role"` in the core manifest. It is granted
   only to holders of the relevant role. Ordinary apps cannot request it.
3. For certain features, additional permissions:
   - `ADD_TRUSTED_DISPLAY` for clipboard policy customization.
   - `ADD_ALWAYS_UNLOCKED_DISPLAY` for always-unlocked displays.
   - `ADD_MIRROR_DISPLAY` for mirror displays.
   - `ACCESS_COMPUTER_CONTROL` for computer control features.

Example code flow:

```java
// Step 1: Create a CompanionDeviceManager association
CompanionDeviceManager cdm = getSystemService(CompanionDeviceManager.class);
AssociationRequest request = new AssociationRequest.Builder()
        .setDeviceProfile(AssociationRequest.DEVICE_PROFILE_APP_STREAMING)
        .setDisplayName("My Companion")
        .setSelfManaged(true)
        .build();
cdm.associate(request, callback, handler);

// Step 2: In the callback, create a virtual device
VirtualDeviceManager vdm = getSystemService(VirtualDeviceManager.class);
VirtualDeviceParams params = new VirtualDeviceParams.Builder()
        .setDevicePolicy(VirtualDeviceParams.POLICY_TYPE_AUDIO,
                VirtualDeviceParams.DEVICE_POLICY_CUSTOM)
        .setName("Streaming Device")
        .build();
VirtualDevice device = vdm.createVirtualDevice(associationInfo.getId(), params);

// Step 3: Create a virtual display (an Executor, then a VirtualDisplay.Callback)
VirtualDisplay display = device.createVirtualDisplay(
        new VirtualDisplayConfig.Builder("MyDisplay", 1920, 1080, 240)
                .build(),
        executor, displayCallback);

// Step 4: Create input devices
VirtualTouchscreenConfig touchConfig = new VirtualTouchscreenConfig.Builder(1920, 1080)
        .setAssociatedDisplayId(display.getDisplay().getDisplayId())
        .build();
device.createVirtualTouchscreen(touchConfig);
```

### 52.12.5 Debugging Transport Issues

To inspect active transports, run the unfiltered CDM dump -- the transport
manager's state is one of its sections (the dump takes no sub-arguments):

```bash
adb shell dumpsys companiondevice
```

There is no shell command to override the transport type. For tests, the
`@TestApi` method `CompanionDeviceManager.overrideTransportType(int)`
(`CompanionDeviceManager.java`, line 2662) forces the type for transports
that attach later. Use `0` for default, `1` for raw (unencrypted), and `2` for
secure. It requires the `MANAGE_COMPANION_DEVICES` permission.

### 52.12.6 Inspecting Window Policy

To see which activities are blocked on virtual displays:

```bash
adb logcat -s GenericWindowPolicyController
```

Look for log messages like:

```
D GenericWindowPolicyController: Virtual device activity launch disallowed
    on display 2, reason: Activity launch disallowed by policy: com.example/.SecretActivity
```

### 52.12.7 Testing Sensor Injection

Virtual sensors appear in the standard sensor list. To verify:

```bash
adb shell dumpsys sensorservice
```

Virtual sensors created through VDM will show up with the device ID and
name specified in the `VirtualSensorConfig`.

### 52.12.8 Monitoring Audio Routing

To monitor audio routing changes for virtual devices:

```bash
adb logcat -s VirtualAudioController
```

Key messages to watch for:

```
I VirtualAudioController: Audio is playing, do not change rerouted apps
I VirtualAudioController: The last playing app removed, delay change rerouted apps
```

### 52.12.9 Camera Access Blocking

To monitor camera blocking on virtual devices:

```bash
adb logcat -s CameraAccessController
```

Look for:

```
D CameraAccessController: startBlocking() cameraId: 0 packageName: com.example.camera
```

---

## Summary

The CompanionDeviceManager and VirtualDeviceManager together form a
comprehensive framework for multi-device Android experiences:

- **CDM** handles the trust relationship: discovery, user consent, association
  persistence, presence detection, secure transport, and data synchronization.
  Its modular processor architecture keeps each concern isolated while the
  `AssociationStore` provides a unified data layer with change notification.

- **VDM** handles the virtual representation. It creates virtual displays with
  fine-grained activity policies. It injects input from remote hardware and
  routes audio to/from companion devices. It also provides virtual sensors and
  controls camera access. The `GenericWindowPolicyController` enforces security at the
  WindowManager level. It makes sure that only authorized activities can appear on
  virtual surfaces.

- The **transport layer** ties them together. UKEY2-encrypted channels with
  attestation verification carry permission sync data, call metadata, task
  handoff messages, and custom application data between paired devices.

- The **security model** is layered. CDM permissions gate association creation,
  and device profiles control role grants. Transport encryption protects data
  in transit. Camera injection blocks unauthorized hardware access. Window
  policies prevent sensitive activities from leaking to remote displays.

- **Android 17 and QPR2 additions** broaden the framework. CDM replaces the
  legacy trusted-device flow with `trust_pairing`, BLE OOB pairing, and HKDF
  resumption (`devicetrust/`) feeding `CrossDeviceTrustManager`, while folding
  `CrossDeviceSync` into `system_server`. VDM updates Computer Control
  (`virtual/computercontrol/`) with async interactions, system-owned
  `VirtualDevice` and accessibility proxy ownership, and `AllowlistManager` /
  `AppInteractionAccess` integration, alongside `InputManager`'s `VirtualTouchpad`.
  Generic Ranging adds FLP `LocationAdapter`, default-off BLE CS TAK, 802.15.4ab,
  FiRa 4.0 DL-TDoA elevation, and UCI passthrough. Nearby adds `PowerStateManager`
  Powered Off Finding coordination.

This architecture enables use cases from smartwatch pairing to full
desktop-class app streaming. All of them use the same foundational infrastructure.

---

## Key Source Files Reference

For quick reference, here are all the key source files discussed in this
chapter, organized by subsystem:

**CompanionDeviceManager Core:**

| File | Path |
|------|------|
| Service entry point | `frameworks/base/services/companion/java/com/android/server/companion/CompanionDeviceManagerService.java` |
| Internal API | `frameworks/base/services/companion/java/com/android/server/companion/CompanionDeviceManagerServiceInternal.java` |
| Shell commands | `frameworks/base/services/companion/java/com/android/server/companion/CompanionDeviceShellCommand.java` |
| Configuration | `frameworks/base/services/companion/java/com/android/server/companion/CompanionDeviceConfig.java` |
| Message service | `frameworks/base/core/java/android/companion/CompanionMessageService.java` |
| Message processor | `frameworks/base/services/companion/java/com/android/server/companion/CompanionMessageProcessor.java` |

**Association:**

| File | Path |
|------|------|
| Request processing | `frameworks/base/services/companion/java/com/android/server/companion/association/AssociationRequestsProcessor.java` |
| CRUD store | `frameworks/base/services/companion/java/com/android/server/companion/association/AssociationStore.java` |
| Disk persistence | `frameworks/base/services/companion/java/com/android/server/companion/association/AssociationDiskStore.java` |
| Disassociation | `frameworks/base/services/companion/java/com/android/server/companion/association/DisassociationProcessor.java` |
| Idle cleanup | `frameworks/base/services/companion/java/com/android/server/companion/association/InactiveAssociationsRemovalService.java` |

**Transport and Security:**

| File | Path |
|------|------|
| Transport base | `frameworks/base/services/companion/java/com/android/server/companion/transport/Transport.java` |
| Raw transport | `frameworks/base/services/companion/java/com/android/server/companion/transport/RawTransport.java` |
| Secure transport | `frameworks/base/services/companion/java/com/android/server/companion/transport/SecureTransport.java` |
| Transport manager | `frameworks/base/services/companion/java/com/android/server/companion/transport/CompanionTransportManager.java` |
| Secure channel | `frameworks/base/services/companion/java/com/android/server/companion/securechannel/SecureChannel.java` |
| Attestation verifier | `frameworks/base/services/companion/java/com/android/server/companion/securechannel/AttestationVerifier.java` |

**Device Presence:**

| File | Path |
|------|------|
| Presence processor | `frameworks/base/services/companion/java/com/android/server/companion/devicepresence/DevicePresenceProcessor.java` |
| BLE processor | `frameworks/base/services/companion/java/com/android/server/companion/devicepresence/BleDeviceProcessor.java` |
| Bluetooth processor | `frameworks/base/services/companion/java/com/android/server/companion/devicepresence/BluetoothDeviceProcessor.java` |
| App binder | `frameworks/base/services/companion/java/com/android/server/companion/devicepresence/CompanionAppBinder.java` |

**Data Transfer:**

| File | Path |
|------|------|
| Permission sync | `frameworks/base/services/companion/java/com/android/server/companion/datatransfer/SystemDataTransferProcessor.java` |
| Context sync | `frameworks/base/services/companion/java/com/android/server/companion/datatransfer/contextsync/CrossDeviceSyncController.java` |
| Task continuity | `frameworks/base/services/companion/java/com/android/server/companion/datatransfer/continuity/TaskContinuityManagerService.java` |
| Task subscriptions | `frameworks/base/services/companion/java/com/android/server/companion/datatransfer/continuity/handoff/tasks/TaskSubscriptionManager.java` |
| Universal clipboard | `frameworks/base/services/companion/java/com/android/server/companion/datatransfer/continuity/universalclipboard/UniversalClipboardController.java` |

**Android 17 & QPR2 CDM Subsystems:**

| File | Path |
|------|------|
| Action requests | `frameworks/base/services/companion/java/com/android/server/companion/actionrequest/ActionRequestProcessor.java` |
| Trust pairing initiator | `frameworks/base/services/companion/java/com/android/server/companion/devicetrust/TrustPairingInitiatorProcessor.java` |
| BLE OOB pairing initiator | `frameworks/base/services/companion/java/com/android/server/companion/devicetrust/BluetoothOobPairingInitiatorProcessor.java` |
| Trust resumption | `frameworks/base/services/companion/java/com/android/server/companion/devicetrust/TrustResumptionProcessor.java` |
| Trust key store | `frameworks/base/services/companion/java/com/android/server/companion/devicetrust/TrustKeyStore.java` |
| Cross-device trust manager | `frameworks/base/core/java/android/app/trust/crossdevice/CrossDeviceTrustManager.java` |
| Cross-device trust service | `frameworks/base/services/core/java/com/android/server/trust/crossdevice/primary/CrossDeviceTrustManagerService.java` |
| CrossDeviceSync service | `frameworks/base/services/companion/java/com/android/server/companion/datatransfer/crossdevicesync/services/CrossDeviceSyncServiceImpl.java` |
| Power exemptions | `frameworks/base/services/companion/java/com/android/server/companion/powerexemption/CompanionExemptionProcessor.java` |
| Backup/restore | `frameworks/base/services/companion/java/com/android/server/companion/BackupRestoreProcessor.java` |
| Shared bundle store | `frameworks/base/services/companion/java/com/android/server/companion/utils/PersistableBundleStore.java` |

**VirtualDeviceManager, Generic Ranging, and Nearby:**

| File | Path |
|------|------|
| VDM service | `frameworks/base/services/companion/java/com/android/server/companion/virtual/VirtualDeviceManagerService.java` |
| Device impl | `frameworks/base/services/companion/java/com/android/server/companion/virtual/VirtualDeviceImpl.java` |
| Window policy | `frameworks/base/services/companion/java/com/android/server/companion/virtual/GenericWindowPolicyController.java` |
| Input controller | `frameworks/base/services/companion/java/com/android/server/companion/virtual/InputController.java` |
| Virtual touchpad | `frameworks/base/core/java/android/hardware/input/VirtualTouchpad.java` |
| Sensor controller | `frameworks/base/services/companion/java/com/android/server/companion/virtual/SensorController.java` |
| Camera controller | `frameworks/base/services/companion/java/com/android/server/companion/virtual/CameraAccessController.java` |
| Virtual camera | `frameworks/base/core/java/android/companion/virtual/camera/VirtualCamera.java` |
| Audio controller | `frameworks/base/services/companion/java/com/android/server/companion/virtual/audio/VirtualAudioController.java` |
| Computer Control (Android 17) | `frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/ComputerControlSessionProcessor.java` |
| Computer Control a11y proxy | `frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/ComputerControlAccessibilityProxy.java` |
| Generic Ranging FLP | `packages/modules/Uwb/ranging/service/java/com/android/server/ranging/location/LocationAdapter.java` |
| BLE CS TAK client | `packages/modules/Uwb/ranging/service/java/com/android/server/ranging/tak/TakClient.java` |
| UWB timesync config | `packages/modules/Uwb/framework/java/android/uwb/timesync/TimesyncConfig.java` |
| Nearby power state | `packages/modules/Connectivity/nearby/service/java/com/android/server/nearby/managers/PowerStateManager.java` |
