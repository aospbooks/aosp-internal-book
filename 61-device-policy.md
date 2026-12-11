# Chapter 61: Device Policy and Android Enterprise

Android Enterprise is the umbrella term for the collection of APIs,
infrastructure components, and management modes that allow organizations to
manage Android devices at scale.  At its core is the **Device Policy
Framework**.  This system-server subsystem is centered on
`DevicePolicyManagerService` (DPMS).  DPMS translates high-level enterprise
intentions ("require a six-digit PIN", "block the camera in the work profile")
into concrete, enforced changes across the Android stack.

This chapter traces
every major path through the real AOSP source code.  The paths start at the XML
metadata that declares an admin component.  They go through the sprawling DPMS
implementation and into the policy-engine resolution layer.  They end at the
individual subsystem enforcers that make each policy stick.

---

## 61.1  Enterprise Architecture

### 61.1.1  The Problem Space

Enterprise mobility management (EMM) must reconcile two opposing requirements:

1. **Corporate control** -- the organization needs to enforce security policies,
   deploy apps, push configurations, wipe data on loss, and audit activity.

2. **User privacy** -- employees do not want their employer to see personal
   photos, read personal messages, or track their location after hours.

Android Enterprise solves this tension in three ways.  It uses user-space
isolation (work profiles) and privilege tiers (Device Owner vs. Profile Owner).
It also uses fine-grained policy APIs (over 250 individually controllable
policies in modern AOSP).

### 61.1.2  Management Modes

Android defines four primary management modes, each offering different
trade-offs between IT control and user freedom:

```
Management Mode       | Device Ownership | Profile Ownership | Typical Scenario
----------------------|------------------|-------------------|------------------
Fully Managed         | IT org           | N/A               | Company-issued device
Work Profile (BYOD)   | Employee         | IT org            | Personal device
COPE                  | IT org           | IT org            | Company device, personal use
Legacy Device Admin   | Employee         | N/A               | Pre-Android 5.0 compatibility
```

```mermaid
graph TB
    subgraph "Fully Managed Device"
        FMD_DO[Device Owner DPC]
        FMD_SYS[System Apps]
        FMD_WORK[Enterprise Apps]
        FMD_DO --> FMD_SYS
        FMD_DO --> FMD_WORK
    end

    subgraph "Work Profile (BYOD)"
        WP_PERSONAL["Personal Profile<br/>User 0"]
        WP_MANAGED["Work Profile<br/>User 10"]
        WP_PO[Profile Owner DPC]
        WP_PERSONAL -. "cross-profile<br/>intent filters" .-> WP_MANAGED
        WP_PO --> WP_MANAGED
    end

    subgraph "COPE"
        COPE_PERSONAL["Personal Profile<br/>User 0"]
        COPE_WORK["Work Profile<br/>User 10"]
        COPE_PO["Profile Owner DPC<br/>(org-owned)"]
        COPE_PO --> COPE_WORK
        COPE_PO -. "org-owned<br/>restrictions" .-> COPE_PERSONAL
    end
```

### 61.1.3  Device Owner (DO)

A Device Owner is a Device Policy Client (DPC) app that has full management
authority over the entire device.  It is provisioned during the initial setup
wizard (or via `adb` for development).  In source terms, a Device Owner is
tracked in:

```
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/Owners.java
class Owners {
    @GuardedBy("mData")
    private final OwnersData mData;
    // mData.mDeviceOwner holds the OwnerInfo for the Device Owner
    // mData.mDeviceOwnerUserId identifies which user the DO runs as
}
```

Key characteristics:

- **Singleton**: exactly one Device Owner may exist per device.
- **Provisioning**: set during the out-of-box experience (OOBE) via NFC bump,
  QR code, zero-touch enrollment, or `adb shell dpm set-device-owner`.

- **Scope**: can set global policies (Wi-Fi, time zone, system update policy,
  factory reset protection) and per-user policies.

- **Cannot be removed**: once set, the Device Owner can only be removed by a
  factory reset (or the DO itself calling `clearDeviceOwnerApp()`).

The DPMS tracks management modes through stats logging constants:

```
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   DevicePolicyManagerService.java (line ~244-250)
import static com.android.server.devicepolicy.DevicePolicyStatsLog
    .DEVICE_POLICY_MANAGEMENT_MODE__MANAGEMENT_MODE__DEVICE_OWNER;
import static com.android.server.devicepolicy.DevicePolicyStatsLog
    .DEVICE_POLICY_MANAGEMENT_MODE__MANAGEMENT_MODE__COPE;
import static com.android.server.devicepolicy.DevicePolicyStatsLog
    .DEVICE_POLICY_MANAGEMENT_MODE__MANAGEMENT_MODE__PROFILE_OWNER;
```

### 61.1.4  Profile Owner (PO)

A Profile Owner manages a single Android user (typically a managed profile).
Unlike a Device Owner, multiple Profile Owners can coexist on a device (one
per user).  The `Owners` class stores them in an `ArrayMap` keyed by userId:

```
// OwnersData.java
// mData.mProfileOwners is ArrayMap<Integer, OwnerInfo> keyed by userId
```

When the `Owners` class loads configuration from disk, it pushes owner
information to multiple subsystems:

```java
// Owners.java, load()
void load() {
    synchronized (mData) {
        int[] usersIds =
            mUserManager.getAliveUsers().stream().mapToInt(u -> u.id).toArray();
        mData.load(usersIds);
        // ... push to DeviceStateCache, ActivityTaskManager, PackageManager
        notifyChangeLocked();
        pushDeviceOwnerUidToActivityTaskManagerLocked();
        pushProfileOwnerUidsToActivityTaskManagerLocked();
    }
}
```

### 61.1.5  COPE (Corporate-Owned, Personally-Enabled)

COPE is a hybrid mode introduced in Android 11.  The device is corporate-owned,
but there is **no Device Owner**.  A Profile Owner runs in the work profile and
is marked as the "profile owner on an organization-owned device".  That marking
grants it a limited set of powers over the personal side.  DPMS reports the COPE
management mode only when no Device Owner exists and
`isProfileOwnerOfOrganizationOwnedDevice()` is true for the work profile's
owner.

The COPE relationship is encoded in the provisioning parameters:

```java
// frameworks/base/core/java/android/app/admin/ManagedProfileProvisioningParams.java
public final class ManagedProfileProvisioningParams implements Parcelable {
    private final boolean mOrganizationOwnedProvisioning;
    // When true, the profile owner gains elevated privileges over
    // the personal profile (e.g., suspending personal apps).
}
```

The owner type tracking in `UserManagerInternal` distinguishes the three cases:

```java
// Referenced by DevicePolicyManagerService.java
import static com.android.server.pm.UserManagerInternal.OWNER_TYPE_DEVICE_OWNER;
import static com.android.server.pm.UserManagerInternal.OWNER_TYPE_PROFILE_OWNER;
import static com.android.server.pm.UserManagerInternal
    .OWNER_TYPE_PROFILE_OWNER_OF_ORGANIZATION_OWNED_DEVICE;
```

### 61.1.6  BYOD (Bring Your Own Device)

In BYOD mode, the device belongs to the employee.  Only a work profile is
created, and the Profile Owner manages only that profile.  The IT admin has no
control over the personal side.  This is the most privacy-respecting
management mode.

### 61.1.7  Management Mode Decision Flow

```mermaid
flowchart TD
    START([Device Setup Begins])
    Q1{Who owns the device?}
    Q2{Personal use needed?}
    Q3{Work profile only?}

    START --> Q1
    Q1 -- "Organization" --> Q2
    Q1 -- "Employee" --> Q3

    Q2 -- "Yes" --> COPE["COPE Mode<br/>Org-owned PO in work profile"]
    Q2 -- "No" --> FULLY["Fully Managed<br/>Device Owner only"]

    Q3 -- "Yes" --> BYOD["Work Profile / BYOD<br/>PO in managed profile"]
    Q3 -- "No" --> LEGACY["Legacy Device Admin<br/>Deprecated"]

    style COPE fill:#f9f,stroke:#333,stroke-width:2px
    style FULLY fill:#bbf,stroke:#333,stroke-width:2px
    style BYOD fill:#bfb,stroke:#333,stroke-width:2px
    style LEGACY fill:#fbb,stroke:#333,stroke-width:2px
```

### 61.1.8  Management Modes in Detail: Policy Scope Matrix

The following matrix shows which DPM APIs are available under each management
mode.  Understanding these scopes is essential when building a DPC.

```
API Category             | DO   | PO (BYOD) | PO (COPE) | Legacy Admin
-------------------------|------|-----------|-----------|-------------
Password quality         | Yes  | Work only | Work+Dev  | Yes
Camera disable           | Yes  | Work only | Work+Dev  | Yes
Screen capture disable   | Yes  | Work only | Work only | No
Wi-Fi configuration      | Yes  | No        | No        | No
System update policy     | Yes  | No        | No        | No
Factory reset            | Yes  | Profile   | Profile   | Yes
Lock now                 | Yes  | Work lock | Both      | Yes
Install CA cert          | Yes  | Work only | Work only | No
Security logging         | Yes  | No        | Yes       | No
Network logging          | Yes  | No        | Yes       | No
Personal app suspension  | N/A  | No        | Yes       | No
Always-on VPN            | Yes  | Work only | Work only | No
Cross-profile policies   | N/A  | Yes       | Yes       | No
Lock task mode           | Yes  | Yes       | Yes       | No
App restrictions         | Yes  | Work only | Work only | No
USB data signaling       | Yes  | No        | No        | No
```

### 61.1.9  Android Enterprise Feature Evolution

Android Enterprise capabilities have evolved significantly across platform
versions:

```
Android Version | Key Enterprise Features
----------------|------------------------
5.0 (Lollipop)  | Work profiles, Profile Owner, Device Owner
6.0 (M)         | COSU (Corporate-Owned Single-Use), always-on VPN
7.0 (Nougat)    | Network logging, security logging, DPC transfer
8.0 (Oreo)      | Ephemeral users, mandatory backup, companion DPC
9.0 (Pie)       | Compliance, QR provisioning improvements
10              | Work profile provisioning improvements, manual system update installation
11              | COPE (organization-owned managed profile), personal app suspension
12              | Compliance acknowledgement, privacy dashboard
13              | Role-based management, fine-grained permissions
14              | DevicePolicyEngine, multi-admin resolution
15              | Enhanced MTE, audit logging, device theft API
16              | Content protection policy, system authority admins
17              | Advanced Protection coexistence, multi-user managed provisioning
17 QPR2         | Per-user security logging, DataLeakPrevention, supervision limits, managed Wi-Fi
```

Android 16 added a tri-state content-protection policy
(`setContentProtectionPolicy`) and the `system:` authority prefix that lets
trusted platform services act as policy-engine admins. Android 17 builds on
that foundation.  Advanced Protection Mode (AAPM) drives several
device policies (MTE, USB, install-unknown-sources, debugging features) as a *system admin*.  A
multi-user managed-device provisioning flow lands for headless deployments.  Android 17 QPR2
adds per-user `SecurityLogMonitor` buffers, `DataLeakPreventionService`, supervision app limits,
and streamlined connectivity policies (sections 61.8 and 61.9).

### 61.1.10  Headless System User Mode

Modern Android supports headless system user mode, particularly relevant for
automotive and multi-user scenarios.  The `DeviceAdminInfo` class defines
three headless modes:

```java
// frameworks/base/core/java/android/app/admin/DeviceAdminInfo.java
public static final int HEADLESS_DEVICE_OWNER_MODE_UNSUPPORTED = 0;
public static final int HEADLESS_DEVICE_OWNER_MODE_AFFILIATED = 1;
public static final int HEADLESS_DEVICE_OWNER_MODE_SINGLE_USER = 2;
```

In affiliated mode, a Profile Owner is automatically added to all users
other than the system user (where the Device Owner runs).  In single-user
mode, the Device Owner is provisioned into the first secondary user, and
creation of additional secondary users is blocked.

---

## 61.2  DevicePolicyManagerService

### 61.2.1  Overview and Class Hierarchy

`DevicePolicyManagerService` is one of the largest system services in AOSP
(`frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java`).
It implements the `IDevicePolicyManager` AIDL interface and runs inside the
system server process.

```mermaid
classDiagram
    class IDevicePolicyManager {
        <<interface>>
        +setPasswordQuality()
        +setCameraDisabled()
        +wipeData()
        +addCrossProfileIntentFilter()
        +setApplicationRestrictions()
        +createAndProvisionManagedProfile()
        ... 250+ methods ...
    }

    class DevicePolicyManagerService {
        -DeviceAdmins mDeviceAdmins
        -DevicePolicyEngine mDevicePolicyEngine
        -SecurityLogMonitor mSecurityLogMonitor
        -NetworkLogger mNetworkLogger
        -CertificateMonitor mCertificateMonitor
        +systemReady()
    }

    class DeviceAdmins {
        -Owners mOwners
        -SparseArray~DevicePolicyData~ mUserData
        +getOwners()
        +getUserData()
    }

    class DevicePolicyManager {
        -IDevicePolicyManager mService
        +setPasswordQuality()
        +setCameraDisabled()
        +wipeData()
    }

    class DevicePolicyEngine {
        -Map localPolicies
        -Map globalPolicies
        +setLocalPolicy()
        +setGlobalPolicy()
        +resolvePolicy()
    }

    class Owners {
        -OwnersData mData
        +hasDeviceOwner()
        +hasProfileOwner()
        +load()
    }

    class ActiveAdmin {
        +DeviceAdminInfo info
        +PasswordPolicy mPasswordPolicy
        +boolean disableCamera
        +boolean disableScreenCapture
        +int disabledKeyguardFeatures
    }

    IDevicePolicyManager <|.. DevicePolicyManagerService
    DevicePolicyManager --> IDevicePolicyManager : Binder proxy
    DevicePolicyManagerService --> DevicePolicyEngine
    DevicePolicyManagerService --> DeviceAdmins
    DeviceAdmins --> Owners
    DevicePolicyManagerService --> ActiveAdmin
```

Source file locations:

| Component | Path |
|-----------|------|
| AIDL interface | `frameworks/base/core/java/android/app/admin/IDevicePolicyManager.aidl` |
| Client API | `frameworks/base/core/java/android/app/admin/DevicePolicyManager.java` |
| Service impl | `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java` |
| Policy engine | `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyEngine.java` |
| Owner tracking | `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/Owners.java` |
| Admin state | `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/ActiveAdmin.java` |
| Per-user data | `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyData.java` |

### 61.2.2  DPMS Internal Architecture

Before diving into boot, it helps to see the internal components of DPMS
and how they relate:

```mermaid
graph TB
    subgraph "DevicePolicyManagerService"
        CORE["Core DPMS Logic"]

        subgraph "State Management"
            OWNERS["Owners<br/>DO/PO tracking"]
            DPD["DevicePolicyData<br/>per-user state"]
            AA["ActiveAdmin<br/>per-admin policies"]
        end

        subgraph "Policy Engine"
            ENGINE[DevicePolicyEngine]
            PDEF["PolicyDefinition<br/>Policies + user restrictions"]
            RESOLVE["Resolution Mechanisms<br/>MostRestrictive / TopPriority"]
            ENFORCE["PolicyEnforcerCallbacks<br/>subsystem enforcement"]
        end

        subgraph "Monitoring"
            SECLOG["SecurityLogMonitor<br/>security events"]
            NETLOG["NetworkLogger<br/>DNS/TCP events"]
            CERTMON["CertificateMonitor<br/>CA certs"]
        end

        subgraph "Caching"
            DPCACHE["DevicePolicyCacheImpl<br/>fast reads"]
            DSCACHE["DeviceStateCacheImpl<br/>ownership state"]
        end

        subgraph "Utilities"
            PSH["PersonalAppsSuspensionHelper<br/>COPE suspend logic"]
            ESID["EnterpriseSpecificIdCalc<br/>privacy-preserving ID"]
            BUG["RemoteBugreportManager<br/>remote diagnostics"]
            FACT["FactoryResetter<br/>wipe logic"]
        end
    end

    CORE --> OWNERS
    CORE --> DPD
    CORE --> AA
    CORE --> ENGINE
    ENGINE --> PDEF
    ENGINE --> RESOLVE
    ENGINE --> ENFORCE
    CORE --> SECLOG
    CORE --> NETLOG
    CORE --> CERTMON
    CORE --> DPCACHE
    CORE --> DSCACHE
```

The separation into these components reflects years of refactoring.  The
original DPMS was a single monolithic class; the engine, monitors, and
helpers were extracted to improve maintainability and testability.

### 61.2.3  Service Registration and Boot

DPMS is registered as a system service by `SystemServer`.  Its boot lifecycle
follows the standard `SystemService` phases:

```mermaid
sequenceDiagram
    participant SS as SystemServer
    participant DPMS as DevicePolicyManagerService
    participant Owners as Owners
    participant Engine as DevicePolicyEngine

    SS->>DPMS: new DevicePolicyManagerService(context)
    DPMS->>Owners: new Owners(...)
    DPMS->>Engine: new DevicePolicyEngine(...)
    DPMS->>DPMS: loadOwners()
    Note over DPMS: Constructor also registers the broadcast receivers

    SS->>DPMS: onBootPhase(PHASE_LOCK_SETTINGS_READY)
    Note over DPMS: systemReady(phase) dispatches every phase
    DPMS->>DPMS: onLockSettingsReady() + loadAdminDataAsync()

    SS->>DPMS: onBootPhase(PHASE_ACTIVITY_MANAGER_READY)
    DPMS->>Engine: reapplyAllPoliciesOnBootLocked()
    DPMS->>DPMS: migrate pre-engine policies if needed

    SS->>DPMS: onBootPhase(PHASE_BOOT_COMPLETED)
    DPMS->>DPMS: factoryResetIfDelayedEarlier()
    DPMS->>DPMS: ensureDeviceOwnerUserStarted()
```

Upon `PHASE_BOOT_COMPLETED`, the service handles any delayed factory resets
and makes sure the Device Owner user is started:

```java
// DevicePolicyManagerService.java, systemReady(int phase)
case SystemService.PHASE_BOOT_COMPLETED:
    // Ideally it should be done earlier, but currently it relies on
    // RecoverySystem, which would hang on earlier phases
    factoryResetIfDelayedEarlier();
    ensureDeviceOwnerUserStarted();
    break;
```

### 61.2.4  The Admin Component Model

An admin component is a `BroadcastReceiver` subclass that extends
`DeviceAdminReceiver`.  The system discovers it through manifest declarations:

```xml
<!-- Example: DPC app's AndroidManifest.xml -->
<receiver
    android:name=".MyDeviceAdminReceiver"
    android:permission="android.permission.BIND_DEVICE_ADMIN">
    <meta-data
        android:name="android.app.device_admin"
        android:resource="@xml/device_admin" />
    <intent-filter>
        <action android:name="android.app.action.DEVICE_ADMIN_ENABLED" />
    </intent-filter>
</receiver>
```

The referenced XML resource declares which policies the admin requires:

```xml
<!-- res/xml/device_admin.xml -->
<device-admin xmlns:android="http://schemas.android.com/apk/res/android">
    <uses-policies>
        <limit-password />
        <watch-login />
        <reset-password />
        <force-lock />
        <wipe-data />
        <encrypted-storage />
        <disable-camera />
        <disable-keyguard-features />
    </uses-policies>
</device-admin>
```

These policy tags map directly to constants in `DeviceAdminInfo`:

```java
// frameworks/base/core/java/android/app/admin/DeviceAdminInfo.java
public static final int USES_POLICY_LIMIT_PASSWORD = 0;
public static final int USES_POLICY_WATCH_LOGIN = 1;
public static final int USES_POLICY_RESET_PASSWORD = 2;
public static final int USES_POLICY_FORCE_LOCK = 3;
public static final int USES_POLICY_WIPE_DATA = 4;
public static final int USES_POLICY_SETS_GLOBAL_PROXY = 5;
public static final int USES_POLICY_EXPIRE_PASSWORD = 6;
public static final int USES_ENCRYPTED_STORAGE = 7;
public static final int USES_POLICY_DISABLE_CAMERA = 8;
public static final int USES_POLICY_DISABLE_KEYGUARD_FEATURES = 9;
```

### 61.2.5  ActiveAdmin: Per-Admin State

When an admin component is activated (either as a device admin, profile owner,
or device owner), DPMS creates an `ActiveAdmin` object.  The object stores the
complete policy state for that admin:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/ActiveAdmin.java
class ActiveAdmin {
    DeviceAdminInfo info;
    PasswordPolicy mPasswordPolicy;
    boolean disableCamera;
    boolean disableScreenCapture;
    boolean disableCallerId;
    boolean disableContactsSearch;
    boolean disableBluetoothContactSharing;
    int disabledKeyguardFeatures;
    long maximumTimeToUnlock;
    int maximumFailedPasswordsForWipe;
    boolean encryptionRequested;
    boolean testOnlyAdmin;
    // ... dozens more policy fields
}
```

The `ActiveAdmin` class contains serialization tags for persisting every
policy field to XML:

```java
// ActiveAdmin.java
private static final String TAG_DISABLE_KEYGUARD_FEATURES = "disable-keyguard-features";
private static final String TAG_DISABLE_CAMERA = "disable-camera";
private static final String TAG_DISABLE_CALLER_ID = "disable-caller-id";
private static final String TAG_DISABLE_CONTACTS_SEARCH = "disable-contacts-search";
private static final String TAG_DISABLE_BLUETOOTH_CONTACT_SHARING =
    "disable-bt-contacts-sharing";
private static final String TAG_DISABLE_SCREEN_CAPTURE = "disable-screen-capture";
private static final String TAG_DISABLE_ACCOUNT_MANAGEMENT = "disable-account-management";
private static final String TAG_ENCRYPTION_REQUESTED = "encryption-requested";
private static final String TAG_MAX_FAILED_PASSWORD_WIPE = "max-failed-password-wipe";
private static final String TAG_MAX_TIME_TO_UNLOCK = "max-time-to-unlock";
private static final String TAG_PASSWORD_QUALITY = "password-quality";
private static final String TAG_MIN_PASSWORD_LENGTH = "min-password-length";
// ... many more
```

### 61.2.6  DevicePolicyData: Per-User State

Beyond individual admin state, DPMS maintains per-user data in
`DevicePolicyData`:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   DevicePolicyData.java
class DevicePolicyData {
    private static final String TAG_ACCEPTED_CA_CERTIFICATES = "accepted-ca-certificate";
    private static final String TAG_LOCK_TASK_COMPONENTS = "lock-task-component";
    private static final String TAG_LOCK_TASK_FEATURES = "lock-task-features";
    private static final String TAG_STATUS_BAR = "statusbar";
    private static final String TAG_APPS_SUSPENDED = "apps-suspended";
    private static final String TAG_SECONDARY_LOCK_SCREEN = "secondary-lock-screen";
    private static final String TAG_AFFILIATION_ID = "affiliation-id";
    private static final String TAG_LAST_SECURITY_LOG_RETRIEVAL = "last-security-log-retrieval";
    private static final String TAG_LAST_BUG_REPORT_REQUEST = "last-bug-report-request";
    private static final String TAG_LAST_NETWORK_LOG_RETRIEVAL = "last-network-log-retrieval";
    // ...
}
```

Per-user data includes:

- **Lock task mode configuration** (allowed packages, features).
- **Accepted CA certificates** installed by the admin.
- **Affiliation IDs** used to determine if users are affiliated.
- **Factory reset tracking** (pending flags, reason).
- **Password token handle** for escrow tokens.

The data is persisted to XML files in each user's system directory:

```
/data/system/users/<userId>/device_policies.xml
/data/system/device_owner_2.xml
```

### 61.2.7  The DevicePolicyEngine: Multi-Admin Policy Resolution

Starting in Android 14, AOSP introduced the `DevicePolicyEngine` to handle
scenarios where multiple management admins set conflicting policies.  This is
critical for the coexistence of Device Owner, Profile Owner, and role-based
admins.

```mermaid
graph LR
    subgraph "Multiple Admins"
        A1["DPC Admin<br/>Camera Disabled: true"]
        A2["Role Admin<br/>Camera Disabled: false"]
        A3["Device Admin<br/>Camera Disabled: true"]
    end

    subgraph "DevicePolicyEngine"
        RESOLVE["Resolution Mechanism<br/>MostRestrictive / TopPriority"]
    end

    subgraph "Resolved Policy"
        RESULT["Camera Disabled: true<br/>Most restrictive wins"]
    end

    A1 --> RESOLVE
    A2 --> RESOLVE
    A3 --> RESOLVE
    RESOLVE --> RESULT
```

The engine stores policies at two scopes:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   DevicePolicyEngine.java
final class DevicePolicyEngine {
    // Map of <userId, Map<policyKey, policyState>>
    @GuardedBy("mLock")
    private final Map<Integer, Map<PolicyKey, PolicyState<?>>> mLocalPolicies;

    // Map of <policyKey, policyState>
    @GuardedBy("mLock")
    private final Map<PolicyKey, PolicyState<?>> mGlobalPolicies;
}
```

### 61.2.8  Resolution Mechanisms

Each policy definition declares a resolution mechanism that determines how
conflicting values from multiple admins are reconciled:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   PolicyDefinition.java
public static final MostRestrictive<Boolean> FALSE_MORE_RESTRICTIVE =
    new MostRestrictive<>(
        List.of(new BooleanPolicyValue(false), new BooleanPolicyValue(true)));

static final MostRestrictive<Boolean> TRUE_MORE_RESTRICTIVE =
    new MostRestrictive<>(
        List.of(new BooleanPolicyValue(true), new BooleanPolicyValue(false)));
```

Every resolution mechanism implements the `ResolutionMechanism<V>` interface (`ResolutionMechanism.java:26`).
The Android 17 tree ships eight implementations (all in the
`com.android.server.devicepolicy` package).  Seven are concrete classes.  The eighth is
the abstract `ListUnion<T>`, which is instantiated through its STRING and
PACKAGE variants.  `LeastRecent` and `ListUnion` were added in Android 17:

| Mechanism | Source file | Description | Example Policy |
|-----------|-------------|-------------|----------------|
| `MostRestrictive<V>` | `MostRestrictive.java` | The most restrictive value (per a declared ordering) wins | Camera disable, screen capture disable |
| `TopPriority<V>` | `TopPriority.java` | Highest-priority admin (per an authority priority list) wins | Lock task, persistent preferred activity |
| `MostRecent<V>` | `MostRecent.java` | The most recently set value wins | Per-admin settings without a strict ordering |
| `LeastRecent<V>` | `LeastRecent.java` | The earliest set value wins (new in 17) | First-writer-wins policies |
| `PackageSetUnion` | `PackageSetUnion.java` | Union of all admins' package sets | User-control disabled packages |
| `ListUnion<T>` | `ListUnion.java` | Union of all admins' list values (abstract, new in 17) | Permitted-input-method style lists |
| `FlagUnion` | `FlagUnion.java` | Bitwise OR of all admins' integer flags | Keyguard feature disable flags |
| `StringSetIntersection` | `StringSetIntersection.java` | Intersection of all admins' string sets | Cross-profile widget providers |

Example: Security logging is resolved with `TRUE_MORE_RESTRICTIVE`, meaning
if any admin enables security logging, it stays enabled:

```java
// PolicyDefinition.java
static PolicyDefinition<Boolean> SECURITY_LOGGING = new PolicyDefinition<>(
    new NoArgsPolicyKey(DevicePolicyIdentifiers.SECURITY_LOGGING_POLICY),
    TRUE_MORE_RESTRICTIVE,
    POLICY_FLAG_GLOBAL_ONLY_POLICY,
    PolicyEnforcerCallbacks::enforceSecurityLogging,
    new BooleanPolicySerializer());
```

### 61.2.9  Policy Flags

Each `PolicyDefinition` carries flags that control its scope and behavior:

```java
// PolicyDefinition.java
static final int POLICY_FLAG_NONE = 0;
public static final int POLICY_FLAG_GLOBAL_ONLY_POLICY = 1;
public static final int POLICY_FLAG_LOCAL_ONLY_POLICY = 1 << 1;
static final int POLICY_FLAG_INHERITABLE = 1 << 2;
static final int POLICY_FLAG_NON_COEXISTABLE_POLICY = 1 << 3;
static final int POLICY_FLAG_USER_RESTRICTION_POLICY = 1 << 4;
static final int POLICY_FLAG_SKIP_ENFORCEMENT_IF_UNCHANGED = 1 << 5;
private static final int POLICY_FLAG_PACKAGE_POLICY = 1 << 6;
```

- **GLOBAL_ONLY**: the policy applies device-wide (e.g., auto time zone).
- **LOCAL_ONLY**: the policy applies per-user (e.g., permission grants).
- **INHERITABLE**: child profiles inherit the policy from their parent.
- **NON_COEXISTABLE**: admin values are kept separate (e.g., app restrictions).
- **USER_RESTRICTION**: marks user-restriction policies for special handling.
- **SKIP_ENFORCEMENT_IF_UNCHANGED**: skips the enforcer callback when the
  resolved value did not change, avoiding redundant downstream work.
- **PACKAGE_POLICY**: marks package-scoped policies whose enforcement callback
  only takes effect on installed packages; the callback is re-applied when the
  package is (re)installed.

### 61.2.10  EnforcingAdmin: Admin Identity in the Policy Engine

The `EnforcingAdmin` class models the identity of an admin within the policy
engine.  On the Android 17 tree it recognizes four authority kinds, encoded as
constant strings (or string prefixes):

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   EnforcingAdmin.java
public final class EnforcingAdmin {
    public static final String ROLE_AUTHORITY_PREFIX = "role:";
    public static final String SYSTEM_AUTHORITY_PREFIX = "system:";
    public static final String DPC_AUTHORITY = "enterprise";
    public static final String DEVICE_ADMIN_AUTHORITY = "device_admin";

    private final ComponentName mComponentName;
    private final AdminKey mAdminKey;
    private Set<String> mAuthorities;
    private final boolean mIsRoleAuthority;
}
```

The earlier `DevicePolicyEngine` design keyed admins by `<packageName, userId>`.
Android 16/17 refactored that into a sealed `AdminKey` hierarchy
(`AdminKey.Package`, `AdminKey.Legacy`, `AdminKey.System`).  With this
hierarchy, an enterprise/role admin, a legacy device admin, and a system admin
can never collide, even when they share a package name.  Static factory methods build the
appropriate identity for each authority:

```java
static EnforcingAdmin createEnterpriseEnforcingAdmin(
        ComponentName componentName, int userId) {
    return new EnforcingAdmin(
        new AdminKey.Package(userId, componentName.getPackageName()),
        componentName, /* isRoleAuthority */ false,
        new HashSet<>(Set.of(DPC_AUTHORITY)));
}

static EnforcingAdmin createDeviceAdminEnforcingAdmin(
        ComponentName componentName, int userId) {
    return new EnforcingAdmin(
        new AdminKey.Legacy(userId, componentName),
        componentName, /* isRoleAuthority */ false,
        new HashSet<>(Set.of(DEVICE_ADMIN_AUTHORITY)));
}

static EnforcingAdmin createSystemEnforcingAdmin(String systemEntity) {
    return new EnforcingAdmin(
        new AdminKey.System(systemEntity),
        /* componentName */ null, /* isRoleAuthority */ false,
        getSystemAuthority(systemEntity));
}
```

The fourth factory, `createRoleEnforcingAdmin`, takes only a package name and
user (no `ComponentName`) and resolves the package's held roles into a set of
`role:<roleName>` authorities.  The `SYSTEM_AUTHORITY_PREFIX` (`"system:"`) and
`createSystemEnforcingAdmin` path are the load-bearing addition.  They let
trusted platform services set device policies through the same engine that DPCs
use.  These services do not need to be DPCs.  The most notable one is Advanced
Protection Mode (section 61.8.28).

Parsing of a persisted authority string back
into an `android.app.admin.Authority` instance lives in
`getParcelableAuthority`.  It maps `"enterprise"` to `DpcAuthority`, `"device_admin"` to
`DeviceAdminAuthority`, a `role:` prefix to `RoleAuthority`, and a `system:`
prefix to `SystemAuthority`.

### 61.2.11  Permission Model for Policy APIs

Starting in Android 13, many DPM APIs transitioned from requiring a specific
admin `ComponentName` to using fine-grained permissions.  The DPMS imports
dozens of `MANAGE_DEVICE_POLICY_*` permissions:

```java
// DevicePolicyManagerService.java (lines 19-49)
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_ACCOUNT_MANAGEMENT;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_APPS_CONTROL;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_APP_RESTRICTIONS;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_CAMERA;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_CERTIFICATES;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_FACTORY_RESET;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_INPUT_METHODS;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_KEYGUARD;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_LOCK;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_LOCK_CREDENTIALS;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_LOCK_TASK;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_SCREEN_CAPTURE;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_SECURITY_LOGGING;
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_WIPE_DATA;
// ... and many more
```

This allows non-DPC apps (such as role holders) to manage specific policies
without being a full Device Owner or Profile Owner.

### 61.2.12  Delegation: Sharing Admin Capabilities

A Device Owner or Profile Owner can delegate specific management capabilities
to other apps without granting them full admin status:

```java
// DevicePolicyManager.java
public static final String DELEGATION_APP_RESTRICTIONS = "delegation-app-restrictions";
public static final String DELEGATION_BLOCK_UNINSTALL = "delegation-block-uninstall";
public static final String DELEGATION_CERT_INSTALL = "delegation-cert-install";
public static final String DELEGATION_CERT_SELECTION = "delegation-cert-selection";
public static final String DELEGATION_ENABLE_SYSTEM_APP = "delegation-enable-system-app";
public static final String DELEGATION_INSTALL_EXISTING_PACKAGE =
    "delegation-install-existing-package";
public static final String DELEGATION_KEEP_UNINSTALLED_PACKAGES =
    "delegation-keep-uninstalled-packages";
public static final String DELEGATION_NETWORK_LOGGING = "delegation-network-logging";
public static final String DELEGATION_PACKAGE_ACCESS = "delegation-package-access";
public static final String DELEGATION_PERMISSION_GRANT = "delegation-permission-grant";
public static final String DELEGATION_SECURITY_LOGGING = "delegation-security-logging";
```

Delegated apps receive the `DelegatedAdminReceiver` callbacks:

```java
// frameworks/base/core/java/android/app/admin/DelegatedAdminReceiver.java
public class DelegatedAdminReceiver extends BroadcastReceiver {
    // Receives callbacks for delegated operations like
    // network logging, security logging, certificate selection
}
```

### 61.2.13  Policy Persistence and XML Format

DPMS persists all policy state to XML files.  Understanding the XML format
is essential for debugging and for reading the `dumpsys device_policy` output.

**Device Owner file** (`/data/system/device_owner_2.xml`):

```xml
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<root>
    <device-owner
        package="com.example.dpc"
        name="Enterprise DPC"
        component="com.example.dpc/.MyDeviceAdminReceiver"
        userRestrictionsMigrated="true" />
    <device-owner-context userId="0" />
</root>
```

**Per-user policy file** (`/data/system/users/<userId>/device_policies.xml`):

```xml
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<policies setup-complete="true" provisioning-state="3"
    permission-policy="0" device-paired="true"
    new-user-disclaimer="not_needed">
    <admin name="com.example.dpc/.MyDeviceAdminReceiver">
        <policies flags="255" />
        <password-quality value="327680" />
        <min-password-length value="6" />
        <password-history-length value="3" />
        <max-time-to-unlock value="300000" />
        <max-failed-password-wipe value="10" />
        <disable-camera value="true" />
        <disable-keyguard-features value="56" />
        <disable-screen-capture value="true" />
        <encryption-requested value="true" />
    </admin>
    <lock-task-component value="com.example.kiosk" />
    <lock-task-features value="16" />
    <affiliation-id id="enterprise-corp-123" />
</policies>
```

Key attributes in the policy XML:

| XML Tag | Description |
|---------|-------------|
| `password-quality` | Password quality level (hex-encoded constant) |
| `min-password-length` | Minimum password length |
| `max-time-to-unlock` | Maximum idle time before lock (milliseconds) |
| `max-failed-password-wipe` | Wipe after N failed attempts |
| `disable-camera` | Camera disabled flag |
| `disable-keyguard-features` | Bitmask of disabled keyguard features |
| `lock-task-component` | Allowed lock task packages |
| `affiliation-id` | Enterprise affiliation identifier |

### 61.2.14  Caller Identity and Permission Checking

Every DPM API call goes through rigorous caller identity verification.
The `CallerIdentity` class captures the calling context:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   CallerIdentity.java
// Captures: calling UID, PID, package name, user ID
// Used to verify the caller is an active admin, DO, PO, or has
// the required MANAGE_DEVICE_POLICY_* permission
```

The typical permission check flow:

```mermaid
flowchart TD
    API[DPM API Called]
    CHECK1{"Is caller the<br/>admin component?"}
    CHECK2{Is caller DO?}
    CHECK3{Is caller PO?}
    CHECK4{"Has MANAGE_DEVICE_POLICY_*<br/>permission?"}
    CHECK5{"Is delegated<br/>admin?"}
    ALLOW[Allow]
    DENY[SecurityException]

    API --> CHECK1
    CHECK1 -- Yes --> ALLOW
    CHECK1 -- No --> CHECK2
    CHECK2 -- Yes --> ALLOW
    CHECK2 -- No --> CHECK3
    CHECK3 -- Yes --> ALLOW
    CHECK3 -- No --> CHECK4
    CHECK4 -- Yes --> ALLOW
    CHECK4 -- No --> CHECK5
    CHECK5 -- Yes --> ALLOW
    CHECK5 -- No --> DENY
```

### 61.2.15  Thread Safety and Locking

DPMS uses a global lock object for synchronization:

```java
// DevicePolicyManagerService.java
// getLockObject() returns the main synchronization lock
// Many methods are synchronized on this lock to ensure consistency
```

The `Owners` class uses its own lock (`mData`) to protect ownership data.
The `DevicePolicyEngine` uses `mLock` for policy state.  Care must be taken
to avoid deadlocks when acquiring multiple locks.

### 61.2.16  Policy Enforcement Flow

When an admin calls a DPM API, the request flows through several layers:

```mermaid
sequenceDiagram
    participant DPC as DPC App
    participant DPM as DevicePolicyManager (client)
    participant Binder as Binder IPC
    participant DPMS as DevicePolicyManagerService
    participant Engine as DevicePolicyEngine
    participant CB as PolicyEnforcerCallbacks
    participant SYS as Target Subsystem

    DPC->>DPM: setCameraDisabled(admin, true)
    DPM->>Binder: transact(SET_CAMERA_DISABLED)
    Binder->>DPMS: setCameraDisabled(admin, true)

    DPMS->>DPMS: checkCallerPermission()
    DPMS->>DPMS: validateAdminComponent()

    DPMS->>Engine: setLocalPolicy(CAMERA_DISABLED, admin, true)
    Engine->>Engine: resolve(MostRestrictive)
    Engine->>CB: enforcePolicy(resolvedValue)
    CB->>SYS: Apply to DevicePolicyCache

    DPMS->>DPMS: saveSettingsLocked()
    DPMS-->>DPC: return
```

### 61.2.17  Binder Caches

DPMS uses `IpcDataCache` to avoid repeated Binder calls for frequently
queried policy states.  The `DevicePolicyCacheImpl` class provides an
in-process cache for common queries:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   DevicePolicyCacheImpl.java
// Caches: screen-capture-disallowed users, password quality, permission
// policy, launcher shortcut overrides, sensors-permission grant, and
// content protection policy
```

When ownership changes, the cache is explicitly invalidated:

```java
// Owners.java
private void pushToDevicePolicyManager() {
    DevicePolicyManagerService.invalidateBinderCaches();
}
```

---

## 61.3  Work Profiles

### 61.3.1  Conceptual Model

A work profile is an Android managed profile -- a separate user space that
runs on the same device as the personal profile.  It has its own:

- App instances (separate copies of apps)
- Data directory (`/data/user/<profileUserId>/`)
- Contacts database
- Calendar storage
- Notification shade section
- Separate encryption keys (with File-Based Encryption)

The work profile appears to the user as a "Work" tab in the launcher and a
briefcase badge on work app icons.

```mermaid
graph TB
    subgraph "Android Device"
        subgraph "User 0 - Personal"
            PA1[Personal Gmail]
            PA2[Personal Photos]
            PA3[Personal Browser]
            PD["/data/user/0/"]
        end

        subgraph "User 10 - Work Profile"
            WA1[Work Gmail]
            WA2[Work Drive]
            WA3[Work Slack]
            WD["/data/user/10/"]
            PO[Profile Owner DPC]
        end

        CROSS["Cross-Profile<br/>Intent Filters"]
        PA1 -. "View work contact" .-> CROSS
        CROSS -. "Resolve in work" .-> WA1
    end
```

### 61.3.2  Managed Profile Creation

Work profiles are created through the `DevicePolicyManager` API.  The
primary entry point is `createAndProvisionManagedProfile()`:

```java
// DevicePolicyManager.java
// @SystemApi
public UserHandle createAndProvisionManagedProfile(
    @NonNull ManagedProfileProvisioningParams provisioningParams)
    throws ProvisioningException { ... }
```

The provisioning parameters control the profile setup:

```java
// ManagedProfileProvisioningParams.java
public final class ManagedProfileProvisioningParams implements Parcelable {
    @NonNull private final ComponentName mProfileAdminComponentName;
    @NonNull private final String mOwnerName;
    @Nullable private final String mProfileName;
    @Nullable private final Account mAccountToMigrate;
    private final boolean mLeaveAllSystemAppsEnabled;
    private final boolean mOrganizationOwnedProvisioning;
    private final boolean mKeepAccountOnMigration;
    @NonNull private final PersistableBundle mAdminExtras;
}
```

On the server side, DPMS orchestrates the creation:

```mermaid
sequenceDiagram
    participant DPC as DPC App
    participant DPMS as DPMS
    participant UM as UserManager
    participant PM as PackageManager
    participant PO as ProfileOwner

    DPC->>DPMS: createAndProvisionManagedProfile(params)

    DPMS->>DPMS: checkCanExecuteOrThrowUnsafe()<br/>Verify preconditions

    DPMS->>DPMS: onCreateAndProvisionManagedProfileStarted()

    DPMS->>UM: createProfileForUser()<br/>Create managed profile user

    DPMS->>PM: installExistingPackageAsUser()<br/>Install DPC in profile

    DPMS->>DPMS: setProfileOwnerOnOrganizationOwnedDevice()<br/>or setActiveAdmin()

    DPMS->>DPMS: enableNonRequiredApps()

    DPMS->>DPMS: setUserProvisioningState(FINALIZED)

    DPMS->>DPMS: onCreateAndProvisionManagedProfileCompleted()

    DPMS-->>DPC: return UserHandle of new profile
```

The DPMS implementation validates numerous preconditions before creating
the profile:

```java
// DevicePolicyManagerService.java, createAndProvisionManagedProfile()
@Override
public UserHandle createAndProvisionManagedProfile(
        @NonNull ManagedProfileProvisioningParams provisioningParams,
        @NonNull String callerPackage) {
    Objects.requireNonNull(provisioningParams, "provisioningParams is null");
    Objects.requireNonNull(callerPackage, "callerPackage is null");
    // ... permission checks, precondition validation, profile creation
}
```

### 61.3.3  Profile Provisioning Preconditions

DPMS checks extensive preconditions before allowing profile creation.  The
status codes reveal what can go wrong:

```java
// DevicePolicyManager.java
public static final int STATUS_OK = 0;
public static final int STATUS_HAS_DEVICE_OWNER = 1;
public static final int STATUS_USER_HAS_PROFILE_OWNER = 2;
public static final int STATUS_USER_NOT_RUNNING = 3;
public static final int STATUS_USER_SETUP_COMPLETED = 4;
public static final int STATUS_ACCOUNTS_NOT_EMPTY = 6;
public static final int STATUS_NOT_SYSTEM_USER = 7;
public static final int STATUS_MANAGED_USERS_NOT_SUPPORTED = 9;
public static final int STATUS_CANNOT_ADD_MANAGED_PROFILE = 11;
// ... and more
```

### 61.3.4  Cross-Profile Intent Filters

Cross-profile intent filters control which intents can be resolved across
the work/personal boundary.  The DPC configures them through:

```java
// DevicePolicyManager.java
public static final int FLAG_PARENT_CAN_ACCESS_MANAGED = 0x0001;
public static final int FLAG_MANAGED_CAN_ACCESS_PARENT = 0x0002;

@RequiresPermission(value = MANAGE_DEVICE_POLICY_PROFILE_INTERACTION,
                     conditional = true)
public void addCrossProfileIntentFilter(
    @Nullable ComponentName admin, IntentFilter filter, int flags) { ... }
```

When a personal app fires an intent that matches a cross-profile filter,
the system resolves it in the work profile. The reverse direction also
exists, depending on the flags.

Common cross-profile intent filter scenarios:

```mermaid
graph LR
    subgraph "Personal Profile"
        PHONE[Phone Dialer]
        CONTACTS[Contacts App]
        BROWSER[Browser]
    end

    subgraph "Cross-Profile Filter"
        F1["ACTION_DIAL<br/>FLAG_MANAGED_CAN_ACCESS_PARENT"]
        F2["ACTION_VIEW (http)<br/>FLAG_PARENT_CAN_ACCESS_MANAGED"]
    end

    subgraph "Work Profile"
        W_CONTACTS[Work Contacts]
        W_BROWSER[Work Browser]
    end

    PHONE --> F1 --> W_CONTACTS
    W_BROWSER --> F2 --> BROWSER
```

The `PolicyDefinition` for cross-profile widgets illustrates the engine
integration:

```java
// PolicyDefinition.java (referenced via ActiveAdmin)
private static final String TAG_CROSS_PROFILE_WIDGET_PROVIDERS =
    "cross-profile-widget-providers";
```

### 61.3.5  Work Mode Toggle

Users can turn the work profile on and off.  When the work profile is
paused, all work apps are suspended, notifications are hidden, and
work data is inaccessible.

The system broadcasts specific intents when the profile state changes:

```java
// DevicePolicyManagerService.java
import static android.content.Intent.ACTION_MANAGED_PROFILE_AVAILABLE;
import static android.content.Intent.ACTION_MANAGED_PROFILE_UNAVAILABLE;
```

The DPMS tracks the profile state and can suspend personal apps if the
work profile has been off for too long (COPE mode):

```java
// ActiveAdmin.java
private static final String TAG_SUSPEND_PERSONAL_APPS = "suspend-personal-apps";
private static final String TAG_PROFILE_MAXIMUM_TIME_OFF = "profile-max-time-off";
private static final String TAG_PROFILE_OFF_DEADLINE = "profile-off-deadline";
```

### 61.3.6  Personal Apps Suspension (COPE)

In organization-owned scenarios, the Profile Owner can suspend personal
apps if the work profile has been turned off beyond a configured deadline.
The `PersonalAppsSuspensionHelper` determines which personal apps to
suspend:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   PersonalAppsSuspensionHelper.java
public final class PersonalAppsSuspensionHelper {
    // Determines which personal apps to suspend, excluding:
    // - IME apps
    // - Accessibility services
    // - Default SMS app
    // - Required system apps
}
```

The suspension states are tracked in `DevicePolicyManager`:

```java
// DevicePolicyManager.java
public static final int PERSONAL_APPS_NOT_SUSPENDED = 0;
public static final int PERSONAL_APPS_SUSPENDED_EXPLICITLY = 1;
public static final int PERSONAL_APPS_SUSPENDED_PROFILE_TIMEOUT = 2;
```

### 61.3.7  Work Profile Data Isolation

The work profile achieves data isolation through multiple mechanisms:

```mermaid
graph TB
    subgraph "Isolation Layers"
        subgraph "File System"
            FS_P["/data/user/0/<br/>Personal data"]
            FS_W["/data/user/10/<br/>Work data"]
            FBE["File-Based Encryption<br/>Separate CE/DE keys"]
        end

        subgraph "Content Providers"
            CP_P["Personal Contacts<br/>content://contacts (user 0)"]
            CP_W["Work Contacts<br/>content://contacts (user 10)"]
        end

        subgraph "Account Manager"
            AM_P["Personal Accounts"]
            AM_W["Work Accounts"]
        end

        subgraph "Notification Shade"
            NS_P["Personal Notifications"]
            NS_W["Work Notifications<br/>(badged with briefcase)"]
        end
    end

    FBE --> FS_P
    FBE --> FS_W
```

Each isolation boundary is enforced independently:

1. **File system**: each user gets its own directory under `/data/user/`.
   With File-Based Encryption (FBE), each user's credential-encrypted (CE)
   storage has its own key.  When the work profile is locked, the CE key is
   evicted, making work data inaccessible.

2. **Content providers**: the framework routes queries to the correct user's
   content provider instance.  A personal app querying `content://contacts`
   sees only personal contacts unless cross-profile access is explicitly
   granted.

3. **Package visibility**: by default, apps in one profile cannot see apps
   in another profile.  The `PackageManager` filters results based on the
   calling user.

4. **Network**: the work profile can have its own VPN, proxy, and network
   preferences.  The DPMS configures these through `ConnectivityManager`:

```java
// DevicePolicyManagerService.java
import static android.net.ConnectivityManager.PROFILE_NETWORK_PREFERENCE_DEFAULT;
import static android.net.ConnectivityManager.PROFILE_NETWORK_PREFERENCE_ENTERPRISE;
import static android.net.ConnectivityManager
    .PROFILE_NETWORK_PREFERENCE_ENTERPRISE_BLOCKING;
import static android.net.ConnectivityManager
    .PROFILE_NETWORK_PREFERENCE_ENTERPRISE_NO_FALLBACK;
```

### 61.3.8  Work Profile Managed Subscriptions

On devices with eSIM support, the work profile can have its own managed
subscription:

```java
// frameworks/base/core/java/android/app/admin/ManagedSubscriptionsPolicy.java
public final class ManagedSubscriptionsPolicy implements Parcelable {
    // Controls how managed subscriptions are handled in the work profile
}
```

### 61.3.9  Keep Profiles Running

A relatively new feature allows profiles to keep running even when they
are in the "quiet" state:

```java
// DevicePolicyData.java
private static final String TAG_KEEP_PROFILES_RUNNING = "keep-profiles-running";
```

This is important when work apps must receive push notifications or sync
data. It applies even when the work profile is "paused" from the user's
perspective.

### 61.3.10  Work Profile Telephony

Work profiles have implications for telephony.  When the work profile is
paused, the DPMS can show notifications about missed work calls:

```java
// DevicePolicyManagerService.java (referenced string resources)
import static android.app.admin.DevicePolicyResources.Strings.Core
    .WORK_PROFILE_TELEPHONY_PAUSED_BODY;
import static android.app.admin.DevicePolicyResources.Strings.Core
    .WORK_PROFILE_TELEPHONY_PAUSED_TITLE;
import static android.app.admin.DevicePolicyResources.Strings.Core
    .WORK_PROFILE_TELEPHONY_PAUSED_TURN_ON_BUTTON;
```

### 61.3.11  Work Profile Deletion

When a work profile is deleted (either by the user, the admin, or due to
policy violations), the DPMS sends appropriate notifications:

```java
// Referenced string resources
import static android.app.admin.DevicePolicyResources.Strings.Core
    .WORK_PROFILE_DELETED_FAILED_PASSWORD_ATTEMPTS_MESSAGE;
import static android.app.admin.DevicePolicyResources.Strings.Core
    .WORK_PROFILE_DELETED_GENERIC_MESSAGE;
import static android.app.admin.DevicePolicyResources.Strings.Core
    .WORK_PROFILE_DELETED_ORG_OWNED_MESSAGE;
import static android.app.admin.DevicePolicyResources.Strings.Core
    .WORK_PROFILE_DELETED_TITLE;
```

---

## 61.4  Device Administration

### 61.4.1  DeviceAdminReceiver: The Admin Callback Interface

`DeviceAdminReceiver` is the base class for all device admin components.  It
extends `BroadcastReceiver` and provides callback methods for policy events:

```java
// frameworks/base/core/java/android/app/admin/DeviceAdminReceiver.java
public class DeviceAdminReceiver extends BroadcastReceiver {
    // Lifecycle callbacks
    public static final String ACTION_DEVICE_ADMIN_ENABLED
        = "android.app.action.DEVICE_ADMIN_ENABLED";
    public static final String ACTION_DEVICE_ADMIN_DISABLE_REQUESTED
        = "android.app.action.DEVICE_ADMIN_DISABLE_REQUESTED";
    public static final String ACTION_DEVICE_ADMIN_DISABLED
        = "android.app.action.DEVICE_ADMIN_DISABLED";

    // Password callbacks
    public static final String ACTION_PASSWORD_CHANGED
        = "android.app.action.ACTION_PASSWORD_CHANGED";
    public static final String ACTION_PASSWORD_FAILED
        = "android.app.action.ACTION_PASSWORD_FAILED";
    public static final String ACTION_PASSWORD_SUCCEEDED
        = "android.app.action.ACTION_PASSWORD_SUCCEEDED";
    public static final String ACTION_PASSWORD_EXPIRING
        = "android.app.action.ACTION_PASSWORD_EXPIRING";
}
```

```mermaid
classDiagram
    class BroadcastReceiver {
        +onReceive(Context, Intent)
    }

    class DeviceAdminReceiver {
        +onEnabled(Context, Intent)
        +onDisabled(Context, Intent)
        +onDisableRequested(Context, Intent)
        +onPasswordChanged(Context, Intent, UserHandle)
        +onPasswordFailed(Context, Intent, UserHandle)
        +onPasswordSucceeded(Context, Intent, UserHandle)
        +onPasswordExpiring(Context, Intent, UserHandle)
        +onProfileProvisioningComplete(Context, Intent)
        +onLockTaskModeEntering(Context, Intent, String)
        +onLockTaskModeExiting(Context, Intent)
        +onTransferOwnership(Context, ComponentName, ComponentName, PersistableBundle)
        +onComplianceAcknowledgementRequired(Context, Intent)
    }

    BroadcastReceiver <|-- DeviceAdminReceiver
```

### 61.4.2  Admin Lifecycle

The admin lifecycle follows a specific sequence:

```mermaid
stateDiagram-v2
    [*] --> Inactive : App installed
    Inactive --> Requested : User or system activates
    Requested --> Active : ACTION_DEVICE_ADMIN_ENABLED
    Active --> DisableRequested : User requests disable
    DisableRequested --> Active : User cancels
    DisableRequested --> Disabled : ACTION_DEVICE_ADMIN_DISABLED
    Disabled --> [*]

    Active --> DeviceOwner : Set as DO
    Active --> ProfileOwner : Set as PO

    DeviceOwner --> Active : clearDeviceOwnerApp
    ProfileOwner --> Active : clearProfileOwner
```

### 61.4.3  Password Policies

Password policies are among the most commonly used device admin capabilities.
Android supports two approaches:

**Legacy quality-based approach** (deprecated but still supported):

```java
// DevicePolicyManager.java
public static final int PASSWORD_QUALITY_UNSPECIFIED = 0;
public static final int PASSWORD_QUALITY_BIOMETRIC_WEAK = 0x8000;
public static final int PASSWORD_QUALITY_SOMETHING = 0x10000;
public static final int PASSWORD_QUALITY_NUMERIC = 0x20000;
public static final int PASSWORD_QUALITY_NUMERIC_COMPLEX = 0x30000;
public static final int PASSWORD_QUALITY_ALPHABETIC = 0x40000;
public static final int PASSWORD_QUALITY_ALPHANUMERIC = 0x50000;
public static final int PASSWORD_QUALITY_COMPLEX = 0x60000;
```

**Modern complexity-based approach** (recommended):

```java
// DevicePolicyManager.java
public static final int PASSWORD_COMPLEXITY_NONE = 0;
public static final int PASSWORD_COMPLEXITY_LOW = 0x10000;
public static final int PASSWORD_COMPLEXITY_MEDIUM = 0x30000;
public static final int PASSWORD_COMPLEXITY_HIGH = 0x50000;
```

The complexity bands map to concrete requirements:

| Complexity | PIN | Pattern | Password |
|-----------|-----|---------|----------|
| LOW | 4+ digits | any | 4+ chars |
| MEDIUM | 4+ digits, no repeating/ordered | N/A | 4+ chars |
| HIGH | 8+ digits, no repeating/ordered | N/A | 6+ chars incl. a non-numeric char |

A pattern only ever satisfies LOW (`PasswordMetrics` allows the pattern
credential type in the LOW and NONE buckets only). The HIGH minimum length
is 6 when the credential contains any non-numeric character, and 8
otherwise.

The `ActiveAdmin` class stores the password policy in a dedicated object:

```java
// ActiveAdmin.java
PasswordPolicy mPasswordPolicy = new PasswordPolicy();
// Fields include: quality, length, uppercase, lowercase,
// letters, numeric, symbols, nonletter, history length
```

### 61.4.4  Password Expiration

Admins can force periodic password changes:

```java
// ActiveAdmin.java
private static final String TAG_PASSWORD_EXPIRATION_DATE = "password-expiration-date";
private static final String TAG_PASSWORD_EXPIRATION_TIMEOUT = "password-expiration-timeout";
```

When a password expires, the `ACTION_PASSWORD_EXPIRING` broadcast is sent
to the admin.  The admin can then prompt the user to change their password.

### 61.4.5  Maximum Failed Password Attempts

Admins can configure automatic data wipe after too many failed unlock
attempts:

```java
// ActiveAdmin.java
private static final String TAG_MAX_FAILED_PASSWORD_WIPE = "max-failed-password-wipe";
```

When the threshold is exceeded, DPMS either wipes the work profile (for
a Profile Owner) or factory-resets the device (for a Device Owner).

### 61.4.6  Device Lock

The `USES_POLICY_FORCE_LOCK` policy allows an admin to immediately lock the
device or set a maximum idle time before automatic lock:

```java
// DeviceAdminInfo.java
public static final int USES_POLICY_FORCE_LOCK = 3;
```

```java
// ActiveAdmin.java
private static final String TAG_MAX_TIME_TO_UNLOCK = "max-time-to-unlock";
private static final String TAG_STRONG_AUTH_UNLOCK_TIMEOUT = "strong-auth-unlock-timeout";
```

When `lockNow()` is called, DPMS triggers strong authentication:

```java
// DevicePolicyManagerService.java (referenced constants)
import static com.android.internal.widget.LockPatternUtils.StrongAuthTracker
    .STRONG_AUTH_REQUIRED_AFTER_DPM_LOCK_NOW;
```

### 61.4.7  Encryption Policy

Admins can require storage encryption:

```java
// DeviceAdminInfo.java
public static final int USES_ENCRYPTED_STORAGE = 7;

// ActiveAdmin.java
private static final String TAG_ENCRYPTION_REQUESTED = "encryption-requested";
```

The DPMS queries encryption status through `DevicePolicyManager` constants:

```java
// DevicePolicyManager.java
public static final int ENCRYPTION_STATUS_ACTIVE_PER_USER = 5;
// Indicates file-based encryption is active
```

### 61.4.8  Camera Disable Policy

The camera disable policy is a boolean policy that can be set per-user or
globally:

```java
// DeviceAdminInfo.java
public static final int USES_POLICY_DISABLE_CAMERA = 8;

// ActiveAdmin.java
private static final String TAG_DISABLE_CAMERA = "disable-camera";
```

In the policy engine, camera disable uses the `TRUE_MORE_RESTRICTIVE`
resolution -- if any admin disables the camera, it stays disabled:

```mermaid
graph TD
    A1[Admin A: camera=disabled] --> ENGINE["Policy Engine<br/>MostRestrictive"]
    A2[Admin B: camera=enabled] --> ENGINE
    ENGINE --> RESULT[Resolved: camera=DISABLED]
    RESULT --> RESTR["Applied as UserManager.DISALLOW_CAMERA<br/>via PolicyEnforcerCallbacks.setUserRestriction"]
    RESTR --> CAMERA["Camera stack queries DPMS<br/>getCameraDisabled()"]
```

### 61.4.9  Screen Capture Disable

Similar to camera disable, screen capture can be disabled per-user:

```java
// ActiveAdmin.java
private static final String TAG_DISABLE_SCREEN_CAPTURE = "disable-screen-capture";
```

### 61.4.10  Keyguard Feature Disable

Admins can selectively disable keyguard features:

```java
// DeviceAdminInfo.java
public static final int USES_POLICY_DISABLE_KEYGUARD_FEATURES = 9;

// DevicePolicyManager.java (lock task features, related)
public static final int LOCK_TASK_FEATURE_KEYGUARD = ...;
public static final int LOCK_TASK_FEATURE_NOTIFICATIONS = ...;
public static final int LOCK_TASK_FEATURE_OVERVIEW = ...;
public static final int LOCK_TASK_FEATURE_GLOBAL_ACTIONS = ...;
public static final int LOCK_TASK_FEATURE_HOME = ...;
```

The `KEYGUARD_DISABLED_FEATURES` policy is handled specially in the engine:

```java
// PolicyDefinition.java (referenced)
static final PolicyDefinition<Integer> KEYGUARD_DISABLED_FEATURES = ...;
```

### 61.4.11  Factory Reset (Wipe)

The most drastic admin action is wiping the device:

```java
// DeviceAdminInfo.java
public static final int USES_POLICY_WIPE_DATA = 4;

// DevicePolicyManager.java (wipe flags)
public static final int WIPE_EXTERNAL_STORAGE = 0x0001;
public static final int WIPE_RESET_PROTECTION_DATA = 0x0002;
public static final int WIPE_EUICC = 0x0004;
public static final int WIPE_SILENTLY = 0x0008;
```

The DPMS implementation delegates to a `FactoryResetter`:

```java
// DevicePolicyManagerService.java, factoryResetIfDelayedEarlier()
FactoryResetter factoryResetter = FactoryResetter.newBuilder(mContext)
        .setReason(policy.mFactoryResetReason).setForce(true)
        // ... wipe flags from the persisted DevicePolicyData
        .build();
factoryResetter.factoryReset();
```

Factory reset can be delayed if the system is not fully booted:

```java
// DevicePolicyData.java
public static final int FACTORY_RESET_FLAG_ON_BOOT = 1;
public static final int FACTORY_RESET_FLAG_WIPE_EXTERNAL_STORAGE = 2;
public static final int FACTORY_RESET_FLAG_WIPE_EUICC = 4;
public static final int FACTORY_RESET_FLAG_WIPE_FACTORY_RESET_PROTECTION = 8;
```

### 61.4.12  Factory Reset Protection (FRP)

FRP prevents unauthorized factory resets.  The admin can configure which
accounts are allowed to unlock after a factory reset:

```java
// frameworks/base/core/java/android/app/admin/FactoryResetProtectionPolicy.java
public final class FactoryResetProtectionPolicy implements Parcelable {
    // Contains list of allowed accounts and whether FRP is enabled
}
```

### 61.4.13  Account Management

Admins can control which account types can be added or removed:

```java
// ActiveAdmin.java
private static final String TAG_DISABLE_ACCOUNT_MANAGEMENT = "disable-account-management";
private static final String TAG_ACCOUNT_TYPE = "account-type";
```

### 61.4.14  VPN Policy

Admins can enforce always-on VPN with lockdown mode:

```mermaid
graph LR
    subgraph "VPN Policy"
        CONF["Admin configures<br/>always-on VPN"]
        VPN_APP[VPN App]
        LOCKDOWN[Lockdown Mode]
    end

    subgraph "Network Stack"
        CONN[ConnectivityManager]
        FW[Firewall Rules]
    end

    CONF --> VPN_APP
    CONF --> LOCKDOWN
    LOCKDOWN --> FW
    VPN_APP --> CONN
    FW --> |"Block non-VPN<br/>traffic"| CONN
```

When lockdown mode is enabled:

- All network traffic is blocked until the VPN connects.
- If the VPN disconnects, traffic is blocked again.
- Certain system-level traffic (captive portal detection) may be exempted.

### 61.4.15  Permitted Services Control

Admins can restrict which accessibility services and input methods are allowed:

```java
// ActiveAdmin.java
private static final String TAG_PERMITTED_ACCESSIBILITY_SERVICES =
    "permitted-accessiblity-services";  // Note: typo preserved from source
private static final String TAG_PERMITTED_IMES = "permitted-imes";
private static final String TAG_PERMITTED_NOTIFICATION_LISTENERS =
    "permitted-notification-listeners";
```

This ensures that only approved accessibility services and keyboards are
used in the managed environment, preventing data leakage through malicious
input methods or accessibility services.

### 61.4.16  Metered Data Control

Admins can prevent specific apps from using metered (cellular) data:

```java
// ActiveAdmin.java
private static final String TAG_METERED_DATA_DISABLED_PACKAGES =
    "metered_data_disabled_packages";
```

### 61.4.17  Trust Agent Management

Admins can control trust agents (Smart Lock features):

```java
// ActiveAdmin.java
private static final String TAG_MANAGE_TRUST_AGENT_FEATURES =
    "manage-trust-agent-features";
private static final String TAG_TRUST_AGENT_COMPONENT_OPTIONS =
    "trust-agent-component-options";
private static final String TAG_TRUST_AGENT_COMPONENT = "component";
```

### 61.4.18  Nearby Streaming Policies

Admins can control nearby streaming of notifications and apps:

```java
// ActiveAdmin.java
private static final String TAG_NEARBY_NOTIFICATION_STREAMING_POLICY =
    "nearby-notification-streaming-policy";
private static final String TAG_NEARBY_APP_STREAMING_POLICY =
    "nearby-app-streaming-policy";
```

### 61.4.19  Organization Identity

The admin can set organization name and color for branding:

```java
// ActiveAdmin.java
private static final String TAG_ORGANIZATION_COLOR = "organization-color";
private static final String TAG_ORGANIZATION_NAME = "organization-name";
```

The organization name appears in Settings and in notifications related to
the managed profile.

### 61.4.20  Support Messages

Admins can set short and long support messages displayed to users:

```java
// ActiveAdmin.java
private static final String TAG_SHORT_SUPPORT_MESSAGE = "short-support-message";
private static final String TAG_LONG_SUPPORT_MESSAGE = "long-support-message";
```

The short message appears in the Settings app next to the admin entry.
The long message provides detailed information about the management policies.

### 61.4.21  Session Messages (Multi-User)

For multi-user devices (e.g., shared tablets), admins can set session
start/end messages:

```java
// ActiveAdmin.java
private static final String TAG_START_USER_SESSION_MESSAGE = "start_user_session_message";
private static final String TAG_END_USER_SESSION_MESSAGE = "end_user_session_message";
```

### 61.4.22  User Restrictions

Beyond the specific policy APIs, Device Owners and Profile Owners can set
user restrictions that limit device functionality:

```java
// ActiveAdmin.java
private static final String TAG_USER_RESTRICTIONS = "user-restrictions";
private static final String TAG_DEFAULT_ENABLED_USER_RESTRICTIONS =
    "default-enabled-user-restrictions";
private static final String TAG_RESTRICTION = "restriction";
```

Common user restrictions include:

```
UserManager.DISALLOW_INSTALL_APPS
UserManager.DISALLOW_UNINSTALL_APPS
UserManager.DISALLOW_CONFIG_WIFI
UserManager.DISALLOW_SHARE_LOCATION
UserManager.DISALLOW_MODIFY_ACCOUNTS
UserManager.DISALLOW_CONFIG_BLUETOOTH
UserManager.DISALLOW_USB_FILE_TRANSFER
UserManager.DISALLOW_DEBUGGING_FEATURES
UserManager.DISALLOW_CONFIG_VPN
UserManager.DISALLOW_FACTORY_RESET
UserManager.DISALLOW_REMOVE_MANAGED_PROFILE
UserManager.DISALLOW_ADD_USER
UserManager.DISALLOW_MOUNT_PHYSICAL_MEDIA
UserManager.DISALLOW_OUTGOING_CALLS
UserManager.DISALLOW_SMS
UserManager.DISALLOW_CELLULAR_2G
```

The policy engine handles user restrictions specially:

```java
// PolicyDefinition.java
static final int POLICY_FLAG_USER_RESTRICTION_POLICY = 1 << 4;
// "Add this flag to any policy that is a user restriction, the reason for
//  this is that there are some special APIs to handle user restriction
//  policies and this is the way we can identify them."
```

### 61.4.23  Lock Task Mode

Lock task mode pins the device to specific apps, useful for kiosks and
single-purpose devices:

```java
// DevicePolicyManager.java
public static final int LOCK_TASK_FEATURE_BLOCK_ACTIVITY_START_IN_TASK = ...;
public static final int LOCK_TASK_FEATURE_GLOBAL_ACTIONS = ...;
public static final int LOCK_TASK_FEATURE_HOME = ...;
public static final int LOCK_TASK_FEATURE_KEYGUARD = ...;
public static final int LOCK_TASK_FEATURE_NOTIFICATIONS = ...;
public static final int LOCK_TASK_FEATURE_OVERVIEW = ...;
public static final int LOCK_TASK_FEATURE_QUICK_SETTINGS = ...;
public static final int LOCK_TASK_FEATURE_SYSTEM_INFO = ...;
```

The policy definition uses `TopPriority` resolution:

```java
// PolicyDefinition.java
static PolicyDefinition<LockTaskPolicy> LOCK_TASK = new PolicyDefinition<>(
    new NoArgsPolicyKey(DevicePolicyIdentifiers.LOCK_TASK_POLICY),
    new TopPriority<>(List.of(
        EnforcingAdmin.getRoleAuthorityOf(ROLE_SYSTEM_FINANCED_DEVICE_CONTROLLER),
        EnforcingAdmin.DPC_AUTHORITY)),
    POLICY_FLAG_LOCAL_ONLY_POLICY,
    (LockTaskPolicy value, Context context, Integer userId, PolicyKey policyKey) ->
        PolicyEnforcerCallbacks.setLockTask(value, context, userId),
    new LockTaskPolicySerializer());
```

---

## 61.5  Managed Configurations

### 61.5.1  App Restrictions Framework

Managed configurations (also called app restrictions) allow an admin to
push key-value configuration to managed apps.  This is the primary mechanism
for configuring work apps without user interaction.

```mermaid
sequenceDiagram
    participant EMM as EMM Console
    participant DPC as DPC App
    participant DPM as DevicePolicyManager
    participant DPMS as DPMS
    participant APP as Managed App

    EMM->>DPC: Push config for com.example.mail
    DPC->>DPM: setApplicationRestrictions(admin,<br/>"com.example.mail", bundle)
    DPM->>DPMS: setApplicationRestrictions(...)
    DPMS->>DPMS: Persist to XML
    DPMS->>APP: Broadcast ACTION_APPLICATION_RESTRICTIONS_CHANGED

    APP->>DPM: getApplicationRestrictions(packageName)
    DPM->>DPMS: getApplicationRestrictions(...)
    DPMS-->>APP: Bundle with restrictions
```

### 61.5.2  Restriction Types

The restrictions are communicated as a `Bundle` containing typed key-value
pairs.  Apps declare their supported restrictions in an XML resource:

```xml
<!-- res/xml/app_restrictions.xml -->
<restrictions xmlns:android="http://schemas.android.com/apk/res/android">
    <restriction
        android:key="server_url"
        android:restrictionType="string"
        android:title="@string/server_url_title"
        android:description="@string/server_url_description"
        android:defaultValue="https://mail.example.com" />
    <restriction
        android:key="allow_personal_use"
        android:restrictionType="bool"
        android:title="@string/personal_use_title"
        android:defaultValue="false" />
    <restriction
        android:key="max_attachment_size"
        android:restrictionType="integer"
        android:title="@string/max_attachment_title"
        android:defaultValue="10" />
</restrictions>
```

Supported restriction types:

| Type | XML Value | Java Type |
|------|-----------|-----------|
| Boolean | `bool` | `boolean` |
| String | `string` | `String` |
| Integer | `integer` | `int` |
| Multi-select | `multi-select` | `String[]` |
| Choice | `choice` | `String` |
| Bundle | `bundle` | `Bundle` (nested) |
| Bundle array | `bundle_array` | `Parcelable[]` |

### 61.5.3  Delegation of App Restrictions

The app-restrictions capability can be delegated:

```java
// DevicePolicyManager.java
public static final String DELEGATION_APP_RESTRICTIONS = "delegation-app-restrictions";
```

This allows an EMM agent to delegate configuration management to a
purpose-built configuration app.

### 61.5.4  RestrictionsManager

Apps retrieve their managed configurations through `RestrictionsManager`:

```java
// android.content.RestrictionsManager
public Bundle getApplicationRestrictions() { ... }
public List<RestrictionEntry> getManifestRestrictions(String packageName) { ... }
```

The `RestrictionsReceiver` allows apps to receive asynchronous restriction
updates:

```java
// frameworks/base/core/java/android/service/restrictions/RestrictionsReceiver.java
// Referenced in DevicePolicyManager.java imports:
import android.service.restrictions.RestrictionsReceiver;
```

In `system_server`, `RestrictionsManagerService`
(`frameworks/base/services/restrictions/java/com/android/server/restrictions/RestrictionsManagerService.java:47-62`)
publishes `Context.RESTRICTIONS_SERVICE` via `RestrictionsManagerImpl`.
It brokers per-admin managed configuration queries alongside `DevicePolicyManager.getApplicationRestrictions()`:

- **Per-admin restriction queries**: `getApplicationRestrictionsPerAdminForUser()`
  (`RestrictionsManagerService.java:84-90`) delegates to
  `DevicePolicyManagerInternal.getApplicationRestrictionsPerAdminForUser()`.
- **Approval brokering**: `hasRestrictionsProvider()`, `requestPermission()`,
  `createLocalApprovalIntent()`, and `notifyPermissionResponse()`
  (`RestrictionsManagerService.java:93-202`) query `IDevicePolicyManager.getRestrictionsProvider()`.
  They route `ACTION_REQUEST_PERMISSION`, `ACTION_REQUEST_LOCAL_APPROVAL`, and
  `ACTION_PERMISSION_RESPONSE_RECEIVED` between managed apps and the registered provider.

### 61.5.5  Policy Engine Treatment

App restrictions use the `NON_COEXISTABLE_POLICY` flag, meaning each admin's
restrictions are stored independently rather than being merged:

```java
// PolicyDefinition.java
// POLICY_FLAG_NON_COEXISTABLE_POLICY = 1 << 3
// "admin policies should be treated independently of each other and should not
//  have any resolution logic applied... e.g. application restrictions set by
//  different admins for a single package should not be merged, but saved and
//  queried independent of each other."
```

### 61.5.6  Managed Configurations Architecture

```mermaid
graph TB
    subgraph "EMM Server"
        CONSOLE[Admin Console]
    end

    subgraph "DPC on Device"
        DPC[Device Policy Controller]
        DPC_STORE[Restriction Cache]
    end

    subgraph "Android Framework"
        DPM[DevicePolicyManager]
        DPMS_R[DPMS: Restrictions Storage]
        RM[RestrictionsManager]
    end

    subgraph "Managed App"
        APP[App Code]
        APP_XML[app_restrictions.xml]
    end

    CONSOLE --> |"Push config"| DPC
    DPC --> |"setApplicationRestrictions()"| DPM
    DPM --> |"Binder"| DPMS_R
    DPMS_R --> |"ACTION_APPLICATION_<br/>RESTRICTIONS_CHANGED"| APP
    APP --> |"getApplicationRestrictions()"| RM
    RM --> |"Query"| DPMS_R

    APP_XML --> |"Declare supported<br/>restrictions"| CONSOLE
```

### 61.5.7  Managed App Config for Common Use Cases

Common managed configuration patterns:

**VPN Configuration**:
```xml
<restriction android:key="vpn_server" android:restrictionType="string" />
<restriction android:key="vpn_protocol" android:restrictionType="choice"
    android:entries="@array/vpn_protocols"
    android:entryValues="@array/vpn_protocol_values" />
```

**Email Configuration**:
```xml
<restriction android:key="email_server" android:restrictionType="string" />
<restriction android:key="email_port" android:restrictionType="integer" />
<restriction android:key="use_ssl" android:restrictionType="bool" />
```

**Wi-Fi Configuration** (via DPC):
```xml
<restriction android:key="wifi_ssid" android:restrictionType="string" />
<restriction android:key="wifi_security_type" android:restrictionType="choice" />
```

---

## 61.6  COPE and Fully Managed Devices

### 61.6.1  Fully Managed Device Provisioning

A fully managed device is provisioned during the initial setup through
`provisionFullyManagedDevice()`:

```java
// frameworks/base/core/java/android/app/admin/FullyManagedDeviceProvisioningParams.java
public final class FullyManagedDeviceProvisioningParams implements Parcelable {
    @NonNull private final ComponentName mDeviceAdminComponentName;
    @NonNull private final String mOwnerName;
    private final boolean mLeaveAllSystemAppsEnabled;
    @Nullable private final String mTimeZone;
    private final long mLocalTime;
    @Nullable private final Locale mLocale;
    private final boolean mDeviceOwnerCanGrantSensorsPermissions;
    @NonNull private final PersistableBundle mAdminExtras;
    private final boolean mDemoDevice;
}
```

### 61.6.2  Provisioning Methods

Android supports multiple provisioning entry points:

```mermaid
graph TB
    subgraph "Provisioning Methods"
        QR[QR Code Scan]
        NFC[NFC Bump]
        ZTE["Zero-Touch<br/>Enrollment"]
        ADB["adb shell dpm<br/>set-device-owner"]
        CLOUD["Cloud Enrollment<br/>Knox/ZTE portal"]
    end

    subgraph "ManagedProvisioning App"
        MP["Managed Provisioning<br/>System App"]
    end

    subgraph "DevicePolicyManagerService"
        DPMS_PROV["provisionFullyManagedDevice()"]
        DPMS_SHELL["setActiveAdmin() +<br/>setDeviceOwner()"]
    end

    QR --> MP
    NFC --> MP
    ZTE --> MP
    ADB --> DPMS_SHELL
    CLOUD --> MP
    MP --> DPMS_PROV
```

The `dpm set-device-owner` shell command does not go through
`provisionFullyManagedDevice()` -- its handler in
`DevicePolicyManagerServiceShellCommand.runSetDeviceOwner()` calls
`setActiveAdmin()` followed by `setDeviceOwner()` directly.
`provisionFullyManagedDevice()` is the entry point used by the
ManagedProvisioning system app.

The provisioning intents:

```java
// DevicePolicyManager.java
public static final String ACTION_PROVISION_MANAGED_DEVICE
    = "android.app.action.PROVISION_MANAGED_DEVICE";
public static final String ACTION_PROVISION_MANAGED_PROFILE
    = "android.app.action.PROVISION_MANAGED_PROFILE";
public static final String ACTION_PROVISION_MANAGED_USER
    = "android.app.action.PROVISION_MANAGED_USER";
```

#### ManagedProvisioning Intent Parsing and Pre-Provisioning Setup

`packages/apps/ManagedProvisioning` orchestrates device and profile setup before calling `DevicePolicyManagerService`.
First, `MessageParser.parse()`
(`packages/apps/ManagedProvisioning/src/com/android/managedprovisioning/parser/MessageParser.java:58-66`)
delegates to `ExtrasProvisioningDataParser` (`parser/ExtrasProvisioningDataParser.java:114-118`).
This parser validates the provisioning action and intent extras into a `ProvisioningParams` model.

Next, `PreProvisioningActivityController`
(`preprovisioning/PreProvisioningActivityController.java:134,232-250`) checks whether provisioning should
hand off to the device management role holder (`DeviceManagementRoleHolderHelper`) or run on-platform
when `allowOffline` is set.
`PreProvisioningActivityBridgeImpl` (`preprovisioning/PreProvisioningActivityBridgeImpl.java:43-54`)
initializes `ConsentUiHelper` to display terms and disclaimers.
Before downloading a DPC, `EstablishNetworkConnectionController`
(`networkconnection/EstablishNetworkConnectionController.java:36,75-82`) queues `AddWifiNetworkTask` or
`ConnectMobileNetworkTask` to establish connectivity.

#### Ordered Task Pipeline and DPC Verification

`AbstractProvisioningController` (`provisioning/AbstractProvisioningController.java:50,96-168,221-237`)
executes subclasses of `AbstractProvisioningTask` (`task/AbstractProvisioningTask.java:37,116`) one by
one on a background `ProvisioningTaskHandler` thread.
Each task reports completion via `Callback.onSuccess()` or `Callback.onError()`.

Depending on the provisioning mode, controllers assemble distinct task sequences:

- **DPC download and verification**: `addDownloadAndInstallDeviceOwnerPackageTasks()`
  (`AbstractProvisioningController.java:193-213`), used by `AdminIntegratedFlowPrepareController`
  (`provisioning/AdminIntegratedFlowPrepareController.java:76-84`) and
  `DeviceOwnerProvisioningController` (`provisioning/DeviceOwnerProvisioningController.java:70-78`),
  chains `DownloadPackageTask` (`task/DownloadPackageTask.java:55,100-120`) with
  `VerifyAdminPackageTask` (`task/VerifyAdminPackageTask.java:50,93-135`) and `InstallPackageTask`.
  `VerifyAdminPackageTask` checks for the declared `DeviceAdminReceiver` and verifies either
  `packageChecksum` or `signatureChecksum`.
  In headless system user mode, the controller appends `InstallExistingPackageTask` for `USER_SYSTEM`.
- **Managed profile creation**: `ProfileOwnerProvisioningController` runs
  `CreateAndProvisionManagedProfileTask` (`task/CreateAndProvisionManagedProfileTask.java:44,76-132`).
  This task builds `ManagedProfileProvisioningParams` and calls
  `DevicePolicyManager.createAndProvisionManagedProfile()`.
- **Device owner and financed setup**: `DeviceOwnerProvisioningController` runs
  `ProvisionFullyManagedDeviceTask` (`task/ProvisionFullyManagedDeviceTask.java:45,79-133`) to invoke
  `DevicePolicyManager.provisionFullyManagedDevice()`.
  For financed devices, `FinancedDeviceProvisioningController`
  (`provisioning/FinancedDeviceProvisioningController.java:62`) schedules
  `DeviceOwnerInitializeProvisioningTask` (`task/DeviceOwnerInitializeProvisioningTask.java:31,39-73`)
  to configure timezone, time, and locale.
- **System app pruning**: `DeleteNonRequiredAppsTask`
  (`task/DeleteNonRequiredAppsTask.java:48,96-115`) uses `NonRequiredAppsLogic` to snapshot system apps
  and remove disallowed launcher packages via `PackageManager.deletePackageAsUser()`.

#### Finalization, OTA Migration, and DPMS Handoff

Once `DevicePolicyManagerService` establishes the admin, `PreFinalizationController.deviceManagementEstablished()`
(`finalization/PreFinalizationController.java:101-120`) updates the user provisioning state via
`UserProvisioningStateHelper`.
Outside Setup Wizard, it starts `SendDpcBroadcastService`
(`finalization/SendDpcBroadcastService.java:43,52-103`) immediately.
Inside Setup Wizard, `FinalizationController` (`finalization/FinalizationController.java:50,154-238`)
defers DPC notification until setup finishes, then broadcasts `ACTION_PROFILE_PROVISIONING_COMPLETE`
and commits finalized state.

After an OTA update, `PreBootListener` (`ota/PreBootListener.java:27,30-41`) handles
`Intent.ACTION_PRE_BOOT_COMPLETED` and invokes `OtaController.run()` (`ota/OtaController.java:58,94-205`).
`OtaController` migrates app snapshots (`MigrateSystemAppsSnapshotTask`), re-runs
`DeleteNonRequiredAppsTask` and `DisallowAddUserTask`, resets default cross-profile intent filters,
copies missing system IMEs into managed profiles, and runs `UpdateInteractAcrossProfilesAppOpTask`.

### 61.6.3  Device Owner Capabilities

A Device Owner has the broadest set of capabilities:

| Category | Capabilities |
|----------|-------------|
| **Network** | Set global proxy, configure Wi-Fi, set VPN, configure private DNS |
| **Security** | Enable security logging, enable network logging, generate attestation keys |
| **Apps** | Install/uninstall apps silently, hide apps, suspend apps, block uninstall |
| **System** | Set system update policy, reboot device, set time/timezone |
| **Users** | Create/remove users, switch users, set affiliation IDs |
| **Hardware** | Disable camera, disable screen capture, disable USB data |
| **Telephony** | Configure APNs, manage subscriptions |
| **Identity** | Set organization name, set device owner lock screen info |

### 61.6.4  COPE Architecture

COPE has no Device Owner.  Instead, the work-profile Profile Owner is flagged
as the profile owner of an organization-owned device.  This flag grants it a
limited set of device-wide powers over the personal side.  The key distinction at
provisioning time is the `mOrganizationOwnedProvisioning` flag:

```java
// ManagedProfileProvisioningParams.java
private final boolean mOrganizationOwnedProvisioning;
```

When this flag is true, the Profile Owner gains additional capabilities over
the personal profile:

1. **Suspend personal apps** when the work profile is off too long.
2. **Enforce password policies** on the device-level lock screen.
3. **Control network logging** for the entire device.
4. **Query device identifiers** (IMEI, serial number).

```mermaid
graph TB
    subgraph "COPE Device"
        subgraph "Personal Profile (User 0)"
            PP_APPS[Personal Apps]
            PP_SETTINGS[Personal Settings]
            PP_RESTRICT["IT-restricted:<br/>- Password complexity<br/>- Camera policy<br/>- App suspension"]
        end

        subgraph "Work Profile (User 10)"
            WP_APPS[Work Apps]
            WP_DPC[Profile Owner DPC]
            WP_CONFIG[Managed Configs]
            WP_FULL["Full IT control:<br/>- App install/remove<br/>- App restrictions<br/>- VPN<br/>- Certificates"]
        end

        WP_DPC --> |"org-owned<br/>privileges"| PP_RESTRICT
        WP_DPC --> WP_FULL
    end
```

### 61.6.5  COPE vs. Fully Managed Comparison

```
Feature                  | Fully Managed | COPE
-------------------------|---------------|------
Device Owner present     | Yes           | No (profile owner with elevated rights)
Personal apps allowed    | IT decision   | Yes (primary purpose)
Personal app visibility  | IT can see    | IT cannot see
Work profile exists      | Optional      | Yes
User can remove work     | No            | No (org-owned)
Factory reset control    | Full          | Via FRP
Personal app suspension  | N/A           | Yes (if work off too long)
```

### 61.6.6  Financed Devices

Android also supports a "financed device" mode for devices under a financing
agreement:

```java
// DevicePolicyManager.java
public static final int DEVICE_OWNER_TYPE_DEFAULT = 0;
public static final int DEVICE_OWNER_TYPE_FINANCED = 1;
```

Financed device controllers use the `ROLE_SYSTEM_FINANCED_DEVICE_CONTROLLER`
role and have specific priority in policy resolution:

```java
// PolicyDefinition.java (example: Lock task)
new TopPriority<>(List.of(
    EnforcingAdmin.getRoleAuthorityOf(ROLE_SYSTEM_FINANCED_DEVICE_CONTROLLER),
    EnforcingAdmin.DPC_AUTHORITY))
```

### 61.6.7  DeviceLock Module (`com.android.devicelock`)

Beyond Device Owner financing, AOSP provides a dedicated Mainline module under
`packages/modules/DeviceLock/` (APEX `com.android.devicelock`).
It coordinates device check-in, kiosk app provisioning, lock-state enforcement, and program
completion without making the kiosk app a full Device Owner.

#### DeviceLock Binder, Controller, and Policy Architecture

```mermaid
graph LR
    KIOSK["Creditor Kiosk App"] -->|"DeviceLockManager"| DLS["DeviceLockServiceImpl<br/>(system_server)"]
    DLS -->|"DeviceLockControllerConnectorImpl"| DLCS["DeviceLockControllerService<br/>(Controller APK)"]
    DLCS --> DSC["DeviceStateControllerImpl"]
    DLCS --> DPC["DevicePolicyControllerImpl"]
    DLCS --> FIN["FinalizationControllerImpl"]
    DSC --> PSC["ProvisionStateControllerImpl"]
    PSC --> DPC
    DPC --> LTM["LockTaskModePolicyHandler"]
    DPC --> URH["UserRestrictionsPolicyHandler"]
    DPC --> RPH["RolePolicyHandler"]
    FIN -->|"gRPC"| DF["DeviceFinalizeClientImpl"]
    DCW["DeviceCheckInWorker"] -->|"gRPC"| DC["DeviceCheckInClientImpl"]
```

The module spans three layers:

- **Framework client and system service**: `DeviceLockManager`
  (`packages/modules/DeviceLock/framework/java/android/devicelock/DeviceLockManager.java:59-61`,
  annotated `@SystemService(Context.DEVICE_LOCK_SERVICE)`) exposes `lockDevice()`, `unlockDevice()`,
  `isDeviceLocked()`, `clearDeviceRestrictions()`, `getDeviceId()`, `getKioskApps()`,
  `getEnrollmentType()`, and `notifyKioskSetupFinished()`.
  In `system_server`, `DeviceLockService`
  (`service/java/com/android/server/devicelock/DeviceLockService.java:37,55-58`) publishes
  `DeviceLockServiceImpl` (`service/java/com/android/server/devicelock/DeviceLockServiceImpl.java:91,196-214`).
  `DeviceLockServiceImpl` binds lazily per user through `DeviceLockControllerConnectorImpl`
  (`service/java/com/android/server/devicelock/DeviceLockControllerConnectorImpl.java:50,85-139,230-241`)
  to `DeviceLockControllerService` (`IDeviceLockControllerService`).
- **Controller state machines and policy handlers**: `DeviceLockControllerService`
  (`DeviceLockController/src/com/android/devicelockcontroller/DeviceLockControllerService.java:56,73-247`)
  delegates to three core controllers:
  - `ProvisionStateControllerImpl` (`policy/ProvisionStateControllerImpl.java:75,144-210,282-329`)
    drives the state machine across `UNPROVISIONED`, `PROVISION_IN_PROGRESS`, `PROVISION_PAUSED`,
    `PROVISION_FAILED`, `KIOSK_PROVISIONED`, and `PROVISION_SUCCEEDED`.
  - `DeviceStateControllerImpl` (`policy/DeviceStateControllerImpl.java:43,69-162`) tracks
    `LOCKED`, `UNLOCKED`, and terminal `CLEARED` device states.
  - `DevicePolicyControllerImpl` (`policy/DevicePolicyControllerImpl.java:83,112-165,292-366`)
    evaluates eight `PolicyHandler` implementations in response to state transitions.
    Among them, `LockTaskModePolicyHandler` (`policy/LockTaskModePolicyHandler.java:51,72-193`)
    configures lock-task allowlists and features for controller setup or kiosk lock screens.
    `UserRestrictionsPolicyHandler` (`policy/UserRestrictionsPolicyHandler.java:48,81-144`) enforces
    `DISALLOW_SAFE_BOOT`, optional `DISALLOW_INSTALL_UNKNOWN_SOURCES` and `DISALLOW_DEBUGGING_FEATURES`,
    and lock-time `DISALLOW_OUTGOING_CALLS`.
    `RolePolicyHandler` (`policy/RolePolicyHandler.java:35,48-119`) calls back into
    `DeviceLockServiceImpl.addFinancedDeviceKioskRole()` and `removeFinancedDeviceKioskRole()`
    (`DeviceLockServiceImpl.java:886-923`) to assign `ROLE_FINANCED_DEVICE_KIOSK`.
- **gRPC provisioning and finalization**: `DeviceCheckInWorker`
  (`provision/worker/DeviceCheckInWorker.java:55,98-148`) invokes `DeviceCheckInClientImpl`
  (`provision/grpc/impl/DeviceCheckInClientImpl.java:90,191-253`), a blocking gRPC client for
  `DeviceLockCheckinService` (`proto/checkin_service.proto:32-53`) with non-VPN network fallback.
  When the program completes, `FinalizationControllerImpl`
  (`policy/FinalizationControllerImpl.java:75,156-225`) transitions from `UNFINALIZED` to
  `FINALIZED_UNREPORTED`.
  It schedules `DeviceFinalizeClientImpl`
  (`provision/grpc/impl/DeviceFinalizeClientImpl.java:45,64-99`) to call
  `reportDeviceProgramComplete()`, then enters `FINALIZED` to clear state or disable the
  controller.
  See `§61.9.5` for Android 17 QPR2 offline secondary-user kiosk provisioning via
  `ProvisionHelperImpl`.

### 61.6.8  System Update Policy

Device Owners can control how system updates are applied:

```java
// Referenced in Owners.java
import android.app.admin.SystemUpdatePolicy;
import android.app.admin.SystemUpdateInfo;
```

Four update strategies:

- **Automatic** -- install updates as soon as available.
- **Windowed** -- install during a configured maintenance window.
- **Postpone** -- postpone updates for up to 30 days.
- **Freeze periods** -- block updates entirely during specified date ranges.

```java
// frameworks/base/core/java/android/app/admin/FreezePeriod.java
// A FreezePeriod is a repeating date range during which updates are
// blocked (e.g., during holiday sales); the admin installs them via
// SystemUpdatePolicy.setFreezePeriods(List<FreezePeriod>)
```

### 61.6.9  Always-On VPN

Device and profile owners can enforce always-on VPN:

```java
// ActiveAdmin.java
private static final String TAG_ALWAYS_ON_VPN_PACKAGE = "vpn-package";
```

When always-on VPN is configured, network traffic is blocked until the VPN
connects (lockdown mode).

---

## 61.7  Cross-Profile Communication

### 61.7.1  The Cross-Profile Boundary

The work/personal boundary is one of Android Enterprise's most important
security features.  By default, apps in one profile cannot see or interact
with apps or data in another profile.  Cross-profile communication must be
explicitly enabled through several mechanisms.

```mermaid
graph TB
    subgraph "Personal Profile"
        P_APP[Personal App]
        P_CONTACTS[Personal Contacts]
        P_CALENDAR[Personal Calendar]
    end

    subgraph "Cross-Profile Mechanisms"
        CPI["Cross-Profile<br/>Intent Filters"]
        CPA["CrossProfileApps<br/>API"]
        CPP["Cross-Profile<br/>Providers"]
        CPCP["Cross-Profile<br/>Calendar/Contacts"]
    end

    subgraph "Work Profile"
        W_APP[Work App]
        W_CONTACTS[Work Contacts]
        W_CALENDAR[Work Calendar]
    end

    P_APP --> CPI --> W_APP
    P_APP --> CPA --> W_APP
    P_CONTACTS <--> CPP <--> W_CONTACTS
    P_CALENDAR <--> CPCP <--> W_CALENDAR
```

### 61.7.2  Cross-Profile Intent Filters

The DPC controls which intents cross the profile boundary:

```java
// DevicePolicyManager.java
public void addCrossProfileIntentFilter(
    @Nullable ComponentName admin,
    IntentFilter filter,
    int flags) { ... }

public void clearCrossProfileIntentFilters(
    @Nullable ComponentName admin) { ... }
```

The flags control direction:

```java
// DevicePolicyManager.java
public static final int FLAG_PARENT_CAN_ACCESS_MANAGED = 0x0001;
// Intents sent from the work profile can resolve to personal (parent) apps

public static final int FLAG_MANAGED_CAN_ACCESS_PARENT = 0x0002;
// Intents sent from the personal (parent) profile can resolve to work apps
```

### 61.7.3  Default Cross-Profile Intent Filters

The system provides default cross-profile intent filters for essential
functionality even before the DPC configures any.  These typically include:

- **Phone calls**: allowing the personal dialer to show work contacts.
- **Web URLs**: allowing link navigation across profiles.
- **Settings**: allowing access to device settings from either profile.

### 61.7.4  CrossProfileApps API

The `CrossProfileApps` class provides a higher-level API for cross-profile
interaction:

```java
// frameworks/base/core/java/android/content/pm/CrossProfileApps.java
public class CrossProfileApps {

    public static final String ACTION_CAN_INTERACT_ACROSS_PROFILES_CHANGED =
        "android.content.pm.action.CAN_INTERACT_ACROSS_PROFILES_CHANGED";

    // Start an activity in another profile
    public void startMainActivity(
        ComponentName component, UserHandle targetUser) { ... }

    // Get profiles available for cross-profile interaction
    public List<UserHandle> getTargetUserProfiles() { ... }

    // Check if cross-profile interaction is allowed
    public boolean canInteractAcrossProfiles() { ... }
    public boolean canRequestInteractAcrossProfiles() { ... }
}
```

### 61.7.5  Cross-Profile App Manifest Declaration

Apps that want to interact across profiles declare this in their manifest:

```xml
<manifest>
    <application android:crossProfile="true">
        <!-- App can receive CAN_INTERACT_ACROSS_PROFILES_CHANGED
             in manifest receivers -->
    </application>
</manifest>
```

### 61.7.6  Work Contacts in Personal Apps

One of the most visible cross-profile features is showing work contacts
in the personal phone app.  This is controlled by multiple policies:

```java
// ActiveAdmin.java
private static final String TAG_DISABLE_CALLER_ID = "disable-caller-id";
private static final String TAG_DISABLE_CONTACTS_SEARCH = "disable-contacts-search";
private static final String TAG_DISABLE_BLUETOOTH_CONTACT_SHARING =
    "disable-bt-contacts-sharing";
```

The admin can independently control:

1. **Caller ID** across profiles (showing work contact names for incoming calls).
2. **Contact search** across profiles (finding work contacts from personal apps).
3. **Bluetooth contact sharing** (sharing work contacts via Bluetooth with car kits).

```mermaid
graph LR
    subgraph "Personal Side"
        DIALER[Phone Dialer]
        BT["Bluetooth<br/>Car Kit"]
    end

    subgraph "Policy Controls"
        CID["disableCallerId<br/>(per admin)"]
        CS["disableContactsSearch<br/>(per admin)"]
        BCS["disableBluetoothContactSharing<br/>(per admin)"]
    end

    subgraph "Work Contacts"
        WC[Work Contacts DB]
    end

    DIALER -->|"Caller ID lookup"| CID
    DIALER -->|"Contact search"| CS
    BT -->|"Contact sync"| BCS
    CID -->|"if allowed"| WC
    CS -->|"if allowed"| WC
    BCS -->|"if allowed"| WC
```

### 61.7.7  Cross-Profile Calendar

The admin can allow personal calendar apps to see work calendar events:

```java
// ActiveAdmin.java
private static final String TAG_CROSS_PROFILE_CALENDAR_PACKAGES =
    "cross-profile-calendar-packages";
private static final String TAG_CROSS_PROFILE_CALENDAR_PACKAGES_NULL =
    "cross-profile-calendar-packages-null";
```

### 61.7.8  Cross-Profile Widget Providers

Widget providers can be allowed to show work widgets on the personal
launcher:

```java
// ActiveAdmin.java
private static final String TAG_CROSS_PROFILE_WIDGET_PROVIDERS =
    "cross-profile-widget-providers";
private static final String TAG_PROVIDER = "provider";
```

The policy engine defines this as a specific policy:

```java
// PolicyDefinition.java (referenced)
static final PolicyDefinition<...> CROSS_PROFILE_WIDGET_PROVIDER = ...;
```

### 61.7.9  Cross-Profile Packages

Admins can configure a set of packages allowed for cross-profile communication:

```java
// ActiveAdmin.java
private static final String TAG_CROSS_PROFILE_PACKAGES = "cross-profile-packages";
```

### 61.7.10  Connected Work and Personal Apps

The `crossProfile` manifest attribute enables "connected" apps that work
across both profiles:

```xml
<!-- App manifest -->
<application android:crossProfile="true">
    <activity android:name=".MainActivity">
        <intent-filter>
            <action android:name="android.intent.action.MAIN" />
            <category android:name="android.intent.category.LAUNCHER" />
        </intent-filter>
    </activity>
</application>
```

When an app declares `crossProfile="true"`, it gains several capabilities:

1. It can receive the `CAN_INTERACT_ACROSS_PROFILES_CHANGED` broadcast
   in manifest receivers (not just dynamically registered ones).

2. The system may prompt the user to grant cross-profile interaction
   permission to the app.

3. The app can use `CrossProfileApps.canInteractAcrossProfiles()` to check
   whether it currently has permission.

### 61.7.11  Cross-Profile Data Sharing Patterns

Several patterns exist for sharing data across profiles:

```mermaid
graph TB
    subgraph "Pattern 1: Intent-Based"
        P1_SRC[Personal App] -->|"startActivity()"| P1_FILTER["Cross-Profile<br/>Intent Filter"]
        P1_FILTER -->|"Resolved"| P1_DST[Work App]
    end

    subgraph "Pattern 2: Provider-Based"
        P2_SRC[Personal App] -->|"ContentResolver.query()"| P2_PROV["Cross-Profile<br/>Content Provider"]
        P2_PROV -->|"Filtered results"| P2_DATA[Work Data]
    end

    subgraph "Pattern 3: Direct Start"
        P3_SRC[Personal App] -->|"CrossProfileApps<br/>.startMainActivity()"| P3_DST[Work App Instance]
    end

    subgraph "Pattern 4: Clipboard"
        P4_SRC["Work App<br/>(copy)"] -->|"Clipboard<br/>(if allowed)"| P4_DST["Personal App<br/>(paste)"]
    end
```

Each pattern has different security implications:

| Pattern | Control Level | Use Case |
|---------|--------------|----------|
| Intent-based | Admin configures filters | Opening links, sharing content |
| Provider-based | Admin + system control | Contacts, calendar lookup |
| Direct start | App + user + admin consent | Switching between personal/work instances |
| Clipboard | Admin-controlled | Copy-paste across profiles |

### 61.7.12  Cross-Profile Content Provider Access

The system provides special URIs for cross-profile provider access.
For contacts, the `ContactsContract.Directory` class provides:

```java
// DevicePolicyManager.java imports
import android.provider.ContactsContract.Directory;
```

Directories with the `ENTERPRISE` flag indicate work contacts available
to the personal profile.  The system enforces access based on the admin's
caller ID and contact search policies.

### 61.7.13  Profile Interaction Flow

The complete flow when a personal app tries to interact with a work app:

```mermaid
sequenceDiagram
    participant PA as Personal App
    participant AMS as ActivityManagerService
    participant PMS as PackageManagerService
    participant DPMS as DevicePolicyManagerService
    participant WA as Work App

    Note over DPMS,PMS: At policy-set time
    DPMS->>PMS: addCrossProfileIntentFilter(filter,<br/>sourceUser, targetUser)
    PMS->>PMS: Store in per-user<br/>CrossProfileIntentResolver

    Note over PA,PMS: At startActivity time -- PMS never calls DPMS
    PA->>AMS: startActivity(intent)
    AMS->>PMS: resolveActivity(intent, userId=0)

    PMS->>PMS: Check local resolvers<br/>(personal profile)

    PMS->>PMS: CrossProfileIntentResolverEngine<br/>matches stored filters

    alt Filter added with FLAG_MANAGED_CAN_ACCESS_PARENT
        PMS->>PMS: Resolve in work profile (userId=10)
        PMS-->>AMS: ResolveInfo (work app)
        AMS->>WA: Start activity in work profile
    else No match
        PMS-->>AMS: No cross-profile match
        AMS-->>PA: ActivityNotFoundException
    end
```

---

## 61.8  Compliance and Security

### 61.8.1  Security Logging

Security logging captures security-relevant events on the device.  The
`SecurityLogMonitor` class manages the log buffer:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   SecurityLogMonitor.java
class SecurityLogMonitor implements Runnable {
    // "A class managing access to the security logs. It maintains an internal
    //  buffer of pending logs to be retrieved by the device owner. The logs are
    //  retrieved from the logd daemon via JNI binding, and kept until device
    //  owner has retrieved to prevent loss of logs. Access to the logs from
    //  the device owner is rate-limited, and device owner is notified when the
    //  logs are ready to be retrieved. This happens every two hours, or when
    //  our internal buffer is larger than a certain threshold."
}
```

```mermaid
graph LR
    subgraph "Kernel/System"
        LOGD[logd daemon]
    end

    subgraph "SecurityLogMonitor"
        JNI[JNI Bridge]
        BUFFER[Internal Buffer]
        TIMER[2-hour Timer]
        THRESHOLD["1024 Entry<br/>Threshold"]
    end

    subgraph "Device Owner"
        DPC_SEC[DPC App]
        DPC_CB["onSecurityLogsAvailable()"]
    end

    LOGD -->|"Security events"| JNI
    JNI --> BUFFER

    TIMER -->|"Notify"| DPC_CB
    THRESHOLD -->|"Notify"| DPC_CB
    DPC_SEC -->|"retrieveSecurityLogs()"| BUFFER
```

Security events include:

- ADB connection/disconnection
- App process start and package install/uninstall failures (`TAG_PACKAGE_INSTALL_FAILED`, `TAG_PACKAGE_UNINSTALL_FAILED`)
- Keyguard dismissed/secured and user login/logout (`TAG_USER_LOGIN_ATTEMPT`, `TAG_USER_LOGOUT`)
- Media mount/unmount and Data Leak Prevention events (`TAG_DATA_LEAK_PREVENTION_EVENT`)
- OS startup/shutdown
- Password changes/failures
- Certificate installs
- Key generation events

#### Per-User Buffers and Streamlined Security Logging in Android 17 QPR2

In Android 17 QPR2, `SecurityLogMonitor` transitions from a single device-wide pending list to
per-user `UserLogState` buffers (`mUserLogStates` in `SecurityLogMonitor.java:123-164`).
The `isMultiUserLoggingEnabled()` check gates this path behind both
`Flags.policyStreamliningSecurityLoggingEnabled()` and `Flags.multiUserManagementReporting()`.

Under policy streamlining (`frameworks/base/core/java/android/app/admin/policy/Reporting.java:193-261`),
legacy global `SECURITY_LOGGING` splits into two `PolicyIdentifier<Integer>` definitions:

- **`Reporting.USER_SECURITY_LOGGING`** (`POLICY_SCOPE_USER`, `RESOURCE_PER_USER`): requires
  `MANAGE_DEVICE_POLICY_USER_SECURITY_LOGGING`. It captures only events within the target user or
  profile boundary.

- **`Reporting.DEVICE_SECURITY_LOGGING`** (`POLICY_SCOPE_DEVICE`, `RESOURCE_DEVICE_WIDE`): requires
  `MANAGE_DEVICE_POLICY_DEVICE_SECURITY_LOGGING`. It controls global events (such as volume mount or
  user login and logout) across the device.

`DEVICE_SECURITY_LOGGING` operates in non-redacting mode for Device Owners and Device Controllers
when all users are affiliated.  It operates in redacting mode for COPE Profile Owners and for
Device Controllers with non-affiliated users.  A Device Owner enables both
`DEVICE_SECURITY_LOGGING` and `USER_SECURITY_LOGGING` for full device-scope logging.

In `DevicePolicyManagerService.getSecurityLoggingTargetUserId()`
(`DevicePolicyManagerService.java:18740-18764`), callers map to distinct `mUserLogStates` entries:

- Device Owner maps to `UserHandle.USER_ALL`.

- Device Controller maps to `UserHandle.USER_SYSTEM` (sharing the buffer with device-wide events).

- COPE Profile Owner maps to its managed profile user ID.

- User Controller on a multi-user managed device maps to the target user ID.

During batch merging, `SecurityLogMonitor.mergeBatchLocked()` (`SecurityLogMonitor.java:673-695`)
iterates over `mUserLogStates`.  It filters events per buffer with
`SecurityLog.redactEvents(userLogs, canAccessNonUserSpecificEvent, accessingUser)`
(`SecurityLog.java:1174-1189`) and assigns each consumer an independent monotonic `mNextId` sequence.

Android 17 QPR2 also adds four `SecurityLog` tags (`SecurityLog.java:676-725`):

- `TAG_USER_LOGIN_ATTEMPT` (`FLAG_USER_LOGIN_ATTEMPT_SECURITY_LOGGING_ENABLED`): logs a user
  login attempt with a `UserHandle` and an integer success flag (`1` or `0`).

- `TAG_DATA_LEAK_PREVENTION_EVENT` (`FLAG_ENABLE_DATA_LEAK_PREVENTION`): carries a JSON-encoded
  `DataLeakPreventionEvent` written via `SecurityLog.writeDataLeakPreventionEvent()` (capped at
  4,000 UTF-8 bytes).

- `TAG_PACKAGE_INSTALL_FAILED` and `TAG_PACKAGE_UNINSTALL_FAILED`
  (`FLAG_PACKAGE_FAILURE_SECURITY_LOGGING_ENABLED`): record failed app installations or removals
  with a `UserHandle` and `PackageDetails`.

### 61.8.2  Audit Logging

In addition to security logging, Android supports audit logging:

```java
// PolicyDefinition.java
static PolicyDefinition<Boolean> AUDIT_LOGGING = new PolicyDefinition<>(
    new NoArgsPolicyKey(DevicePolicyIdentifiers.AUDIT_LOGGING_POLICY),
    TRUE_MORE_RESTRICTIVE,
    POLICY_FLAG_GLOBAL_ONLY_POLICY,
    PolicyEnforcerCallbacks::enforceAuditLogging,
    new BooleanPolicySerializer());
```

On the client side, `DevicePolicyManager` exposes audit logging through
`setAuditLogEnabled(boolean)` / `isAuditLogEnabled()` and a streaming callback
registered via `setAuditLogEventCallback(...)`.  The callback is delivered over
the `IAuditLogEventsCallback` AIDL interface:

```java
// frameworks/base/core/java/android/app/admin/DevicePolicyManager.java
public void setAuditLogEnabled(boolean enabled) { ... }
public boolean isAuditLogEnabled() { ... }
public void setAuditLogEventCallback(Executor executor,
        Consumer<List<SecurityEvent>> callback) {
    // wraps the consumer in an IAuditLogEventsCallback.Stub
}
```

Legacy security logging batches events. It notifies the admin only when a
buffer fills. Audit logging is different: it streams `SecurityEvent`s to the
registered callback as they are produced. This makes it usable for
near-real-time compliance monitoring. The corresponding server methods are
`setAuditLogEnabled(String callerPackage, boolean enabled)` and
`isAuditLogEnabled(String callerPackage)` on `IDevicePolicyManager`.

### 61.8.3  Network Logging

Network logging captures DNS queries and TCP connections:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   NetworkLogger.java
final class NetworkLogger {
    private final DevicePolicyManagerService mDpm;
    private final PackageManagerInternal mPm;
    private final AtomicBoolean mIsLoggingEnabled = new AtomicBoolean(false);
    private final int mTargetUserId;
}
```

The `NetworkLogger` registers a `INetdEventCallback` to intercept network
events:

```java
// NetworkLogger.java
private final INetdEventCallback mNetdEventCallback = new BaseNetdEventCallback() {
    @Override
    public void onDnsEvent(int netId, int eventType, int returnCode,
            String hostname, String[] ipAddresses, int ipAddressesCount,
            long timestamp, int uid) {
        if (!mIsLoggingEnabled.get()) return;
        if (!shouldLogNetworkEvent(uid)) return;
        DnsEvent dnsEvent = new DnsEvent(hostname, ipAddresses,
            ipAddressesCount, mPm.getNameForUid(uid), timestamp);
        sendNetworkEvent(dnsEvent);
    }

    @Override
    public void onConnectEvent(String ipAddr, int port,
            long timestamp, int uid) {
        if (!mIsLoggingEnabled.get()) return;
        // ... similar filtering and event creation
    }
};
```

The network logging handler batches events:

```java
// NetworkLoggingHandler.java
// (companion to NetworkLogger, handles batching and delivery)
```

```mermaid
sequenceDiagram
    participant NET as Network Stack
    participant NL as NetworkLogger
    participant NLH as NetworkLoggingHandler
    participant DPMS as DPMS
    participant DPC as DPC App

    NET->>NL: onDnsEvent(hostname, ips, uid)
    NL->>NL: shouldLogNetworkEvent(uid)?
    NL->>NLH: sendNetworkEvent(DnsEvent)

    NLH->>NLH: Buffer events<br/>(batch by time/count)

    NLH->>DPMS: Notify batch ready
    DPMS->>DPC: ACTION_NETWORK_LOGS_AVAILABLE

    DPC->>DPMS: retrieveNetworkLogs(batchToken)
    DPMS-->>DPC: List<NetworkEvent>
```

When `Flags.networkLogStreamingEnabled()` is active, admins can replace
batch polling with streaming delivery via
`DevicePolicyManager.setNetworkLogEventCallback()`
(`DevicePolicyManager.java:15816-15834`). The client wraps the callback in
`INetworkLogEventsCallback.Stub`
(`frameworks/base/core/java/android/app/admin/INetworkLogEventsCallback.aidl:23-25`),
which defines `oneway void onNewNetworkLogEvents(in ParceledListSlice<NetworkEvent> events)`.

`DevicePolicyManagerService.setNetworkLogEventsCallback()`
(`DevicePolicyManagerService.java:19056-19077`) enforces
`MANAGE_DEVICE_POLICY_NETWORK_LOGGING` and forwards the binder callback to
`NetworkLogger`. `NetworkLoggingHandler.setNetworkLogEventsCallback()`
(`NetworkLoggingHandler.java:174-206, 649-666`) switches from
`BatchMessageHandler` to `StreamingMessageHandler` while any callback is
registered, suppressing `DeviceAdminReceiver.onNetworkLogsAvailable()`.

### 61.8.4  Device Attestation

Device attestation allows the DPC to prove device identity to a remote
server using hardware-backed keys:

```java
// DevicePolicyManager.java
public static final int ID_TYPE_BASE_INFO = 1;   // Manufacturer info
public static final int ID_TYPE_SERIAL = 2;       // Serial number
public static final int ID_TYPE_IMEI = 4;         // IMEI
public static final int ID_TYPE_MEID = 8;         // MEID
public static final int ID_TYPE_INDIVIDUAL_ATTESTATION = 16; // Device-unique key
```

The attestation flow:

```mermaid
sequenceDiagram
    participant DPC as DPC App
    participant DPM as DevicePolicyManager
    participant KS as KeyStore
    participant TEE as TEE/StrongBox
    participant SRV as Remote Server

    DPC->>DPM: generateKeyPair("RSA", keySpec,<br/>ID_TYPE_SERIAL | ID_TYPE_IMEI)
    DPM->>KS: Generate key with attestation
    KS->>TEE: Create key in secure hardware
    TEE-->>KS: Attestation certificate chain

    KS-->>DPM: AttestedKeyPair
    DPM-->>DPC: AttestedKeyPair

    DPC->>DPC: Extract attestation certs
    DPC->>SRV: Send attestation chain

    SRV->>SRV: Verify chain against<br/>Google root certificate
    SRV->>SRV: Extract device properties<br/>from attestation extension
    SRV-->>DPC: Device verified
```

The generated key pair includes an attestation certificate chain that
can be verified against Google's root CA.  The attestation extension
contains device properties (OS version, patch level, boot state,
device IDs).

### 61.8.5  Attestation Certificate Chain Structure

The attestation certificate chain has a specific structure that remote
servers verify:

```mermaid
graph TB
    subgraph "Attestation Chain"
        ROOT["Google Hardware<br/>Attestation Root CA"]
        INTER["Intermediate CA<br/>Batch Certificate"]
        DEVICE["Device Attestation<br/>Certificate"]
        KEY["Key Attestation<br/>Certificate"]
    end

    ROOT --> INTER
    INTER --> DEVICE
    DEVICE --> KEY

    subgraph "Attestation Extension"
        EXT_OS["OS Version: 15"]
        EXT_PATCH["Patch Level: 2025-03-01"]
        EXT_BOOT["Boot State: verified"]
        EXT_ID["Device ID: serial/IMEI"]
        EXT_VB["Verified Boot State: green"]
        EXT_APP["App ID: SHA-256 of signing cert"]
    end

    KEY --> EXT_OS
    KEY --> EXT_PATCH
    KEY --> EXT_BOOT
    KEY --> EXT_ID
    KEY --> EXT_VB
    KEY --> EXT_APP
```

The attestation extension (OID 1.3.6.1.4.1.11129.2.1.17) contains:

| Field | Description |
|-------|-------------|
| `attestationVersion` | Attestation format version |
| `attestationSecurityLevel` | TEE or StrongBox |
| `keymasterVersion` | KeyMaster/KeyMint version |
| `keymasterSecurityLevel` | Execution environment |
| `attestationChallenge` | Server-provided challenge (nonce) |
| `uniqueId` | Device-unique ID (if requested) |
| `softwareEnforced` | Software-enforced key properties |
| `teeEnforced` | Hardware-enforced key properties |

Within `teeEnforced`, the server can verify:

- `osVersion` -- exact Android version
- `osPatchLevel` -- security patch level
- `rootOfTrust` -- verified boot state, public key, device locked state
- `attestationApplicationId` -- signing certificate of requesting app

### 61.8.6  Certificate Management

The DPC can install CA certificates and client certificates:

```java
// DevicePolicyManager.java (delegation)
public static final String DELEGATION_CERT_INSTALL = "delegation-cert-install";
public static final String DELEGATION_CERT_SELECTION = "delegation-cert-selection";
```

The `CertificateMonitor` tracks admin-installed certificates:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   CertificateMonitor.java
// Monitors CA certificates installed by the admin
```

### 61.8.7  Password Compliance Checking

The DPC can check if the current password meets requirements:

```java
// DevicePolicyManager.java
// isActivePasswordSufficient() - checks against admin's password policy
// getPasswordComplexity() - returns current complexity level

@RequiresPermission(REQUEST_PASSWORD_COMPLEXITY)
public static final String EXTRA_PASSWORD_COMPLEXITY =
    "android.app.extra.PASSWORD_COMPLEXITY";
```

The compliance action:

```java
// DevicePolicyManager.java
public static final String ACTION_CHECK_POLICY_COMPLIANCE
    = "android.app.action.CHECK_POLICY_COMPLIANCE";
```

### 61.8.8  Compliance Acknowledgement

Starting in Android 12, the system requires DPCs to acknowledge compliance
status:

```java
// DeviceAdminReceiver.java
public static final String ACTION_COMPLIANCE_ACKNOWLEDGEMENT_REQUIRED
    = "android.app.action.COMPLIANCE_ACKNOWLEDGEMENT_REQUIRED";
```

### 61.8.9  Security Patching Verification

The DPC can query the device's security patch level and enforce minimum
levels.  The DPMS imports system update query permissions:

```java
// DevicePolicyManagerService.java
import static android.Manifest.permission
    .MANAGE_DEVICE_POLICY_QUERY_SYSTEM_UPDATES;
```

### 61.8.10  USB Data Signaling Control

For high-security environments, USB data can be disabled:

```java
// DevicePolicyManagerService.java
import static android.Manifest.permission
    .MANAGE_DEVICE_POLICY_USB_DATA_SIGNALLING;
```

### 61.8.11  Memory Tagging Extension (MTE)

On supported hardware, the DPC can enable MTE for enhanced memory safety:

```java
// DevicePolicyManagerService.java
import static android.Manifest.permission.MANAGE_DEVICE_POLICY_MTE;

// PolicyDefinition.java
import static android.app.admin.DevicePolicyIdentifiers.MEMORY_TAGGING_POLICY;
```

### 61.8.12  Content Protection

The DPC can control content protection through a tri-state policy.  The
`DevicePolicyManager` constants are:

```java
// frameworks/base/core/java/android/app/admin/DevicePolicyManager.java
public static final int CONTENT_PROTECTION_NOT_CONTROLLED_BY_POLICY = 0;
public static final int CONTENT_PROTECTION_DISABLED = 1;
public static final int CONTENT_PROTECTION_ENABLED = 2;
```

`setContentProtectionPolicy`/`getContentProtectionPolicy` are routed through the
policy engine under `DevicePolicyIdentifiers.CONTENT_PROTECTION_POLICY`
(`"contentProtection"`), and the client API is gated by
`MANAGE_DEVICE_POLICY_CONTENT_PROTECTION`.  The default state,
`CONTENT_PROTECTION_NOT_CONTROLLED_BY_POLICY`, leaves the device's own content
protection setting untouched, distinguishing "no opinion" from an explicit
disable.

### 61.8.13  Stolen Device State

Android supports a device theft API:

```java
// DevicePolicyManager.java (flags)
import static android.app.admin.flags.Flags.FLAG_DEVICE_THEFT_API_ENABLED;

// DevicePolicyManagerService.java
import static android.Manifest.permission.QUERY_DEVICE_STOLEN_STATE;
```

### 61.8.14  Device Policy State

The DPC can query the complete device policy state:

```java
// frameworks/base/core/java/android/app/admin/DevicePolicyState.java
public final class DevicePolicyState implements Parcelable {
    // Complete snapshot of all active policies on the device
}
```

### 61.8.15  Enterprise-Specific ID

For privacy-preserving device identification, Android generates
enterprise-specific IDs:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   EnterpriseSpecificIdCalculator.java
// Generates a stable per-enterprise device ID without exposing
// hardware identifiers
```

### 61.8.16  Remote Bugreport

The DPC can request a bug report from the device:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   RemoteBugreportManager.java
// Manages remote bug report requests from the admin

// DevicePolicyData.java
private static final String TAG_LAST_BUG_REPORT_REQUEST = "last-bug-report-request";
```

### 61.8.17  Wi-Fi SSID Policy

Admins can control which Wi-Fi networks the device can connect to:

```java
// ActiveAdmin.java references WifiSsidPolicy
import android.app.admin.WifiSsidPolicy;

// Two modes:
import static android.app.admin.WifiSsidPolicy.WIFI_SSID_POLICY_TYPE_ALLOWLIST;
import static android.app.admin.WifiSsidPolicy.WIFI_SSID_POLICY_TYPE_DENYLIST;
```

In allowlist mode, only specified SSIDs can be connected to.  In denylist
mode, specified SSIDs are blocked.

### 61.8.18  Private DNS Policy

The admin can configure private DNS (DNS-over-TLS) settings:

```java
// DevicePolicyManager.java
public static final int PRIVATE_DNS_MODE_OFF = 1;
public static final int PRIVATE_DNS_MODE_OPPORTUNISTIC = 2;
public static final int PRIVATE_DNS_MODE_PROVIDER_HOSTNAME = 3;
public static final int PRIVATE_DNS_MODE_UNKNOWN = 0;

public static final int PRIVATE_DNS_SET_NO_ERROR = 0;
public static final int PRIVATE_DNS_SET_ERROR_HOST_NOT_SERVING = 1;
public static final int PRIVATE_DNS_SET_ERROR_FAILURE_SETTING = 2;
```

### 61.8.19  Preferential Network Service

For enterprise scenarios requiring dedicated network paths:

```java
// Referenced in ActiveAdmin
import android.app.admin.PreferentialNetworkServiceConfig;
```

This allows the admin to configure enterprise network preferences, ensuring
work traffic uses specific network slices or enterprise APNs.

### 61.8.20  APN Configuration (Telephony)

Device Owners can manage APN (Access Point Name) settings:

```java
// DevicePolicyManagerService.java
import static android.provider.Telephony.Carriers.DPC_URI;
import static android.provider.Telephony.Carriers.ENFORCE_KEY;
import static android.provider.Telephony.Carriers.ENFORCE_MANAGED_URI;
import static android.provider.Telephony.Carriers.INVALID_APN_ID;
```

### 61.8.21  Package Policy

Admins can control which packages are allowed for specific purposes:

```java
// Referenced in DevicePolicyManager
import android.app.admin.PackagePolicy;
// PackagePolicy allows allowlist/denylist of packages for specific
// capabilities (e.g., cross-profile intent handling)
```

### 61.8.22  Ephemeral Users

Device Owners can force ephemeral user creation. This makes sure all user data
is deleted when the user logs out:

```java
// ActiveAdmin.java
private static final String TAG_FORCE_EPHEMERAL_USERS = "force_ephemeral_users";
```

This is particularly useful for shared devices in education or retail
environments.

### 61.8.23  Protected Packages

The admin can protect specific packages from user interference:

```java
// DevicePolicyData.java
private static final String TAG_PROTECTED_PACKAGES = "protected-packages";
```

### 61.8.24  Bypass Role Qualifications

In some enterprise scenarios, the admin needs to grant roles to packages
that do not meet the normal qualification criteria:

```java
// DevicePolicyData.java
private static final String TAG_BYPASS_ROLE_QUALIFICATIONS =
    "bypass-role-qualifications";
```

### 61.8.25  Secondary Lock Screen

The admin can enable a secondary lock screen:

```java
// DevicePolicyData.java
private static final String TAG_SECONDARY_LOCK_SCREEN = "secondary-lock-screen";
```

This allows the DPC to implement an additional lock screen (e.g., for
compliance verification) that appears before or after the standard lock
screen.

### 61.8.26  App Exemptions

Admins can exempt specific apps from various system restrictions:

```java
// DevicePolicyManager.java
public static final int EXEMPT_FROM_ACTIVITY_BG_START_RESTRICTION = ...;
public static final int EXEMPT_FROM_DISMISSIBLE_NOTIFICATIONS = ...;
public static final int EXEMPT_FROM_HIBERNATION = ...;
public static final int EXEMPT_FROM_POWER_RESTRICTIONS = ...;
public static final int EXEMPT_FROM_SUSPENSION = ...;
```

These exemptions make sure that critical enterprise apps (like VPN clients
or management agents) continue to function even under battery optimization
or suspension policies.

### 61.8.27  Complete Compliance Architecture

```mermaid
graph TB
    subgraph "EMM Server"
        SRV_POLICY[Policy Configuration]
        SRV_COMPLIANCE[Compliance Engine]
        SRV_ATTEST[Attestation Verifier]
    end

    subgraph "Device"
        subgraph "DPC App"
            DPC_AGENT[Management Agent]
            DPC_COMPLIANCE[Compliance Checker]
        end

        subgraph "DPMS"
            SEC_LOG[Security Log Monitor]
            NET_LOG[Network Logger]
            CERT_MON[Certificate Monitor]
            ATTEST[Key Attestation]
        end

        subgraph "Hardware"
            TEE_HW[TEE / StrongBox]
            KS_HW[Hardware Keystore]
        end
    end

    SRV_POLICY --> |"Push policies"| DPC_AGENT
    DPC_AGENT --> |"Set policies"| SEC_LOG
    DPC_AGENT --> |"Set policies"| NET_LOG
    DPC_AGENT --> |"Install certs"| CERT_MON

    SEC_LOG --> |"Security events"| DPC_COMPLIANCE
    NET_LOG --> |"Network events"| DPC_COMPLIANCE
    DPC_COMPLIANCE --> |"Report status"| SRV_COMPLIANCE

    DPC_AGENT --> |"Request attestation"| ATTEST
    ATTEST --> |"Generate key"| TEE_HW
    TEE_HW --> |"Cert chain"| ATTEST
    ATTEST --> |"Attestation result"| SRV_ATTEST
```

### 61.8.28  Advanced Protection Mode as a System Admin

Android 16 introduced, and Android 17 expands, **Advanced Protection Mode
(AAPM)**. AAPM is a single user-facing toggle (Settings) that turns on a
hardened profile of security features at once.  Architecturally the interesting
part is *how* it enforces those features: AAPM is **not** part of DPMS and is
**not** a DPC.  It is a standalone system service.  It drives a handful of
existing device policies as a *system admin*.  It does this through the same
policy engine described in section 61.2.

The service and its client API live outside the devicepolicy package:

```java
// frameworks/base/services/core/java/com/android/server/security/advancedprotection/
//   AdvancedProtectionService.java                (the system service)
// frameworks/base/core/java/android/security/advancedprotection/
//   AdvancedProtectionManager.java                (the @SystemService client)
public static final String ADVANCED_PROTECTION_SYSTEM_ENTITY =
        "android.security.advancedprotection";
```

Each hardened capability is a "feature hook" under
`services/core/java/com/android/server/security/advancedprotection/features/`,
keyed by a stable feature id from `AdvancedProtectionManager`:

```java
// AdvancedProtectionManager.java
public static final int FEATURE_ID_DISALLOW_CELLULAR_2G = 0;
public static final int FEATURE_ID_DISALLOW_INSTALL_UNKNOWN_SOURCES = 1;
public static final int FEATURE_ID_DISALLOW_USB = 2;
public static final int FEATURE_ID_DISALLOW_WEP = 3;
public static final int FEATURE_ID_ENABLE_MTE = 4;
public static final int FEATURE_ID_DISALLOW_INSECURE_WIFI_AUTOJOIN = 5;
public static final int FEATURE_ID_RESTRICT_NON_TOOL_A11Y_SERVICES = 6;
public static final int FEATURE_ID_DISALLOW_DEBUGGING_FEATURES = 7;
public static final int FEATURE_ID_DISALLOW_STATE_CHANGE_VIA_ADB = 8;
```

The bridge into device policy is what ties this chapter together.
`MemoryTaggingExtensionHook`, for example, calls the *system* overload of
`setMtePolicy` rather than the public `ComponentName` one:

```java
// services/core/java/com/android/server/security/advancedprotection/features/
//   MemoryTaggingExtensionHook.java
mDevicePolicyManager.setMtePolicy(ADVANCED_PROTECTION_SYSTEM_ENTITY, mtePolicy);
```

That overload (`DevicePolicyManager.setMtePolicy(String systemEntity, int
policy)`) calls `IDevicePolicyManager.setMtePolicyBySystem(systemEntity,
policy)`, and DPMS records the value against a
`createSystemEnforcingAdmin(ADVANCED_PROTECTION_SYSTEM_ENTITY)` identity -- the
`system:` authority from section 61.2.10.  AAPM's MTE preference enters the
engine as just another admin's value.  So it coexists with any DPC's MTE policy
under the normal resolution rules instead of fighting it.

Five concrete hooks (each extending `AdvancedProtectionHook`) ship in the
`features/` directory in Android 17 QPR2:
`MemoryTaggingExtensionHook`, `DisallowInstallUnknownSourcesAdvancedProtectionHook`,
`DisallowCellular2GAdvancedProtectionHook`,
`DisallowDebuggingFeaturesAdvancedProtectionHook` (gated by
`android.security.Flags.aapmFeatureDisableDebuggingFeatures()`), and
`UsbDataAdvancedProtectionHook`.  Four of them route through DPMS as the
`system:` admin, using two different DPM calls.  MTE uses
`setMtePolicy(ADVANCED_PROTECTION_SYSTEM_ENTITY, ...)` as shown above.  The
install-unknown-sources, 2G, and debugging-features hooks pin a *global* user
restriction from the system entity, e.g.

```java
// DisallowInstallUnknownSourcesAdvancedProtectionHook.java
mDevicePolicyManager.addUserRestrictionGlobally(ADVANCED_PROTECTION_SYSTEM_ENTITY,
        UserManager.DISALLOW_INSTALL_UNKNOWN_SOURCES_GLOBALLY);
// DisallowCellular2GAdvancedProtectionHook.java -> ...DISALLOW_CELLULAR_2G
// DisallowDebuggingFeaturesAdvancedProtectionHook.java -> ...DISALLOW_DEBUGGING_FEATURES
```

`addUserRestrictionGlobally(systemEntity, ...)` still lands in DPMS.  It records
the restriction against the same system `EnforcingAdmin`.  So the user-restriction
sits in the policy engine alongside any DPC's value.  It is not written
straight into `UserManager`.  Separately, `DisallowStateChangeViaAdbAdvancedProtectionProvider`
(gated by `aapmEnterpriseIntegration()`) supports `FEATURE_ID_DISALLOW_STATE_CHANGE_VIA_ADB`.

The USB hook is the odd one out: it does **not** set
a user restriction at all.  On enable it toggles USB *data signaling* via
`setUsbDataSignalIfPossible(...)`.  The keyguard state gates this toggle.  The hook
disables the data line only while the device is locked.  It re-enables the line on
unlock, by way of `IUsbManagerInternal.enableUsbDataSignal`.  There is no `DISALLOW_USB`
`UserManager` constant; `FEATURE_ID_DISALLOW_USB` is only the hook's feature id.

#### Advanced Protection Hooks and DevicePolicyManagerService

```mermaid
graph LR
    subgraph "AdvancedProtectionService"
        TOGGLE["AAPM toggle<br/>(Settings)"]
        UIS_HOOK["DisallowInstallUnknownSources<br/>AdvancedProtectionHook"]
        G2_HOOK["DisallowCellular2G<br/>AdvancedProtectionHook"]
        DBG_HOOK["DisallowDebuggingFeatures<br/>AdvancedProtectionHook"]
        MTE_HOOK["MemoryTaggingExtensionHook"]
        USB_HOOK["UsbDataAdvancedProtectionHook"]
    end

    TOGGLE --> UIS_HOOK
    TOGGLE --> G2_HOOK
    TOGGLE --> DBG_HOOK
    TOGGLE --> MTE_HOOK
    TOGGLE --> USB_HOOK

    UIS_HOOK -- "addUserRestrictionGlobally<br/>(system:,<br/>DISALLOW_INSTALL_UNKNOWN_SOURCES_GLOBALLY)" --> DPMS["DevicePolicyManagerService<br/>(system EnforcingAdmin)"]
    G2_HOOK -- "addUserRestrictionGlobally<br/>(system:, DISALLOW_CELLULAR_2G)" --> DPMS
    DBG_HOOK -- "addUserRestrictionGlobally<br/>(system:, DISALLOW_DEBUGGING_FEATURES)" --> DPMS
    MTE_HOOK -- "setMtePolicy (system:)" --> DPMS
    USB_HOOK -- "enableUsbDataSignal<br/>(keyguard-gated)" --> USB["IUsbManagerInternal<br/>USB data signaling"]

    DPMS --> ENGINE["DevicePolicyEngine<br/>MostRestrictive for user restrictions<br/>TopPriority for MEMORY_TAGGING"]
```

A subtle but important rule: a DPC cannot silently undo AAPM.  The user
opted into Advanced Protection.  So several of these features are resolved with the
restrictive value pinned by the system admin.  An enterprise admin's "allow"
cannot relax a protection the user explicitly enabled.

### 61.8.29  Multi-User Managed Device Provisioning

Headless system user mode (section 61.1.10) needs a provisioning flow that does
not assume the Device Owner runs as the human-facing user.  Android 17 lands the
**multi-user managed device** provisioning path for exactly this case.  The new
client surface in `DevicePolicyManager` is:

```java
// frameworks/base/core/java/android/app/admin/DevicePolicyManager.java
public static final String ACTION_PROVISION_MULTIUSER_MANAGED_DEVICE =
        "android.app.admin.action.PROVISION_MULTIUSER_MANAGED_DEVICE";
public static final String ACTION_PROVISION_MULTIUSER_MANAGED_USER =
        "android.app.admin.action.PROVISION_MULTIUSER_MANAGED_USER";

// New provisioning result code
public static final int RESULT_MULTIUSER_MANAGED_DEVICE_PROVISIONED = 124;

// Kicks off the provisioning state machine (system API)
public void startMultiuserManagedDeviceProvisioning();
```

The parameter objects for the flow are the `Multiuser*ProvisioningParams`
family in `frameworks/base/core/java/android/app/admin/`
(`MultiuserManagedDeviceProvisioningParams.java`,
`MultiuserManagedUserProvisioningParams.java`, and their `*Transport.aidl`
parcelable forms).  Completion is reported through
`MultiuserDeviceProvisioningCompletion.java`.  The older
`MultiUserDeviceProvisioningParams` is being deprecated in favor of these.

Conceptually this separates "provision the device" from "provision a managed
user on that device".  The Device Owner is established against the headless
system user.  Managed users are then provisioned with their own owner state.
This is the provisioning counterpart to `HEADLESS_DEVICE_OWNER_MODE_SINGLE_USER`
and `HEADLESS_DEVICE_OWNER_MODE_AFFILIATED` from `DeviceAdminInfo`.

### 61.8.30  Policy Schema Versioning and Migration

The policy engine persists resolved state to disk (section 61.2.13).  So the
on-disk schema is versioned. This lets an OTA migrate older XML forward.  DPMS
pins the current schema version:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   DevicePolicyManagerService.java (lines 736, 773-777)
static final int DPMS_VERSION;
// ...
if (Flags.useAdminRecord()) {
    DPMS_VERSION = 7;
} else {
    DPMS_VERSION = 6;
}
// ... during boot:
upgrader.upgradePolicy(DPMS_VERSION);
```

`PolicyVersionUpgrader.upgradePolicy(int)` walks a chain of `if (currentVersion
== N)` steps from the persisted version up to `DPMS_VERSION`.  At each step it
rewrites policies and bumps the stored version.  For example, the version 5 -> 6
step flips the default of a boolean policy.  So a version-5 file loads with the
field set to the old default, before it is re-persisted at version 6.  In
Android 17 QPR2, `PolicyVersionUpgrader.java:137-141` adds a version 6 -> 7 step
(`upgradeAdminRecords()`) gated by `Flags.useAdminRecord()`.  It migrates
`mOrganizationId` and `mEnrollmentSpecificId` from `ActiveAdmin` into per-package
`AdminRecord` entries (`AdminRecord.java`).

A separate
`PolicyMigrator.migrateV1PoliciesToDevicePolicyEngineLocked()` handles the
one-time migration of pre-engine (Android 13 and earlier) policies -- permitted
input methods, account-management-disabled, and similar -- into the
`DevicePolicyEngine` representation.  Both run inside the DPMS lock during boot.
For this reason a first boot after a major upgrade does a small amount of policy
bookkeeping before management APIs become fully live.

### 61.8.31  Enterprise RCS Archival

A smaller Android 17 addition is enterprise control over which app receives
archived RCS messages.  `RcsArchivalAppTracker` tracks the single granted
archival package per user:

```java
// frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
//   RcsArchivalAppTracker.java
// "Tracks the enterprise RCS archival application."
// KEY_ARCHIVAL_PACKAGE = "messages_archival"
// Mapping: userId -> currently granted archival package name
```

It exists so that, on a managed device, the messaging-archival capability can be
delegated to a designated app (for compliance retention).  The capability can
then be revoked cleanly when that app changes.  It is not a free-for-all grant.

---

## 61.9  Android 17 QPR2 Enterprise Extensions

Android 17 QPR2 expands device management beyond DPMS into dedicated services and
Mainline modules.  Key additions include `DataLeakPreventionService`, updated
`SupervisionService` protections and app limits, XDR telemetry hooks, streamlined
connectivity policies, and offline `DeviceLock` provisioning.

### 61.9.1  DataLeakPreventionService and Policy Enforcement

`DataLeakPreventionService` (`frameworks/base/services/core/java/com/android/server/dataleakprevention/DataLeakPreventionService.java`)
centralizes policy evaluation and reporting for enterprise Data Leak Prevention (DLP).
`SystemServer.java:1720-1724` starts `DataLeakPreventionService.Lifecycle` when
`android.app.dataleakprevention.flags.Flags.enableDataLeakPrevention()` is enabled.

The client manager, `DataLeakPreventionManager`
(`frameworks/base/core/java/android/app/admin/dataleakprevention/DataLeakPreventionManager.java:40-44`),
registers under `Context.DATA_LEAK_PREVENTION_SERVICE` (`"data_leak_prevention"`).  It
exposes `@SystemApi` methods guarded by `CHECK_DATA_LEAK_PREVENTION`:

- `isDataLeakPreventionEnabled()`: uses a client `IpcDataCache` for fast user-level checks.

- `checkContentUriAccess()` and `checkContentUriOperation()`: evaluate content URI reads,
  grants, and copy/move/zip operations under `UI_HANDLING_MODE_SILENT`,
  `UI_HANDLING_MODE_SYSTEM_OWNED`, or `UI_HANDLING_MODE_CALLER_OWNED`.

- `checkPrintingAction()`: checks print jobs against active DLP rules.

Admins push rules through `DevicePolicyManager.setDataLeakPreventionRules(DataLeakPreventionRules)`
(`DevicePolicyManager.java:19913`, requiring `MANAGE_DEVICE_POLICY_DATA_LEAK_PREVENTION`).
`PolicyDefinition.DATA_LEAK_PREVENTION_RULES` (`PolicyDefinition.java:418-424`) uses
`LeastRecent` resolution.  `PolicyEnforcerCallbacks.setDataLeakPreventionRules()`
(`PolicyEnforcerCallbacks.java:556-573`) forwards updates to
`DataLeakPreventionManagerInternal.onDataLeakPreventionRulesPolicyChanged()`.

`PolicyEnforcerCallbacks.setScreenCaptureDisabled()` (`PolicyEnforcerCallbacks.java:542-548`)
also calls `setScreenCaptureDisallowedUser()`.  When no DLP screen-capture rules apply,
`DataLeakPreventionService` falls back to that Android Enterprise restriction.

Inside `system_server`, multiple subsystems query `DataLeakPreventionManagerInternal`:

- **WindowManagerService**: calls `checkScreenCaptureAction()`,
  `checkScreenRecordingAction()`, and `isScreenCaptureDisallowed()`.

- **UriGrantsManagerService**: calls `checkContentUriPermissionGrant()` and
  `checkContentUriPermissionCheck()`.

- **ActivityTaskManager**: registers `DataLeakPreventionActivityInterceptorCallback`
  (`DataLeakPreventionService.java:1453-1461`) at `PHASE_ACTIVITY_MANAGER_READY` to call
  `checkIntentSharingAction()`.

- **Clipboard and drag-and-drop**: call `isCheckOnClipboardReadRequired()`,
  `precheckClipboardReadAction()`, `checkClipboardReadAction()`, and
  `checkDragAndDropAction()`.

When a rule enables reporting and `SecurityLog.isLoggingEnabled()` is true,
`DataLeakPreventionEventReporter` (`DataLeakPreventionEventReporter.java:76-96`)
serializes events to JSON via `DataLeakPreventionEventCodec`.  It logs them through
`SecurityLog.writeDataLeakPreventionEvent()` (`TAG_DATA_LEAK_PREVENTION_EVENT`).  Separately,
`android.app.admin.policy.DataLeakPrevention` (`DataLeakPrevention.java`) defines streamlined
`PolicyIdentifier<Integer>` constants (`SCREEN_CAPTURE`, `ASSIST_CONTENT`,
`CONTENT_CAPTURE`, `UNIVERSAL_CLIPBOARD`, `PHYSICAL_MEDIA_ACCESS`).

Structured parameter and verdict objects carry URI policy checks across Binder:

- **URI check parameters**: `CheckContentUriAccessParams`
  (`frameworks/base/core/java/android/app/admin/dataleakprevention/CheckContentUriAccessParams.java:39-44`)
  bundles the target `Uri`, caller `uid`, optional `filePath`, and `modeFlags`.
  `CheckContentUriOperationParams` (`CheckContentUriOperationParams.java:37-63`)
  carries source and destination URIs plus `FILE_OPERATION_TYPE_*` constants
  (`COPY_AND_PASTE`, `MOVE`, `COMPRESS`).

- **Verdict transport**: `DataLeakPreventionService` wraps
  `DataLeakPreventionVerdictAllow`, `DataLeakPreventionVerdictBlock`
  (`DataLeakPreventionVerdictBlock.java:35`), or `DataLeakPreventionVerdictRedact`
  inside `DataLeakPreventionVerdictTransport`
  (`DataLeakPreventionVerdictTransport.java:33-53`) for IPC return over
  `IDataLeakPreventionManager.aidl:26-40`.

- **Out-of-process helper service**:
  `frameworks/base/core/java/android/service/dataleakprevention/IDataLeakPreventionHelperService.aidl:27-36`
  declares `oneway void computeContentUriContextForLogging(in Uri uri, in IFileContextForLoggingCallback callback)`.
  The companion `DataLeakPrevention` app implements
  `DataLeakPreventionHelperService`
  (`frameworks/base/packages/DataLeakPrevention/src/com/android/dataleakprevention/DataLeakPreventionHelperService.kt:25-33`),
  guarded by the signature permission
  `com.android.dataleakprevention.permission.MANAGE_DATA_LEAK_PREVENTION`
  (`AndroidManifest.xml:34-40`). Its `onComputeContentUriContextForLogging()`
  override remains a `TODO` stub in the current tree.

#### Data Leak Prevention Policy and Enforcement Flow

```mermaid
flowchart LR
    DPC["DPC / Admin"] -->|"setDataLeakPreventionRules()"| DPMS["DevicePolicyManagerService<br/>(DATA_LEAK_PREVENTION_RULES)"]
    DPMS -->|"onDataLeakPreventionRulesPolicyChanged()"| DLP["DataLeakPreventionService<br/>(DataLeakPreventionManagerInternal)"]
    WMS["WindowManagerService"] -->|"checkScreenCaptureAction()"| DLP
    UGMS["UriGrantsManagerService"] -->|"checkContentUriPermission*"| DLP
    ATM["ActivityTaskManager"] -->|"DataLeakPreventionActivity<br/>InterceptorCallback"| DLP
    DLP -->|"writeDataLeakPreventionEvent()"| SECLOG["SecurityLog<br/>(TAG_DATA_LEAK_PREVENTION_EVENT)"]
```

### 61.9.2  SupervisionService Updates and App Limits

`SupervisionService` (`frameworks/base/services/supervision/java/com/android/server/supervision/SupervisionService.java`)
manages platform parental controls (`Context.SUPERVISION_SERVICE`).  In Android 17 QPR2,
listener registration and teardown receive tighter enforcement:

- **Listener permissions**: `registerSupervisionListener()` and
  `unregisterSupervisionListener()` (`SupervisionService.java:537-567`) call
  `enforceCallerCanRegisterListener()` (`:1527-1532`), requiring system UID, `QUERY_USERS`,
  or `MANAGE_USERS` (plus `INTERACT_ACROSS_USERS` for cross-user calls).

- **Settings protection**: `ProtectedPackages.isSupervisionPackage()`
  (`frameworks/base/services/core/java/com/android/server/pm/ProtectedPackages.java:260-268`)
  protects the Settings app package while supervision is active for the user when
  `Flags.enableSupervisionPackageUsageApis()` is enabled.

- **Teardown unsuspension**: `clearAllDevicePoliciesAndSuspendedPackages()`
  (`SupervisionService.java:1288-1292`) calls
  `PackageManagerInternal.unsuspendForSuspendingPackage()` for
  `SupervisionManager.SUPERVISION_SYSTEM_ENTITY` when supervision is disabled.

Supervision also integrates per-app daily usage limits behind
`android.app.supervision.flags.Flags.enableSupervisionPackageUsageApis()`.
`SupervisionService.applyTimeLimitPolicy()` (`SupervisionService.java:716-763`) registers
limits with `UsageStatsManagerInternal.addAppUsageLimit()` under
`SUPERVISION_SYSTEM_ENTITY`.  When `LIMIT_REACHED_MS` (`0`) is hit, it suspends the app
via `PackageManagerInternal.setPackagesSuspendedBySystemEntity()`.  In Settings,
`SupervisionManageAllAppsScreen` (`packages/apps/Settings/src/com/android/settings/supervision/applimits/view/SupervisionManageAllAppsScreen.kt:63-64`)
and `SupervisionAppLimitEditorScreen` (`SupervisionAppLimitEditorScreen.kt:58-59`)
provide the Catalyst UI for these limits.

### 61.9.3  Advanced Security Telemetry (XDR) and FlatBuffers

Android 17 QPR2 adds internal telemetry hooks for extended detection and response (XDR).
`DevicePolicyManagerInternal` (`DevicePolicyManagerInternal.java:417-456`) defines
`AdvancedSecurityTelemetrySource` and `AdvancedSecurityTelemetrySourceType`
(`SECURITY_LOGS` and `NETWORK_LOGS`).  Privileged callers register and unregister pull
sources through `registerAdvancedSecurityTelemetrySource()` and
`unregisterAdvancedSecurityTelemetrySource()`.

In `DevicePolicyManagerService.java:16420-16465`, both methods are gated by
`android.app.admin.flags.Flags.xdrReportingEnabled()`.  The `NETWORK_LOGS` path passes
the source to `mNetworkLogger`.  For `SECURITY_LOGS`, `SecurityLogMonitor.setAdvancedSecurityTelemetrySource()`
(`SecurityLogMonitor.java:263-265`) remains a `TODO` placeholder in QPR2.

Companion schema definitions move from protobuf into FlatBuffers at
`system/security/security_telemetry/flatbuffer/security_telemetry.fbs` (namespace
`android.app.admin.advanced_security_telemetry`).  The schema models `TcbAttributes`
(`SecurityChipKind`), `NativeProcess` and `AppProcess` (inside `union Process`),
`AgentStartEvent`, `AgentHeartbeatEvent`, `ProcessExecEvent`, `ProcessTerminateEvent`,
`NetworkFlowEvent`, `NetworkSocketListenEvent`, and root table `SecurityTelemetryBatch`.

### 61.9.4  Streamlined Connectivity Policies and Managed Wi-Fi

`DeviceConnectivityManagement`
(`frameworks/base/core/java/android/app/admin/policy/DeviceConnectivityManagement.java`)
defines streamlined `PolicyIdentifier<Integer>` constants used with
`DevicePolicyManager.setPolicy()` and `getResolvedDeviceWidePolicy()`.  Two new Wi-Fi
policies target enterprise connectivity in Android 17 QPR2:

- **`Wifi.WIFI_NETWORK_SELECTION`** (`DeviceConnectivityManagement.java:435-436`, gated by
  `FLAG_POLICY_STREAMLINING_WIFI_NETWORK_SELECTION`): defines three values --
  `WIFI_NETWORK_SELECTION_NO_RESTRICTION` (`1`),
  `WIFI_NETWORK_SELECTION_MANAGED_WHEN_AVAILABLE` (`2`), and
  `WIFI_NETWORK_SELECTION_MANAGED_ONLY` (`3`).

    In `packages/modules/Wifi`, `WifiDevicePolicyChangeManager`
    (`WifiDevicePolicyChangeManager.java:106-134`, gated by `managed_wifi_for_mum`,
    `Flags.policyStreamlining()`, and `policy_streamlining_wifi_network_selection`) registers a
    `ResolvedDeviceWidePolicyCallback`.  `WifiPermissionsUtil.getWifiNetworkSelectionPolicy()`
    (`WifiPermissionsUtil.java:1468-1483`, checking the same three flags),
    `WifiNetworkSelector.isNetworkSelectionNeededForPolicy()`
    (`WifiNetworkSelector.java:463-495`), and `WifiServiceImpl.onWifiSelectionPolicyChange()`
    (`WifiServiceImpl.java:10535-10549`) enforce managed-network selection and disconnect
    unmanaged networks under `MANAGED_ONLY`.  `WifiTrackerLib` exposes matching checks in
    `WifiEntry.isManaged()` and `WifiEntry.isForceManagedWifiOnly()` (`WifiEntry.java:339-343`).

- **`Wifi.WIFI_TETHERING_MINIMUM_SECURITY_LEVEL`** (`DeviceConnectivityManagement.java:572-573`,
  gated by `FLAG_POLICY_STREAMLINING_WIFI_TETHERING_MINIMUM_SECURITY_LEVEL`): defines four
  minimum SoftAp security tiers -- `_ANY` (`1`), `_WPA2_PERSONAL` (`2`),
  `_WPA2_WPA3_PERSONAL` (`3`), and `_WPA3_PERSONAL` (`4`).

    In Android 17 QPR2, `RestrictedLockUtilsInternal.checkIfWifiTetheringSecurityLevelIsRestricted()`
    (`RestrictedLockUtilsInternal.java:1170-1208`) and Settings
    (`WifiTetherSecurityPreferenceController.java:109-121`, `WifiHotspotSecurityViewModel.java:77-84`)
    restrict disallowed hotspot security options in UI.  SoftAp enforcement in
    `packages/modules/Wifi` is not yet wired to this identifier in QPR2.

### 61.9.5  Cross-Profile AppSearch and Offline DeviceLock Kiosk Provisioning

Two adjacent modules tighten enterprise boundaries and provisioning in Android 17 QPR2:

- **AppSearch `ENTERPRISE_ACCESS` policy check**: this rule lives in
  `packages/modules/AppSearch/service/java/com/android/server/appsearch/visibilitystore/VisibilityCheckerImpl.java:444-457`.
  When `Flags.enableRestrictEnterpriseAccessWithoutPolicy()` is active, a schema may declare
  `SetSchemaRequest.ENTERPRISE_ACCESS` without an approved enterprise policy (such as
  `MANAGED_PROFILE_CONTACTS_ACCESS`).  In that case, the caller must hold
  `INTERACT_ACROSS_USERS_FULL`.

- **DeviceLock offline secondary-user kiosk provisioning**: building on the `DeviceLock`
  controller architecture in `§61.6.7`, `ProvisionHelperImpl`
  (`packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/policy/ProvisionHelperImpl.java:164-218,375-376,515-546`) handles offline kiosk setup.
  `GlobalParametersService.setTrustedKioskInstalled()` (`GlobalParametersService.java:126-129`,
  called at `ProvisionHelperImpl.java:215,375-376`) records whether a trusted kiosk app was
  provisioned over the network.  `GlobalParametersService.isTrustedKioskInstalled()`
  (`GlobalParametersService.java:122-124`) reports that state.  When true,
  `canEnsurePackageInstalledForCurrentUser()` checks `isPackageInstalledForAnyUser()`
  (`PackageManager.MATCH_ANY_USER`) and installs it via `installExistingPackage()`, letting
  secondary users provision offline during Setup Wizard.  QPR2 also marks five legacy flags
  `[DEPRECATED]` in `packages/modules/DeviceLock/flags/flags.aconfig:4-52`:
  `notify_kiosk_setup_finished`, `device_id_type_serial`, `get_enrollment_type`,
  `extra_device_lock_version`, and `clear_device_restrictions`.  QPR2 removes their code
  references and tests while retaining the flag declarations for exported container compatibility.

### 61.9.6  PolicyCallbackManager and Enabled Enterprise APIs

`PolicyCallbackManager`
(`frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyCallbackManager.java:38-45,281`)
implements `DevicePolicyEngine.PolicyChangeListener` to push resolved policy
updates to registered subscribers. `DevicePolicyManagerService` exposes
`addResolvedDeviceWidePolicyCallback()` and `addResolvedPerUserPolicyCallback()`
(`DevicePolicyManagerService.java:25630-25760`) when
`Flags.policyStreamliningSubscriptions()` is enabled.

`PolicyCallbackManager` tracks device-wide and per-user
`IDevicePolicyValueCallback` binders alongside `IBinder.DeathRecipient` entries.
When `onPolicyChanged()` fires (`PolicyCallbackManager.java:281-298`), it
converts `newPolicyValue` and `oldPolicyValue` via
`PolicyTransportValueConvertor` and invokes callbacks on its `Handler`.

Several `android.app.admin.flags` enterprise APIs and hardening checks are
also enabled in `cp3a` and `cp4a`:

- **WPA-personal Wi-Fi tier (`cp4a`)**: `DevicePolicyManager.WIFI_SECURITY_PERSONAL_WPA`
  (`DevicePolicyManager.java:2093`, value `4`, gated by
  `dpm_security_level_wpa_only`) adds a WPA-personal minimum Wi-Fi security
  level.

- **Admin transparency extras (`cp4a`)**: `DevicePolicyManager.EXTRA_ENFORCING_ADMIN`
  (`DevicePolicyManager.java:2323`, `enforcing_admin_extra_enabled`) and
  `EnforcingAdmin.getComponentName()` (`EnforcingAdmin.java:101`,
  `enforcing_admin_get_component_name_enabled`) pass the enforcing `EnforcingAdmin`
  and its optional component name in restriction intents (`RestrictedLockUtils.java:134`).

- **Managed eSIM transfer query (`cp4a`)**:
  `DevicePolicyManager.isOutgoingEsimTransferAllowed(int)`
  (`DevicePolicyManager.java:4516-4527`, `managed_esim_outgoing_transfer_policy`)
  checks whether policy permits transferring a managed eSIM subscription.

- **Coexisting `setTime` and role hardening (`cp4a`)**: `set_time_coexistence`
  (`DevicePolicyManagerService.java:15251-15254`) switches `setTime()` to
  `SET_TIME` permission checks via `CallerIdentity` so coexisting admins can
  set device time. `secure_adb_role_bypassing`
  (`DevicePolicyManagerService.java:10996-11001`) rejects setting a non-test-only
  profile owner when a non-default Device Policy Management role holder exists.

- **Policy transparency and FRP checks (`cp3a`)**:
  `policy_transparency_refactor_enabled` (`RestrictedPreferenceHelper.java:262`,
  `RestrictedLockUtilsInternal.java:199`) routes Settings restriction UI to the
  generic policy-transparency API. `use_hardened_frp_active_check`
  (`ChooseLockGeneric.java:476-480`) checks
  `PersistentDataBlockManager.isFactoryResetProtectionActive()` instead of
  assuming a zero data-block size clears Factory Reset Protection.

---

## 61.10  Try It

This section provides hands-on exercises to explore the Device Policy
framework using the AOSP source code and Android development tools.

### 61.10.1  Exercise 1: Inspect the DPMS Source

Examine the scale of the Device Policy Manager Service:

```bash
# Count lines in the main service file
wc -l frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java
# Expect a very large file -- DPMS is one of AOSP's largest system services

# Count all Java files in the devicepolicy package
find frameworks/base/services/devicepolicy/ -name "*.java" | wc -l

# List all policy definition constants
grep -n "static PolicyDefinition" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyDefinition.java

# Count the MANAGE_DEVICE_POLICY_* permissions imported by DPMS
grep "MANAGE_DEVICE_POLICY_" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java \
    | wc -l
```

### 61.10.2  Exercise 2: Explore the DPM Client API

```bash
# Count public API methods in DevicePolicyManager
grep -c "public.*(" \
    frameworks/base/core/java/android/app/admin/DevicePolicyManager.java

# List all delegation scopes
grep "DELEGATION_" \
    frameworks/base/core/java/android/app/admin/DevicePolicyManager.java \
    | grep "public static final"

# Find all PASSWORD_COMPLEXITY constants
grep "PASSWORD_COMPLEXITY_" \
    frameworks/base/core/java/android/app/admin/DevicePolicyManager.java

# List all provisioning-related actions
grep "ACTION_PROVISION" \
    frameworks/base/core/java/android/app/admin/DevicePolicyManager.java
```

### 61.10.3  Exercise 3: Build a Minimal Device Admin

Create a minimal device admin app to understand the admin component lifecycle.

**Step 1: Create the admin receiver**

```java
// MyDeviceAdminReceiver.java
package com.example.myadmin;

import android.app.admin.DeviceAdminReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.UserHandle;
import android.util.Log;

public class MyDeviceAdminReceiver extends DeviceAdminReceiver {
    private static final String TAG = "MyDeviceAdmin";

    @Override
    public void onEnabled(Context context, Intent intent) {
        Log.i(TAG, "Device admin enabled");
    }

    @Override
    public void onDisabled(Context context, Intent intent) {
        Log.i(TAG, "Device admin disabled");
    }

    @Override
    public void onPasswordChanged(Context context, Intent intent,
            UserHandle user) {
        Log.i(TAG, "Password changed for user: " + user);
    }

    @Override
    public void onPasswordFailed(Context context, Intent intent,
            UserHandle user) {
        Log.i(TAG, "Password failed for user: " + user);
    }

    @Override
    public void onPasswordSucceeded(Context context, Intent intent,
            UserHandle user) {
        Log.i(TAG, "Password succeeded for user: " + user);
    }
}
```

**Step 2: Create the admin policies XML**

```xml
<!-- res/xml/device_admin.xml -->
<device-admin xmlns:android="http://schemas.android.com/apk/res/android">
    <uses-policies>
        <limit-password />
        <watch-login />
        <force-lock />
        <wipe-data />
        <disable-camera />
    </uses-policies>
</device-admin>
```

**Step 3: Declare in manifest**

```xml
<receiver
    android:name=".MyDeviceAdminReceiver"
    android:exported="true"
    android:permission="android.permission.BIND_DEVICE_ADMIN">
    <meta-data
        android:name="android.app.device_admin"
        android:resource="@xml/device_admin" />
    <intent-filter>
        <action android:name="android.app.action.DEVICE_ADMIN_ENABLED" />
    </intent-filter>
</receiver>
```

**Step 4: Create a management activity**

```java
// AdminActivity.java
package com.example.myadmin;

import android.app.Activity;
import android.app.admin.DevicePolicyManager;
import android.content.ComponentName;
import android.content.Context;
import android.os.Bundle;
import android.util.Log;

public class AdminActivity extends Activity {
    private static final String TAG = "MyDeviceAdmin";
    private DevicePolicyManager mDPM;
    private ComponentName mAdminComponent;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        mDPM = (DevicePolicyManager)
            getSystemService(Context.DEVICE_POLICY_SERVICE);
        mAdminComponent = new ComponentName(this,
            MyDeviceAdminReceiver.class);

        if (mDPM.isAdminActive(mAdminComponent)) {
            Log.i(TAG, "Admin is active");
            logPolicyState();
        } else {
            Log.i(TAG, "Admin is NOT active");
        }
    }

    private void logPolicyState() {
        Log.i(TAG, "Password sufficient: "
            + mDPM.isActivePasswordSufficient());
        Log.i(TAG, "Encryption status: "
            + mDPM.getStorageEncryptionStatus());
        Log.i(TAG, "Camera disabled: "
            + mDPM.getCameraDisabled(mAdminComponent));
    }
}
```

### 61.10.4  Exercise 4: Set Up a Test Device Owner

Use ADB to explore device owner functionality on an emulator:

```bash
# Start a fresh emulator (factory reset state)
emulator -avd Pixel_8_API_35 -wipe-data

# After initial setup, set a device owner
# (must be done before the user completes setup)
adb shell dpm set-device-owner com.example.myadmin/.MyDeviceAdminReceiver

# Verify the device owner is set
adb shell dumpsys device_policy

# Examine the device policy XML
adb shell cat /data/system/device_owner_2.xml

# Inspect per-user policy data
adb shell cat /data/system/users/0/device_policies.xml
```

### 61.10.5  Exercise 5: Create and Inspect a Work Profile

```bash
# On an emulator with the DPC test app installed:

# List current users
adb shell pm list users

# Create a managed profile (using TestDPC or similar)
# After creation, list users again
adb shell pm list users
# Expected: UserInfo{10:Work profile:...}

# Inspect the work profile's policy data
adb shell cat /data/system/users/10/device_policies.xml

# List packages in the work profile
adb shell pm list packages --user 10

# Check cross-profile intent filters (search the full package dump;
# there is no dedicated dumpsys argument for them)
adb shell dumpsys package | grep -A 5 "CrossProfileIntentFilter"

# Toggle work mode: quiet mode is requested through
# UserManager.requestQuietModeEnabled() (normally by the launcher).
# ACTION_MANAGED_PROFILE_UNAVAILABLE is a protected broadcast the system
# sends AFTER quiet mode changes -- adb cannot broadcast it. From the
# shell, stopping/starting the profile user has a similar effect:
adb shell am stop-user 10
adb shell am start-user 10
```

### 61.10.6  Exercise 6: Explore Managed Configurations

```bash
# Query the Settings.System device_provisioned flag
# (app restrictions themselves can only be set through
#  DevicePolicyManager.setApplicationRestrictions from a DPC)
adb shell content call \
    --uri content://com.android.providers.settings \
    --method GET_system \
    --arg device_provisioned

# Dump the device policy state
adb shell dumpsys device_policy | grep -A 20 "Active Admins"

# Look for app restrictions in the policy dump
adb shell dumpsys device_policy | grep -A 10 "application-restrictions"
```

### 61.10.7  Exercise 7: Examine Policy Engine Resolution

Study how the policy engine resolves conflicting policies:

```bash
# Find all resolution mechanisms in the source
grep -r "class.*Resolution\|MostRestrictive\|TopPriority\|PackageSetUnion\|MostRecent" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/ \
    --include="*.java" -l

# List all policy definitions
grep "static.*PolicyDefinition" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyDefinition.java

# Find the policy enforcer callbacks
grep "static.*CompletableFuture" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyEnforcerCallbacks.java \
    | head -20
```

### 61.10.8  Exercise 8: Security and Network Logging

```bash
# Enable security logging (requires device owner)
adb shell dpm set-device-owner com.example.myadmin/.MyDeviceAdminReceiver
# Then programmatically:
# dpm.setSecurityLoggingEnabled(admin, true);

# Check security log state
adb shell dumpsys device_policy | grep -A 5 "Security Log"

# Check network logging state
adb shell dumpsys device_policy | grep -A 5 "Network Log"

# Examine the SecurityLogMonitor implementation
wc -l frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/SecurityLogMonitor.java

# Examine the NetworkLogger implementation
wc -l frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/NetworkLogger.java
```

### 61.10.9  Exercise 9: Trace a Policy Call Through the Stack

Follow the `setCameraDisabled()` call from the client API through to
enforcement:

```bash
# 1. Find the client-side method
grep -n "setCameraDisabled" \
    frameworks/base/core/java/android/app/admin/DevicePolicyManager.java | head -5

# 2. Find the AIDL interface method
grep -n "setCameraDisabled" \
    frameworks/base/core/java/android/app/admin/IDevicePolicyManager.aidl

# 3. Find the server-side implementation
grep -n "setCameraDisabled" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java | head -5

# 4. Find how the policy is resolved
grep -n "CAMERA\|camera.*disable" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyDefinition.java

# 5. Find the enforcer callback
grep -n "camera\|Camera" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyEnforcerCallbacks.java | head -5

# 6. Find how CameraService checks the policy
grep -rn "DevicePolicyCache\|isCameraDisabled\|CAMERA_DISABLED" \
    frameworks/base/services/core/ --include="*.java" | head -10
```

### 61.10.10  Exercise 10: Build a Complete DPC with Managed Config

Create a DPC that demonstrates managed configurations:

**Step 1: Create the managed app's restriction schema**

```xml
<!-- managed-app/res/xml/app_restrictions.xml -->
<restrictions xmlns:android="http://schemas.android.com/apk/res/android">
    <restriction
        android:key="server_url"
        android:restrictionType="string"
        android:title="Server URL"
        android:description="The server URL for syncing data"
        android:defaultValue="https://default.example.com" />
    <restriction
        android:key="auto_sync"
        android:restrictionType="bool"
        android:title="Auto Sync"
        android:description="Enable automatic data synchronization"
        android:defaultValue="true" />
    <restriction
        android:key="sync_interval_minutes"
        android:restrictionType="integer"
        android:title="Sync Interval"
        android:description="Minutes between automatic syncs"
        android:defaultValue="30" />
    <restriction
        android:key="allowed_file_types"
        android:restrictionType="multi-select"
        android:title="Allowed File Types"
        android:entries="@array/file_types"
        android:entryValues="@array/file_type_values" />
</restrictions>
```

**Step 2: Create the DPC that pushes config**

```java
// DPC: pushing restrictions to a managed app
public void configureApp(ComponentName admin) {
    DevicePolicyManager dpm = getSystemService(DevicePolicyManager.class);

    Bundle restrictions = new Bundle();
    restrictions.putString("server_url", "https://corp.example.com");
    restrictions.putBoolean("auto_sync", true);
    restrictions.putInt("sync_interval_minutes", 15);
    restrictions.putStringArray("allowed_file_types",
        new String[]{"pdf", "docx", "xlsx"});

    dpm.setApplicationRestrictions(admin,
        "com.example.managedapp", restrictions);
}
```

**Step 3: Managed app reads restrictions**

```java
// Managed app: reading restrictions
public void loadConfig() {
    RestrictionsManager rm = getSystemService(RestrictionsManager.class);
    Bundle restrictions = rm.getApplicationRestrictions();

    String serverUrl = restrictions.getString("server_url",
        "https://default.example.com");
    boolean autoSync = restrictions.getBoolean("auto_sync", true);
    int syncInterval = restrictions.getInt("sync_interval_minutes", 30);

    Log.i(TAG, "Server: " + serverUrl);
    Log.i(TAG, "Auto sync: " + autoSync);
    Log.i(TAG, "Interval: " + syncInterval + " min");
}

// Register for restriction changes
private void registerForChanges() {
    IntentFilter filter = new IntentFilter(
        Intent.ACTION_APPLICATION_RESTRICTIONS_CHANGED);
    registerReceiver(new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            loadConfig(); // Reload restrictions
        }
    }, filter);
}
```

### 61.10.11  Exercise 11: Explore the Ownership Transfer API

Device and profile ownership can be transferred between DPC apps:

```java
// DevicePolicyManager API
public void transferOwnership(ComponentName admin,
    ComponentName target, PersistableBundle bundle) { ... }
```

```bash
# Find the transfer ownership implementation
grep -n "transferOwnership" \
    frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java \
    | head -5

# Find the transfer metadata manager
cat frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/TransferOwnershipMetadataManager.java \
    | head -30
```

The `TransferOwnershipMetadataManager` tracks admin types during transfer:

```java
// TransferOwnershipMetadataManager.java
static final String ADMIN_TYPE_DEVICE_OWNER = "device-owner";
static final String ADMIN_TYPE_PROFILE_OWNER = "profile-owner";
```

### 61.10.12  Exercise 12: ADB Device Policy Commands

The DPMS provides a shell command interface:

```bash
# List all available dpm commands
adb shell dpm help

# Key commands:
adb shell dpm set-device-owner <component>
adb shell dpm set-profile-owner <component>
adb shell dpm remove-active-admin <component>
adb shell dpm set-active-admin <component>

# DevicePolicyManagerService also supports dumpsys
adb shell dumpsys device_policy

# Key sections in dumpsys output:
# - Device Owner
# - Profile Owner (per user)
# - Active Admins (per user)
# - Policy states
# - Affiliation IDs
# - Security/Network logging status
```

The shell command handler is implemented in:

```
frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/
    DevicePolicyManagerServiceShellCommand.java
```

### 61.10.13  Exercise 13: Cross-Profile Communication

Test cross-profile intent resolution:

```bash
# Verify the work profile exists
adb shell pm list users

# Check current cross-profile intent filters
adb shell dumpsys device_policy | grep -A 30 "cross-profile"

# Test intent resolution across profiles
# From personal profile, try to open a web URL
adb shell am start -a android.intent.action.VIEW \
    -d "https://example.com" --user 0

# Check if it resolves in the work profile
adb shell dumpsys activity activities | grep -B 2 -A 5 "example.com"
```

Programmatically configure cross-profile intent filters:

```java
// In the DPC, add a cross-profile filter for web browsing
DevicePolicyManager dpm = getSystemService(DevicePolicyManager.class);
ComponentName admin = new ComponentName(this,
    MyDeviceAdminReceiver.class);

IntentFilter filter = new IntentFilter();
filter.addAction(Intent.ACTION_VIEW);
filter.addCategory(Intent.CATEGORY_BROWSABLE);
filter.addDataScheme("https");

// Allow personal apps to open links in work browser
dpm.addCrossProfileIntentFilter(admin, filter,
    DevicePolicyManager.FLAG_MANAGED_CAN_ACCESS_PARENT);

// Allow work apps to open links in personal browser
dpm.addCrossProfileIntentFilter(admin, filter,
    DevicePolicyManager.FLAG_PARENT_CAN_ACCESS_MANAGED);
```

### 61.10.14  Exercise 14: Implement Password Complexity Enforcement

```java
// DPC: enforcing password complexity
public void enforcePasswordPolicy(ComponentName admin) {
    DevicePolicyManager dpm = getSystemService(DevicePolicyManager.class);

    // Modern approach: use password complexity
    // (requires targetSdk >= 31)
    dpm.setRequiredPasswordComplexity(PASSWORD_COMPLEXITY_HIGH);

    // Check if current password meets requirements
    boolean sufficient = dpm.isActivePasswordSufficient();
    Log.i(TAG, "Password sufficient: " + sufficient);

    if (!sufficient) {
        // Launch password change screen
        Intent intent = new Intent(
            DevicePolicyManager.ACTION_SET_NEW_PASSWORD);
        intent.putExtra(DevicePolicyManager.EXTRA_PASSWORD_COMPLEXITY,
            PASSWORD_COMPLEXITY_HIGH);
        startActivity(intent);
    }

    // Set maximum failed password attempts before wipe
    dpm.setMaximumFailedPasswordsForWipe(admin, 10);

    // Set maximum idle time before lock (5 minutes)
    dpm.setMaximumTimeToLock(admin, 5 * 60 * 1000);
}
```

### 61.10.15  Exercise 15: Device Attestation Verification

```java
// DPC: generate an attested key pair
public void performDeviceAttestation(ComponentName admin) {
    DevicePolicyManager dpm = getSystemService(DevicePolicyManager.class);

    try {
        KeyGenParameterSpec spec = new KeyGenParameterSpec.Builder(
                "attestation-key",
                KeyProperties.PURPOSE_SIGN | KeyProperties.PURPOSE_VERIFY)
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setAttestationChallenge(
                generateServerChallenge()) // nonce from server
            .build();

        AttestedKeyPair keyPair = dpm.generateKeyPair(admin, "EC", spec,
            DevicePolicyManager.ID_TYPE_SERIAL
                | DevicePolicyManager.ID_TYPE_IMEI);

        if (keyPair != null) {
            List<Certificate> chain = keyPair.getAttestationRecord();
            Log.i(TAG, "Attestation chain length: " + chain.size());

            // Send chain to server for verification
            sendAttestationToServer(chain);
        }
    } catch (Exception e) {
        Log.e(TAG, "Attestation failed", e);
    }
}

private byte[] generateServerChallenge() {
    // In production, this comes from the EMM server
    byte[] challenge = new byte[32];
    new java.security.SecureRandom().nextBytes(challenge);
    return challenge;
}
```

### 61.10.16  Exercise 16: Work Profile with Managed Config End-to-End

This exercise combines profile creation, app installation, and managed
configuration in a complete flow:

```java
// Step 1: Create work profile
public void setupWorkProfile() {
    DevicePolicyManager dpm = getSystemService(DevicePolicyManager.class);

    ManagedProfileProvisioningParams params =
        new ManagedProfileProvisioningParams.Builder(
            new ComponentName("com.example.dpc",
                "com.example.dpc.MyDeviceAdminReceiver"),
            "Corporate IT")
        .setProfileName("Work")
        .setOrganizationOwnedProvisioning(false) // BYOD mode
        .build();

    try {
        UserHandle workProfile =
            dpm.createAndProvisionManagedProfile(params);
        Log.i(TAG, "Work profile created: " + workProfile);
        configureWorkProfile(workProfile);
    } catch (ProvisioningException e) {
        Log.e(TAG, "Provisioning failed", e);
    }
}

// Step 2: Configure the work profile
private void configureWorkProfile(UserHandle workProfile) {
    DevicePolicyManager dpm = getSystemService(DevicePolicyManager.class);
    ComponentName admin = new ComponentName("com.example.dpc",
        "com.example.dpc.MyDeviceAdminReceiver");

    // Set password policy for work profile
    dpm.setRequiredPasswordComplexity(PASSWORD_COMPLEXITY_MEDIUM);

    // Configure cross-profile contacts
    // (allow personal phone app to see work contacts)
    // dpm.setCrossProfileContactsSearchDisabled(admin, false);

    // Push managed configuration to work email app
    Bundle emailConfig = new Bundle();
    emailConfig.putString("server", "mail.corp.example.com");
    emailConfig.putInt("port", 993);
    emailConfig.putBoolean("use_ssl", true);
    dpm.setApplicationRestrictions(admin,
        "com.example.workmail", emailConfig);

    // Set organization name
    dpm.setOrganizationName(admin, "Example Corp");
}
```

### 61.10.17  Key Source Files Reference

For further exploration, here are the critical source files:

| File | Purpose |
|------|---------|
| `frameworks/base/core/java/android/app/admin/DevicePolicyManager.java` | Client API |
| `frameworks/base/core/java/android/app/admin/DeviceAdminReceiver.java` | Admin callback interface |
| `frameworks/base/core/java/android/app/admin/DeviceAdminInfo.java` | Admin metadata parsing |
| `frameworks/base/core/java/android/app/admin/IDevicePolicyManager.aidl` | Binder interface |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java` | Service implementation |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyEngine.java` | Multi-admin policy resolution |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyDefinition.java` | Policy definitions and resolution mechanisms |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/ActiveAdmin.java` | Per-admin policy state |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/Owners.java` | DO/PO tracking |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyData.java` | Per-user policy data |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/EnforcingAdmin.java` | Admin identity in policy engine |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/SecurityLogMonitor.java` | Security event logging |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/NetworkLogger.java` | Network event logging |
| `frameworks/base/core/java/android/app/admin/INetworkLogEventsCallback.aidl` | Streaming network log callback interface |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PolicyCallbackManager.java` | Resolved policy subscription dispatcher |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/CertificateMonitor.java` | CA cert monitoring |
| `frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/PersonalAppsSuspensionHelper.java` | COPE personal app suspension |
| `frameworks/base/core/java/android/app/admin/ManagedProfileProvisioningParams.java` | Work profile provisioning params |
| `frameworks/base/core/java/android/app/admin/FullyManagedDeviceProvisioningParams.java` | Full management provisioning params |
| `frameworks/base/core/java/android/content/pm/CrossProfileApps.java` | Cross-profile interaction API |
| `frameworks/base/core/java/android/app/admin/FactoryResetProtectionPolicy.java` | FRP configuration |
| `frameworks/base/core/java/android/app/admin/policy/Reporting.java` | Streamlined `USER_SECURITY_LOGGING` and `DEVICE_SECURITY_LOGGING` |
| `frameworks/base/core/java/android/app/admin/policy/DeviceConnectivityManagement.java` | Streamlined Wi-Fi, USB, VPN, and SIM policies |
| `frameworks/base/services/core/java/com/android/server/dataleakprevention/DataLeakPreventionService.java` | Data Leak Prevention system service |
| `frameworks/base/core/java/android/service/dataleakprevention/IDataLeakPreventionHelperService.aidl` | Out-of-process DLP helper Binder interface |
| `frameworks/base/packages/DataLeakPrevention/src/com/android/dataleakprevention/DataLeakPreventionHelperService.kt` | Companion DLP helper service implementation |
| `frameworks/base/services/supervision/java/com/android/server/supervision/SupervisionService.java` | Platform supervision and app usage limits |
| `system/security/security_telemetry/flatbuffer/security_telemetry.fbs` | XDR security telemetry FlatBuffers schema |
| `packages/modules/Wifi/service/java/com/android/server/wifi/WifiDevicePolicyChangeManager.java` | Managed Wi-Fi policy listener |
| `packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/policy/ProvisionHelperImpl.java` | DeviceLock kiosk provisioning helper |
| `packages/modules/DeviceLock/framework/java/android/devicelock/DeviceLockManager.java` | `@SystemService` client API for DeviceLock |
| `packages/modules/DeviceLock/service/java/com/android/server/devicelock/DeviceLockServiceImpl.java` | `system_server` Binder service and kiosk role broker |
| `packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/DeviceLockControllerService.java` | Bound DeviceLock controller service |
| `packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/policy/ProvisionStateControllerImpl.java` | DeviceLock provisioning state machine |
| `packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/policy/DevicePolicyControllerImpl.java` | DeviceLock policy handler orchestrator |
| `packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/policy/FinalizationControllerImpl.java` | DeviceLock program completion and cleanup controller |
| `packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/provision/grpc/impl/DeviceCheckInClientImpl.java` | DeviceLock gRPC check-in client |
| `packages/apps/ManagedProvisioning/src/com/android/managedprovisioning/parser/MessageParser.java` | Provisioning intent and extras parser entry point |
| `packages/apps/ManagedProvisioning/src/com/android/managedprovisioning/preprovisioning/PreProvisioningActivityController.java` | Pre-provisioning role-holder and consent controller |
| `packages/apps/ManagedProvisioning/src/com/android/managedprovisioning/provisioning/AbstractProvisioningController.java` | Sequential `AbstractProvisioningTask` pipeline runner |
| `packages/apps/ManagedProvisioning/src/com/android/managedprovisioning/finalization/FinalizationController.java` | Post-provisioning DPC notification and state finalizer |
| `packages/apps/ManagedProvisioning/src/com/android/managedprovisioning/ota/OtaController.java` | Post-OTA managed device and profile migration runner |
| `frameworks/base/services/restrictions/java/com/android/server/restrictions/RestrictionsManagerService.java` | `RESTRICTIONS_SERVICE` broker for managed app configurations |

---

## Summary

The Android Enterprise framework is one of the most complex subsystems in AOSP,
spanning the core service and its client API.
Here are the key architectural insights:

1. **Management modes** (Fully Managed, Work Profile/BYOD, COPE) offer a
   spectrum from complete IT control to maximum user privacy.  The mode is set at
   provisioning time.  It fundamentally shapes what policies can
   be enforced.

2. **DevicePolicyManagerService** is the central policy broker and one of
   AOSP's largest system services.  It validates
   caller permissions and delegates to the policy engine for resolution.  It
   persists versioned state to XML (`DPMS_VERSION` is `7` with `AdminRecord`, or `6`).  It also
   notifies subsystems of policy changes.

3. **The DevicePolicyEngine** (introduced in Android 14) brings formal
   multi-admin policy resolution.  Android 17 ships eight resolution strategies:
   `MostRestrictive`, `TopPriority`, `MostRecent`, `LeastRecent`,
   `PackageSetUnion`, `ListUnion`, `FlagUnion`, and `StringSetIntersection`.
   It also has four admin authority
   kinds (`enterprise`, `device_admin`, `role:`, and `system:`).  This
   lets DPC admins, role-based admins, legacy device admins, and trusted system
   services such as Advanced Protection Mode coexist on the same policies.

4. **Work profiles** use Android's multi-user infrastructure to create
   a cryptographically separate container for work data.  Cross-profile
   communication is tightly controlled through intent filters, provider
   access policies, and the `CrossProfileApps` API.

5. **Security infrastructure** includes per-user `SecurityLogMonitor` buffers
   (`USER_SECURITY_LOGGING` and `DEVICE_SECURITY_LOGGING`), network logging,
   hardware-backed device attestation, `DataLeakPreventionService`, and XDR
   telemetry schemas (`security_telemetry.fbs`).

6. **Supervision and connectivity extensions** in Android 17 QPR2 tighten listener
   permissions, Settings protection, and per-app usage limits in `SupervisionService`.
   They also add streamlined `WIFI_NETWORK_SELECTION` and
   `WIFI_TETHERING_MINIMUM_SECURITY_LEVEL` policies, `AppSearch` `ENTERPRISE_ACCESS` checks,
   and offline secondary-user `DeviceLock` kiosk provisioning.

7. **The permission model** has evolved from requiring a specific admin
   `ComponentName` to fine-grained `MANAGE_DEVICE_POLICY_*` permissions.
   Non-DPC apps can now participate in device management through roles
   and delegation.
